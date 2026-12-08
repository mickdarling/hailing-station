# Native Mac echo cancellation verification

The Mac Settings Listening tab has **Echo cancellation during replies**, enabled by
default. The microphone still goes through the normal reply mask. A qualified
same-engine speaker reference and ready echo-cancelled samples allow replacement
just before the existing encoder. All fixtures inject audio buffers and timestamps.

| Invariant | Named test | Observable result |
| --- | --- | --- |
| F-1 | `testMacAEC3SuppressesEchoAndPreservesNearEnd` | Real AEC3 runs between the ordinary mic callback and packet encoder. Each callback reaches encoding before the fixture issues the next mic callback. Fixed wire intervals measure the echo and near-end components against uncancelled, clean near-end, and masked controls. |
| F-2 | `testMacAEC3QualificationLossMasksThroughReplyTail` | A ready packet precedes render coverage loss, worker failure, output binding loss, or route revocation. Subsequent packets fall back through the tail and a fresh reply recovers. |
| F-3 | `testMacAEC3PreservesHardMasksAndAdmission` | A previously ready span falls back when tap-to-talk starts while it waits to encode. The tap tail and explicit mask yield silence. An admission rejection keeps an owned buffer out of the encoder. |
| F-4 | `testMacAEC3OffMatchesMainAndOnWaitsForNextReply` | Off invalidates an already-submitted span. On during that reply preserves the mask through the tail. Starting Off matches baseline packet bytes. |
| F-5 | `testMobileAndIPadOnMacKeepBaselineAmbientPath` | The Station composition and target dependencies keep the native Mac factory out of mobile. The route resolver keeps speaker and headphone behavior on iOS and the plain path for iPad on Mac. |
| F-6 | `testMacAEC3SplicesBeforeEncodingWithoutChangingCadence` | Uneven callback sizes feed the same 100 ms packet intervals in order. A stalled lookup uses same-length silence. Sequence, stream identity, resume and final flags stay aligned. |
| F-7 | `testMacAEC3AddsNoTapAllocationsOrLocks` | The warmed mic and mixer callbacks return while the live render drain is paused. The ring storage allocator runs once during setup and is untouched during delivery. `ordinaryTapReturnsWhileOptionalAllocatorIsBlocked` covers startup. |

Additional F-2 coverage exercises a non-delivering render tap, optional setup failure,
unqualified routes, wrong-engine or missing proof, and a capture backlog overrun.
`nativeTimingRejectsUnmatchedOrOverBudgetAnchors` exercises the production calculation
with controlled mixer and output sample/host anchors. The output timestamp must remain
stable across the mixer read and represent the same sample quantum. The calculation adds
the I/O node's device/stream presentation latency, allows one native output frame and
host timestamp quantization, and caps its proof uncertainty at 925 µs. The frame owner
also budgets native callback drift, interpolation and continuous render coverage.

The live owner retires all replacement for the reply when a hard-mask transition or
admission veto invalidates already-submitted work. It resumes adaptation in a later
qualified reply. A complete span with a missing dependency can only contribute the
original masked samples. `privatePathBResumeWithholdsPCMUntilDuckConfirmation` tests
that a live replacement stream withholds audio while Privacy awaits Duck confirmation.
The existing host gates classify packets on receipt. The source hold can shift when
a packet arrives relative to a Duck transition.

Synthetic signal measurements and generic app builds establish code-path behavior and
compilation. Physical route timing, acoustic performance, and captured-output
round trips remain unverified.
