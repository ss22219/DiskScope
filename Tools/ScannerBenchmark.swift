import Foundation

@main
struct ScannerBenchmark {
    static func main() async throws {
        let path = CommandLine.arguments.dropFirst().first ?? FileManager.default.homeDirectoryForCurrentUser.path
        let root = URL(fileURLWithPath: path)
        let children = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )

        let start = ContinuousClock.now
        let measurements = try await FastDiskScanner.measureChildren(
            of: root,
            childURLs: children
        )
        let elapsed = start.duration(to: .now)
        let total = measurements.values.reduce(Int64(0)) { $0 + $1.size }

        print("path=\(path)")
        print("children=\(measurements.count)")
        print("bytes=\(total)")
        print("elapsed=\(elapsed)")
    }
}
