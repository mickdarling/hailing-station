import Foundation
import HailProtocol

/// Preserve live status and unavailable warnings without caching them. The wire has no
/// confirmation tag, so distinguishing fresh requestless clips during exit still depends
/// on the host's reply hold and notice ordering. Pre-Privacy IDs stay retired across exit.
struct PrivateConfirmation {
    let generation: UUID
    var sidecar: ReplyDescriptor?
}

extension ReplyPlaybackController {
    func acceptsDuringPrivacy(_ event: HostReplyEvent, descriptor: ReplyDescriptor) -> Bool {
        let host = event.endpointID
        guard privateEndpoints.contains(host) else { return true }
        let key = ReplyStreamKey(endpointID: host, replyID: descriptor.id)
        // Retire even text-only arrivals, so late audio after exit cannot start a new stream.
        let fresh = completed.insert(key).inserted
        guard let clip = privateClips[host], HostNoticeOrigin.generation == clip.generation,
              descriptor.requestID == nil, descriptor.sessionUpdateID == nil,
              let streamID = descriptor.audioStreamID else { return false }
        switch event.frame.payload {
        case .text where fresh:
            privateClips[host]?.sidecar = descriptor
        case .audio(let audio):
            guard fresh || clip.sidecar == descriptor,
                  audio.sequence == 0, audio.isFinal, !audio.isSegmentEnd, audio.streamID == streamID,
                  audio.codec == .pcm16, audio.channels == 1, !audio.bytes.isEmpty,
                  audio.bytes.count.isMultiple(of: 2) else { return false }
            privateClips[host]?.sidecar = nil
            // A paused or suppressed FIFO cannot drain. Bound these non-replayable cues too.
            let retained = retainedPausedAudio
            guard retained.bytes + audio.bytes.count <= pausedAudioBudget.bytes,
                  retained.seconds + Self.seconds(of: audio) <= pausedAudioBudget.seconds else { return false }
            // Keep the original key so removing the host clears its queued cues. Marked complete
            // above, they cannot enter the replay archive or accept additional frames.
            streams[key] = ReplyStreamState(segments: [0: audio])
            queue.append(key)
            drain()
        default: break
        }
        return false
    }
}
