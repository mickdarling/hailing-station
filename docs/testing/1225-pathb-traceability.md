# Native Mac echo cancellation verification

The Mac Settings Listening tab has **Echo cancellation during replies**, enabled by
default. The microphone still goes through the normal reply mask. A qualified
same-engine speaker reference and ready echo-cancelled samples allow replacement
just before the existing encoder. All fixtures inject audio buffers and timestamps.

| Invariant | Named test | Observable result |
| --- | --- | --- |
| F-1 | `testMacAEC3SuppressesEchoAndPreservesNearEnd` | Real AEC3 runs between the ordinary mic callback and packet encoder. Each callback reaches encoding before the fixture issues the next mic callback. Fixed wire intervals measure the echo and near-end components against uncancelled, clean near-end, and masked controls. |
| F-2 | `testMacAEC3QualificationLossMasksThroughReplyTail`, `nativePreflightVetoesUnsafeGraphs`, `nativePreflightOwnsBusUntilRemoval`, `unqualifiedOrNonDeliveringSetupKeepsOrdinaryMaskedCapture` | The production timing provider and mixer preflight run with synthetic hardware reads. A ready packet precedes render loss, worker failure, device rebinding, or route revocation. Unsafe graphs and occupied buses veto installation. A successful tap install with no callbacks continues to pass ordinary masked mic PCM through the tail. A later qualified reply recovers. |
| F-3 | `testMacAEC3PreservesHardMasksAndAdmission`, `admissionVetoRetiresAnActiveReplyWithReadyPCM`, `privatePathBResumeWithholdsPCMUntilDuckConfirmation` | Hard masks invalidate an already-submitted span. A marked ready callback is vetoed while its episode is still active, never reaches the encoder, and causes the worker to reset. Private reconnect withholds replacement audio until Duck confirmation. |
| F-4 | `testMacAEC3OffMatchesMainAndOnWaitsForNextReply`, `disablingAECRemovesTheActiveTapAndResetsTheWorker` | Off invalidates an already-submitted span, resets the worker, and removes the render tap while ordinary mic capture continues. On during that reply preserves the mask through the tail. Starting Off matches baseline packet bytes. |
| F-5 | `testMobileAndIPadOnMacKeepBaselineAmbientPath` | The mobile plain and voice-processing paths produce the same wire bytes as native Off under a matched capture and masking pattern. The route resolver preserves headphone and speaker selection. The iPad app on Mac uses plain capture. No mobile target links AEC3 or calls its factory. |
| F-6 | `testMacAEC3SplicesBeforeEncodingWithoutChangingCadence`, `aBlockedRenderDrainCannotDelayTheEncoderOrWire`, `liveRenewalRetiresTheActiveReplyBeforeTheNewEncoder`, `backlogOverflowRetiresTheReadyHeadBeforeEncoding` | Uneven callbacks preserve sample placement and 3,200-byte packet sizing. A blocked producer stays blocked until several encodes and sends complete within the test deadline. Output falls back to masking during the stall and uses AEC again after release. Live stream renewal retires the current reply before the new encoder and preserves sequence, resume and final flags. |
| F-7 | `testMacAEC3AddsNoTapAllocationsOrLocks`, `ordinaryTapReturnsWhileOptionalAllocatorIsBlocked` | The test audits the direct mic and render callback bodies for added operations, including a direct allocation or an uncontended lock. The warmed callbacks return during drain contention, and the optional ring allocator runs only during setup. |

The tests substitute synthetic data at the hardware reads, tap attachment, and mic input.
They exercise the same preflight and timing provider used by native capture.
`nativeTimingRejectsUnmatchedOrOverBudgetAnchors` exercises the production calculation
with controlled mixer and output sample/host anchors. The output timestamp must remain
stable across the mixer read and represent the same sample quantum. The calculation adds
the I/O node's device/stream presentation latency, allows one native output frame and
host timestamp quantization, and caps its proof uncertainty at 925 µs. The frame owner
also budgets native callback drift, interpolation and continuous render coverage.

The ordinary capture forwarder sends masked PCM to the encoder backlog and offers a
separate copy to bounded optional staging. The AEC owner drains render and submits
work independently. At its turn, the encoder makes a nonblocking read of ready
samples for the published source interval and checks that capture, reply, and
admission still agree. If optional work stalls, it releases fallback
at the 100 ms deadline. The blocked-drain test allows up to 275 ms for scheduler and
converter overhead under load. It holds the drain until encoding and wire progress
are observed. Positive controls that compare exact packet contents wait for
matching synthetic submissions before the encoder reads ready samples. A dropped
buffer, a hard-mask transition, or an admission veto retires
substitution through the current reply. The existing host gates classify packets on
receipt. The source hold can shift when a packet arrives relative to a Duck transition.

Synthetic signal measurements and generic app builds establish code-path behavior and
compilation. Physical route timing, acoustic performance, and captured-output
round trips remain unverified.
