import Darwin
import Foundation

struct DiskMeasurement: Sendable {
    let size: Int64
    let isRestricted: Bool
}

private struct NativeScanTask: Sendable {
    let path: String
    let bucket: String
}

private final class NativeScanState: @unchecked Sendable {
    private let lock = NSLock()
    private let tasks: [NativeScanTask]
    private var nextIndex = 0
    private var sizes: [String: Int64]
    private var restricted: Set<String>
    private var cancelled = false
    private var lastProgressUpdate = Date.distantPast
    private let progressHandler: (@Sendable ([String: DiskMeasurement]) -> Void)?

    init(
        tasks: [NativeScanTask],
        sizes: [String: Int64],
        restricted: Set<String>,
        progressHandler: (@Sendable ([String: DiskMeasurement]) -> Void)?
    ) {
        self.tasks = tasks
        self.sizes = sizes
        self.restricted = restricted
        self.progressHandler = progressHandler
    }

    func nextTask() -> NativeScanTask? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, nextIndex < tasks.count else { return nil }
        defer { nextIndex += 1 }
        return tasks[nextIndex]
    }

    func add(
        size: UInt64,
        restricted hadError: Bool,
        to bucket: String
    ) {
        lock.lock()
        let current = sizes[bucket] ?? 0
        let addition = size > UInt64(Int64.max) ? Int64.max : Int64(size)
        let (sum, overflow) = current.addingReportingOverflow(addition)
        sizes[bucket] = overflow ? Int64.max : sum
        if hadError { restricted.insert(bucket) }
        let now = Date()
        let partial = now.timeIntervalSince(lastProgressUpdate) >= 0.2
            ? snapshotUnlocked()
            : nil
        if partial != nil { lastProgressUpdate = now }
        lock.unlock()
        if let partial { progressHandler?(partial) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func snapshot() -> [String: DiskMeasurement] {
        lock.lock()
        defer { lock.unlock() }
        return snapshotUnlocked()
    }

    private func snapshotUnlocked() -> [String: DiskMeasurement] {
        sizes.mapValues { size in
            DiskMeasurement(size: size, isRestricted: false)
        }.merging(
            restricted.reduce(into: [:]) { result, path in
                result[path] = DiskMeasurement(
                    size: sizes[path] ?? 0,
                    isRestricted: true
                )
            },
            uniquingKeysWith: { _, restrictedValue in restrictedValue }
        )
    }
}

enum FastDiskScanner {
    private static let threadCount = min(
        16,
        max(4, ProcessInfo.processInfo.activeProcessorCount * 2)
    )

    static func measureChildren(
        of rootURL: URL,
        childURLs: [URL],
        progress: (@Sendable ([String: DiskMeasurement]) -> Void)? = nil
    ) async throws -> [String: DiskMeasurement] {
        guard !childURLs.isEmpty else { return [:] }

        var sizes = Dictionary(
            uniqueKeysWithValues: childURLs.map { ($0.path, Int64(0)) }
        )
        var restricted = Set<String>()
        var frontier: [NativeScanTask] = []

        for childURL in childURLs {
            guard let info = statInfo(at: childURL.path) else {
                restricted.insert(childURL.path)
                continue
            }
            if isDirectory(info) {
                if !shouldSkip(childURL.path, rootURL: rootURL) {
                    frontier.append(NativeScanTask(path: childURL.path, bucket: childURL.path))
                }
            } else {
                sizes[childURL.path] = allocatedBytes(info)
            }
        }

        let targetTaskCount = threadCount * 4
        for _ in 0..<3 where !frontier.isEmpty && frontier.count < targetTaskCount {
            var nextFrontier: [NativeScanTask] = []
            nextFrontier.reserveCapacity(targetTaskCount)

            for item in frontier {
                if Task.isCancelled { throw CancellationError() }
                guard let directoryInfo = statInfo(at: item.path) else {
                    restricted.insert(item.bucket)
                    continue
                }
                add(allocatedBytes(directoryInfo), to: item.bucket, sizes: &sizes)

                let names: [String]
                do {
                    names = try FileManager.default.contentsOfDirectory(atPath: item.path)
                } catch {
                    restricted.insert(item.bucket)
                    continue
                }

                for name in names where name != ".DS_Store" {
                    let childPath = (item.path as NSString).appendingPathComponent(name)
                    guard let info = statInfo(at: childPath) else {
                        restricted.insert(item.bucket)
                        continue
                    }
                    if isDirectory(info) {
                        if !shouldSkip(childPath, rootURL: rootURL) {
                            nextFrontier.append(
                                NativeScanTask(path: childPath, bucket: item.bucket)
                            )
                        }
                    } else {
                        add(allocatedBytes(info), to: item.bucket, sizes: &sizes)
                    }
                }
            }

            frontier = nextFrontier
        }

        let state = NativeScanState(
            tasks: frontier,
            sizes: sizes,
            restricted: restricted,
            progressHandler: progress
        )
        progress?(state.snapshot())

        let result = await withTaskCancellationHandler {
            await runTasks(state: state, taskCount: frontier.count)
        } onCancel: {
            state.cancel()
        }

        if Task.isCancelled { throw CancellationError() }
        return result
    }

    private static func runTasks(
        state: NativeScanState,
        taskCount: Int
    ) async -> [String: DiskMeasurement] {
        guard taskCount > 0 else { return state.snapshot() }

        return await withCheckedContinuation { continuation in
            let queue = OperationQueue()
            queue.name = "com.ss22219.diskscope.scanner"
            queue.qualityOfService = .userInitiated
            queue.maxConcurrentOperationCount = min(threadCount, taskCount)

            let group = DispatchGroup()
            for _ in 0..<queue.maxConcurrentOperationCount {
                group.enter()
                queue.addOperation {
                    defer { group.leave() }
                    while let task = state.nextTask() {
                        var hadError: Int32 = 0
                        let size = task.path.withCString { path in
                            ds_scan_path(path, &hadError)
                        }
                        state.add(
                            size: size,
                            restricted: hadError != 0,
                            to: task.bucket
                        )
                    }
                }
            }

            group.notify(queue: .global(qos: .userInitiated)) {
                _ = queue
                continuation.resume(returning: state.snapshot())
            }
        }
    }

    private static func statInfo(at path: String) -> stat? {
        var info = stat()
        let result = path.withCString { pointer in
            Darwin.lstat(pointer, &info)
        }
        return result == 0 ? info : nil
    }

    private static func isDirectory(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func allocatedBytes(_ info: stat) -> Int64 {
        let blocks = max(Int64(info.st_blocks), 0)
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: 512)
        return overflow ? Int64.max : bytes
    }

    private static func add(
        _ amount: Int64,
        to bucket: String,
        sizes: inout [String: Int64]
    ) {
        let (sum, overflow) = (sizes[bucket] ?? 0).addingReportingOverflow(amount)
        sizes[bucket] = overflow ? Int64.max : sum
    }

    private static func shouldSkip(_ path: String, rootURL: URL) -> Bool {
        let normalized = path.count > 1 && path.hasSuffix("/")
            ? String(path.dropLast())
            : path
        if normalized == "/.nofollow" { return true }
        if normalized == "/System/Volumes/Data" { return true }
        if rootURL.path == "/", normalized.hasPrefix("/Volumes/") { return true }
        return false
    }
}
