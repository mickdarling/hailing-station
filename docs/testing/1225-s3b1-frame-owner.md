# Ambient echo frame owner and reference validity

Slice S3b-1a of #1225 adds a synthetic frame-consumer seam to the opt-in S3a reference
capture. Production keeps the original mic tap, owned copy, stall watchdog, ending
signals, and restart path. An injected frame run takes microphone PCM exclusively from
the S3a mic ring and reports pending frames through the injected consumer. An engine
restart replaces the feed and its route qualification within the same serial owner.
S3b-1b owns mask policy and sender delivery.

A serial canceller queue owns the injected canceller from construction through
reset and teardown. Configuration and processing run on that queue, leaving the
pacing queue free to drain the rings and deliver slots. Each ring is bounded to
16 callbacks, with up to 8,192 frames per callback. The owner validates complete native PCM planes, signed sample positions,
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
The owner delivers every due slot, including timed silence while configuration is
pending or has failed. A configure error resets the canceller before retry. The
same continuity generation starts at most one configure attempt per 100 ms, with
one canceller operation in flight. A break resets alignment and adaptation and
retires configuration and processing completions from the previous generation.

The owner establishes AEC latency before the first processing submission. Timed
silence before configuration uses the delivery sample clock without committing an
AEC latency. Once delivery starts, its sample positions advance continuously.
When configuration finishes after delivery starts, the owner maps submissions to
that clock using the negotiated latency. The return must match the due position.
The owner submits at most once per tick. A late wake expires preceding slots as
timed silence and reports their count with the current result. Unavailable,
adapting, malformed, and expired output use same-length silence. If processing
is still in flight at the deadline, pacing expires that slot once and continues
to deliver subsequent slots. Normalized native positions can repeat after a break
while delivery positions continue advancing.

Immediately before calling render or process, the canceller queue samples the
deadline clock first and then checks feed and admission identity, route validity,
continuity, and both rings' fault counters and inspected publication cursors.
Nothing that can yield runs between that validity check and the call. The pacing
queue samples the clock and rechecks validity after process completes. Release
independently rechecks validity. A fresh PCM publication
temporarily blocks release until inspected. A dropped claim or buffer fault is
visible immediately, even while its marker remains queued. A gap produced when a
drain clears a parked write cursor breaks continuity just as a concurrent callback
would. Admission close and retirement publish revocation without joining the owner.
The callback keeps the existing single-CAS claim and defers final ring release until
the pinned callback returns. The CurrentDevice notifier shares the atomic
invalidation that makes the route unknown.

| Carried requirement | Synthetic fixture |
| --- | --- |
| 1. Recheck at use and release | `carry1GenerationAdmissionAndRouteAreRecheckedAtUseAndRelease`, the clock-call revocation matrix, and the uninspected-publication fixture |
| 2. Discontinuities revoke held work on either tap | `carry2DiscontinuitiesOnEitherTapInvalidateAHandedOverPair` |
| 3. Overflow, retirement, admission and route revocation | `carry3IngressOverflowAdmissionCloseAndRetirementImmediatelyRevokeHandedOverPair` and the notifier fixture |
| 4. Revocation during a blocked callout | `carry4AdmissionCloseAndRouteRetirementNeverWaitOnABlockedOwnerCallout` |
| 5. Tap ownership and off-tap reclamation | `carry5StampedTapRetirementReleasesStorageOffTapWithNoConsumerCalloutLock` and the existing blocked allocator/drain fixture |
| 6. Invalidation ordered with unknown route | `carry6And7NotifierRevokesHandedOverPairBeforeUnknownIsObserved` |
| 7. CurrentDevice notifier path | The notifier fixture and `currentDeviceCallbackInvalidatesWhileRegistrationIsLocked` |
| 8. Prequalification callbacks and sample time | `carry8And9PrequalificationIngressAndSampleTimeCannotBePaired` |
| 9. Queued stamps, absent ingress stamps, missing timestamps, and same-format replacement | The prequalification and discontinuity fixtures and `warmupAndLateCompletionsStaySilentAcrossRepeatedNativePositions` |
| 10. A drain-induced drop is a break | `carry10DrainClearingParkedGapCanDropAClaimWithoutOverlap` and the held-pair rejected-claim fixture |

The fixtures synthesize PCM, timestamps, clocks and property notifications. App
builds exercise compilation. Live playout offset, acoustic behavior, and a
captured-output round trip remain for physical verification.
