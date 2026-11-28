#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// A child-local signal. Registration happens before the host can write privacy controls.
final class RightyoPrivacyOffReceipt: Sendable {
    private let receiver = Mutex<(@Sendable () -> Void)?>(nil)

    func observe(_ body: @escaping @Sendable () -> Void) { receiver.withLock { $0 = body } }
    func notify() { receiver.withLock { $0 }?() }
}

private struct RightyoPrivacyOffLine {
    private var line: [UInt8] = []
    private var overlong = false

    mutating func consume(_ bytes: ArraySlice<UInt8>, onPrivacyOff: () -> Void) {
        for byte in bytes {
            if byte == 10 {
                if !overlong, Self.confirmed(line) { onPrivacyOff() }
                line.removeAll(keepingCapacity: true)
                overlong = false
            } else if line.count < 160 {
                line.append(byte)
            } else {
                overlong = true
            }
        }
    }

    // RightyO reports this only when an actual private interval ends, after applying the off.
    private static func confirmed(_ line: [UInt8]) -> Bool {
        guard line.starts(with: "rightyo: privacy off: discarded=".utf8),
              let text = String(bytes: line, encoding: .ascii) else { return false }
        let parts = text.split(separator: " ", omittingEmptySubsequences: false)
        guard (6...7).contains(parts.count), count(parts[3], prefix: "discarded="),
              count(parts[4], prefix: "diarizer_private_frames=") else { return false }
        if parts.count == 6 { return parts[5] == "forget=skipped" }
        return parts[5] == "forget=full"
            && ["reason=private_frames", "reason=privacy_unknown", "reason=audit_unavailable"].contains(parts[6])
    }

    private static func count(_ token: Substring, prefix: String) -> Bool {
        guard token.hasPrefix(prefix) else { return false }
        let digits = token.utf8.dropFirst(prefix.utf8.count)
        return !digits.isEmpty && digits.allSatisfy { (48...57).contains($0) }
    }
}

extension RightyoChildProcess {
    /// Count and discard diagnostics. Only the existing content-free applied-off line may leave this reader.
    static func drainErrors(_ errors: Int32, onPrivacyOff: (() -> Void)? = nil, counting: (Int) -> Void) {
        defer { close(errors) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        var diagnostic = RightyoPrivacyOffLine()
        while true {
            let count = buffer.withUnsafeMutableBytes { read(errors, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            counting(count)
            if let onPrivacyOff { diagnostic.consume(buffer.prefix(count), onPrivacyOff: onPrivacyOff) }
        }
    }
}
#endif
