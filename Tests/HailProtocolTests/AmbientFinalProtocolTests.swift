import Foundation
import HailProtocol
import Testing

struct AmbientFinalProtocolTests {
    private func control(_ kind: AmbientFinal.Kind, text: String = "Synthetic") -> ControlPayload {
        let final = AmbientFinal(text: text, stream: UUID(), position: 1, utterance: UUID(), kind: kind)
        return .ambientFinal(targetID: "tmux:a", final: final)
    }

    @Test(arguments: AmbientFinal.Kind.allCases)
    func fullSizeTurnRoundTrips(kind: AmbientFinal.Kind) throws {
        let text = String(repeating: "🌐", count: 4_000)
        let frame = Frame(timestamp: 1, source: "haild", payload: .control(control(kind, text: text)))
        #expect(try FrameCoding.decode(FrameCoding.encode(frame)) == frame)
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(control(kind, text: text + "a")) }
    }

    @Test func strictWireShapeAndBounds() throws {
        let bytes = try JSONEncoder().encode(control(.otherContext))
        let original = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let invalid: [(String, Any)] = [
            ("stream", "bad"), ("utterance", NSNull()), ("position", 0), ("position", 1_001),
            ("kind", "guest"), ("text", ""), ("text", String(repeating: "a", count: 16_001)),
            ("target", ""), ("turn", UUID().uuidString), ("extra", true)
        ]
        for (field, value) in invalid {
            var changed = original
            changed[field] = value
            let data = try JSONSerialization.data(withJSONObject: changed)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(ControlPayload.self, from: data) }
        }
    }
}
