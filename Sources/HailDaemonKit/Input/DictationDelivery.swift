/// A request was public when decoded, but dictation began while routing or showing the heard turn.
struct DictationStarted: Error {}

/// RightyO reports turn times on the received 16 kHz mono s16le stream. Count bytes actually written,
/// including gap fill in the position but never treating silence or evicted PCM as dictated speech.
struct DictationSpans: Sendable {
    private var spans: [Range<Int>] = []

    mutating func record(bytes: Int, endingAt end: Int) {
        guard bytes > 0 else { return }
        let startMs = (end - bytes) / 32
        let endMs = (end + 31) / 32
        if let last = spans.last, last.upperBound >= startMs {
            spans[spans.count - 1] = last.lowerBound..<endMs
        } else {
            // Keep memory bounded under repeated toggles. Conservatively join the oldest two spans.
            if spans.count == 1_024 {
                spans[1] = spans[0].lowerBound..<spans[1].upperBound
                spans.removeFirst()
            }
            spans.append(startMs..<endMs)
        }
    }

    func overlaps(start: Int, end: Int) -> Bool {
        // Raw, not yet validated producer times. Do not construct a Range from them.
        spans.contains { $0.contains(start) || (start < $0.lowerBound && end > $0.lowerBound) }
    }
}

/// One per child. The same bounded utterance IDs that the consumer validates link delayed attention,
/// request and conversation records back to their transcript. No audio or words are retained here.
struct DictationDelivery: Sendable {
    private(set) var withheld = Set<String>()
    private var blockedFollowUp = false
    private var sequence = 0
    private(set) var replay = false

    mutating func interrupted(_ event: RightyoInputEvent) {
        if let turn = event.turn { withheld.insert(turn.utteranceId) }
        blockedFollowUp = true
    }

    mutating func suppress(_ event: RightyoInputEvent, active: Bool, spans: DictationSpans) -> Bool {
        replay = event.sequence <= sequence
        guard !replay else { return true } // The consumer still validates exact replays.
        sequence = event.sequence
        let utterance = switch event.type {
        case "transcript", "request": event.turn?.utteranceId
        case "attention", "conversation", "dismiss": event.utteranceId
        case "override": event.byUtteranceId
        default: nil as String?
        }
        guard let id = utterance else { return false }
        let overlap = event.turn.map { spans.overlaps(start: $0.startMs, end: $0.endMs) } ?? false
        let followUp = blockedFollowUp && event.decision?.followUp == true
        let hold = withheld.contains(id) || active || overlap || followUp
        if hold { withheld.insert(id) }
        // A producer can open its own window on a request the host never sent. Do not grant authority
        // to those follow-ups. A fresh addressed request needs no delay or producer timeout.
        if event.type == "request" { blockedFollowUp = hold }
        return hold
    }
}
