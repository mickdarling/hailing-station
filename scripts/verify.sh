#!/usr/bin/env bash
# Single source of truth for verification. CI runs this same script (#19, #24).
set -euo pipefail
cd "$(dirname "$0")/.."

cmd="${1:-all}"

# When xcode-select points at CommandLineTools, Swift Testing lives inside Xcode. CI selects Xcode explicitly.
# Warnings are errors in the packages too, not only in the app target (review of #53).
SWIFT_FLAGS=(-Xswiftc -warnings-as-errors)
if ! xcodebuild -version >/dev/null 2>&1 && [[ -d /Applications/Xcode.app ]]; then
  XCODE_FW=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Frameworks
  SWIFT_FLAGS+=(-Xswiftc "-F$XCODE_FW" -Xlinker "-F$XCODE_FW" -Xlinker -rpath -Xlinker "$XCODE_FW")
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
fi

tools() {
  echo "== tools"
  swift --version 2>&1 | head -1
  xcodebuild -version 2>/dev/null | tr '\n' ' ' || echo "xcodebuild: unavailable (set DEVELOPER_DIR)"
  echo
  swiftlint version | sed 's/^/swiftlint /'
  xcodegen --version
}

build() { echo "== build"; swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}; }
# Suites with wall-clock deadlines or real subprocesses (#208) miss their deadlines when they compete with the
# parallel lane on a loaded runner. They run serially in their own lane until each family gets injected clocks.
# This changes scheduling only: every test still runs and gates, and no assertion is relaxed.
TIMING_SUITES=(
  OwnedReply OwnedStdioChild CodexStdio ProviderObservedSession ProviderInputCoordinator LocalReplyEndpoint
  TmuxDeliveryCommit AmbientWiring RightyoInput RightyoChildProcess SFSpeechRecognizerTranscriber
  TmuxPrePaste TmuxStaleInput TmuxCursorInput TmuxSubmitConfirmation TmuxIntegration TmuxPasteAgent TmuxPasteEnter
  CoachingTransportRegression AmbientSharedAudit CoachingStartupEvent DiagnosticComposition CodexAppServer
  SessionUpdate TaskProgress Proactive
)
TIMING_PATTERN="($(IFS='|'; echo "${TIMING_SUITES[*]}"))"
CORE_PATTERN='^HailCoreTests\.'

# A lane whose Swift Testing event stream stays silent this long is stalled (#449): it is stopped and fails at once,
# naming the tests that started and never ended, instead of hanging until the CI job's timeout. The event stream is
# written per event; the captured console output is block-buffered and would lose its tail when the lane is stopped.
STALL_SECONDS="${HAIL_TEST_STALL_SECONDS:-300}"
[[ $STALL_SECONDS =~ ^[1-9][0-9]{0,5}$ ]] || {
  echo "HAIL_TEST_STALL_SECONDS must be a positive integer of at most 6 digits" >&2
  exit 2
}
LANE_PID=""
SAMPLER_PID=""
# The sampler run on a stalled lane's processes before they are stopped, and how long each run may take before it is
# killed; the fixtures point it at a fake and shorten the limit.
STALL_SAMPLER="${HAIL_STALL_SAMPLER:-/usr/bin/sample}"
SAMPLE_SECONDS="${HAIL_STALL_SAMPLE_SECONDS:-15}"
[[ $SAMPLE_SECONDS =~ ^[1-9][0-9]{0,2}$ ]] || {
  echo "HAIL_STALL_SAMPLE_SECONDS must be a positive integer of at most 3 digits" >&2
  exit 2
}

# Prints a process and every descendant, deepest first.
process_tree() {
  local child
  for child in $(pgrep -P "$1" || :); do process_tree "$child"; done
  echo "$1"
}

# Stops a process and its descendants: TERM, then KILL whatever is left after 5 s, so `wait` cannot block forever.
stop_tree() {
  local pid alive tries pids=()
  while IFS= read -r pid; do pids+=("$pid"); done < <(process_tree "$1")
  kill -TERM "${pids[@]}" 2>/dev/null || :
  for (( tries = 0; tries < 50; tries++ )); do
    alive=0
    for pid in "${pids[@]}"; do kill -0 "$pid" 2>/dev/null && alive=1; done
    (( alive )) || return 0
    sleep 0.1
  done
  kill -KILL "${pids[@]}" 2>/dev/null || :
}

# Interrupting verify.sh must not leave a test lane, or a stall sampler, running behind it.
stop_lane_and_exit() {
  [[ -z $SAMPLER_PID ]] || kill -KILL "$SAMPLER_PID" 2>/dev/null || :
  [[ -z $LANE_PID ]] || stop_tree "$LANE_PID"
  exit 130
}

# Samples a stalled lane's processes before they are stopped (#704): the stacks show what every unfinished test waits
# on, which the event stream cannot. Shallowest first, so `swift test` and its test runner come before any child a test
# spawned, and at most eight. One second at 200 ms suspends a process five times, not the thousand of sample's default
# interval. Each run is killed after SAMPLE_SECONDS, so sampling can never hold off the stop for long. Only the call
# graph is kept; without one, the sampler's last lines say why.
sample_stalled() {
  local pid out sampler waited sampled=0 pids=()
  [[ -x $STALL_SAMPLER ]] || { echo "no sampler at $STALL_SAMPLER; no stacks"; return 0; }
  while IFS= read -r pid; do pids=("$pid" ${pids[@]+"${pids[@]}"}); done < <(process_tree "$1")
  out="$(mktemp "${TMPDIR:-/tmp}/hailing-stall-sample.XXXXXX")"
  for pid in "${pids[@]}"; do
    (( sampled++ < 8 )) || { echo "$(( ${#pids[@]} - 8 )) more processes not sampled"; break; }
    printf '=== stall sample of pid %s: %s ===\n' "$pid" "$(ps -o comm= -p "$pid" 2>/dev/null || echo exited)"
    "$STALL_SAMPLER" "$pid" 1 200 > "$out" 2>&1 &
    sampler=$!
    SAMPLER_PID=$sampler
    for (( waited = 0; waited < SAMPLE_SECONDS * 10; waited++ )); do
      kill -0 "$sampler" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$sampler" 2>/dev/null; then
      kill -KILL "$sampler" 2>/dev/null || :
      echo "sampler still running after $SAMPLE_SECONDS s; stopped"
    fi
    wait "$sampler" 2>/dev/null || :
    SAMPLER_PID=""
    awk '/^Call graph:/ { keep = 1 } /^Total number in stack/ { keep = 0 } keep' "$out" | grep . || tail -n 3 "$out"
  done
  rm -f -- "$out"
}

# The test functions the event stream shows as started without having ended or been skipped.
unfinished_tests() {
  python3 - "$1" <<'PY'
import json, sys
started = {}
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        payload = json.loads(line)["payload"]
    except (ValueError, KeyError, TypeError):
        continue  # A record cut off when the lane was stopped.
    test, kind = payload.get("testID"), payload.get("kind")
    if not test or "/" not in test:
        continue  # Suites and the run itself.
    if kind == "testStarted":
        started[test] = started.get(test, 0) + 1
    elif kind in ("testEnded", "testSkipped") and started.get(test):
        started[test] -= 1
for test in sorted(t for t, n in started.items() if n > 0):
    print("  " + test)
PY
}

# Whether an event stream (JSON Lines, one event each) records a test function starting, not only a suite. One awk,
# no pipeline: under pipefail, `grep … | grep -q` fails when -q exits early and the first grep takes SIGPIPE.
started_a_test() {
  awk '/"kind" *: *"testStarted"/ && /"testID" *: *"[^"]*[.]swift:[0-9]+:[0-9]+"/ { found = 1; exit }
       END { exit !found }' "$1" 2>/dev/null
}

# A slow console consumer must not stall test reporting while deadlines run (#185): output goes to a private file
# and is replayed in full afterwards. A failed capture is kept, and neither failure masks the other.
run_captured() {
  local log events stacks pid idle status=0 report=0 stalled=0 dir="${HAIL_TEST_CAPTURE_DIR:-${TMPDIR:-/tmp}}"
  # CI points HAIL_TEST_CAPTURE_DIR at a directory it uploads even when the job fails or times out (#264).
  mkdir -p "$dir"
  log="$(mktemp "$dir/hailing-swift-tests.XXXXXX")"
  events="$(mktemp "$dir/hailing-swift-events.XXXXXX")"
  trap stop_lane_and_exit INT TERM
  "$@" --experimental-event-stream-output "$events" --experimental-event-stream-version 0 > "$log" 2>&1 &
  pid=$!
  LANE_PID=$pid
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    idle=$(( $(date +%s) - $(stat -f %m "$events") ))
    if (( idle >= STALL_SECONDS )); then
      stalled=1
      stacks="$(mktemp "$dir/hailing-swift-stall-stacks.XXXXXX")" || stacks=/dev/null
      sample_stalled "$pid" > "$stacks" 2>&1 || :
      stop_tree "$pid"
      break
    fi
  done
  wait "$pid" || status=$?
  LANE_PID=""
  trap - INT TERM
  cat "$log" || report=$?
  # `swift test` passes a selection that matches nothing (#704): a lane that started no test fails, so a renamed target
  # or pattern can never turn a lane silently green. A test's ID ends in its source location; a suite's does not, so a
  # selection that still matches an empty suite fails too.
  if (( !stalled && status == 0 && report == 0 )) && ! started_a_test "$events"; then
    printf 'No test started in this lane (no testStarted with a source location in its event stream);' >&2 || :
    printf ' an empty selection fails (#704): %s\n' "$*" >&2 || :
    status=65
  fi
  if (( stalled )); then
    status=124
    {
      printf 'Stalled: no test event for %s s; stopped (#449). Started and never ended:\n' "$STALL_SECONDS"
      unfinished_tests "$events"
      printf 'Stacks of the stalled lane (#704), also kept in %s:\n' "$stacks"
      cat "$stacks"
    } >&2 || :
  fi
  if (( status || report )); then
    printf 'Preserved Swift test output: %s\nPreserved Swift test events: %s\n' "$log" "$events" >&2 || :
    (( status == 0 )) || return "$status"
    return "$report"
  fi
  rm -f -- "$log" "$events"
}

test_() {
  # Tests are built once, before the lanes, so each lane's event stream starts with the tests, not a build (#449).
  echo "== build tests"
  swift build --build-tests ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
  # HailCoreTests' waiters run in a process of their own (#704): the other targets' start-up burst once held every
  # cooperative thread, so a 5 ms poll overslept by 10-13 s. Every test still runs once, and a failing half stops the
  # script (set -e) before the next.
  echo "== test (parallel, HailCoreTests, #704)"
  run_captured swift test --skip-build --parallel --filter "$CORE_PATTERN" --skip "$TIMING_PATTERN"
  echo "== test (parallel, other targets)"
  run_captured swift test --skip-build --parallel --skip "$CORE_PATTERN" --skip "$TIMING_PATTERN"
  echo "== test (timing suites, serial, #208)"
  run_captured swift test --skip-build --no-parallel --filter "$TIMING_PATTERN"
}

lint()  { echo "== lint";  swiftlint lint --strict --quiet; }

trace_tests() {
  if [[ -n ${SPEC_TRACE_PYTHON:-} ]]; then
    "$SPEC_TRACE_PYTHON" -m unittest scripts/tests/test_trace.py
    return
  fi

  # Never install into managed/system Python. Serialize rebuilds and tests sharing this venv.
  python3 - <<'PYTHON'
import fcntl
import hashlib
import os
from pathlib import Path
import subprocess
import sys

requirements = Path("scripts/spec-trace-requirements.txt")
cache = Path(os.environ.get("HAIL_SPEC_TRACE_VENV") or ".build/spec-trace-venv")
cache.mkdir(parents=True, exist_ok=True)
managed = cache / "hailing-station-trace"
owner = managed / ".owner"
owner_text = "Hailing Station spec trace cache\n"
venv = managed / "venv"
python = venv / "bin/python"
stamp = venv / ".requirements-sha256"

with (cache / ".hailing-station-trace.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    # Keep the ownership marker outside the venv so it survives an interrupted rebuild.
    try:
        managed.mkdir()
    except FileExistsError:
        pass
    else:
        owner.write_text(owner_text)
    if (managed.is_symlink() or owner.is_symlink() or not owner.is_file()
            or owner.read_text() != owner_text or venv.is_symlink()):
        sys.exit(f"Refusing to use an unmanaged spec trace cache at {managed}")
    digest = hashlib.sha256(requirements.read_bytes()).hexdigest()
    if not (python.is_file() and stamp.is_file() and stamp.read_text() == digest):
        subprocess.run([sys.executable, "-m", "venv", "--clear", str(venv)], check=True)
        subprocess.run([str(python), "-m", "pip", "install", "-r", str(requirements)], check=True)
        stamp.write_text(digest)
    sys.exit(subprocess.call([str(python), "-m", "unittest", "scripts/tests/test_trace.py"]))
PYTHON
}

scripts_() {
  echo "== scripts"
  local f dirs=(scripts)
  [[ -d bin ]] && dirs+=(bin)
  while IFS= read -r f; do
    bash -n "$f"
    shellcheck "$f"
  done < <(find "${dirs[@]}" -type f \( -name '*.sh' -o -name 'hail-*' \) | sort)
  scripts/tests/test-testflight.sh
  scripts/tests/test-host.sh
  npm ci --prefix scripts/codex-recovery --ignore-scripts --no-audit --no-fund
  npm test --prefix scripts/codex-recovery
  python3 -m unittest scripts/tests/test_codex_recovery_lock.py
  trace_tests
  python3 -m unittest discover -s Tests/LocalIntentEvalTests
  python3 -m unittest scripts/tests/test_verify_test_output.py
  python3 -m unittest scripts/tests/test_reply_timing_summary.py
  python3 -m unittest scripts/tests/test_pr_shape.py
  # `scripts` is also a standalone entry point; the CLI integration must not rely on `all` building first.
  swift build --product haild ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
  python3 -m unittest discover -s Tests/ReplyCLITests
  if command -v actionlint >/dev/null; then actionlint; else echo "actionlint not installed; skipped"; fi
}

audit_cli() { echo "== audit CLI"; scripts/tests/test-audit-cli.sh; }

sim() {
  local mode="$1" device name udid destination result checked_at="$SECONDS" status=0
  local smoke_expected=0 maximum_allowance
  local derived_data="${HAIL_VERIFY_DERIVED_DATA:-$PWD/.build/verify-ios}"
  local results
  local build_args=(-project HailingStation.xcodeproj -scheme Hail-iOS
    -configuration Debug-iOSUITests -derivedDataPath "$derived_data" CODE_SIGNING_ALLOWED=NO)
  local selection
  case "$mode" in
    full) selection=(-only-testing:Hail-iOSUITests) ;;
    smoke)
      selection=(
        -only-testing:Hail-iOSUITests/ShellWindowStationScreenTests/testOnboarding
        -only-testing:Hail-iOSUITests/ShellWindowUITests/testRedesignedConversationHasNoTextSizeControl
      )
      smoke_expected="${#selection[@]}"
      ;;
    *) echo "usage: scripts/verify.sh sim [full|smoke]" >&2; return 2 ;;
  esac

  echo "== simulator build-for-testing (Hail-iOS)"
  xcodegen generate --quiet
  NSUnbufferedIO=YES xcodebuild build-for-testing "${build_args[@]}" \
    -destination 'generic/platform=iOS Simulator' 2>&1 | pretty

  results="$(mktemp -d "$derived_data/ui-results.XXXXXX")"
  for device in iphone ipad; do
    # Only iPad onboarding opts into a longer allowance for the simulator's cold install.
    maximum_allowance=120
    if [[ $device == ipad ]]; then maximum_allowance=180; fi
    case "$device" in
      iphone) name="${HAIL_UI_IPHONE_SIMULATOR:-iPhone 17}"; udid="${HAIL_UI_IPHONE_UDID:-}" ;;
      ipad) name="${HAIL_UI_IPAD_SIMULATOR:-iPad (A16)}"; udid="${HAIL_UI_IPAD_UDID:-}" ;;
    esac
    destination="platform=iOS Simulator,name=$name,OS=latest"
    if [[ -n $udid ]]; then
      destination="id=$udid"
    fi
    result="$results/$device.xcresult"
    echo "== simulator UI tests ($mode, $name)"
    # Stream XCTest case starts and verdicts. XCTest reports a named timeout before the Swift lane's 300 s budget.
    if NSUnbufferedIO=YES xcodebuild test-without-building "${build_args[@]}" \
      -destination "$destination" -destination-timeout 60 \
      -parallel-testing-enabled NO -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 120 -maximum-test-execution-time-allowance "$maximum_allowance" \
      -resultBundlePath "$result" "${selection[@]}"; then
      # Smoke requires both selected cases. Full allows device-specific skips but requires a passing case.
      if ! xcrun xcresulttool get test-results summary --path "$result" |
        jq -es --argjson expected "$smoke_expected" '
          length == 1 and (.[0].passedTests | numbers |
            . == floor and . > 0 and ($expected == 0 or . == $expected))
        ' >/dev/null; then
        echo "$name: missing required passing $mode tests (see $result)" >&2
        status=1
      fi
    else
      status=$?
    fi
  done
  printf '== simulator UI verification took %s s; results in %s\n' "$((SECONDS - checked_at))" "$results"
  return "$status"
}

mac() {
  echo "== macOS build (Hail-macOS, #266)"
  xcodegen generate --quiet
  # Set the output path so diagnostics cannot affect which plist we check.
  local derived_data="${HAIL_VERIFY_DERIVED_DATA:-$PWD/.build/verify-mac}"
  xcodebuild build -project HailingStation.xcodeproj -scheme Hail-macOS \
    -configuration Debug -derivedDataPath "$derived_data" \
    -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO 2>&1 | pretty --quiet

  local plist="$derived_data/Build/Products/Debug/Hail-macOS.app/Contents/Info.plist"
  if ! plutil -convert json -o - "$plist" |
    jq -e '.CFBundleName == "Hailing Station" and .CFBundleDisplayName == .CFBundleName' >/dev/null; then
    echo "$plist: CFBundleName and CFBundleDisplayName must both be 'Hailing Station'" >&2
    return 1
  fi
}

pretty() {
  if command -v xcbeautify >/dev/null; then NSUnbufferedIO=YES xcbeautify "$@"; else cat; fi
}

all() { tools; build; test_; audit_cli; lint; scripts_; echo "== verify: OK"; }

case "$cmd" in
  tools) tools ;;
  build) build ;;
  test) test_ ;;
  lint) lint ;;
  scripts) scripts_ ;;
  sim) sim "${2:-smoke}" ;;
  mac) mac ;;
  all) all ;;
  *) echo "usage: scripts/verify.sh {tools|build|test|lint|scripts|sim [full|smoke]|mac|all}"; exit 2 ;;
esac
