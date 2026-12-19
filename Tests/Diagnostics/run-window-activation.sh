#!/bin/bash
# Dedicated single-display GUI lab only. The root-owned 0644 sentinel contains
# the decimal UID, one space, the uppercase gethostuuid() UUID and a newline.
# First run window57-preflight-eager and window57-preflight-fresh separately.
# They check native realization without posting a key. Hosted trials cannot open A2.
# One fresh test process and ten switches per timed invocation. Example campaign:
#   for arm in floor eager fresh eager fresh floor fresh floor eager; do
#     RPCE_RUN_SCALE_TESTS=window57-$arm Tests/Diagnostics/run-window-activation.sh >> runs.ndjson || break
#   done
#   python3 Tests/Diagnostics/window_activation_trace.py report < runs.ndjson
# In one Dock session run bare-reveal once (30 switches), then eager-reveal
# three times before the three fresh-reveal runs. Chrome suffixes omit components.
set -euo pipefail
umask 077

refuse() { printf '%s\n' "$1" >&2; exit 78; }
cell=${RPCE_RUN_SCALE_TESTS-}
pattern='^window57-(bare-reveal|preflight-(eager|fresh)|(floor|(eager|fresh)(-visited|-reveal)?)(-toolbar|-accessory|-both|-probes-off)?)$'
[[ $# == 0 && -z ${CI+x} && -z ${GITHUB_ACTIONS+x} && $cell =~ $pattern ]] ||
    refuse 'A single explicit window57 lab cell is required outside CI.'
lab=/private/etc/rpce-window-activation-lab
[[ $EUID != 0 && -f $lab && ! -L $lab && ! -w $lab && $(/usr/bin/stat -f %u "$lab") == 0 ]] ||
    refuse 'Dedicated window activation lab required.'

cd "$(dirname "$0")/../.."
work=.build/window-activation-lab
[[ ! -L .build ]] || refuse 'Expected a local build directory.'
mkdir -p .build
mkdir -m 700 "$work" || refuse 'An existing lab directory cannot be reused.'
cleanup() {
    rm -f "$work/driver" "$work/suite.log"
    rm -rf "$work/home" "$work/tmp"
    rmdir "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

# The same executable checks the sentinel UID and machine, console session and
# existing TCC grants here, in XCTest preflight and again before capture.
/usr/bin/clang -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra -Werror -O2 \
    Tests/Diagnostics/WindowActivationDriver.m -o "$work/driver" \
    -framework AppKit -framework Foundation -framework CoreGraphics -framework CoreMedia \
    -framework CoreVideo -framework ScreenCaptureKit
"$work/driver" --preflight || refuse 'Lab identity, GUI or capture/input grants unavailable.'

# Read only after lab admission. --dock checks effective Reduce Motion and
# returns the Dock launch time so a restart cannot split a comparison.
dock_session() {
    [[ $(/usr/bin/defaults read com.apple.dock mineffect 2>/dev/null) == scale &&
       $(/usr/bin/defaults read com.apple.dock minimize-to-application 2>/dev/null) == 0 ]] || return 1
    "$work/driver" --dock
}
if [[ $cell == *-reveal* ]]; then
    dock=$(dock_session) && [[ $dock =~ ^[1-9][0-9]+$ ]] ||
        refuse 'Dock control requires Scale, Reduce Motion off and separate window tiles.'
fi
start=$(/bin/date +%s)
status=0
if [[ $cell == window57-bare-reveal ]]; then
    mkdir -m 700 "$work/home" "$work/tmp"
    /usr/bin/env -i HOME="$PWD/$work/home" CFFIXED_USER_HOME="$PWD/$work/home" TMPDIR="$PWD/$work/tmp" \
        RPCE_RUN_SCALE_TESTS="$cell" "$PWD/$work/driver" --bare >"$work/suite.log" 2>&1 || status=$?
else
    ./conductor test --filter '^RepoPromptTests\.WindowActivationBenchmarkTests/testWindowActivation$' \
        --timeout 1800 --full-log >"$work/suite.log" 2>&1 || status=$?
fi
if [[ $cell == *-reveal* ]]; then
    [[ $(dock_session) == "$dock" ]] || refuse 'Dock configuration changed during the reveal block.'
    printf 'RPCE_WINDOW57_DOCK {"started_ms":%s,"effect":"scale","reduce_motion":false,"separate_tiles":true}\n' "$dock" >>"$work/suite.log"
fi
trace=Tests/Diagnostics/window_activation_trace.py
if [[ $cell == window57-preflight-* ]]; then
    /usr/bin/python3 "$trace" preflight "$work/suite.log" "${cell#window57-}"
    exit "$status"
fi
pid=$(/usr/bin/python3 "$trace" pid "$work/suite.log") || refuse 'No isolated activation trials recorded.'
[[ $pid =~ ^[0-9]+$ ]] || refuse 'Invalid lab process.'
predicate="processIdentifier == $pid AND type == 'signpostEvent' AND (
    (subsystem == 'com.apple.coreanimation' AND category == 'Transaction.Stalls' AND signpostName == 'Commit') OR
    (subsystem == 'com.apple.AppKit' AND category == 'UpdateCycle.Stalls' AND signpostName == 'UpdateSequence'))"
# Never store or echo raw unified-log records. Filter to this process and the two intervals.
/usr/bin/log show --start "@$start" --style ndjson --info --signpost --predicate "$predicate" |
    /usr/bin/python3 "$trace" join "$work/suite.log" "${cell#window57-}"
exit "$status"
