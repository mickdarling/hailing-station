# Ambient echo frame owner and reference validity

Slice S3b-1a of #1225 adds a synthetic frame-consumer seam to the opt-in S3a reference
capture. Production keeps the original mic tap, owned copy, stall watchdog, ending
signals, and restart path. An injected frame run takes microphone PCM exclusively from
the S3a mic ring and reports pending frames through the injected consumer. An engine
restart replaces the feed and its route qualification within the same serial owner.
S3b-1b owns mask policy and sender delivery.

The owner constructs and configures one injected frame canceller off the main actor
and off the audio threads. Each ring is bounded to 16 callbacks, with up to 8,192 frames
per callback. The owner validates complete native PCM planes, signed sample positions,
and the first sample's host and sample timestamps. It averages channels and uses
rational-phase linear interpolation to produce 16 kHz mono PCM16 from 44.1 or 48 kHz
Float32 or PCM16. A following anchor supplies the measured period and any sample
needed to finish an interpolation footprint. Each staging/history queue holds up to
64 blocks of 160 samples.

Reference requires a single built-in-speaker qualification, proof that replies use the
capture engine, and a mixer-to-playout offset for that qualification. Callback-entry
feed, admission and route stamps and a host-time boundary exclude prequalification
PCM, including a callback that publishes late. The owner records measured render
through `EchoCaptureAlignment`, recording silence explicitly only when native
samples confirm it. The capture footprint, alignment uncertainty and injected timing
uncertainty must fit the continuous playout window. Any uncovered sample makes the
pair unavailable.

The synthetic clock allows 250 ms of staging ahead of each 10 ms delivery slot.
Declared AEC latency independently shifts the returned sample position. The owner
submits at most once per tick. A late wake expires preceding slots as timed silence
and reports their count with the current result. Unavailable, adapting, malformed,
and expired output use same-length silence. A break resets alignment and adaptation
and advances the continuity epoch. Normalized native positions can repeat after a
break while delivery positions continue advancing.

Before reference use, between render and process, after process, and before release,
the consumer checks feed and admission identity, route validity, continuity, and both
rings' fault counters and inspected publication cursors. A fresh PCM publication
temporarily blocks release until inspected. A dropped claim or buffer fault is
visible immediately, even while its marker remains queued. A gap produced when a
drain clears a parked write cursor breaks continuity just as a concurrent callback
would. Admission close and retirement publish revocation without joining the owner.
The callback keeps the existing single-CAS claim and defers final ring release until
the pinned callback returns. The CurrentDevice notifier shares the atomic
invalidation that makes the route unknown.

| Carried requirement | Synthetic fixture |
| --- | --- |
| 1. Recheck at use and release | `carry1GenerationAdmissionAndRouteAreRecheckedAtUseAndRelease` and the uninspected-publication fixture |
| 2. Discontinuities revoke held work on either tap | `carry2DiscontinuitiesOnEitherTapInvalidateAHandedOverPair` |
| 3. Overflow, retirement, admission and route revocation | `carry3IngressOverflowAdmissionCloseAndRetirementImmediatelyRevokeHandedOverPair` and the notifier fixture |
| 4. Revocation during a blocked callout | `carry4AdmissionCloseAndRouteRetirementNeverWaitOnABlockedOwnerCallout` |
| 5. Tap ownership and off-tap reclamation | `carry5StampedTapRetirementReleasesStorageOffTapWithNoConsumerCalloutLock` and the existing blocked allocator/drain fixture |
| 6. Invalidation ordered with unknown route | `carry6And7NotifierRevokesHandedOverPairBeforeUnknownIsObserved` |
| 7. CurrentDevice notifier path | The notifier fixture and `currentDeviceCallbackInvalidatesWhileRegistrationIsLocked` |
| 8. Prequalification callbacks and sample time | `carry8And9PrequalificationIngressAndSampleTimeCannotBePaired` |
| 9. Queued stamps, missing timestamps, and same-format replacement | The prequalification and discontinuity fixtures and `warmupAndLateCompletionsStaySilentAcrossRepeatedNativePositions` |
| 10. A drain-induced drop is a break | `carry10DrainClearingParkedGapCanDropAClaimWithoutOverlap` and the held-pair rejected-claim fixture |

The fixtures synthesize PCM, timestamps, clocks and property notifications. App
builds exercise compilation. Live playout offset, acoustic behavior, and a
captured-output round trip remain for physical verification.
