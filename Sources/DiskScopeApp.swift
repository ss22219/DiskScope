import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

@main
struct DiskScopeApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 980, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
    }
}

struct DiskNode: Identifiable, Sendable {
    let id: String
    let name: String
    let url: URL
    let size: Int64
    let isDirectory: Bool
    let isRestricted: Bool
    let children: [DiskNode]

    var sortedChildren: [DiskNode] {
        children.sorted { lhs, rhs in
            if lhs.size == rhs.size { return lhs.name < rhs.name }
            return lhs.size > rhs.size
        }
    }
}

enum ScanError: LocalizedError {
    case missing(URL)

    var errorDescription: String? {
        switch self {
        case .missing(let url):
            return "找不到 \(url.path)"
        }
    }
}

enum FileScanner {
    private struct ChildDescriptor: Sendable {
        let name: String
        let url: URL
        let isDirectory: Bool
        let isSymbolicLink: Bool
        let fallbackSize: Int64
        let metadataMissing: Bool
    }

    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .fileAllocatedSizeKey,
        .totalFileAllocatedSizeKey,
        .fileSizeKey,
        .nameKey
    ]

    static func scanLevel(
        _ url: URL,
        progress: (@Sendable (DiskNode) -> Void)? = nil
    ) async throws -> DiskNode {
        if withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) {
            throw CancellationError()
        }

        var isDirectoryValue: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectoryValue) else {
            throw ScanError.missing(url)
        }

        let values = try? url.resourceValues(forKeys: keys)
        let name = values?.name ?? url.lastPathComponent.ifEmpty(url.path)
        let isDirectory = values?.isDirectory ?? isDirectoryValue.boolValue
        let isSymbolicLink = values?.isSymbolicLink ?? false

        if isSymbolicLink {
            return DiskNode(
                id: url.path,
                name: name,
                url: url,
                size: 0,
                isDirectory: isDirectory,
                isRestricted: false,
                children: []
            )
        }

        if !isDirectory {
            let size = Int64(values?.totalFileAllocatedSize
                ?? values?.fileAllocatedSize
                ?? values?.fileSize
                ?? 0)
            return DiskNode(
                id: url.path,
                name: name,
                url: url,
                size: max(size, 0),
                isDirectory: false,
                isRestricted: false,
                children: []
            )
        }

        let childURLs: [URL]
        do {
            childURLs = try FileManager.default
                .contentsOfDirectory(atPath: url.path)
                .map { url.appendingPathComponent($0) }
        } catch {
            return DiskNode(
                id: url.path,
                name: name,
                url: url,
                size: 0,
                isDirectory: true,
                isRestricted: true,
                children: []
            )
        }

        let visibleChildURLs = childURLs.filter { $0.lastPathComponent != ".DS_Store" }
        let descriptors = visibleChildURLs.map(makeDescriptor)

        let initialMeasurements = Dictionary(uniqueKeysWithValues: descriptors.map { descriptor in
            (
                descriptor.url.path,
                DiskMeasurement(
                    size: descriptor.isDirectory ? 0 : max(descriptor.fallbackSize, 0),
                    isRestricted: descriptor.metadataMissing
                )
            )
        })
        progress?(makeDirectoryNode(
            name: name,
            url: url,
            descriptors: descriptors,
            measurements: initialMeasurements
        ))

        let sizeMap = try await FastDiskScanner.measureChildren(
            of: url,
            childURLs: visibleChildURLs,
            progress: { measurements in
                progress?(makeDirectoryNode(
                    name: name,
                    url: url,
                    descriptors: descriptors,
                    measurements: measurements
                ))
            }
        )
        return makeDirectoryNode(
            name: name,
            url: url,
            descriptors: descriptors,
            measurements: sizeMap
        )
    }

    private static func makeDescriptor(for childURL: URL) -> ChildDescriptor {
        var info = stat()
        let status = childURL.path.withCString { pointer in
            Darwin.lstat(pointer, &info)
        }
        guard status == 0 else {
            return ChildDescriptor(
                name: childURL.lastPathComponent,
                url: childURL,
                isDirectory: false,
                isSymbolicLink: false,
                fallbackSize: 0,
                metadataMissing: true
            )
        }

        let kind = info.st_mode & S_IFMT
        let blocks = max(Int64(info.st_blocks), 0)
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: 512)
        return ChildDescriptor(
            name: childURL.lastPathComponent,
            url: childURL,
            isDirectory: kind == S_IFDIR,
            isSymbolicLink: kind == S_IFLNK,
            fallbackSize: overflow ? Int64.max : bytes,
            metadataMissing: false
        )
    }

    private static func makeDirectoryNode(
        name: String,
        url: URL,
        descriptors: [ChildDescriptor],
        measurements: [String: DiskMeasurement]
    ) -> DiskNode {
        let children = descriptors.map { descriptor in
            let measurement = measurements[descriptor.url.path]
            let measuredSize = descriptor.isSymbolicLink ? 0 : measurement?.size
            return DiskNode(
                id: descriptor.url.path,
                name: descriptor.name,
                url: descriptor.url,
                size: max(measuredSize ?? descriptor.fallbackSize, 0),
                isDirectory: descriptor.isDirectory,
                isRestricted: descriptor.metadataMissing || measurement?.isRestricted == true,
                children: []
            )
        }
        let size = children.reduce(Int64(0)) { partial, child in
            let (sum, overflow) = partial.addingReportingOverflow(child.size)
            return overflow ? Int64.max : sum
        }
        return DiskNode(
            id: url.path,
            name: name,
            url: url,
            size: size,
            isDirectory: true,
            isRestricted: false,
            children: children
        )
    }

}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}

private final class WeakBox<Value: AnyObject>: @unchecked Sendable {
    weak var value: Value?

    init(_ value: Value) {
        self.value = value
    }
}

@MainActor
final class ScanViewModel: ObservableObject {
    @Published var currentNode: DiskNode?
    @Published var navigationStack: [DiskNode] = []
    @Published var isScanning = false
    @Published var errorMessage: String?
    @Published var actionErrorMessage: String?

    private var scanTask: Task<Void, Never>?
    private var scanID = UUID()
    private var cache: [URL: (date: Date, node: DiskNode)] = [:]
    private let cacheLifetime: TimeInterval = 300

    init() {
        scanRoot(URL(fileURLWithPath: "/Applications"))
    }

    deinit {
        scanTask?.cancel()
    }

    func scanRoot(_ url: URL) {
        navigationStack = []
        scan(url, useCache: true)
    }

    private func scan(_ url: URL, useCache: Bool) {
        scanTask?.cancel()
        let requestID = UUID()
        scanID = requestID
        isScanning = true
        errorMessage = nil

        if useCache,
           let cached = cache[url],
           Date().timeIntervalSince(cached.date) < cacheLifetime {
            currentNode = cached.node
            isScanning = false
            return
        }
        currentNode = nil

        let owner = WeakBox(self)
        scanTask = Task { [owner] in
            do {
                let node = try await FileScanner.scanLevel(url) { partialNode in
                    Task { @MainActor in
                        guard let model = owner.value, model.scanID == requestID else { return }
                        model.currentNode = partialNode
                    }
                }

                guard let model = owner.value,
                      !Task.isCancelled,
                      model.scanID == requestID else { return }
                model.cache[url] = (Date(), node)
                model.currentNode = node
                model.isScanning = false
            } catch is CancellationError {
                return
            } catch {
                owner.value?.errorMessage = error.localizedDescription
                owner.value?.isScanning = false
            }
        }
    }

    func open(_ node: DiskNode) {
        guard node.isDirectory else { return }
        if let currentNode { navigationStack.append(currentNode) }
        scan(node.url, useCache: true)
    }

    func goBack() {
        guard let previous = navigationStack.popLast() else { return }
        scan(previous.url, useCache: true)
    }

    func refresh() {
        guard let currentNode else { return }
        cache.removeAll()
        scan(currentNode.url, useCache: false)
    }

    func cancelScan() {
        scanTask?.cancel()
        isScanning = false
    }

    func revealInFinder(_ node: DiskNode) {
        NSWorkspace.shared.activateFileViewerSelecting([node.url])
    }

    func moveToTrash(_ node: DiskNode) {
        guard !isProtectedFromDeletion(node.url) else {
            actionErrorMessage = "为了避免损坏系统，这个位置不能从 DiskScope 删除。"
            return
        }
        let currentURL = currentNode?.url
        Task { [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) {
                    var resultingURL: NSURL?
                    try FileManager.default.trashItem(at: node.url, resultingItemURL: &resultingURL)
                }.value
                self?.cache.removeAll()
                if let currentURL {
                    self?.scan(currentURL, useCache: false)
                }
            } catch {
                self?.actionErrorMessage = error.localizedDescription
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = ScanViewModel()

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model, chooseFolder: chooseFolder)
                .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 260)
        } detail: {
            ZStack {
                Color(nsColor: .windowBackgroundColor).ignoresSafeArea()

                if let node = model.currentNode {
                    NodeDashboard(
                        node: node,
                        canGoBack: !model.navigationStack.isEmpty,
                        goBack: model.goBack,
                        openNode: model.open,
                        revealNode: model.revealInFinder,
                        deleteNode: model.moveToTrash
                    )

                    if model.isScanning {
                        VStack {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("扫描中，结果会持续更新；现在就可以继续浏览")
                                    .font(.callout.weight(.medium))
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial)
                            Divider()
                            Spacer()
                        }
                    }
                } else if model.isScanning {
                    VStack(spacing: 14) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在计算磁盘占用…")
                            .font(.headline)
                        Text("文件越多，扫描时间越长")
                            .foregroundStyle(.secondary)
                    }
                } else if let message = model.errorMessage {
                    ContentUnavailableView(
                        "扫描失败",
                        systemImage: "exclamationmark.triangle",
                        description: Text(message)
                    )
                }
            }
        }
        .toolbar {
            if model.isScanning {
                ToolbarItem {
                    Button(action: model.cancelScan) {
                        Label("停止扫描", systemImage: "stop.fill")
                    }
                }
            }
            ToolbarItem {
                Button(action: model.refresh) {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
                .disabled(model.isScanning || model.currentNode == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: chooseFolder) {
                    Label("选择文件夹", systemImage: "folder.badge.plus")
                }
            }
        }
        .alert("操作失败", isPresented: Binding(
            get: { model.actionErrorMessage != nil },
            set: { if !$0 { model.actionErrorMessage = nil } }
        )) {
            Button("确定", role: .cancel) { model.actionErrorMessage = nil }
        } message: {
            Text(model.actionErrorMessage ?? "未知错误")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择要分析的文件夹或磁盘"
        panel.prompt = "开始扫描"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false

        if panel.runModal() == .OK, let url = panel.url {
            model.scanRoot(url)
        }
    }
}

struct Sidebar: View {
    @ObservedObject var model: ScanViewModel
    let chooseFolder: () -> Void

    private var locations: [(String, String, URL)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            ("下载", "arrow.down.circle", home.appendingPathComponent("Downloads")),
            ("文稿", "doc", home.appendingPathComponent("Documents")),
            ("桌面", "desktopcomputer", home.appendingPathComponent("Desktop")),
            ("个人目录", "house", home),
            ("应用程序", "app.dashed", URL(fileURLWithPath: "/Applications")),
            ("Macintosh HD", "internaldrive", URL(fileURLWithPath: "/"))
        ]
    }

    var body: some View {
        List {
            Section("磁盘空间") {
                Label("DiskScope", systemImage: "chart.pie.fill")
                    .font(.headline)
                    .foregroundStyle(.blue)
            }

            Section("快速扫描") {
                ForEach(locations, id: \.0) { location in
                    Button {
                        model.scanRoot(location.2)
                    } label: {
                        Label(location.0, systemImage: location.1)
                    }
                    .buttonStyle(.plain)
                }
            }

            Section {
                Button(action: chooseFolder) {
                    Label("选择其他位置…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.plain)
            }

            Section("安全说明") {
                Label("删除操作只会移到废纸篓", systemImage: "trash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
    }
}

struct NodeDashboard: View {
    let node: DiskNode
    let canGoBack: Bool
    let goBack: () -> Void
    let openNode: (DiskNode) -> Void
    let revealNode: (DiskNode) -> Void
    let deleteNode: (DiskNode) -> Void
    @State private var pendingDelete: DiskNode?

    private var children: [DiskNode] {
        node.sortedChildren.filter { $0.size > 0 || $0.isRestricted }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                summaryPills

                SpaceMapView(nodes: Array(children.prefix(40)), openNode: openNode)
                    .frame(minHeight: 310)

                VStack(alignment: .leading, spacing: 12) {
                    Text("占用最大的项目")
                        .font(.title3.bold())

                    if children.isEmpty {
                        ContentUnavailableView(
                            "这里没有可统计的文件",
                            systemImage: "folder"
                        )
                        .frame(maxWidth: .infinity, minHeight: 180)
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(children.prefix(100))) { child in
                                ItemRow(
                                    node: child,
                                    totalSize: max(node.size, 1),
                                    openAction: { openNode(child) },
                                    revealAction: { revealNode(child) },
                                    deleteAction: { pendingDelete = child }
                                )
                            }
                        }
                    }
                }
            }
            .padding(26)
        }
        .confirmationDialog(
            "移到废纸篓？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("移到废纸篓", role: .destructive) {
                if let pendingDelete { deleteNode(pendingDelete) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if let pendingDelete {
                Text("“\(pendingDelete.name)”（\(formatBytes(pendingDelete.size))）可以稍后从废纸篓恢复。")
            }
        }
    }

    private var summaryPills: some View {
        HStack(spacing: 10) {
            SummaryPill(
                icon: "internaldrive",
                title: "总占用",
                value: formatBytes(node.size),
                tint: .blue
            )
            SummaryPill(
                icon: "folder.fill",
                title: "文件夹",
                value: "\(node.children.filter(\.isDirectory).count)",
                tint: .indigo
            )
            SummaryPill(
                icon: "doc.fill",
                title: "文件",
                value: "\(node.children.filter { !$0.isDirectory }.count)",
                tint: .teal
            )
            Spacer()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Button(action: goBack) {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.bordered)
            .disabled(!canGoBack)

            VStack(alignment: .leading, spacing: 5) {
                Text(node.name)
                    .font(.largeTitle.bold())
                    .lineLimit(1)
                Text(node.url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            Button {
                revealNode(node)
            } label: {
                Label("在访达中显示", systemImage: "magnifyingglass")
            }

            VStack(alignment: .trailing, spacing: 4) {
                Text(formatBytes(node.size))
                    .font(.title.bold())
                    .monospacedDigit()
                Text("已统计空间")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SummaryPill: View {
    let icon: String
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(title)
                .foregroundStyle(.secondary)
            Text(value)
                .fontWeight(.semibold)
                .monospacedDigit()
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background {
            Capsule()
                .fill(Color(nsColor: .controlBackgroundColor))
        }
        .overlay {
            Capsule()
                .stroke(.quaternary, lineWidth: 1)
        }
    }
}

struct ItemRow: View {
    let node: DiskNode
    let totalSize: Int64
    let openAction: () -> Void
    let revealAction: () -> Void
    let deleteAction: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                Image(systemName: node.isRestricted ? "lock.fill" : (node.isDirectory ? "folder.fill" : "doc.fill"))
                    .foregroundStyle(node.isRestricted ? .orange : (node.isDirectory ? .blue : .secondary))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(node.name)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Spacer()
                        Text(node.isRestricted
                            ? "部分受限 · \(formatBytes(node.size))"
                            : formatBytes(node.size))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    GeometryReader { geometry in
                        Rectangle()
                            .fill(.quaternary)
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(node.isRestricted ? Color.orange : Color.blue)
                                    .frame(width: geometry.size.width * max(0.01, min(1, Double(node.size) / Double(totalSize))))
                            }
                    }
                    .frame(height: 5)
                }

                if node.isDirectory {
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.tertiary)
                }

                Button(action: revealAction) {
                    Label("访达", systemImage: "magnifyingglass")
                }
                .buttonStyle(.borderless)

                if !isProtectedFromDeletion(node.url) {
                    Button(role: .destructive, action: deleteAction) {
                        Label("删除", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
            .onTapGesture {
                if node.isDirectory { openAction() }
            }

            Divider()
        }
    }
}

private struct TreemapEntry: Identifiable {
    let node: DiskNode
    let rect: CGRect
    var id: String { node.id }
}

struct SpaceMapView: View {
    let nodes: [DiskNode]
    let openNode: (DiskNode) -> Void

    var body: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let entries = treemapEntries(nodes: nodes.filter { $0.size > 0 }, in: bounds)

            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color(nsColor: .controlBackgroundColor))

                ForEach(entries) { entry in
                    Button {
                        openNode(entry.node)
                    } label: {
                        ZStack(alignment: .topLeading) {
                            Rectangle()
                                .fill(color(for: entry.node).gradient)

                            if entry.rect.width > 92, entry.rect.height > 52 {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.node.name)
                                        .font(.subheadline.bold())
                                        .lineLimit(2)
                                    Text(formatBytes(entry.node.size))
                                        .font(.caption)
                                        .opacity(0.82)
                                }
                                .foregroundStyle(.white)
                                .padding(10)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .frame(width: max(0, entry.rect.width - 4), height: max(0, entry.rect.height - 4))
                    .position(x: entry.rect.midX, y: entry.rect.midY)
                    .help("\(entry.node.name) · \(formatBytes(entry.node.size))")
                }
            }
            .overlay {
                Rectangle()
                    .stroke(.quaternary, lineWidth: 1)
            }
        }
    }

    private func color(for node: DiskNode) -> Color {
        let colors: [Color] = [.blue, .cyan, .indigo, .purple, .mint, .teal, .orange, .pink]
        return colors[abs(node.name.hashValue) % colors.count]
    }

    private func treemapEntries(nodes: [DiskNode], in rect: CGRect) -> [TreemapEntry] {
        guard !nodes.isEmpty, rect.width > 2, rect.height > 2 else { return [] }
        if nodes.count == 1 {
            return [TreemapEntry(node: nodes[0], rect: rect)]
        }

        let total = nodes.reduce(0.0) { $0 + Double(max($1.size, 0)) }
        guard total > 0 else { return [] }

        var firstTotal = 0.0
        var splitIndex = 1
        let half = total / 2
        for index in 0..<(nodes.count - 1) {
            firstTotal += Double(max(nodes[index].size, 0))
            splitIndex = index + 1
            if firstTotal >= half { break }
        }

        let ratio = max(0.08, min(0.92, firstTotal / total))
        let firstNodes = Array(nodes[..<splitIndex])
        let secondNodes = Array(nodes[splitIndex...])

        let firstRect: CGRect
        let secondRect: CGRect
        if rect.width >= rect.height {
            let width = rect.width * ratio
            firstRect = CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
            secondRect = CGRect(x: rect.minX + width, y: rect.minY, width: rect.width - width, height: rect.height)
        } else {
            let height = rect.height * ratio
            firstRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: height)
            secondRect = CGRect(x: rect.minX, y: rect.minY + height, width: rect.width, height: rect.height - height)
        }

        return treemapEntries(nodes: firstNodes, in: firstRect)
            + treemapEntries(nodes: secondNodes, in: secondRect)
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func isProtectedFromDeletion(_ url: URL) -> Bool {
    let path = url.standardizedFileURL.path
    if path == "/" || path == FileManager.default.homeDirectoryForCurrentUser.path {
        return true
    }
    return url.deletingLastPathComponent().standardizedFileURL.path == "/"
}
