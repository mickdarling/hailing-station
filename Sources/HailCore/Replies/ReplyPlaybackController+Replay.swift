import Foundation
import HailProtocol

/// Completion order, independent of which reply is being replayed. Live streams own their own
/// buffers. Only complete, contiguous replies enter this in-memory archive.
struct ReplyReplayArchive {
    private struct Entry {
        let key: ReplyStreamKey
        let id: String
        let audio: [AudioPayload]
        let bytes: Int
    }

    let countLimit: Int
    let byteLimit: Int
    private let frameLimit = 8_192 // Bound descriptor overhead even for tiny PCM frames.
    private var frames: Int { entries.reduce(0) { $0 + $1.audio.count } }
    private var entries: [Entry] = []
    private(set) var bytes = 0

    init(countLimit: Int = 24, byteLimit: Int = 40 * 1_024 * 1_024) {
        self.countLimit = countLimit
        self.byteLimit = byteLimit
    }

    var keys: [ReplyStreamKey] { entries.map(\.key) }
    // If the latest answer is too large or was cleared, More must not substitute an older answer.
    private(set) var latest: ReplyStreamKey?

    /// Both ConversationEntry and ReplyPresentation use the endpoint-qualified reply UUID.
    func key(for id: String) -> ReplyStreamKey? {
        entries.first { $0.id == id }?.key
    }

    subscript(key: ReplyStreamKey) -> [AudioPayload]? { entries.first { $0.key == key }?.audio }

    mutating func retain(_ audio: [AudioPayload], for key: ReplyStreamKey, protecting active: ReplyStreamKey?) {
        guard !audio.isEmpty, self[key] == nil else { return }
        latest = nil
        let size = audio.reduce(0) { $0 + $1.bytes.count }
        guard size <= byteLimit, audio.count <= frameLimit else { return }
        while entries.count >= countLimit || bytes + size > byteLimit || frames + audio.count > frameLimit {
            guard let index = entries.firstIndex(where: { $0.key != active }) else { return }
            bytes -= entries.remove(at: index).bytes
        }
        entries.append(Entry(key: key, id: key.presentationID, audio: audio, bytes: size))
        bytes += size
        latest = key
    }

    mutating func removeAll(for endpoint: HostEndpoint.Identifier) {
        if latest?.endpointID == endpoint { latest = nil }
        entries.removeAll { $0.key.endpointID == endpoint }
        bytes = entries.reduce(0) { $0 + $1.bytes }
    }
}

extension ReplyPlaybackController {
    func archiveIfEligible(_ stream: ReplyStreamState, for key: ReplyStreamKey) {
        // A segmented replay drains through the same scheduler. Never promote it over a newer answer.
        guard !key.isAnnouncement, !completed.contains(key),
              let audio = retainedReplayAudio(in: stream) else { return }
        archive.retain(audio, for: key, protecting: activeKey)
        updateReplayExpiries()
    }

    // Capture can stall silently after the active player watchdog has stopped. One timer
    // covers all completed updates, including the case where quiet buffers keep arriving.
    func updateReplayExpiries() {
        cancelReplayExpiry?()
        cancelReplayExpiry = nil
        let now = idleNow()
        guard let epoch = proactive.activity?.quietEpoch, let fresh = proactive.activity?.validUntil,
              fresh > now else { return }
        let deadlines = archive.keys.compactMap { key -> ContinuousClock.Instant? in
            guard let permit = proactive.identities[key], permit.activityEpoch == epoch,
                  permit.expires > now else { return nil }
            return permit.expires
        }
        guard let next = deadlines.min() else { return }
        cancelReplayExpiry = idleScheduler(now.duration(to: min(fresh, next))) { [weak self] in
            self?.replayPolicyRevision &+= 1
            self?.updateReplayExpiries()
        }
    }

    /// Retire the entire endpoint synchronously. Leave other endpoints' FIFO turns alone and
    /// keep completed keys so late frames cannot restart them.
    func resetPlayback(for endpoint: HostEndpoint.Identifier) {
        privateClips[endpoint] = nil
        // An idle Pause loses its only Resume control with the latest row.
        if isPaused, livePlaybackOwnerID == nil, lastKey?.endpointID == endpoint {
            player.cancel()
            isPaused = false
            status = isCaptureSuppressed ? holdStatus : (isMuted ? "Muted" : "Ready for replies")
        }
        archive.removeAll(for: endpoint)
        updateReplayExpiries()
        let pending = Set(queue).union(firstAudio.keys).union(cancelledFirstAudio).union(expiredFirstAudio)
        let retired = pending.filter { $0.endpointID == endpoint }
        cancelFirstAudio(for: retired)
        expiredFirstAudio.subtract(retired)
        completed.formUnion(retired)
        if activeKey?.endpointID == endpoint {
            playbackGeneration &+= 1
            player.cancel()
            playbackOrder.removeAll { retired.contains($0) }
            activeKey = playbackOrder.first
            idleWatch.aheadUntil = idleNow()
            status = "Stopped"
        }
        let visible = Set(replies.map(\.id))
        for key in retired {
            streams[key] = nil
            let id = key.presentationID
            if visible.contains(id), audioProblem(replyID: id) == nil { presentationStatuses[id] = "Stopped" }
        }
        queue.removeAll { retired.contains($0) }
        proactive.identities = proactive.identities.filter { $0.key.endpointID != endpoint }
        drain()
    }

    var lastKey: ReplyStreamKey? { archive.latest }
    var lastAudio: [AudioPayload] { lastKey.flatMap { archive[$0] } ?? [] }
    public func hasReplay(for id: String) -> Bool { archive.key(for: id) != nil }

    /// Also identifies an audio-only owner when a visible row offers its controls.
    public var playbackOwnerID: String? { (activeKey ?? queue.first ?? lastKey)?.presentationID }
    public var livePlaybackOwnerID: String? { (activeKey ?? queue.first)?.presentationID }

    public func ownsPlayback(for id: String) -> Bool {
        // Local announcements have no row. Keep Resume reachable on the last spoken reply.
        let head = activeKey ?? queue.first
        let owner = head?.isAnnouncement == true ? lastKey : head ?? lastKey
        return owner?.presentationID == id
    }

    /// Audio-only clips and replies from other threads have no row in this transcript.
    public func controlsOwner(in entries: [ConversationEntry]) -> String? {
        if let head = playbackOwnerID, entries.contains(where: { $0.id == head }) { return head }
        guard let key = activeKey ?? queue.first else { return nil }
        if key.isAnnouncement { return entries.last { ownsPlayback(for: $0.id) }?.id }
        guard let clip = presentation(for: key), clip.transcript == nil else { return nil }
        return entries.last {
            $0.endpointID == clip.endpointID && $0.targetID == clip.target && $0.spoken && !$0.notice
        }?.id
    }

    public func canReplay(for id: String) -> Bool {
        guard let key = archive.key(for: id), permitsRowReplay(key) else { return false }
        return canReplay(key)
    }

    public var canReplayLatest: Bool {
        guard let lastKey else { return false }
        return canReplay(lastKey)
    }

    private func canReplay(_ key: ReplyStreamKey) -> Bool {
        if archive[key]?.first?.reply?.sessionUpdateID != nil { _ = replayPolicyRevision }
        return !holds.contains(.tapToTalk) && (activeKey == nil || activeKey == key) && proactiveReplayAllowed(key)
    }
    public func replayLatest() { replay(lastKey, fromRow: false) }
    public func replay(for id: String) { replay(archive.key(for: id), fromRow: true) }
    private func replay(_ requested: ReplyStreamKey?, fromRow: Bool) {
        guard !holds.contains(.tapToTalk) else {
            status = "Replay available after listening"
            return
        }
        guard let key = requested, let audio = archive[key] else { return }
        // A live head awaiting frame zero owns its turn. More retains its explicit paused replay behavior.
        guard activeKey == nil || activeKey == key, !fromRow || permitsRowReplay(key) else {
            status = "Replay available when this reply finishes"
            return
        }
        guard allowProactiveReplay(key) else { return }
        if audio.contains(where: \.isSegmentEnd) {
            replaySegmented(key, audio: audio)
            return
        }
        playbackGeneration &+= 1
        let generation = playbackGeneration
        playbackOrder = [key]
        if !holds.isEmpty { replayOverride = key }
        activeKey = key
        do {
            try player.replaceQueue(with: audio) { [weak self] in
                self?.playbackFinished(key, generation: generation)
            }
            noteReplay(audio)
            armHoldLimits()
            setPresentationStatus(nil, for: key)
            isPaused = false
            syncIdleHold()
            status = "Replaying"
        } catch {
            playbackFinished(key, generation: generation)
            setPresentationStatus("Replay failed", for: key)
        }
    }
}
