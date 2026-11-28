# Record a public ambient clip

Tell everyone within earshot before starting. The operator can speak the notice or send it as a card. On the Mac running the daemon, use the owner account and choose a fresh name.

```sh
haild record-clip --seconds 5 --name sample
```

The CLI prints the start notice before it sends the request, then reports the daemon's outcome. The daemon starts capture after writing the start audit and accepting the request.
Before publishing a WAV, the daemon writes a `clip_publishing` audit event. It writes `clip_ended` only after publication succeeds, or `clip_discarded` if publication fails. Relay the end notice as well. The daemon stops at the requested deadline even if the terminal closes.

Choose 1–15 whole seconds. Names accept up to 64 ASCII letters, digits, underscores, hyphens and periods. A leading period, two consecutive periods and path separators are refused. The daemon appends `.wav` unless the name already ends in it. It creates the recordings directory with mode 700 and saves a new mode-600 WAV under `~/.local/share/rightyo-fixtures/recordings/`. Existing files are preserved.

One clip can use the current public ambient stream at a time. Privacy must be known and off. After a privacy exit, recording waits for the child to confirm the transition. Privacy entry, a change in the active child's mode, or loss or replacement of that stream discards the clip. Only complete mono 16 kHz signed 16-bit PCM samples written to the child while public reach the WAV. Gaps in delivery can make the audio shorter than the requested wall time. A clip with no samples is discarded.

The recorder runs locally. It produces no transcript or upload. Use `haild audit today` to see the outcome, reason, duration in milliseconds and PCM byte count, including after a disconnect. Start records give the requested duration. Terminal records give elapsed time. Refusals have zero elapsed time and bytes.

Verification uses synthetic PCM, a fake child and a temporary home. Physical phone capture remains unverified.
