# Native Mac echo cancellation verification

The Mac Settings Listening tab has **Echo cancellation during replies**, enabled by
default. The microphone still goes through the normal reply mask. A qualified
same-engine speaker reference and ready echo-cancelled samples allow replacement
just before the existing encoder. All fixtures inject audio buffers and timestamps.

The serial timing lane runs `PathBTests.AmbientWiringPathBDeadline`,
`PathBTests.AmbientWiringPathBFraming`, `PathBTests.AmbientWiringPathBGuard`,
and `AmbientWiringPathBPrivacyGateTests`. `PathBTests.Signal` runs in the
parallel lane for targets outside `HailCoreTests`.

| Invariant | Named test | Observable result |
| --- | --- | --- |
| F-1 | `testMacAEC3SuppressesEchoAndPreservesNearEnd` | Real AEC3 runs between the ordinary mic callback and packet encoder. Each callback reaches encoding before the fixture issues the next mic callback. Fixed wire intervals measure the echo and near-end components against uncancelled, clean near-end, and masked controls. |
| F-2 | `testMacAEC3QualificationLossMasksThroughReplyTail`, `nativePreflightVetoesUnsafeGraphs`, `nativePreflightOwnsBusUntilRemoval`, `unqualifiedOrNonDeliveringSetupKeepsOrdinaryMaskedCapture`, `failedRenderSetupRetriesOnTheNextReply`, `stalledEngineRestartMasksQueuedPCMAndRequalifiesTheSameStream` | The production timing provider and mixer preflight run with synthetic hardware reads. A ready packet precedes render loss, worker failure, device rebinding, or route revocation. Unsafe graphs and occupied buses veto installation. A successful tap install with no callbacks continues to pass ordinary masked mic PCM through the tail. A rejected preflight or thrown setup error leaves zero PCM through the first reply and its tail, even after the graph becomes eligible. The next reply installs the tap and emits replacement PCM in the same capture run. The stall watchdog restarts the synthetic engine while a ready buffer waits at the encoder. That buffer and the tail use the reply mask. The next reply requalifies and substitutes on the same stream with continuous sequence numbers. |
| F-3 | `testMacAEC3PreservesHardMasksAndAdmission`, `admissionVetoRetiresAnActiveReplyWithReadyPCM`, `privatePathBResumeWithholdsPCMUntilDuckConfirmation`, `duckOffWithholdsReadyPathBPCMAndReportsFailedPrivacy`, `heldElsewhereWithholdsReadyPathBPCMUntilLiveDuckConfirmation`, `freshPathBStreamLeavesParkedPrivacyUnconfirmedBeforeHeldElsewhere`, `heldElsewhereKeepsUnqualifiedPathBReplyBytesZero` | Hard masks and admission veto ready spans. The private reconnect fixtures first send marked replacement PCM, then park a second ready span at the encoder when the socket drops. Duck Off fails private restoration and produces a Privacy stop with no audio on the replacement socket. A `held_elsewhere` notice leaves the binding pending and audio withheld until live Duck On. A fresh stream whose first packet contains marked PCM changes the parked snapshot to unconfirmed before a live `held_elsewhere` notice arrives. On a successfully resumed stream, a later Duck Off followed by an unqualified reply emits a byte-for-byte zero packet. A fresh stream started while `held_elsewhere` already applies also emits a full zero packet during an unqualified reply. |
| F-4 | `testMacAEC3OffMatchesMainAndOnWaitsForNextReply`, `disablingAECRemovesTheActiveTapAndResetsTheWorker` | Off invalidates an already-submitted span, resets the worker, and removes the render tap while ordinary mic capture continues. On during that reply preserves the mask through the tail. Starting Off matches baseline packet bytes. |
| F-5 | `testMobileAndIPadOnMacKeepBaselineAmbientPath` | With the default override setting, the iPhone/iPad speaker route preserves injected voice-processed PCM on the wire during playback and its tail. Headphones and the iPad app on Mac use plain capture and match native Off masking. No mobile target links AEC3 or calls its factory. |
| F-6 | `testMacAEC3SplicesBeforeEncodingWithoutChangingCadence`, `aBlockedRenderDrainCannotDelayTheEncoderOrWire`, `blockedRenderDrainDoesNotDelayProductionBindingOrWire`, `healthyShortCallbacksFitInsideTheHold`, `backlogOverflowRetiresTheReadyHeadBeforeEncoding`, `retiringUnevenSpanKeepsBothSharedNeighborsAt4097`, `liveRenewalRetiresTheActiveReplyBeforeTheNewEncoder`, `formatChangeFlushesSelectedPCMWithoutLeakingIntoTheNewFormat` | The production sender resolves the binding through the controller and store and sends masked packets within 450 ms of capture with the render drain held open, including the normal resampler and held-packet cadence. AEC resumes after release. Consecutive 48 kHz/480-frame timestamps exercise the hold with a readiness check for each callback. The overflow fixture parks a ready head at the encoder, fills the real capture backlog, and releases the head only after observing a capture drop. After a split at native sample 4,097, both shared interpolation samples survive retirement. A live switch from 48 kHz to 16 kHz flushes the selected AEC PCM and emits only zeros for the subsequent masked spans. Framing, format change, and renewal preserve 3,200-byte packets, sequence, resume and final flags. |
| F-7 | `testMacAEC3AddsNoTapAllocationsOrLocks`, `ordinaryTapReturnsWhileOptionalAllocatorIsBlocked` | A test-only child process counts actual allocations and lock acquisitions on the warmed callback thread. The stamped mic callback matches the ordinary owned-copy and yield counts, and the render callback does zero of each. Contention tests also verify tap return while the drain or optional allocator is blocked. |

The tests substitute synthetic data at the hardware reads, tap attachment, and mic input.
They exercise the same preflight and timing provider used by native capture.
`nativeTimingRejectsUnmatchedOrOverBudgetAnchors` exercises the production calculation
with controlled mixer and output sample/host anchors. The output timestamp must remain
stable across the mixer read and represent the same sample quantum. The calculation adds
the I/O node's device/stream presentation latency, allows one native output frame and
host timestamp quantization, and caps its proof uncertainty at 925 µs. The frame owner
also budgets native callback drift, interpolation and continuous render coverage.

The ordinary capture forwarder sends masked PCM to the encoder backlog and offers a
separate copy to bounded optional staging. The producer has its own serial executor for
ring allocation and draining, output timing reads, normalization, worker submission,
and retirement. The capture graph owner performs native speaker qualification and mixer
tap preflight and lifecycle operations. A separate encoder executor makes a nonblocking
ready-PCM lookup and interpolates the selected span, checking capture, reply, admission,
and worker validity. If optional work stalls, it releases fallback
at the 100 ms deadline. The encoder deadline fixture allows up to 275 ms per encoder turn. The fixture using the
production sender measures each masked packet from its own capture and allows 450 ms for
the source hold, normal packet cadence, and scheduler overhead. Both hold the drain until
wire progress is observed. The production sender fixture observes replacement PCM on the
established binding before parking a ready encoder turn. Both fixtures wait for an actual
render drain to block before starting their wire clocks. The successors carry
consecutive native timestamps. Positive fixtures wait for the production render proof
before sending reference, then hold the encoder until the producer has installed a
reader for the corresponding span. The real-signal fixture runs the native AEC3 worker
inline on the optional producer. Its callbacks are paced by the test, so it disables
the engine stall watchdog for the signal measurements. The restart test runs that watchdog
through the production capture. The deadline fixtures wait for queued submissions
after releasing the drain and before feeding recovery. The renewal fixture prepares
both the recovery turn and its queued successor before releasing the encoder. It parks
the next encoder entry using the entry count, which includes discarded input. A dropped buffer, a hard-mask transition, or an admission veto retires
substitution through the current reply. The existing host gates classify packets on
receipt. The source hold can shift when a packet arrives relative to a Duck transition.

Synthetic signal measurements and generic app builds establish code-path behavior and
compilation. Physical route timing, acoustic performance, and captured-output
round trips remain unverified.
