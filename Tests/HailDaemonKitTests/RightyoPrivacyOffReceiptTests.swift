#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

@Suite struct RightyoPrivacyOffReceiptTests {
    @Test func stderrOnlyRelaysTheCompleteAppliedOffDiagnostic() throws {
        var descriptors: [Int32] = [-1, -1]
        try #require(pipe(&descriptors) == 0)
        let writer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let note = "rightyo: privacy off: discarded=2 diarizer_private_frames=0 forget=skipped"
        let ignored = "quoted \(note)\n" + String(repeating: "x", count: 4_096) + "\(note)\n"
            + "rightyo: privacy off: discarded=invalid diarizer_private_frames=0 forget=skipped\n"
        let padding = String(repeating: "x", count: 8_170 - ignored.utf8.count) + "\n"
        // The only accepted line spans the reader's 8,192-byte boundary. The last line has no newline.
        let diagnostics = ignored + padding + "\(note)\n\(note)"
        try writer.write(contentsOf: Data(diagnostics.utf8))
        try writer.close()
        var count = 0, received = 0
        RightyoChildProcess.drainErrors(descriptors[0], onPrivacyOff: { received += 1 }, counting: { count += $0 })
        #expect(count == diagnostics.utf8.count)
        #expect(received == 1)
    }
}
#endif
