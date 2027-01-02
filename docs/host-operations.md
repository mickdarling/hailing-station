# Host operations

The packaged Codex voice recovery work and next-agent handoff are in
[Codex voice recovery](codex-voice-recovery.md) (#1002). Its controller is not yet
installed or composed into the host; the existing audio and reply pipeline remains
the owner. Do not use agent prompts as a substitute for the missing lifecycle wiring.

How to install, run and check the Mac host daemon (#246). The LaunchAgent and the `haild` on `PATH` always run the same installed release, so a rebuild cannot leave the daemon and `haild reply` on different builds (#115).

## Configure

Create the config directory privately (`mkdir -m 700 ~/.config/hail`; the daemon refuses one that other accounts can read), then `~/.config/hail/host.json`:

```json
{
  "bind": "127.0.0.1",
  "port": 8765,
  "singleTerminalReplyFallback": true,
  "deviceDiagnostics": false,
  "ambient": {
    "rightyo": "/absolute/path/to/rightyo",
    "config": "/absolute/path/to/rightyo-config.json",
    "target": "tmux:session-name"
  }
}
```

- `bind` (an IP address literal) and `port` are required. If you use Tailscale Serve, `port` must differ from the Serve port; see [Remote access through Tailscale Serve](#remote-access-through-tailscale-serve). Everything else is optional; leave out `ambient` to run without ambient listening.
- Values must have the right JSON type: strings for `bind`, `hostID`, paths and target, an integer `port`, and `true` or `false` for flags. Ambient listening requires `"singleTerminalReplyFallback": true`.
- Values may not contain control characters or start with `-`. The launcher checks these arguments before touching the running daemon.
- `hostID` is optional. Without it, the daemon and `haild reply` both use the Mac's LocalHostName as `<name>.local`. If you set it, the target sessions that run `haild reply` must use the same value through `HAIL_HOST_ID`.
- Ambient paths must be absolute and exist, and `target` must be letters, digits and `._:-`. The daemon applies its own ownership, permission and guarded-word checks when ambient listening starts.

### Dictation on the host Mac (#559)

With ambient input enabled, `haild` watches Core Audio input activity for Superwhisper
(`com.superduper.superwhisper`) and DictationIM (`com.apple.inputmethod.ironwood`) by default.
To replace the list, add `"dictationBundleIDs": ["com.example.dictation"]` inside `ambient`.
Use `[]` to disable host detection. The daemon reads this option at startup from the same
`host.json` as the launcher, including the `HAIL_CONFIG_DIR` override. An absent or invalid
option falls back to the defaults. Use up to 64 exact bundle IDs of at most 255 ASCII letters,
digits, hyphens or dots each. The reader accepts a config file of up to 64 KiB.

This applies to the active ambient stream on this host, regardless of which device streams it.
The [Mac station's local pause switch and indicator](testing/mac-external-dictation.md)
are independent. Turning off that switch leaves the host setting in effect. Apps that keep
input running between takes can keep delivery paused. Detection is best effort. Use Privacy
to withhold speech explicitly.

## Remote access through Tailscale Serve

Give `haild` its own loopback port, not the port Tailscale Serve exposes on the tailnet. Devices keep using the tailnet port, and Serve forwards it:

```sh
# host.json: "bind": "127.0.0.1", "port": 18765
tailscale serve --bg --tcp 8765 tcp://localhost:18765
```

- **Why:** Network.framework will not listen on a port that any address on the Mac already holds (#262). Serve listens on the tailnet addresses, so if it uses the daemon's port, `haild` fails at every start with `Address already in use`. That includes restarts and crash recovery, and probably logins where Tailscale starts first.
- **Check:** `tailscale serve status --json` should forward the tailnet port to the `port` in `host.json`.

## Install and restart

```sh
scripts/host.sh deploy    # install, then restart: the usual one-command path
scripts/host.sh install   # build a release haild and stage it; nothing running changes
scripts/host.sh restart   # start the staged release under launchd and wait until it is ready
scripts/host.sh status    # staged release, running daemon, PATH haild, and problems
```

- `install` builds `haild` in release mode and stages it read-only at `~/Library/Application Support/HailingStation/releases/<sha256-prefix>/haild`, with `current` pointing at it. `--binary PATH` installs a prebuilt binary instead.
- `restart`:
  1. Checks the config and writes the new LaunchAgent before touching anything.
  2. Stops the legacy ad-hoc job (`com.mickdarling.hailing-station-session`) and the managed job, and waits until they have unloaded.
  3. Starts `com.hailingstation.haild`, retrying the bootstrap.
  4. Waits until the listener reports ready, the reply socket exists, and the process stays up.
  5. Only then points `running` and `~/.local/bin/haild` at the new release.
- If the new daemon does not become ready, `restart` restores the previous LaunchAgent, checks that it is ready, says whether it is, and exits non-zero.
- The first migration from the legacy job has no previous LaunchAgent to restore. The failed agent is kept as `com.hailingstation.haild.plist.failed`, so it does not load at the next login, and no daemon is running. Read the log, fix the cause, and run `restart` again.
- If an existing job does not unload in time, `restart` stops before starting anything new.
- An interrupt (Ctrl-C, a closed terminal) during the legacy job's unload is ignored, because that job is not restored; the switch then continues. At any later point before the new daemon is ready, an interrupt rolls back.
- `install`, `restart` and `deploy` take a per-user lock, so only one runs at a time; they need `python3` (the lock and the `bind` check use it).
- Make sure `~/.local/bin` is on `PATH` for the target sessions, so the `haild reply` named in reply instructions resolves to the running release.

## Logs

`~/Library/Logs/HailingStation/haild.err.log` holds the daemon's structured events. `restart` keeps the previous run's log as `haild.err.log.1`. `haild.out.log` holds standard output.

## Health checks

`haild doctor` compares the running daemon with the `haild` you run it from and prints one line per check, marked `ok`, `WARN` or `FAIL`, with a plain-language fix under each failure or warning. It exits 1 if any check fails; a warning is advisory and alone exits 0. `haild status --json` prints the same report as JSON, with each check's `outcome` (`ok`, `warn` or `fail`) and a `healthy` field that only a failure makes false, and always exits 0. The checks (#247) are:

- `daemon_running`: the daemon's status snapshot exists and its process is alive.
- `build_match`: the daemon and this `haild` are the same build (the release digest), so replies are not refused for build skew (#115).
- `host_id_match`: both resolve the same host ID, so replies are not refused as `sourceHostMismatch`.
- `listener_ready`: the listener is up, and on which address. A port held elsewhere points to the Tailscale Serve section above.
- `ambient_listening`: the last ambient run did not fail; it shows `not enabled` when ambient listening is not configured. A RightyO child that died (`child transportLost`, for example), a refused start or a shutdown timeout fails, with the cause in the fix. A run that ended cleanly, or a request held for confirmation by the target's tier, is healthy and idle. The check reflects the most recent ambient event, so a failure stays visible until the next run.
- `tmux_wrapper` (local `haild doctor` only) counts allowed, bound tmux targets running an agent under a shell wrapper. This warning leaves the exit status unchanged. For a direct session, launch with `exec agy`, `exec claude` or `exec codex` and run `tmux set-option -w remain-on-exit on` for that window. See [agent wrapper checks](pasted-content.md#agents-launched-through-a-shell-1603).
- `target_input`: a warning (`WARN`), never a failure, listed only while the most recent ambient event is a request that the stream's own target refused because its prompt already held unsent text (`ambient_delivery_refused reason=inputPending`, #894). haild itself is healthy and listening goes on, so `ambient_listening` passes, `healthy` stays true and doctor still exits 0. The fix points at `haild targets flush <target-id>` (see [Clear a stale prompt draft](#clear-a-stale-prompt-draft-894)), and at `scripts/host.sh restart` when `~/Library/Logs/HailingStation/haild.err.log` shows `tmux_input_pending reason=tainted`, since a flush cannot clear a taint. The snapshot holds neither the target nor the adapter's reason, so doctor names neither. Its detail gives the refusal's age in whole minutes (`ambient request, 12 min ago, refused: inputPending`), because the next ambient event replaces it, so it can outlast a flush that already cleared the prompt. It stays on the Mac: a device's health summary leaves it off.
- `device_connected`: at least one phone or tablet is connected.
- `recent_refusals`: no reply was refused in the last 15 minutes. Each refused `haild reply` is audited as `delivery_refused` with its code (`noRecipient`, `notUniqueRecipient`, `sourceHostMismatch`, …), never its text. A retryable `requestPending` answer is not a refusal and is not recorded. Doctor counts the records (refused reply frames) by reason over 15 minutes and an hour, and gives the fix for the most frequent one. `status --json` includes the counts.

The daemon keeps the snapshot in `~/.config/hail/status.json` (owner-only). It holds no transcript, peer address or device identifier. With the default loopback `bind`, the output is safe to paste; with any other `bind`, the listener line shows that address.

## Reload RightyO without touching the phone

After a RightyO reinstall, run `haild ambient reload`. It restarts the RightyO child for the stream that is listening now, using the current install and config. The phone keeps streaming and is not told; a second or so of audio around the restart may be lost. It only re-arms listening that is already on: with no active stream it prints `idle` and starts nothing. `busy` (the daemon is busy with this stream: starting, reloading or stopping a child) and `stopping` exit 75; try again shortly. `refused: <reason>` means the new child could not launch, and the running child keeps the stream.

`haild ambient status` shows whether a stream is active, the device class, target, when the stream and its current child started, the RightyO install time (flagged when it is newer than the running child), and the live child count. Neither command prints transcript text. Both use the owner-only reply socket (`--socket <path>` to choose another) and are audited as `local-ambient`. The running daemon must include #409; an older one answers `refused: ... (the daemon may predate ...)`.

## Session updates (opt-in, #609)

A session can tell you about finished work, a needed decision or a failure without a pending request:

```sh
haild notify tmux:work --say "The deck is built" --card "PR #123"
haild notify tmux:work --say "The build failed and needs you" --action
haild notify status
haild notify quiet on
```

The managed LaunchAgent opts in through `host.json`. To enable, merge these optional keys into your existing
config, using an absolute path to a directory you have created privately for update speech:

```json
{
  "sessionUpdates": true,
  "taskProgress": true,
  "sessionUpdateSpeechRoot": "/absolute/path/to/private-update-speech"
}
```

Then run `scripts/host.sh restart`. `sessionUpdates` adds `--session-updates`; `taskProgress` independently adds
`--task-progress`; `sessionUpdateSpeechRoot` independently adds `--session-update-speech-root <dir>`. The latter
two require `sessionUpdates: true`; omit either to leave that feature off. `sessionUpdates` and `taskProgress`
are JSON booleans; the root is a string naming an existing absolute directory owned by your user, with mode 700,
no symlink in any component and no extended ACL. The path must already be normalized: no `.` or `..`
components or repeated slashes; one trailing slash is allowed. This host.sh preflight is stricter than haild's
unchanged ancestor handling. Invalid values are refused before the running daemon is stopped. Absent keys
add no arguments.

The local #1249 candidate sends `info` cards immediately on submit while speech status is `not_configured`.
Display content as it arrives; speech keeps its full, ordered playback. Silent cards have no reply-stream
ordering: a `session_update` frame can arrive between a reply's audio frames. There is no settle timer or setting.

Only explicit `haild notify quiet on` holds silent info cards; clearing quiet offers them immediately.
Privacy, meeting and media modes do not hold these visual cards:
privacy protects people in the room from audio, and a meeting's other participants do not see the owner's cards.
Source policy/binding, selection, capability, lifetime and exact-peer checks still apply. A card held without
a recipient is retried when ambient listening supplies one, or admitted input establishes a last-input recipient.
The current audience is checked again synchronously with transport enqueue. If it changed during preparation,
the old device gets nothing; the held card is offered to the new recipient exactly once.
Pending/admitted requests, finalized turns, device playback and owner speech do not delay silent cards.
This is the host rule. The current app still suppresses card presentation while private or restoring a
connection. Normal chat shows reply text on receipt, but its fallback panel without a selected thread follows
the active audio reply and can hide newer text. These separate app follow-ups are recorded in the
[read-only app findings](testing/session-update-immediate.md#read-only-app-findings).
A configured spoken renderer keeps main's delivery and drain rules, including its privacy discard policy,
quiet/media guards and held-on-submit info behavior in meeting mode. Action cards keep main's immediate path.
The local session API still only permits sessions to turn quiet on; its owner-side flag-clear is tested directly,
not exposed as a new `quiet_off` request or live CLI command by this change.

Every enabled drain attempt emits the content-free event `session_update_drained` with detail
`trigger=<asked|interaction|natural_pause|immediate|hold_cleared|recipient_changed> count=N`; no target, card, transcript
or reply text is included. The count records completed transport sends, not proof that a person saw or heard
an update. See [synthetic verification](testing/session-update-immediate.md). These are local source changes;
no installation or physical-device qualification is recorded.

To roll back, remove all three keys (or set both booleans to `false` and remove the speech-root key), then run
`scripts/host.sh restart` again. To disable only progress or speech, remove its corresponding key and restart.
These steps assume the staged haild already supports these options; they do not install a release or a device build.

This remains the **experimental personal-terminal boundary**: host.sh already passes `--personal-terminal`.
The listener has no TLS or peer authentication. Any local process can notify as any live target, so rate limits
are cooperative, not a security boundary. The target must be live in `haild targets`; its ID identifies the
update and its rate limit. See the [connected task/update candidate](proactive-task-candidate.md) for current
card, task and speech admission and the remaining physical-device qualification. Configuring these keys is not
proof of delivery or hearing, and does not enable APNs.

The following held-queue notes describe the historical foundation:
- **For now every update is held. Nothing is spoken yet:** speaking waits for haild to deliver to the device it chose itself, and held updates are not yet delivered to a device. That comes with the update card and drain work.
- An `--action` update that a device could be told about prints `push: suggested`, so the session can raise its own notification. Quiet suppresses it.
- `haild notify quiet on` turns on do-not-disturb until haild restarts. A session cannot turn it off; that is the user's own control.

The #1258 local source candidate follows the owner's 2026-11-18 decision: no send budget by default for
**action cards, silent info cards or spoken updates**. Protection against a stuck local loop uses an independent
**60 submissions/minute per host** runaway guard that normal use never reaches. Status and quiet-on controls
share a separate **120 requests/minute per host** bucket. Neither bucket spends the local-reply bucket, and
reply traffic cannot block updates or controls. All other local kinds keep their existing admission budgets.
A refusal reports `runaway_guard` or `control_rate_limited` with `retry_after` seconds; `haild notify` prints the
reason and retry time. Each reason produces at most one content-free refusal log line per minute.
Owner-only socket access and frame-size limits remain in force. Held memory bounds remain **5 per session, 20 total, 4 hours**; a queue full of action cards still
refuses with `full`, and held expiry and oldest-info eviction are unchanged. These local changes have
[synthetic verification only](testing/1258-unlimited-session-updates.md), with no install or live config change.

To opt into a send cap, add both flat keys alongside `"sessionUpdates": true`:

```json
{
  "sessionUpdates": true,
  "sessionUpdatePerSessionLimit": 6,
  "sessionUpdateWindowSeconds": 3600
}
```

`sessionUpdatePerSessionLimit` must be a JSON integer from **1 to 10000**; `sessionUpdateWindowSeconds` must be
a JSON integer from **1 to 86400**. Neither key is present by default. Both must be set together and require
`sessionUpdates: true`. Zero, negative, fractional, wrong-type, incomplete and out-of-range values are refused
with a clear validation error before plist generation/restart can stop a running daemon. `scripts/host.sh` passes
`--session-update-per-session-limit N --session-update-window-seconds S` in the LaunchAgent's `ProgramArguments`;
`ConnectionProbeDaemon.options` validates them again and `configureProactive` applies the policy at startup.
The existing `HAIL_CONFIG_DIR` environment bridge continues to identify the host config directory; the cap uses
arguments, not additional environment variables. Remove both cap keys to restore unlimited session sends;
the separate socket runaway guard still applies. Settings are read at start and need a restart to take effect.
A configured cap retains the queue's sliding-window `rate_limited` refusal and `retry_after`; refusals spend no
queue budget. These local changes have
[synthetic verification only](testing/1258-session-update-cap.md), with no install or live config change.

Exit codes: 0 when held or for status; 75 only for `rate_limited` (the optional send cap above); 1 for other refusals, including `runaway_guard` and `control_rate_limited` (deliberately not 75, so a retry-on-75 wrapper does not loop into the guard), `unknown_target`, `full` and `not enabled`. Output gives counts and reasons only, never the words. Requests are audited as `local-update` with the action only.

## When replies stop arriving

1. Run `haild doctor`, then `scripts/host.sh status`. Exit code 3 means one of these:
   - the managed daemon is not running;
   - it runs a different release from the `PATH` haild;
   - the legacy job is still loaded.
   Run `scripts/host.sh restart`.
2. Read the refusal reason printed by `haild reply` (#85). For example, `sourceHostMismatch` means the host IDs differ (see `hostID` above), and `noRecipient` means no terminal is connected for that target.
3. Check the end of `haild.err.log` for `session_connected` and `session_disconnected` events.
4. `listener_failed` with `Address already in use` means another listener holds the daemon's port on some address, often Tailscale Serve. See [Remote access through Tailscale Serve](#remote-access-through-tailscale-serve).

## Rotate or recover an open tmux target (#1658)

Use matching versions of the CLI and the running personal-terminal daemon. Older versions
reject unknown policy keys and audit kinds. Rotation and peer recovery are off by default.
To opt in, add these fields to the existing target object in the owner-only `policy.json`.
Keep the binding set by `targets allow`.

```json
{
  "allowedRotationCommands": [["/Users/me/bin/agy", "--resume"]],
  "recoveryPeers": ["tmux:helper"]
}
```

Use the canonical absolute path to a native, owner-owned `agy`, `codex`, `claude` or
`claude.exe` binary. Writable paths shared with other users, symlinks, scripts and shell
wrappers fail verification. Choose only trusted agent options. Each command is a complete
argument vector with literal tokens limited to ASCII letters, digits and `_./:@+=-`.
The target and peer session names can contain ASCII letters, digits, underscores and hyphens.
Re-allowing a target preserves its configuration. Denying it removes that target's configuration.

```sh
haild targets rotate tmux:work -- /Users/me/bin/agy --resume
haild targets rebind tmux:work --peer tmux:helper
```

Rotation **kills the pinned pane process** and starts the approved command with `exec`.
Run recovery from a process descended from the named peer's pinned, live agent. Recovery
requires an authorized, unlocked peer and a new foreground agent at one of the approved
executable paths in the same session and pane. It does not launch a command or check its
arguments. Both operations require an open target. The daemon checks the caller on a
private local socket beside the policy. Same-account software can still edit unsigned policy.

The daemon locks policy through verification and replaces the file atomically. A respawn
cannot be undone if subsequent verification or persistence fails. In that case the old
binding still refuses the new PID. The daemon records `target_change_authorized` before
the change and `target_rotated` or `target_rebound_peer` after commit. A self-rotation
can interrupt the CLI while the daemon finishes. For a lost response or a post-commit
error, check `haild targets` and `haild audit tail` before taking further action.

`haild status --json` lists mismatched target IDs in `bindingMismatch` and marks the
report unhealthy. `haild doctor` prints a failed check for each rebound target. A failed
tmux listing produces a separate failure. A successful change refreshes daemon policy
for fresh requests. Existing streams and pending requests retain their original boundaries.

## Clear a stale prompt draft (#894)

haild never types after unsent text: when a target's prompt already holds text, every delivery to it is refused (`haild.err.log` shows `tmux_input_pending reason=…`, and after an ambient request `haild doctor` warns `target_input`). `haild targets flush <target-id>` clears that text:

```sh
haild targets flush tmux:work          # shows the draft, then asks you to type flush
haild targets flush tmux:work --yes > draft.txt   # scripts; the draft is kept in draft.txt
```

- **The draft is printed first, alone, on standard output**, so a real draft can be recovered. Everything else goes to standard error. Without `--yes` it asks you to type `flush`. When standard input is not a terminal, it refuses with exit code 8 and sends nothing.
- **What it reads:** the cursor row of the target's pane, after the agent's prompt marker (`>`, `❯` or `›`, at column 0 or inside a `│ ` box). The Antigravity and Codex flush tests use synthetic input.
- **What it sends:** `End`, then exactly one `BSpace` for each character before the cursor. That count includes trailing blanks, which a capture does not show. It **never sends `Escape` or `C-c`**, which would interrupt a running agent turn. The tmux server checks the foreground command before each flush key command, and haild rechecks the binding before each one.
- **It refuses and sends nothing** when the pane is not running Antigravity, Claude Code or Codex directly or through a [verified wrapper](pasted-content.md#agents-launched-through-a-shell-1603), when the cursor row has no prompt marker, when the draft spans more than one line (or wraps), and when it holds a collapsed paste (`[Pasted text #N]`). Clear those by hand. It also refuses if the draft changed after it was shown; by then only the `End` has been sent, which deletes nothing.
- **Policy:** it is gated like Escape from the device. The target must be allowed, still bound and not `locked`, and lockdown refuses it. The `confirm` tier allows it.
- **Afterwards** it looks again. A busy agent redraws its input late, so it keeps looking every 100 ms, for up to 2 s, until the prompt reads empty. It sends nothing more while it waits. It then reports `the prompt is now empty`, or that text is still shown, which exits 6. The reason token says what the last look showed: `text_left`, `text_after_cursor` (likely the agent's greyed hint), `blank_before_cursor`, `no_prompt` or `unreadable`.
- **The live input is the cursor row.** A transcript row above it that echoes an earlier prompt behind its own `❯` is never read or cleared.
- **Logs:** it writes one line to standard error, `targets_flush cleared_chars=<n> result=empty|not_empty|refused reason=<token>`. It never logs the draft, and nothing goes to `haild.err.log`, OSLog or the audit log.
- **A flush cannot clear a taint.** A pane that holds a paste haild knows it never submitted is tainted in the running daemon's memory, and each `haild` command has its own. If deliveries are still refused afterwards with `reason=tainted`, run `scripts/host.sh restart`. The command says so after each flush.

Exit codes: 0 cleared or already empty, 4 refused (nothing cleared), 6 text still shown, 8 confirmation needed or cancelled. Policy denials use the `send` codes (5 unbound, 7 denied), and an unknown target gives 2.

## Keep speech real-time when the Mac is busy (#737)

Spoken replies are rendered on this Mac as they play, so heavy work here can make them choppy. That happened on 2026-10-21, with swap 93% full and a VM using 3+ cores. Load was about 10 when the choppy replies were heard, and about 40 later that day.

The voice path's own processes already ask for interactive scheduling: `haild` (with its RightyO child) and `vbstreamd` use `ProcessType Interactive`, which `launchctl print` shows as `spawn type = interactive (4)`. `launchd.plist(5)` prefers `ProcessType` to `Nice`. So the lever is running everything else in the background.

**Check:** compare the scheduling priority (`pri`, higher wins) of the voice processes with the heavy ones. It prints nothing useful if none of them is running.

```sh
ps -o pid,pri,nice,%cpu,rss,command -p "$(pgrep -d, -f 'haild run|vbstreamd|Virtualization.VirtualMachine|backupd$')"
```

`pri` moves from moment to moment, so read it as a snapshot. On 10-21, `vbstreamd` and `haild` sat in the 30s, while a VM's `com.apple.Virtualization.VirtualMachine` service held **55**, even after `renice +10`. `renice` doesn't lower that service.

**Run heavy work in the background.** `taskpolicy -b` sets `PRIO_DARWIN_BG`: CPU priority drops to about 4, disk and new network I/O are throttled, and the children inherit it.
- **A running VM:** `taskpolicy -b -p <pid of its VirtualMachine service>`, then run the check to confirm its `pri` dropped. With several VMs, pick the busy service by `%cpu`; not every one runs at 55. `taskpolicy -B -p <pid>` undoes it.
  - It's **untested on that service so far**.
  - Expect the guest to slow sharply, close to stalling when the host is loaded.
  - It's lost when the VM restarts. The service is spawned by launchd, not by the tool that starts the VM, so starting that tool under `taskpolicy` probably doesn't reach it. Re-apply `-p` after each VM start.
- **Builds and test lanes:** the compilers and `swift test` are children of your shell, so the policy reaches them: `taskpolicy -b scripts/verify.sh all`, `taskpolicy -b swift build`, `taskpolicy -b xcodebuild …`. Simulators and the test runners `xcodebuild` launches are started by launchd, so they escape it, like the VM service. For work that should still make progress, a softer limit is `taskpolicy -c utility <command>` (a QoS clamp, at launch only).
- **Time Machine:** `backupd` is usually at pri 4, but a running backup can be higher. On 10-21 a backup in its Copying phase showed pri 46, above both voice processes. Check it, and if it's above them during a voice session, `tmutil stopbackup`. `debug.lowpri_throttle_enabled` (1 by default, and 1 on 10-21) throttles low-priority disk I/O. Never set it to 0 on this Mac.

**Memory matters as much as CPU.** With swap nearly full, the TTS model and audio buffers page out, whatever their priority. Check `sysctl vm.swapusage`, and give VMs less memory or stop one before a long voice session. Keeping the voice path resident is #737's next step.

**What the measurements show** (#737 step 1; the first two arrive with #743 and #741):
- **Reply timing**, from a `haild` that includes #743: `log show --last 1h --predicate 'subsystem == "com.mickdarling.hailing-station" && category == "reply-timing"'` gives one line per spoken reply. A `haild` run from a SwiftPM `.build/` directory, such as the CLI tests in `verify.sh scripts`, logs under `reply-timing-dev` instead, so test runs never read as live replies.
  - A `min_lead_ms` below about −100 means the Mac fell behind real time, and the device very likely ran dry, unless it was still playing an earlier reply or was paused.
  - `ack_max_ms` and `ack_p95_ms` are the endpoint's per-frame acknowledgement times, and `resends` counts the retry waits inside them.
  - For an offline aggregate of existing lines, pipe text from `log show` into `python3 scripts/reply-timing-summary.py`. For example:

    ```sh
    /usr/bin/log show --last 24h --info --style compact --predicate 'subsystem == "com.mickdarling.hailing-station" && category == "reply-timing"' | python3 scripts/reply-timing-summary.py
    ```

    The analyzer reads stdin only, ignores lines without a complete recognized record, and prints only counts and numeric aggregates; it does not echo or save input. It counts outcomes separately and calculates metrics for `played` replies only, excluding `none` values from each metric's sample size. Median is the usual middle value (mean of the middle pair for even samples); p95 is nearest-rank, so small samples have coarse tails. The output can still reveal information about activity and should be handled accordingly. Input and logging commands may expose other information if redirected or captured separately. `reply-timing-dev` is excluded by the predicate, not by the analyzer; supply only the intended category and time window.
  - `first_audio_ms` starts inside `streamVBSay` before segmentation and renderer creation. It includes renderer startup, production and accumulation of the first publishable PCM frame (normally 0.5 seconds of 24 kHz mono audio, possibly less at EOF), pacing and local publication acknowledgement. It cannot distinguish those components, and excludes microphone capture, recognition, agent response and actual device playback. `played` means the renderer's audio was sent, not proof of hearing it. These aggregates are observational and do not by themselves establish causes or a latency guarantee.
  - A separate `reply stages v1` line from an instrumented `haild` gives four first-only monotonic offsets from the same reply-job start: `first_pcm_ms` is when the consumer observes a nonempty renderer stdout chunk; `first_frame_ready_ms` is when the first stdout-streamed data frame is eligible to send, including a short EOF remainder and after any deliberate segment hold; `first_publish_start_ms` is after pacing admission, just before local stdout-frame submission; `first_ack_ms` is the first successful stdout-frame acknowledgement. `none` means that milestone was not observed, including file-only rendering or a failed attempt. The first observation is not the time the renderer wrote its pipe. Differences within one stage line help identify accumulation, pacing/setup and local submission delay, but exclude input recognition, agent processing and device playback. Each stage line includes a fixed outcome for filtering and carries no reply ID, so do not pair it with other lines by adjacency when jobs overlap. They contain numeric timings, which can still reveal activity. The offline analyzer above aggregates the original summaries only; it does not combine or aggregate stage records. This is instrumentation, not a measured or deployed performance improvement.
- **Playback gaps**, from a station build that includes #741: with `deviceDiagnostics` on in `host.json` and diagnostics on in the station app, each `reply_playback_end` in `~/.config/hail/diagnostics/diagnostics.jsonl` (see [device diagnostics](device-diagnostics.md)) carries `count` and `ms`, the gaps heard during that playback.
- **TTS speed:** `~/Library/Logs/vbstreamd/vbstreamd.log` gives TTS's per-line realtime factor. `steady` below 1x means generation fell behind playback. This needs voicebox-friday-kit #33 live, which takes a vbstreamd restart.

## Rollback

Releases are never deleted by `install`. `ls -t "$HOME/Library/Application Support/HailingStation/releases"` lists them, newest first. To roll back, run `scripts/host.sh deploy --binary` with the absolute path to the earlier release's `haild`. Releases are read-only: to delete an old one, run `chmod -R u+w` on it first.
