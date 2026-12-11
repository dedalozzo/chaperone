#!/bin/bash
# test/run.sh: tests for Chaperone. Run them with `make test`.
#
# usage: test/run.sh TEST_APP_BINARY RELEASE_APP_BINARY
#
# TEST_APP_BINARY is the app built with -D CHAPERONE_TESTING, which reads its
# allowlist from $CHAPERONE_TEST_ALLOWLIST, so these tests never read or
# change ~/.config/chaperone/allow. It is run directly, not through `open`:
# that tests everything the app decides (the checks, the spawn, the status
# file, the log, signals) without LaunchServices or Developer Tools. What
# only a real `open` launch can show (the responsible process, the skipped
# scan) is checked by hand, as README.md ("How to verify") describes.
#
# RELEASE_APP_BINARY is the real build: the tests check that it is signed
# with the Hardened Runtime and has no trace of the test hook.
#
# Everything happens in a fresh directory under $TMPDIR (mktemp -d), removed
# when the script exits. Not inside the checkout: a checkout under
# ~/Documents would make macOS ask for Documents access on every run.
# Written for /bin/bash 3.2, like the shim.

set -u

app="$1"
release="$2"
here="$(cd "$(dirname "$0")/.." && pwd -P)"
shim="$here/chaperone"

work="$(mktemp -d "${TMPDIR:-/tmp}/chaperone-test.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT
work="$(cd "$work" && pwd -P)"   # the real path, as Chaperone resolves it
chmod 755 "$work"

allowed="$work/allowed"
mkdir -p "$allowed" "$work/outside" "$work/cfg"
chmod 755 "$allowed" "$work/outside" "$work/cfg"
export CHAPERONE_TEST_ALLOWLIST="$work/cfg/allow"
printf '# test allowlist\n%s\n' "$allowed" > "$CHAPERONE_TEST_ALLOWLIST"
chmod 600 "$CHAPERONE_TEST_ALLOWLIST"

st="$work/status"
log="$work/log"
passed=0
failed=0
skipped=0

# --- Helpers -----------------------------------------------------------------

ok() { passed=$((passed + 1)); echo "ok - $1"; }
# skip DESC REASON: a test this environment cannot run (TAP's # SKIP).
skip() { skipped=$((skipped + 1)); echo "ok - $1 # SKIP $2"; }
not_ok() {
    failed=$((failed + 1))
    echo "not ok - $1"
    shift
    for line in "$@"; do echo "    $line"; done
    [ -f "$st" ] && sed 's/^/    status: /' "$st"
}

# Writes an executable script: script PATH BODY...
script() {
    local path="$1"
    shift
    { echo '#!/bin/sh'; printf '%s\n' "$@"; } > "$path"
    chmod 755 "$path"
}

# Runs the app with a fresh status file and log, plus any extra arguments.
run_app() {
    rm -f "$st" "$log"
    "$app" --status "$st" --log "$log" "$@"
}

# The last result line in the status file: exit=N or signal=N.
result() { grep -E '^(exit|signal)=' "$st" 2>/dev/null | tail -n 1; }

# expect_exit DESC CODE ARGS...: the run ends with exit=CODE.
expect_exit() {
    local desc="$1" code="$2"
    shift 2
    run_app "$@"
    if [ "$(result)" = "exit=$code" ] && ! grep -q '^refused=' "$st"; then
        ok "$desc"
    else
        not_ok "$desc" "expected exit=$code"
    fi
}

# expect_refused DESC PATTERN ARGS...: refused, with PATTERN in the reason.
expect_refused() {
    local desc="$1" pattern="$2"
    shift 2
    run_app "$@"
    if [ "$(result)" = "exit=126" ] && grep '^refused=' "$st" | grep -q -- "$pattern"; then
        ok "$desc"
    else
        not_ok "$desc" "expected a refusal matching: $pattern"
    fi
}

mode() { stat -f '%Lp' "$1"; }

# --- Runs that go ahead ------------------------------------------------------

script "$allowed/ok.sh" 'echo "out:$1:$2"' 'echo err >&2' 'exit 3'
expect_exit "an allowed script runs and its exit code is recorded" 3 -- "$allowed/ok.sh" "a b" "-c"
if grep -q '^out:a b:-c$' "$log" && grep -q '^err$' "$log"; then
    ok "arguments reach the script; stdout and stderr go to the log"
else
    not_ok "arguments reach the script; stdout and stderr go to the log" "log: $(cat "$log" 2>/dev/null)"
fi
if grep -q '^app=[0-9][0-9]*$' "$st" && grep -q '^pid=[0-9][0-9]*$' "$st"; then
    ok "the status file has app= and pid= lines"
else
    not_ok "the status file has app= and pid= lines"
fi
if [ "$(mode "$st")" = 600 ] && [ "$(mode "$log")" = 600 ]; then
    ok "new status and log files have mode 0600"
else
    not_ok "new status and log files have mode 0600" "status $(mode "$st"), log $(mode "$log")"
fi

expect_exit "the script is found without -- before it" 3 "$allowed/ok.sh"

expect_exit "--run ID (the shim's name for the run) is accepted and ignored" 3 --run 1-2-3 -- "$allowed/ok.sh"

script "$allowed/stdin.sh" 'if read -r line; then echo "read:$line"; else echo eof; fi'
expect_exit "stdin is /dev/null" 0 -- "$allowed/stdin.sh" < /etc/hosts
grep -q '^eof$' "$log" && ok "the script reads end-of-file from stdin" \
    || not_ok "the script reads end-of-file from stdin" "log: $(cat "$log")"

script "$allowed/cwd.sh" 'pwd -P'
expect_exit "--cwd sets the working directory" 0 --cwd "$work/outside" -- "$allowed/cwd.sh"
[ "$(cat "$log")" = "$work/outside" ] && ok "the script runs in the --cwd directory" \
    || not_ok "the script runs in the --cwd directory" "log: $(cat "$log")"

ln -s "$allowed/ok.sh" "$allowed/link-in.sh"
expect_exit "a symlink to an allowed script runs" 3 -- "$allowed/link-in.sh"

mkdir -p "$allowed/sticky"
chmod 1777 "$allowed/sticky"
script "$allowed/sticky/x.sh" 'exit 0'
expect_exit "a world-writable directory with the sticky bit (like /tmp) is accepted" 0 -- "$allowed/sticky/x.sh"

printf 'first line\n' > "$work/existing.log"
rm -f "$st"
"$app" --status "$st" --log "$work/existing.log" -- "$allowed/ok.sh"
if [ "$(head -n 1 "$work/existing.log")" = "first line" ] && grep -q '^out:' "$work/existing.log"; then
    ok "an existing log is appended to, not truncated"
else
    not_ok "an existing log is appended to, not truncated"
fi

# --- Refusals ----------------------------------------------------------------

expect_refused "a relative script path is refused" "absolute path" -- ok.sh
expect_refused "a missing script is refused" "cannot resolve" -- "$allowed/missing.sh"
expect_refused "an unknown option is refused" "unknown option" --frobnicate -- "$allowed/ok.sh"
expect_refused "no script is refused" "no script" --cwd /

script "$work/outside/x.sh" 'exit 0'
expect_refused "a script outside the allowlist is refused" "not under a prefix" -- "$work/outside/x.sh"

mkdir -p "${allowed}2"
script "${allowed}2/x.sh" 'exit 0'
expect_refused "a prefix matches whole path components only" "not under a prefix" -- "${allowed}2/x.sh"

ln -s "$work/outside/x.sh" "$allowed/link-out.sh"
expect_refused "a symlink pointing out of the allowlist is refused" "not under a prefix" -- "$allowed/link-out.sh"

script "$allowed/gw.sh" 'exit 0'
chmod 775 "$allowed/gw.sh"
expect_refused "a group-writable script is refused" "group- or world-writable" -- "$allowed/gw.sh"

script "$allowed/noexec.sh" 'exit 0'
chmod 644 "$allowed/noexec.sh"
expect_refused "a script that is not executable is refused" "not executable" -- "$allowed/noexec.sh"

mkdir -p "$allowed/dir.sh"
expect_refused "a directory is refused" "not a regular file" -- "$allowed/dir.sh"

printf 'no shebang line\n' > "$allowed/noshebang.sh"
chmod 755 "$allowed/noshebang.sh"
expect_refused "a script without a #! line is refused" "cannot start" -- "$allowed/noshebang.sh"

mkdir -p "$allowed/open"
chmod 775 "$allowed/open"
script "$allowed/open/x.sh" 'exit 0'
expect_refused "a script inside a group-writable directory is refused" "inside $allowed/open, which is group- or world-writable" -- "$allowed/open/x.sh"

mkdir -p "$allowed/open2/deep"
chmod 757 "$allowed/open2"
script "$allowed/open2/deep/x.sh" 'exit 0'
expect_refused "a world-writable directory higher up is refused too" "inside $allowed/open2, which" -- "$allowed/open2/deep/x.sh"

# --- The allowlist -----------------------------------------------------------

mv "$CHAPERONE_TEST_ALLOWLIST" "$work/allow.saved"
expect_refused "no allowlist refuses everything" "no allowlist" -- "$allowed/ok.sh"
mv "$work/allow.saved" "$CHAPERONE_TEST_ALLOWLIST"

chmod 620 "$CHAPERONE_TEST_ALLOWLIST"
expect_refused "a group-writable allowlist is refused" "allowlist .* is group- or world-writable" -- "$allowed/ok.sh"
chmod 600 "$CHAPERONE_TEST_ALLOWLIST"

chmod 775 "$work/cfg"
expect_refused "an allowlist inside a group-writable directory is refused" "allowlist .* is inside $work/cfg" -- "$allowed/ok.sh"
chmod 755 "$work/cfg"

cp "$CHAPERONE_TEST_ALLOWLIST" "$work/allow.saved"
printf 'relative/path\n/\n%s/\n' "$allowed" > "$CHAPERONE_TEST_ALLOWLIST"
expect_exit "relative lines and / are ignored; a trailing slash is fine" 3 -- "$allowed/ok.sh"
printf 'relative/path\n/\n' > "$CHAPERONE_TEST_ALLOWLIST"
expect_refused "an allowlist of only ignored lines allows nothing" "not under a prefix" -- "$allowed/ok.sh"
mv "$work/allow.saved" "$CHAPERONE_TEST_ALLOWLIST"

# --- Status file and log safety ----------------------------------------------

echo "precious" > "$work/target"
ln -s "$work/target" "$work/status-link"
"$app" --status "$work/status-link" -- "$allowed/ok.sh"
code=$?
if [ "$code" = 126 ] && [ "$(cat "$work/target")" = precious ]; then
    ok "a symlinked status file is refused and its target left alone"
else
    not_ok "a symlinked status file is refused and its target left alone" "app exit $code, target: $(cat "$work/target")"
fi

ln -s "$work/target" "$work/log-link"
rm -f "$st"
"$app" --status "$st" --log "$work/log-link" -- "$allowed/ok.sh"
if [ "$(result)" = "exit=126" ] && grep -q '^refused=cannot open the log .* is a symbolic link$' "$st" \
    && [ "$(cat "$work/target")" = precious ]; then
    ok "a symlinked log is refused and its target left alone"
else
    not_ok "a symlinked log is refused and its target left alone" "target: $(cat "$work/target")"
fi

# --- Signals -----------------------------------------------------------------

script "$allowed/sleep.sh" 'sleep 30 &' 'echo "child=$!"' 'wait'
rm -f "$st" "$log"
"$app" --status "$st" --log "$log" -- "$allowed/sleep.sh" &
app_pid=$!
for _ in $(seq 1 50); do grep -q '^child=' "$log" 2>/dev/null && break; sleep 0.1; done
child="$(sed -n 's/^child=//p' "$log")"
kill -TERM "$app_pid"
wait "$app_pid"
if [ "$(result)" = "signal=15" ]; then
    ok "SIGTERM to the app stops the script and is recorded as signal=15"
else
    not_ok "SIGTERM to the app stops the script and is recorded as signal=15"
fi
if [ -n "$child" ] && ! kill -0 "$child" 2>/dev/null; then
    ok "the signal reaches the script's whole process group"
else
    not_ok "the signal reaches the script's whole process group" "child $child still running"
    [ -n "$child" ] && kill "$child" 2>/dev/null
fi

# --- Checking in -------------------------------------------------------------

# The app checks in with appleeventsd, and appleeventsd unregisters its pid
# once it exits. Without that, the record LaunchServices hints for each
# launch outlives the app and poisons its pid for Apple events (see
# "Checking in with appleeventsd" in src/main.swift). Checked in
# appleeventsd's own log, not by sending an Apple event: one sent to a live
# Chaperone could make macOS ask for Automation consent.
#
# That needs the GUI login session `make test` normally runs in, and a user
# who may read the unified log: `log show` wants an admin (or root), and the
# store, /var/db/diagnostics, is root:admin 0750. `sudo port test` runs the
# tests as the unprivileged `macports` user: the app still checks in there,
# but its log cannot be read, so both tests are skipped (with the reason)
# rather than failed. In a normal `make test` they run as before.
ae_skip=""
session="$(launchctl managername 2>/dev/null)"
if [ "$session" != Aqua ]; then
    ae_skip="not in a GUI login session (launchd session: ${session:-unknown})"
elif [ ! -r /var/db/diagnostics ] || [ ! -x /var/db/diagnostics ]; then
    ae_skip="$(id -un) cannot read the unified log store (/var/db/diagnostics)"
else
    probe="$(/usr/bin/log show --last 1s --style compact --predicate 'process == "appleeventsd"' 2>&1 >/dev/null)"
    code=$?
    if [ "$code" != 0 ] || [ -n "$probe" ]; then
        ae_skip="$(id -un) cannot run /usr/bin/log show (exit $code: $(echo "$probe" | head -n 1))"
    fi
fi
if [ -n "$ae_skip" ]; then
    skip "the app checks in with appleeventsd" "$ae_skip"
    skip "appleeventsd unregisters its pid once it exits" "$ae_skip"
else
    rm -f "$st" "$log"
    "$app" --status "$st" --log "$log" -- "$allowed/ok.sh"
    app_pid="$(sed -n 's/^app=//p' "$st")"
    ae=""
    for _ in 1 2 3 4 5; do
        sleep 1
        ae="$(/usr/bin/log show --last 1m --info --style compact \
            --predicate "process == \"appleeventsd\" AND eventMessage CONTAINS \"peer-pid=$app_pid\"" 2>&1)"
        echo "$ae" | grep -q 'unregistering' && break
    done
    if echo "$ae" | grep -q 'command=kAECheckinApp'; then
        ok "the app checks in with appleeventsd"
    else
        not_ok "the app checks in with appleeventsd" "no kAECheckinApp from pid $app_pid in appleeventsd's log"
    fi
    if echo "$ae" | grep -q 'so unregistering any application with that pid'; then
        ok "appleeventsd unregisters its pid once it exits"
    else
        not_ok "appleeventsd unregisters its pid once it exits" "no unregistering line for pid $app_pid"
    fi
fi

# --- The release build -------------------------------------------------------

if codesign -dv "$release" 2>&1 | grep -q 'flags=.*runtime'; then
    ok "the release build is signed with the Hardened Runtime"
else
    not_ok "the release build is signed with the Hardened Runtime" "$(codesign -dv "$release" 2>&1 | grep flags)"
fi
if ! grep -a -q CHAPERONE_TEST_ALLOWLIST "$release"; then
    ok "the release build has no test hook"
else
    not_ok "the release build has no test hook"
fi

# --- The shim (only what needs no `open`) ------------------------------------

expect_shim() {
    local desc="$1" code="$2"
    shift 2
    CHAPERONE_APP="$here/build/Chaperone.app" "$shim" "$@" >/dev/null 2>&1
    local got=$?
    [ "$got" = "$code" ] && ok "$desc" || not_ok "$desc" "expected exit $code, got $got"
}
expect_shim "shim: --help exits 0" 0 --help
expect_shim "shim: no script is a usage error" 2
expect_shim "shim: a relative script is a usage error" 2 -- x.sh
expect_shim "shim: an unknown option is a usage error" 2 --frobnicate
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$here/Info.plist")"
if CHAPERONE_APP="$here/build/Chaperone.app" "$shim" --version | grep -q "^chaperone $version "; then
    ok "shim: --version prints the app's version"
else
    not_ok "shim: --version prints the app's version"
fi
ln -s "$work/target" "$work/shim-status-link"
expect_shim "shim: a symlinked --status is a usage error" 2 --status "$work/shim-status-link" -- "$allowed/ok.sh"

# --- The shim: an instance that never starts ---------------------------------

# A stand-in for `open` and for the app, so nothing goes through
# LaunchServices. The fake open starts the fake app with the arguments after
# --args, then, with FAKE_OPEN_FAIL=1, fails, as the real one does with error
# -600 while leaving the instance frozen; FAKE_OPEN_DELAY makes it take that
# many seconds to return. Like a real instance, the fake app is in a process
# group of its own (set -m), so killing the shim's does not kill it, and it
# inherits none of the shim's descriptors (8 is its watchdog's pipe).
#
# The fake app appends its pid to $FAKE_PIDFILE and its run id to
# $FAKE_PIDFILE.runs (the fake open waits for that), then does what FAKE_MODE
# says:
#   frozen   stops itself the way an instance LaunchServices never resumes
#            sits stopped (for good: if it is stopped when the fake open is
#            killed, the kernel sends it SIGHUP and SIGCONT, which launchd's
#            children never get);
#   started  writes app=<pid> to the status file, as the real app does first
#            (after FAKE_START_DELAY seconds), and stays up a while;
#   done     writes app=<pid>, then exit=7, like a script that ran;
#   crash    writes app=<pid> and quits, with no result;
#   quit     quits at once, having written nothing.
# FAKE_MODE2, FAKE_OPEN_FAIL2 and FAKE_OPEN_DELAY2 replace the first ones from
# the second launch on.
fake_app="$work/fake/Chaperone.app"
mkdir -p "$fake_app/Contents/MacOS"
script "$work/fake/open" \
    'while [ $# -gt 0 ]; do' \
    '  case "$1" in -a) app="$2"; shift ;; --args) shift; break ;; esac' \
    '  shift' \
    'done' \
    'lines() { wc -l 2>/dev/null < "$FAKE_PIDFILE.runs" || echo 0; }' \
    'before=$(lines)' \
    'if [ "$before" -gt 0 ]; then' \
    '  export FAKE_MODE="${FAKE_MODE2:-$FAKE_MODE}"' \
    '  FAKE_OPEN_FAIL="${FAKE_OPEN_FAIL2:-${FAKE_OPEN_FAIL:-0}}"' \
    '  FAKE_OPEN_DELAY="${FAKE_OPEN_DELAY2:-${FAKE_OPEN_DELAY:-0}}"' \
    'fi' \
    'set -m' \
    '"$app/Contents/MacOS/chaperone-app" "$@" </dev/null >/dev/null 2>&1 8>&- 9<&- &' \
    'set +m' \
    'n=0; while [ "$(lines)" -le "$before" ] && [ $n -lt 50 ]; do sleep 0.1; n=$((n + 1)); done' \
    'sleep "${FAKE_OPEN_DELAY:-0}"' \
    'exit "${FAKE_OPEN_FAIL:-0}"'
script "$fake_app/Contents/MacOS/chaperone-app" \
    'echo $$ >> "$FAKE_PIDFILE"' \
    'echo "$2" >> "$FAKE_PIDFILE.runs"' \
    'id=$$' \
    'report() {' \
    '  while [ "$1" != --status ]; do shift; done' \
    '  echo "app=$id" >> "$2"' \
    '  [ "$FAKE_MODE" != done ] || echo "exit=7" >> "$2"' \
    '}' \
    'case "$FAKE_MODE" in' \
    '  frozen) trap "" HUP; while :; do kill -STOP $$; done ;;' \
    '  started) sleep "${FAKE_START_DELAY:-0}"; report "$@"; sleep 10 ;;' \
    '  done|crash) report "$@" ;;' \
    'esac'
export FAKE_PIDFILE="$work/fake/pids"

# Runs the shim against the fake app and open: fake_shim MODE SHIM-ARGS...
# (In the background, the shim is started directly instead, so that $! is
# the shim's pid and not a subshell's.)
fake_shim() {
    FAKE_MODE="$1" CHAPERONE_APP="$fake_app" CHAPERONE_OPEN="$work/fake/open" "$shim" "${@:2}"
}

# Forgets the fake instances launched so far.
new_fakes() { rm -f "$FAKE_PIDFILE" "$FAKE_PIDFILE.runs"; }

# Waits up to 5 s for the fake app to write its pid, and prints it.
fake_pid() {
    for _ in $(seq 1 50); do
        [ -s "$FAKE_PIDFILE" ] && break
        sleep 0.1
    done
    tail -n 1 "$FAKE_PIDFILE" 2>/dev/null
}

# alive PID: the process is still there; gone PID: it has ended. Both use
# kill -0, not ps: /bin/ps is setuid root, and the sandbox MacPorts runs
# `port test` in refuses to run it, so `ps -p` finds nothing there and
# every process looked dead. Every fake instance is a child of launchd, not
# of this script (see start_decoy), so launchd reaps it as soon as it ends
# and kill -0 never sees a zombie; the short waits only cover that reaping.
alive() { sleep 0.5; kill -0 "$1" 2>/dev/null; }
gone() {
    for _ in $(seq 1 20); do
        kill -0 "$1" 2>/dev/null || return 0
        sleep 0.1
    done
    return 1
}

# The status file the shim tests use: not_ok shows it, not the app tests' one.
st="$work/fake/status"

# Decoys that must survive: a frozen instance of another run (another status
# file), and one with this run's very options, of an earlier call.
# Each is started in a subshell that exits at once, so it is launchd's
# child, like a real instance, and not this script's (see alive).
fstatus="$st"
flog="$work/fake/log"
start_decoy() {
    new_fakes
    ( FAKE_MODE=frozen "$fake_app/Contents/MacOS/chaperone-app" "$@" </dev/null >/dev/null 2>&1 & )
    fake_pid
}
other="$(start_decoy --run 1-1-1 --cwd "$work" --log "$flog" --status "$work/fake/other-status" -- "$allowed/ok.sh")"
older="$(start_decoy --run 1-1-2 --cwd "$work" --log "$flog" --status "$fstatus" -- "$allowed/ok.sh")"

new_fakes
err="$(CHAPERONE_START_LIMIT=1 fake_shim frozen --wait --cwd "$work" --log "$flog" --status "$fstatus" \
    -- "$allowed/ok.sh" 2>&1 >/dev/null)"
code=$?
frozen="$(fake_pid)"
if [ "$code" = 125 ] && [ -n "$frozen" ] && gone "$frozen"; then
    ok "shim: --wait kills the instance that never started, then exits 125"
else
    not_ok "shim: --wait kills the instance that never started, then exits 125" "exit $code, pid $frozen, stderr: $err"
fi
if echo "$err" | grep -q "killed the instance that never started (pid $frozen)"; then
    ok "shim: it says which instance it killed"
else
    not_ok "shim: it says which instance it killed" "stderr: $err"
fi
if alive "$other" && alive "$older"; then
    ok "shim: instances of other runs, and older ones with the same arguments, are left alone"
else
    not_ok "shim: instances of other runs, and older ones with the same arguments, are left alone" \
        "other $other alive: $(alive "$other" && echo yes || echo no), older $older alive: $(alive "$older" && echo yes || echo no)"
fi
[ -n "$frozen" ] && kill -KILL "$frozen" 2>/dev/null
kill -KILL "$other" "$older" 2>/dev/null

# A caller that stops the shim (SIGTERM) before the app starts gets the same
# cleanup; once the app has started, stopping the shim leaves the run alone.
new_fakes
FAKE_MODE=frozen CHAPERONE_APP="$fake_app" CHAPERONE_OPEN="$work/fake/open" \
    "$shim" --wait --cwd "$work" --log "$flog" --status "$fstatus" -- "$allowed/ok.sh" >/dev/null 2>&1 &
shim_pid=$!
frozen="$(fake_pid)"
sleep 1
kill -TERM "$shim_pid"
wait "$shim_pid"
code=$?
if [ "$code" = 143 ] && [ -n "$frozen" ] && gone "$frozen"; then
    ok "shim: SIGTERM to a waiting shim kills the instance that never started"
else
    not_ok "shim: SIGTERM to a waiting shim kills the instance that never started" "exit $code, pid $frozen"
    [ -n "$frozen" ] && kill -KILL "$frozen" 2>/dev/null
fi

new_fakes
FAKE_MODE=started CHAPERONE_APP="$fake_app" CHAPERONE_OPEN="$work/fake/open" \
    "$shim" --wait --cwd "$work" --log "$flog" --status "$fstatus" -- "$allowed/ok.sh" >/dev/null 2>&1 &
shim_pid=$!
started_pid="$(fake_pid)"
for _ in $(seq 1 50); do grep -q '^app=' "$fstatus" 2>/dev/null && break; sleep 0.1; done
kill -TERM "$shim_pid"
wait "$shim_pid"
code=$?
if [ "$code" = 143 ] && [ -n "$started_pid" ] && alive "$started_pid"; then
    ok "shim: SIGTERM to a waiting shim leaves an instance that has started running"
else
    not_ok "shim: SIGTERM to a waiting shim leaves an instance that has started running" "exit $code, pid $started_pid"
fi
[ -n "$started_pid" ] && kill -KILL "$started_pid" 2>/dev/null

# Starts the shim in the background against the fake app and open, in a
# process group of its own (set -m), sets $shim_pid, and waits for the fake
# app: bg_shim MODE [VAR=VALUE...]
bg_shim() {
    local mode="$1"
    shift
    new_fakes; rm -f "$fstatus"
    set -m
    env FAKE_MODE="$mode" CHAPERONE_APP="$fake_app" CHAPERONE_OPEN="$work/fake/open" "$@" \
        "$shim" --wait --cwd "$work" --log "$flog" --status "$fstatus" -- "$allowed/ok.sh" >/dev/null 2>&1 &
    shim_pid=$!
    set +m
    inst="$(fake_pid)"
}

# expect_inst gone|alive DESC CODE: the fake instance ends, or lives on, and
# the shim exits with CODE. Cleans the instance up.
expect_inst() {
    local want="$1" desc="$2" code="$3" got
    wait "$shim_pid" 2>/dev/null
    got=$?
    if [ "$got" = "$code" ] && [ -n "$inst" ] && "$want" "$inst"; then
        ok "$desc"
    else
        not_ok "$desc" "exit $got, pid $inst, expected exit $code and the instance $want"
    fi
    [ -z "$inst" ] || kill -KILL "$inst" 2>/dev/null
}

# open fails but leaves a frozen instance behind (error -600). This is how
# nearly all frozen instances come about. The shim kills it and launches once
# more.
#
# try_shim DESC CODE LAUNCHES FATES PATTERN [VAR=VALUE...] -- SHIM-ARGS...:
# the shim exits with CODE after LAUNCHES launches, each with a run id of its
# own; its stderr matches PATTERN; and the instances meet their FATES, in
# order ("gone alive"). Cleans the instances up.
try_shim() {
    local desc="$1" code="$2" launches="$3" fates="$4" pattern="$5" got err ids good=1 i=0 fate
    local -a vars=()
    shift 5
    while [ "$1" != -- ]; do vars+=("$1"); shift; done
    shift
    new_fakes
    err="$(env "${vars[@]}" CHAPERONE_APP="$fake_app" CHAPERONE_OPEN="$work/fake/open" \
        "$shim" "$@" --cwd "$work" --log "$flog" --status "$fstatus" -- "$allowed/ok.sh" 2>&1 >/dev/null)"
    got=$?
    ids="$(sort -u "$FAKE_PIDFILE.runs" | wc -l | tr -d ' ')"
    [ "$got" = "$code" ] && [ "$ids" = "$launches" ] \
        && [ "$(wc -l < "$FAKE_PIDFILE" | tr -d ' ')" = "$launches" ] \
        && echo "$err" | tr '\n' ' ' | grep -Eq -- "$pattern" || good=0
    for fate in $fates; do
        i=$((i + 1))
        "$fate" "$(sed -n "${i}p" "$FAKE_PIDFILE")" || good=0
    done
    if [ "$good" = 1 ]; then ok "$desc"; else
        not_ok "$desc" "exit $got, launches $(wc -l < "$FAKE_PIDFILE"), run ids $ids, stderr: $err"
    fi
    kill -KILL $(cat "$FAKE_PIDFILE") 2>/dev/null
}
killed='killed the instance that never started'
again='the script has not run; launching once more'
for wait_flag in --wait ""; do
    try_shim "shim: when open fails twice, both instances are killed (${wait_flag:-no --wait})" 125 2 "gone gone" \
        "open failed .*$killed.*$again.*open failed .*$killed.*giving up" \
        FAKE_MODE=frozen FAKE_OPEN_FAIL=1 -- $wait_flag
done
try_shim "shim: when open fails, the retry's result counts (--wait)" 7 2 "gone" "open failed .*$killed.*$again" \
    FAKE_MODE=frozen FAKE_OPEN_FAIL=1 FAKE_MODE2=done FAKE_OPEN_FAIL2=0 -- --wait
try_shim "shim: when open fails, the retry's instance is left running (no --wait)" 0 2 "gone alive" "open failed .*$killed.*$again" \
    FAKE_MODE=frozen FAKE_OPEN_FAIL=1 FAKE_MODE2=started FAKE_OPEN_FAIL2=0 --
try_shim "shim: --wait launches again when the instance never starts" 7 2 "gone" "did not start within 1 s.*$killed.*$again" \
    CHAPERONE_START_LIMIT=1 FAKE_MODE=frozen FAKE_MODE2=done -- --wait
try_shim "shim: --wait never retries twice, however the launches fail" 125 2 "gone gone" \
    "open failed .*$again.*did not start within 1 s.*giving up" \
    CHAPERONE_START_LIMIT=1 FAKE_MODE=frozen FAKE_OPEN_FAIL=1 FAKE_OPEN_FAIL2=0 -- --wait
try_shim "shim: no retry when open fails but the app has started" 7 1 "" "so the run goes on" \
    FAKE_MODE=done FAKE_OPEN_FAIL=1 -- --wait
try_shim "shim: no retry when the app started and then quit" 125 1 "gone" "quit without writing" \
    FAKE_MODE=crash -- --wait
try_shim "shim: no retry when there is no frozen instance to kill" 125 1 "gone" "open failed *$" \
    FAKE_MODE=quit FAKE_OPEN_FAIL=1 -- --wait

# Waits for the second launch's fake app, and makes it the one expect_inst
# checks.
second_inst() {
    for _ in $(seq 1 100); do
        inst="$(sed -n 2p "$FAKE_PIDFILE" 2>/dev/null)"
        [ -n "$inst" ] && return
        sleep 0.1
    done
}

# The shim is stopped during the retry: that instance is cleaned up too.
for delay in 0 2; do
    bg_shim frozen FAKE_OPEN_FAIL=1 FAKE_OPEN_FAIL2=0 FAKE_OPEN_DELAY2=$delay
    second_inst
    kill -TERM "$shim_pid"
    expect_inst gone "shim: SIGTERM during the retry kills its instance (open takes $delay s)" 143

    bg_shim frozen FAKE_OPEN_FAIL=1 FAKE_OPEN_FAIL2=0 FAKE_OPEN_DELAY2=$delay
    second_inst
    kill -KILL -- "-$shim_pid"
    expect_inst gone "shim: SIGKILL during the retry kills its instance (open takes $delay s)" 137
done

# SIGTERM while the shim is cleaning up (here, looking for 2 s for an
# instance that has quit): the shim stops, and does not retry.
bg_shim quit FAKE_OPEN_FAIL=1
sleep 1
kill -TERM -- "-$shim_pid"
expect_inst gone "shim: SIGTERM during the cleanup stops the shim" 143

# open fails, but the instance starts all the same: it is left alone.
bg_shim started FAKE_OPEN_FAIL=1 FAKE_OPEN_DELAY=1
kill -TERM "$shim_pid"   # arrives while open runs, or after: the app has started either way
expect_inst alive "shim: an instance that has started is left alone when open fails" 143

# The stop signals while open is still running.
bg_shim frozen FAKE_OPEN_DELAY=2
kill -TERM "$shim_pid"
expect_inst gone "shim: SIGTERM while open is running kills the instance" 143

# As an agent tool stops a command: SIGTERM to the process group, and SIGKILL
# soon after.
bg_shim frozen
sleep 1
kill -TERM -- "-$shim_pid"; sleep 0.05; kill -KILL -- "-$shim_pid" 2>/dev/null
wait "$shim_pid" 2>/dev/null
expect_inst gone "shim: SIGTERM then SIGKILL to its process group leaves no frozen instance" "$?"

# SIGKILL alone, so no trap runs: the watchdog does it.
bg_shim frozen
sleep 1
kill -KILL -- "-$shim_pid"
expect_inst gone "shim: SIGKILL to its process group leaves no frozen instance" 137

bg_shim frozen FAKE_OPEN_DELAY=3
kill -KILL -- "-$shim_pid"
expect_inst gone "shim: SIGKILL while open is running leaves no frozen instance" 137

# The caller deletes the run's folder as soon as the shim is dead: the
# watchdog must still see that the app had started. (SIGSTOP holds the shim
# so that it cannot see app= and dismiss the watchdog first.)
bg_shim started FAKE_START_DELAY=2
kill -STOP "$shim_pid"
for _ in $(seq 1 50); do grep -q '^app=' "$fstatus" 2>/dev/null && break; sleep 0.1; done
rm -f "$fstatus"
kill -KILL -- "-$shim_pid"
sleep 1
expect_inst alive "shim: an instance that has started survives SIGKILL and a deleted status file" 137

# No watchdog outlives the launch: pgrep -f sees it under the shim's own
# arguments, as it is a fork of it.
bg_shim started
for _ in $(seq 1 50); do grep -q '^app=' "$fstatus" 2>/dev/null && break; sleep 0.1; done
sleep 2
shims="$(pgrep -f -- "--status $fstatus " | grep -vx "$inst" | grep -vx "$shim_pid")"
[ -z "$shims" ] && ok "shim: the watchdog quits once the app has started" \
    || not_ok "shim: the watchdog quits once the app has started" "still there: $shims"
kill -TERM "$shim_pid"
expect_inst alive "shim: SIGTERM after that leaves the instance running" 143

# --- Summary -----------------------------------------------------------------

echo
echo "$passed passed, $failed failed, $skipped skipped"
[ "$failed" = 0 ]
