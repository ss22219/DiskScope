import Foundation

@main
struct PathBenchmark {
    static func main() {
        let path = CommandLine.arguments.dropFirst().first ?? "/"
        var hadError: Int32 = 0
        let start = ContinuousClock.now
        let bytes = path.withCString { ds_scan_path($0, &hadError) }
        print("path=\(path)")
        print("bytes=\(bytes)")
        print("error=\(hadError)")
        print("elapsed=\(start.duration(to: .now))")
    }
}
