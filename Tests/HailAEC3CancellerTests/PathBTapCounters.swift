#if os(macOS)
import Darwin
import Foundation
import Testing

struct TapCounters {
    static let childVariable = "HAIL_PATHB_MEASURE_TAPS"
    static let completion = "Path B callback measurement completed"

    struct Counts: Equatable {
        let allocations: UInt32
        let locks: UInt32
    }

    private let start: @convention(c) () -> Void
    private let end: @convention(c) () -> UInt64

    init() throws {
        let scope = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        let setup = try #require(dlsym(scope, "pathb_install_malloc_counter"))
        let start = try #require(dlsym(scope, "pathb_start_tap_measurement"))
        let end = try #require(dlsym(scope, "pathb_end_tap_measurement"))
        unsafeBitCast(setup, to: (@convention(c) () -> Void).self)()
        self.start = unsafeBitCast(start, to: (@convention(c) () -> Void).self)
        self.end = unsafeBitCast(end, to: (@convention(c) () -> UInt64).self)
    }

    func measure(repetitions: Int = 1, _ body: () -> Void) -> Counts {
        var remaining = repetitions
        start()
        while remaining > 0 {
            body()
            remaining -= 1
        }
        let counts = end()
        return Counts(allocations: UInt32(counts >> 32), locks: UInt32(truncatingIfNeeded: counts))
    }

    private enum ChildError: Error {
        case compile(String)
        case missingTestBundle
    }

    static func runInChild() async throws {
        let child = try await Task.detached {
            let files = FileManager.default
            let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: directory) }
            let hook = directory.appendingPathComponent("tap-counters.dylib")
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let source = root.appendingPathComponent("fixtures/audio/PathBTapCounters.c")
            let build = try run("/usr/bin/xcrun", ["clang", "-dynamiclib", source.path, "-o", hook.path])
            guard build.status == 0 else { throw ChildError.compile(build.output) }

            let arguments = ProcessInfo.processInfo.arguments
            guard let bundle = arguments.firstIndex(of: "--test-bundle-path"), bundle + 1 < arguments.count,
                  let executable = arguments.first else { throw ChildError.missingTestBundle }
            return try run(executable, [
                "--test-bundle-path", arguments[bundle + 1], "--testing-library", "swift-testing",
                "--filter", "testMacAEC3AddsNoTapAllocationsOrLocks"
            ], environment: [childVariable: "1", "DYLD_INSERT_LIBRARIES": hook.path])
        }.value
        try #require(child.status == 0 && child.output.contains(completion), Comment(rawValue: child.output))
    }

    private static func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:])
        throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(bytes: data, encoding: .utf8) ?? "")
    }
}
#endif
