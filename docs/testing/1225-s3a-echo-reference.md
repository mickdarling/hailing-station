# Mac echo-reference producer

Slice S3a of #1225 adds an opt-in test seam at plain ambient capture construction. The
production factory passes nil. With no sink, the factory constructs the same capture,
stall watcher, reply routing, and mask wrapper as before. Voice-processing capture takes its
existing path. The app has no setting or call site that injects a sink.
[Owner decisions for S3](https://github.com/mickdarling/hailing-station/issues/1225#issuecomment-7439985704)

With an injected sink, a microphone branch ends at an audio sink outside the output path,
and a render tap observes the same capture engine's main mixer. The original input tap still
forwards ambient PCM. Each reference tap writes into its own fixed storage. Consumers
drain owned native-format PCM, frame counts, and the first sample's host and sample stamps
where AVAudioTime supplies them. One feed identifies one installation of both taps. On overflow
the ring retains the queued PCM and coalesces drops after it into a gap marker, even if the
producer never submits another block. When a tap closes, an off-thread poll waits for any
in-flight write before releasing its ring.

Route qualification uses the bound output unit, terminal evidence, and available jack and
data-source evidence. The published route becomes unknown when that evidence changes or the
graph stops. A fresh qualification re-reads the evidence. Route state is independent of the
PCM feed and does not control masking. S3b-1 owns continuity, revocation, pairing, alignment,
and availability.
The S3b-1 consumer must establish which queued blocks belong to a qualified route and generation,
and treat absent stamps and gap events as continuity and availability inputs.

| Synthetic check | Evidence |
| --- | --- |
| Disabled construction and forwarding | The production factory and explicit nil both forward the same original sample bytes, mask them while a reply is audible and through the existing tail, then resume forwarding them. The fixture sees one existing input tap, the existing masking report task, and no reference setup or retirement scheduling. |
| Timestamp and span fidelity | The injected taps preserve signed sample times, host-time validity, unequal frame counts, native sample rates, and per-plane PCM. A replacement installation has a fresh generation. |
| Bounded storage and ownership | A full ring drains its queued blocks and a trailing overflow marker. Oversized input yields a gap. A producer completes while the consumer and storage allocator are blocked. Retirement waits for an in-flight callback and releases storage on the main thread. |
| Route evidence | Fixtures cover built-in speakers, headphone terminals, Bluetooth and USB transport alone, mixed evidence, initial jack state, contradictory data sources, same-format device rebinds, a control added during qualification, and the iPad app on a Mac with a single identified speaker. |

These fixtures synthesize input and property callbacks. App builds verify compilation. Live
tap delivery, acoustic behavior, and a captured-output round trip remain unverified.
