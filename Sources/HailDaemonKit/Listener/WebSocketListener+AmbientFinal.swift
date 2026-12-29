import Foundation
import HailProtocol

extension HostSession {
    func finalFrame(_ final: AmbientFinal, target: String) -> Frame? {
        guard case .ready(let version) = state, selectedTarget == target,
              peerCapabilities.contains(AmbientHeard.capability),
              peerCapabilities.contains(HeardTurns.capability),
              peerCapabilities.contains(AmbientFinal.capability) else { return nil }
        return response(.ambientFinal(targetID: target, final: final), version: version)
    }
}

extension WebSocketListener {
    /// Request text still precedes acknowledgement. Only the successful handoff supplies its
    /// context, and only to the same selected, capable connection. Never echo a prompt envelope.
    func showAmbientFinals(_ finals: [AmbientFinal], connection: UUID, target: String, request: UUID? = nil) async {
        guard !stopped, let peer = peers.values.first(where: { $0.session.connectionID == connection }) else { return }
        let records = heardTurns[connection] ?? HeardTurnRecords()
        heardTurns[connection] = records
        let capabilities = await peer.session.peerCapabilities
        guard capabilities.contains(AmbientFinal.capability), capabilities.contains(HeardTurns.capability) else {
            if let request, let final = finals.first {
                await showAmbientHeard(connection: connection, target: target, text: final.text, request: request)
            }
            return
        }
        for final in finals {
            guard let frame = await peer.session.finalFrame(final, target: target),
                  await peer.postTranscript(frame, hold: replyHold, request: request, records: records) else { return }
        }
    }
}

extension WebSocketPeer {
    /// The privacy decision and the transport enqueue share a lock. Only the request frame
    /// creates a refusal record, synchronously on successful enqueue, as in postAmbientHeard.
    func postTranscript(_ frame: Frame, hold: PrivateReplyHold, request: UUID? = nil,
                        records: HeardTurnRecords? = nil) -> Bool {
        guard isLive, hold.unlessHeld(session.connectionID, { post(frame) }) else { return false }
        if let request { records?.record(request, turn: frame.id) }
        return true
    }
}
