#if os(macOS)
import Foundation
import HailProtocol

/// One child's admitted public finals. Bounded by the consumer's 1,000-final limit. Keep only
/// identity and disposition here. Words come from the validated request that actually used them.
struct AmbientTranscript {
    private struct Record {
        let id = UUID()
        let position: Int
        var owner = false
        var shown = false
    }

    private let stream = UUID()
    private var records: [String: Record] = [:]
    private var position = 0

    mutating func admit(_ event: RightyoInputEvent) {
        switch event.type {
        case "transcript":
            guard let turn = event.turn else { return }
            position += 1
            records[turn.utteranceId] = Record(position: position)
        case "attention":
            if let id = event.utteranceId { records[id]?.owner = event.decision?.role == "owner" }
        default: break
        }
    }

    func overheardID(_ event: RightyoInputEvent) -> UUID? {
        guard let id = event.utteranceId, let record = records[id], !record.shown else { return nil }
        return record.id
    }

    mutating func exclude(_ event: RightyoInputEvent) {
        if let id = event.utteranceId ?? event.turn?.utteranceId { records[id] = nil }
    }

    /// A request has its own admission, echo, command and refusal handling. Never replay it
    /// as context in a later request, even if it was suppressed.
    mutating func request(_ event: RightyoInputEvent) -> AmbientFinal? {
        guard event.type == "request", let turn = event.turn,
              let record = records.removeValue(forKey: turn.utteranceId) else { return nil }
        return AmbientFinal(text: turn.text, stream: stream, position: record.position,
                            utterance: record.id, kind: .request)
    }

    /// Only after handoff. The same exclusion set is used to filter the prompt for dictation.
    mutating func context(_ event: RightyoInputEvent, excluding withheld: Set<String>,
                          suppressEcho: (RightyoInputEvent.Turn) -> Bool) -> [AmbientFinal] {
        var result: [AmbientFinal] = []
        for turn in event.context?.turns ?? [] {
            let id = turn.utteranceId
            guard let record = records[id], !record.shown, !withheld.contains(id) else { continue }
            // Context can precede attention. Keep a match excluded even after the echo window closes.
            if suppressEcho(turn) {
                records[id] = nil
                continue
            }
            records[id]?.shown = true
            let owner = record.owner && turn.role == "owner"
            result.append(AmbientFinal(text: turn.text, stream: stream, position: record.position,
                                       utterance: record.id, kind: owner ? .ownerContext : .otherContext))
        }
        return result
    }
}
#endif
