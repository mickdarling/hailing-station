# Mac dictation and session input

The Mac station has a native plain-text editor below the window content. Select a connected session
and click the editor or press ⌘L. Type or dictate into the focused field. Inserting text creates a
draft only. Return or Send submits it to the displayed Mac and session. Shift-Return inserts a line
break. Changing the selection or reconnecting requires explicitly addressing an existing draft again.

Short messages use the bound final-text path. Multiline or long messages require a paste-capable
session and use a single paste frame, subject to the existing untrusted-content and size rules.
An unsupported draft stays editable. A successful socket write clears an unchanged draft. It does
not prove that the host accepted the message or that the target acted on it.

## Ambient listening

**Pause ambient listening during Superwhisper input** defaults on in the Mac ambient listening
card. The preference is local to the Mac. The detector watches the Core Audio process list and the
input-running flag of processes with bundle ID `com.superduper.superwhisper`. The app does not
request Accessibility or Screen Recording access, read Superwhisper history or monitor the clipboard.
The detector cannot distinguish dictation from another Superwhisper feature that also runs audio input.

The Mac app and host daemon both reread the input flag when Core Audio reports a change in
input or running state. An app can be running while its microphone is idle. Each monitor also
polls matched inputs every 100 ms. Every fifth tick it checks for new or replaced processes
and retries failed listener registrations. A missing process or failed input read can still
leave ordinary listening available.

The first active input reading applies the mask immediately. After input stops, the mask remains for
200 ms. A new start cancels that release. During the pause the microphone engine and stream stay
live. The Mac substitutes silence before local activity checks and echo replacement. Audio already
forwarded before detection cannot be recalled. The indicator reports the local pause.
The microphone stays live and Privacy requires separate confirmation from the host.

Privacy stays under the existing host controls, including private in-memory exit recognition.
Neither the dictation switch nor Send changes Privacy. The local mask can silence a spoken
command before it reaches the host. Wait for confirmation or use the Privacy switch.
Deliberately submitted text still travels while private, as specified in
[#1430](https://github.com/mickdarling/hailing-station/issues/1430).
Do not use dictation detection as a privacy boundary.

### Isolating the host filter (#559)

The [daemon setting](../host-operations.md#dictation-on-the-host-mac-559) works independently of
the Mac card. The indicator and 200 ms settle above belong to the local mask. The daemon adds no
settle delay and does not report a host pause to the card.

A live check on macOS 15.8.3 saw the Core Audio input flag for Superwhisper
(`com.superduper.superwhisper`) toggle immediately with recording (`0 → 1 → 0`).
This confirms the signal only. End-to-end delivery timing and Apple Dictation's recording
process and input transitions remain unverified.

On an isolated test Mac, turn off the local mask and repeat the recording checks below with
the host defaults. Check both Superwhisper and Apple Dictation. Confirm the process holding input
during a real take, the idle flag between takes, and timing of both edges. Include a turn that
straddles stop and a new addressed turn immediately after stop. Check that the new prompt contains
no dictated context. Repeat with overlapping tools, with Privacy on and with an empty host list.
Use a local speech backend and a disposable target.

With host defaults and the local mask off, have the verified owner say “privacy mode” just before
recording starts, then repeat with the command overlapping recording. Start each case
in public mode. Check for one Privacy confirmation, no heard or overheard text, no request
acknowledgement and no dispatch. Stopping dictation must leave Privacy on.

## Physical qualification still required

Use an isolated test Mac and a disposable session. Use synthetic phrases and retain only counts and
monotonic timings. Do not use a running personal session for this check.

1. Leave Superwhisper idle in the menu bar. Check that ambient listening remains available, including
   when another app uses input. Open and quit Superwhisper and repeat with the switch off.
2. With the switch on, compare recording start and end against the pause indicator and synthetic
   receiver. Measure onset against a 100–250 ms target and verify the 200 ms settle. Try a rapid
   restart, cancellation, a long take and a take during a spoken reply. Check for any ambient request,
   acknowledgement or retained text from the dictated span, including the first and last syllables.
3. Focus with ⌘L. Dictate, edit, use Shift-Return, then Return. Check a single submission, correct
   session, focus, VoiceOver labels, and stale-draft protection after a session change or reconnect.
4. Repeat while Privacy is confirmed. Verify it remains confirmed during and after dictation and
   explicit Send. Check that there is no ambient dispatch or retained private speech. Verify normal
   listening only after the owner explicitly leaves Privacy.
