/// A content-free claim about a half-open span on the capture stream's per-channel sample clock.
public struct SelfEchoTag: Equatable, Sendable {
    public enum Classification: String, Sendable {
        case echoOnly = "echo_only"
        case mixed
    }

    public let replyID: String
    public let fromSample: Int64
    public let toSample: Int64
    public let classification: Classification
    public let confidence: Double?

    public init?(
        replyID: String, fromSample: Int64, toSample: Int64, classification: Classification, confidence: Double?
    ) {
        guard Self.isValidReplyID(replyID), fromSample >= 0, toSample > fromSample else { return nil }
        if let confidence, !(0...1).contains(confidence) { return nil }
        self.replyID = replyID
        self.fromSample = fromSample
        self.toSample = toSample
        self.classification = classification
        let steps = SelfEchoClassifier.Configuration.confidenceSteps
        self.confidence = confidence.map { ($0 * steps).rounded() / steps }
    }

    static func isValidReplyID(_ id: String) -> Bool {
        let bytes = id.utf8
        // Limit the scan even when validating an untrusted id.
        return !bytes.isEmpty && bytes.prefix(65).count <= 64 && bytes.allSatisfy {
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 95: true
            default: false
            }
        }
    }
}
