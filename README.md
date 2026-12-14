# Hailing Station

**Talk to a session on your Mac from an iPhone, iPad or Mac.** Ask for a release
checklist while you’re away from the keyboard. Hear the two things that still
need work, then open the links and read the details when you have a screen handy.

Hailing Station is a personal, audio-first engineering project built with SwiftUI
and licensed under [AGPLv3 or later](LICENSE). You’ll need a Mac, Xcode and a
target you control. Expect to configure the host, speech tools and network
yourself. There’s no turnkey App Store setup.

| iPhone | iPad |
| :---: | :---: |
| <img src="docs/images/station-iphone.png" width="253" alt="iPhone Station in dark mode with speaker-labelled turns and listening and privacy controls"> | <img src="docs/images/station-ipad.png" width="522" alt="Detail of the iPad Station in light mode with a session sidebar and a formatted release checklist with a link"> |

| macOS |
| :---: |
| ![macOS Station window with the Workbench release checklist, session sidebar and voice controls](docs/images/station-macos.png) |

*The iPhone and iPad simulator captures and the macOS window show synthetic data.
The iPad view is cropped to highlight the conversation.
No microphone, connected host or live conversation was used.*

## One conversation, two ways to answer

1. **Choose a destination.** Pick a Mac and an allowed target. Open Sessions to
   return to the current conversation or confirm a switch to another session.
   New ambient streams use the selected session by default. Switching stops
   active listening. Start it again to listen in the new session.
2. **Speak or paste.** Tap to talk uses on-device speech recognition on iPhone
   and iPad. You can attach text for the target to read. For hands-free use,
   open listening controls on the Station. The red bar shows which device is
   listening, with a privacy control beside it.
3. **Hear the short answer.** An ambient request can get a quick acknowledgement
   clip while the target works. The spoken answer follows in audio chunks.
   You can mute or replay it. With dismissal enabled, you can also interrupt
   playback by voice.
4. **Read the rest.** The conversation shows who spoke and which session replied.
   Reply cards break Markdown into paragraphs, lists, code and tables. Tap web
   links or copy the details without having them read aloud.

### What the target sends back

For an ambient request in an authorized tmux session without a reply bridge,
the Mac appends a [reply block](docs/rightyo-input.md#the-reply-block) to the
prompt. Set `reply_uuid` to the UUID that `haild` supplies after `--request`
in that block. RightyO’s `request_id` serves a different purpose. With a
renderer configured, the demo session can send both outputs in one call.

```sh
haild reply tmux:demo --request "$reply_uuid" \
  --say 'Two checks are left before release.' \
  --metadata 'Check speaker routing and reconnect after a call. [Release notes](https://example.com/notes)'
```

`--say` feeds the speech renderer. With local Voicebox and a version of
`vbsay` that supports `VBSAY_STDOUT`, the Mac streams audio as it is synthesized.
With a file-only renderer, it sends audio after rendering finishes.
`--metadata` carries screen-only Markdown. `--request` binds the answer to the
device that asked.

[Reply routing](docs/correlated-reply-cli.md) · [Speech renderer](docs/owned-reply-renderer.md)

## What runs on the Mac

The `haild` daemon lists permitted targets and routes input through adapters.
**tmux** is the default. **Herdr** is opt-in with `HAIL_HERDR=1`. Ordinary
terminal output doesn’t automatically become a spoken reply. A target needs
to publish one, directly or through a configured reply bridge.

For ambient listening, the Mac streams incoming audio to
[RightyO](https://github.com/mickdarling/rightyo). It transcribes speech,
separates speakers and decides which turns address the assistant. The host
routes accepted requests to the selected session. With local speech backends,
audio processing stays on the Mac after capture. Hosted Jev decisions use
bounded transcript context and require opt-in. Check the speech backend
configuration too, since hosted speech services receive audio.
[Ambient input and controls](docs/rightyo-input.md)

**Still in development.** The [Codex app-server adapter](docs/codex-app-server-adapter.md)
has no live registration. Meeting Mode and
[turn-aware reply start](docs/design/1457-turn-aware-reply-start.md) are work
in progress. The current client does not promise to wait for a speaker to
finish before every reply.

## Privacy and trust

**Use an isolated, trusted test network.** The personal-terminal WebSocket has
no TLS or peer authentication. Anyone who can reach it can attempt to send
input to your Mac. Keep it off the public internet. For remote testing, put
the listener behind an authenticated, encrypted private connection and
[bind it to loopback](docs/host-operations.md).
The local reply socket relies on filesystem ownership and a private directory.
See the [security boundary](docs/security.md).

- **Privacy Mode** cuts off ambient transcript and request delivery. Wait for
  confirmation from the Mac. Local processing can still check for a voice
  exit. Stop listening to end ambient capture. Muting a reply only changes
  playback.
- **Target policy** limits where input can go. The tmux adapter keeps
  [pasted text](docs/pasted-content.md) separate from the spoken instruction
  and refuses framed pastes into raw shells. Treat input to any allowed
  application as privileged.
- **Audit history** uses [`AuditChain`](Sources/HailDaemonKit/Audit/AuditChain.swift)
  to link records with SHA-256 under the `hail/audit/1` tag.
  `haild audit verify` checks the sequence and hashes for tampering.
  `haild audit tail` shows recent events.

## Build from source

Use a Mac with full Xcode, Swift 6 and XcodeGen. The deployment targets are
iOS and iPadOS 18+ and macOS 15+. The [Brewfile](Brewfile) lists development
tools. SwiftPM fetches a [pinned audio framework](docs/aec3-package.md).

```sh
swift build --product haild
xcodegen generate
open HailingStation.xcodeproj
```

Choose the `Hail-iOS` scheme for iPhone or iPad, or `Hail-macOS` for the native
Mac app. Configure a test target on the host before trying a round trip.
Run `scripts/verify.sh all` for the package and tooling checks.

[Host setup](docs/host-operations.md) · [Testing on devices](docs/device-testing.md) ·
[Voice routing](docs/voice-routing.md) · [Reporting security issues](SECURITY.md)

## License and contributions

[AGPL-3.0-or-later](LICENSE), without warranty. Separate commercial licensing
may be available. [Bug reports and design discussion](CONTRIBUTING.md) are
welcome. External code contributions are currently closed.
