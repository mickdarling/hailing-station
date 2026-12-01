#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HailDaemonKit

/// A test-owned executable and an acknowledged paste barrier; no tmux server is involved.
final class SlowTmuxCommandFixture: Sendable {
    let directory: URL
    let executable: String
    private let releaseFD: Int32
    static let binding = "$2@1758230001/%2:502"

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("hail-submission-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        executable = directory.appendingPathComponent("tmux-fixture").path
        try Self.script.write(toFile: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable)
        // Pay the cold first exec of the new executable (including any system policy scan) before any
        // acknowledgement or admission barrier is timed, and before the release descriptor exists to leak.
        let warmup = Process()
        warmup.executableURL = URL(fileURLWithPath: executable)
        warmup.arguments = ["warm-up"]
        try warmup.run()
        // A short synchronous wait in fixture setup; it blocks this thread only until the no-op exits.
        warmup.waitUntilExit()
        try #require(warmup.terminationReason == .exit)
        try #require(warmup.terminationStatus == 0)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("launches"))
        let fifo = directory.appendingPathComponent("release").path
        guard mkfifo(fifo, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        releaseFD = open(fifo, O_RDWR | O_NONBLOCK)
        guard releaseFD >= 0 else { throw CocoaError(.fileReadUnknown) }
    }

    deinit {
        release()
        close(releaseFD)
        try? FileManager.default.removeItem(at: directory)
    }

    func release() { _ = "continue\n".withCString { write(releaseFD, $0, strlen($0)) } }
    func mark(_ name: String) throws { try Data().write(to: directory.appendingPathComponent(name)) }
    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }
    func lines(_ name: String) -> [String] {
        let text = (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }
    func wait(_ name: String) async throws {
        let started = ContinuousClock.now
        let deadline = started + .seconds(15)
        while !exists(name) {
            let now = ContinuousClock.now
            if now >= deadline {
                let elapsed = started.duration(to: now)
                let launchCount = lines("launches").count
                let context = "missing after \(elapsed); launches: \(launchCount)"
                let diagnostic: Comment = "fixture acknowledgement \(name) \(context)"
                try #require(now < deadline, diagnostic)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static let script = #"""
    #!/bin/bash
    set -eu
    root="${0%/*}"
    echo launch >> "$root/launches"
    if [ "${1:-}" = '-L' ]; then shift 2; fi
    # The synthetic pane runs Codex and takes the false branch of the raw shell check.
    if [ "$1" = if-shell ]; then set -- $7; fi
    case "$1" in
      warm-up) ;;
      list-sessions)
        if [ -e "$root/rebound" ]; then echo '$2|1758230001|%2|999|codex'
        else echo '$2|1758230001|%2|502|codex'; fi ;;
      set-buffer)
        shift
        append=no
        if [ "$1" = '-a' ]; then append=yes; shift; fi
        buffer="$2"; shift 3
        if [ "$append" = yes ]; then printf '%s' "$1" >> "$root/$buffer"
        else printf '%s' "$1" > "$root/$buffer"; fi
        touch "$root/filled" ;;
      delete-buffer) rm -f "$root/$3"; touch "$root/deleted" ;;
      capture-pane)
        if [ "$#" -eq 4 ] && [ -e "$root/dialog" ]; then
          echo 'Esc to cancel'
        elif [ -e "$root/retry" ] && [ -e "$root/paste-started" ] && [ ! -e "$root/retried" ]; then
          if [ -e "$root/entered" ]; then echo after; else echo before; fi
          input='> [Pasted text #1]'
          printf '%s\n%s,1,200\n' "$input" "${#input}"
        else printf '> \n2,0,200\n'; fi ;;
      paste-buffer|send-keys)
        if [ "$1" = paste-buffer ]; then
          echo paste >> "$root/writes"
          touch "$root/paste-started"
          if [ ! -e "$root/no-barrier" ]; then
            if ! read -r -t 15 line < "$root/release"; then touch "$root/timed-out"; exit 91; fi
          fi
          touch "$root/paste-finished"
        else
          echo enter >> "$root/writes"
          if [ -e "$root/enter-fails" ]; then exit 1; fi
          if [ -e "$root/entered" ]; then touch "$root/retried"; fi
          touch "$root/entered"
        fi ;;
    esac
    """#
}

extension TmuxSubmissionAdmissionTests {
    struct Rig {
        let adapter: TmuxAdapter
        let policy: TargetPolicyAuthority
        let peer: ReplyTransportLifecycle
        let generation: TargetPolicyGeneration
        let stages: RetainedDeliveryStages
        let log: EvidenceLog

        var authority: DeliveryAuthority { deliveryAuthority(classification: .ordinary) }

        func deliveryAuthority(classification: DeliveryClassification) -> DeliveryAuthority {
            stages.composed(policy: generation, classification: classification)
        }
    }

    func submissionRig(
        _ fixture: SlowTmuxCommandFixture, runner: ProcessCommandRunner = .init()
    ) throws -> Rig {
        var policy = Policy()
        try policy.allow("tmux:codex", binding: SlowTmuxCommandFixture.binding, tier: .open)
        let owner = TargetPolicyAuthority(store: InMemoryPolicyStore(policy))
        owner.update(policy)
        let peer = ReplyTransportLifecycle()
        let permit = try #require(peer.issuePermit())
        let stages = RetainedDeliveryStages(gates: [.peerLifecycle: RetainedDeliveryStages.gate {
            permit.performIfCurrent($0) == true
        }])
        let log = EvidenceLog()
        let timing = TmuxSubmitTiming(settleFloor: .zero, pollInterval: .milliseconds(1), quiet: .milliseconds(1),
                                      settleLimit: .seconds(1), confirmLimit: .seconds(1))
        let adapter = TmuxAdapter(runner: runner, tmux: fixture.executable, socket: "synthetic-socket",
                                  pollInterval: nil, submitTiming: timing, evidenceObserver: { log.append($0) })
        return Rig(adapter: adapter, policy: owner, peer: peer, generation: owner.snapshot(for: "tmux:codex"),
                   stages: stages, log: log)
    }
}
#endif
