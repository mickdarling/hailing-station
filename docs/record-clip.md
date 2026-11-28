# Record a public ambient clip

Tell everyone within earshot before starting. The operator can speak the notice or send it as a card. On the Mac running the daemon, use the owner account and choose a fresh name.

```sh
haild record-clip --seconds 5 --name sample
```

The CLI prints the request notice before it sends the request, then reports the daemon's outcome. The daemon writes `clip_requested` before sending its notice and writes `clip_started` after capture arms. A request that cannot arm records `clip_refused`. Each in-flight clip holds a separate lock in the private audit directory, including while the audit writer is closed. Startup skips live clips and records `clip_interrupted` for abandoned requests. A request without a start record leaves arming unknown.
Before publishing a WAV, the daemon writes a `clip_publishing` audit event with an opaque clip ID. It writes `clip_ended` only after publication succeeds, or `clip_discarded` if publication fails. If the WAV is saved and the terminal audit write fails, the CLI reports a failure and startup reconciles the outcome using that ID. If the daemon exits before publication, startup removes the abandoned staged file and records `clip_interrupted`. Relay the end notice as well. The daemon stops at the requested deadline even if the terminal closes.

Choose 1–15 whole seconds. Names accept up to 64 ASCII letters, digits, underscores, hyphens and periods. A leading period, two consecutive periods and path separators are refused. The daemon appends `.wav` unless the name already ends in it. The daemon creates `~/.local/share/rightyo-fixtures/recordings/` and its hidden `.clip-staging/` subdirectory with mode 0700. Both must be owned by the daemon's user. It refuses existing directories with a different owner or mode. It creates WAVs with mode 0600, stages them privately and publishes them without overwriting existing files. It refuses group- or world-writable ancestors except root-owned directories with the sticky bit. It rechecks the identity of `recordings/` before publishing. Startup recovery removes its own interrupted staging files. Clip requests stay blocked until recovery succeeds. A recovery failure disables clips and logs `clip_recovery_failed` while the daemon continues to start.

Other processes running as the owner are trusted; the recorder protects against other users and remote peers.

One clip can use the current public ambient stream at a time. Privacy must be known and off. After a privacy exit, recording waits for the child to confirm the transition. Only segments admitted after the child confirms public mode can reach the clip, and the writer checks that same public generation again. Privacy entry, a change in the active child's mode or meeting profile, or loss or replacement of that stream discards the clip. A child terminal event clears the clip as soon as the stdout reader receives it. Only complete mono 16 kHz signed 16-bit PCM samples written to the child while public reach the WAV. Gaps in delivery can make the audio shorter than the requested wall time. A clip with no samples is discarded.

The recorder runs locally. It produces no transcript or upload. Use `haild audit today` to see the outcome, reason, duration in milliseconds and PCM byte count, including after a disconnect. Request and start records give the requested duration. Interrupted records omit elapsed time and PCM byte count. Refusals have zero elapsed time and bytes.

Verification uses synthetic PCM, a fake child and a temporary home. Physical phone capture remains unverified.
