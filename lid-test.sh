#!/bin/bash
# Guided run of the lid acceptance tests 1-6 in plan.md, on a real MacBook on battery.
# It tells you when to close the lid, measures everything itself and prints PASS or FAIL.
#
#   ./lid-test.sh              all six, about 25 minutes (18 of them with the lid closed)
#   ./lid-test.sh 3 5          only these (1 and 2 share one run)
#   ./lid-test.sh --dry-run    rehearsal on a simulated Mac: touches nothing, takes a second
#
# First: ./build.sh --install, open Caffeinate, then Settings > Set Up. Test 6 revokes that setup.
# This script only reads pmset. Power settings change only through Caffeinate itself.
cd "$(dirname "$0")" || exit 1

usage() { sed -n '2,10s/^# \{0,1\}//p' "$0"; }

dry="" tests=""
for a in "$@"; do
    case "$a" in
        --dry-run) dry=1 ;;
        [1-6]) tests+=" $a" ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
tests="${tests:- 1 2 3 4 5 6} "

support="$HOME/Library/Application Support/Caffeinate"
marker="$support/lid-session"
sudoers=/etc/sudoers.d/caffeinate-my-mac
agent="$HOME/Library/LaunchAgents/com.abraar.caffeinateapp.failsafe.plist"
results=lid-test-results.txt
app=/Applications/Caffeinate.app
[ -d "$app" ] || app="$HOME/Applications/Caffeinate.app"

# --- The Mac: every reading and action goes through these, so --dry-run can replace them. ---

now() { date +%s; }
pause() { sleep "$1"; }
sleep_disabled() { pmset -g | awk '$1 == "SleepDisabled" { v = $2 } END { print v + 0 }'; }
lid() { ioreg -r -k AppleClamshellState -d 1 | grep -q '"AppleClamshellState" = Yes' && echo closed || echo open; }
power() { pmset -g batt | grep -q "'Battery Power'" && echo battery || echo charger; }
has_marker() { [ -f "$marker" ]; }
has_setup() { [ -e "$sudoers" ] || [ -e "$agent" ]; }
cli() { "$app/Contents/Resources/caffeinate-my-mac" "$@"; }
kill_app() { kill -9 "$(sed -n 's/^pid=//p' "$marker")"; }
open_app() { open -g "$app"; }
fake_reading() { defaults write com.abraar.caffeinateapp "$1" -int "$2"; }
clear_fakes() {
    defaults delete com.abraar.caffeinateapp debugBatteryPercent 2>/dev/null
    defaults delete com.abraar.caffeinateapp debugThermal 2>/dev/null
}
press_enter() { read -r -p "   $1 " || exit 1; }
# Epoch seconds of each time the Mac went to sleep between two epochs.
sleeps() {
    pmset -g log | awk -v a="$(date -r "$1" '+%F %T')" -v b="$(date -r "$2" '+%F %T')" \
        '$4 == "Sleep" && ($1 " " $2) >= a && ($1 " " $2) <= b { print $1, $2 }' |
        while read -r at; do date -j -f '%F %T' "$at" +%s; done
}

if [ -n "$dry" ]; then
    # Simulated Mac: `after N cmd` schedules cmd, pause moves the clock. LID_TEST_FAULT=<n> breaks
    # test n, so the unit test can see that each check is able to fail. 7: never set up.
    fault="${LID_TEST_FAULT:-0}"
    T=1000000 events="" slept="" sim_sd=0 sim_lid=open sim_power=battery sim_setup=1
    [ "$fault" != 7 ] || sim_setup=0
    after() { events+="$((T + $1)) $2"$'\n'; }
    pause() {
        T=$((T + $1))
        local due="$events" at cmd
        events=""
        while read -r at cmd; do
            [ -n "$at" ] || continue
            if [ "$at" -le "$T" ]; then $cmd; else events+="$at $cmd"$'\n'; fi
        done <<<"$due"
    }
    restore() { sim_sd=0; }
    set_lid() { sim_lid=$1; }
    nap() { slept+="$T"$'\n'; T=$((T + $1)); }
    plug() { sim_power=$1; [ "$fault" != 4 ] || nap 60; }
    now() { echo "$T"; }
    sleep_disabled() { echo "$sim_sd"; }
    lid() { echo "$sim_lid"; }
    power() { echo "$sim_power"; }
    has_marker() { [ "$sim_sd" = 1 ]; }
    has_setup() { [ "$sim_setup" = 1 ]; }
    cli() {
        [ "$1" = for ] || { restore; return 0; }
        [ "$sim_setup" = 1 ] || [ "$fault" = 6 ] || { echo "Refused: Set up lid mode first (Settings)" >&2; return 1; }
        sim_sd=1 events=""
        after "$((${2%m} * 60))" restore
    }
    kill_app() { [ "$fault" = 3 ] || after 20 restore; }
    open_app() { :; }
    fake_reading() { [ "$fault" = 5 ] || after 25 restore; }
    clear_fakes() { :; }
    press_enter() { echo "   $1"; }
    sleeps() { awk -v a="$1" -v b="$2" '$1 != "" && $1 >= a && $1 <= b' <<<"$slept"; }
fi

# --- Helpers ---

failed=0 session="" ticks="$(mktemp -t lid-test)"

result() { # <PASS|FAIL> <test> <detail>
    local line="$1  test $2: $3"
    echo "   $line"
    [ "$1" = PASS ] || failed=1
    [ -n "$dry" ] || echo "$line" >>"$results"
}
verdict() { # <test> <detail> <condition...>: PASS when the condition holds
    local n=$1 detail=$2
    shift 2
    if "$@"; then result PASS "$n" "$detail"; else result FAIL "$n" "$detail"; fi
}
die() { echo "$1" >&2; exit 1; }
wants() { [[ "$tests" == *" $1 "* ]]; }

# Waits until sleep is allowed again and the session marker is gone. Sets `waited` to the seconds.
wait_restored() {
    local start
    start=$(now)
    while :; do
        waited=$(($(now) - start))
        if [ "$(sleep_disabled)" = 0 ] && ! has_marker; then return 0; fi
        [ "$waited" -lt "$1" ] || return 1
        pause 1
    done
}

start_session() {
    session=1
    cli for "$1" --lid || die "Caffeinate didn't start a lid session. If it gave no answer, an old copy may still
be running: quit it from the menu bar, open $app and try again."
    # Without both, "restored" below would pass on a session that never started.
    [ "$(sleep_disabled)" = 1 ] && has_marker ||
        die "Caffeinate accepted the session, but SleepDisabled or its marker isn't set."
}
stop_session() {
    cli off
    wait_restored 45 || die "Sleep is still disabled after Stop."
    session=""
}

cleanup() {
    clear_fakes
    [ -z "$session" ] || cli off
    if ! wait_restored 45; then
        echo "WARNING: sleep is still disabled. Run: sudo pmset -a disablesleep 0" >&2
    fi
    rm -f "$ticks"
}

# Logs "epoch SleepDisabled lid power" every 5 s until the lid has been closed and opened again.
watch_lid() {
    local state seen=""
    : >"$ticks"
    while :; do
        state=$(lid)
        echo "$(now) $(sleep_disabled) $state $(power)" >>"$ticks"
        if [ "$state" = closed ]; then seen=1; elif [ -n "$seen" ]; then return; fi
        pause 5
    done
}

# Reads the log between the first and last tick of the session into: first, last (epochs),
# closed (seconds shut), gap (longest hole), changes (charger in or out while shut),
# settled (seconds shut after the last change), charging (ticks on the charger while shut).
read_ticks() {
    read -r first last closed gap changes settled charging < <(awk '
        { t[NR] = $1; lid[NR] = $3; p[NR] = $4 }
        $2 == 1 { if (!f) f = $1; l = $1 }
        END {
            for (i = 1; i <= NR; i++) {
                if (t[i] < f || t[i] > l) continue
                if (prev && t[i] - prev > gap) gap = t[i] - prev
                prev = t[i]
                if (lid[i] != "closed") continue
                if (!c0) c0 = t[i]
                c1 = t[i]
                if (was && p[i] != was) { n++; changed = t[i] }
                was = p[i]
                if (was != "battery") ac++
            }
            print f + 0, l + 0, c1 - c0, gap + 0, n + 0, (n ? c1 - changed : 0), ac + 0
        }' "$ticks")
}

# --- Checks before touching anything ---

if [ -n "$dry" ]; then
    echo "Dry run: a simulated Mac. Nothing here is real."
else
    [ -d "$app" ] || die "Caffeinate.app isn't installed. Run ./build.sh --install, open it and use Settings > Set Up."
    for f in caffeinate-my-mac failsafe.sh; do
        cmp -s "Resources/$f" "$app/Contents/Resources/$f" ||
            die "$app wasn't built from this checkout ($f differs). Use Revoke in the old app, quit it,
run ./build.sh --install, open the new one and use Settings > Set Up."
    done
    cli status 2>/dev/null | grep -q '"end"' && die "A Caffeinate session is running. Stop it first."
    if [ "$(sleep_disabled)" = 1 ] || has_marker; then die "Lid sleep is already disabled, so nothing can be measured. Fix that first."; fi
    [ "$(lid)" = open ] || die "Open the lid first."
    [ "$(power)" = battery ] || die "Unplug the charger first: these tests are about battery."
    percent=$(pmset -g batt | sed -n 's/.*[^0-9]\([0-9][0-9]*\)%;.*/\1/p' | head -n 1)
    [ "${percent:-0}" -ge 30 ] || die "Battery at ${percent:-?}%. Charge to 30% or more first: lid mode stops at 15%."
    echo "Disconnect external displays: with one, a Mac can stay awake with the lid shut anyway."
    printf '\n%s, macOS %s, %s, Caffeinate %s, battery %s%%\n' "$(date '+%F %H:%M')" "$(sw_vers -productVersion)" \
        "$(sysctl -n hw.model)" "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" "$percent" >>"$results"
fi
# Test 6 looks for the setup being gone, so it would pass on a Mac that never had one.
has_setup || die "Lid mode isn't set up. Open Caffeinate, use Settings > Set Up, then run this again."
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# --- Tests ---

if wants 1 || wants 2; then
    echo
    echo "Tests 1 and 2: awake with the lid closed, then asleep when the timer ends (16 min)"
    echo "   Set a 15 minute timer on your phone. Close the lid when this says so, leave it shut until"
    echo "   the phone rings, then open it and unlock."
    press_enter "Press Enter to start the session. Keep the lid open for now."
    start_session 12m
    echo "   The session is on. Now close the lid."
    if [ -n "$dry" ]; then
        after 20 "set_lid closed"
        [ "$fault" != 1 ] || after 100 "nap 120"
        [ "$fault" = 2 ] || after 785 "nap 100"
        after 900 "set_lid open"
    fi
    watch_lid
    pause 5  # let the sleep log catch up
    read_ticks
    naps=$(sleeps "$first" "$last" | wc -l)
    verdict 1 "lid closed $((closed / 60)) min (needs 10), longest gap ${gap}s (max 10), slept $((naps)) times (needs 0), charger ticks $charging (needs 0)" \
        [ "$closed" -ge 600 -a "$gap" -le 10 -a "$naps" -eq 0 -a "$charging" -eq 0 ]
    slept_at=$(sleeps "$((last + 1))" "$(now)" | head -n 1)
    # The app itself asks for sleep 60 s after the session if macOS hasn't, so allow a little more.
    if ! wait_restored 0; then
        result FAIL 2 "SleepDisabled or the session marker is still set after the timer"
    elif [ -z "$slept_at" ]; then
        result FAIL 2 "sleep is allowed again, but the Mac didn't sleep before you opened the lid"
    else
        verdict 2 "SleepDisabled back to 0, asleep $((slept_at - last))s after the timer (max 90)" [ "$((slept_at - last))" -le 90 ]
    fi
    stop_session
fi

if wants 3; then
    echo
    echo "Test 3: Caffeinate is killed mid-session (1 min, lid open, nothing to do)"
    start_session 10m
    if ! kill_app; then
        result FAIL 3 "couldn't kill Caffeinate"
    elif wait_restored 40; then
        verdict 3 "the failsafe restored sleep and removed the marker in ${waited}s (max 32)" [ "$waited" -le 32 ]
    else
        result FAIL 3 "sleep still disabled ${waited}s after kill -9"
    fi
    open_app
    pause 5
    stop_session
fi

if wants 4; then
    echo
    echo "Test 4: charger in and out with the lid closed (3 min)"
    echo "   Have the charger at hand, not plugged in. When this says so: close the lid, wait 15 s,"
    echo "   plug it in, wait 1 min, pull it out, wait 1 min, then open the lid."
    press_enter "Press Enter to start the session. Keep the lid open for now."
    start_session 10m
    echo "   The session is on. Now close the lid."
    if [ -n "$dry" ]; then
        after 10 "set_lid closed"
        after 30 "plug charger"
        after 90 "plug battery"
        after 150 "set_lid open"
    fi
    watch_lid
    pause 5
    read_ticks
    naps=$(sleeps "$first" "$last" | wc -l)
    verdict 4 "charger changes with the lid shut: $changes (needs 1+), stayed shut ${settled}s after (needs 30), longest gap ${gap}s (max 10), slept $((naps)) times (needs 0)" \
        [ "$changes" -ge 1 -a "$settled" -ge 30 -a "$gap" -le 10 -a "$naps" -eq 0 ]
    stop_session
fi

if wants 5; then
    echo
    echo "Test 5: battery and heat stops, with faked readings (1 min, lid open, nothing to do)"
    for fake in "debugBatteryPercent 14" "debugThermal 2"; do
        start_session 10m
        fake_reading $fake
        # The app polls every 30 s.
        if wait_restored 40; then
            result PASS 5 "$fake: stopped and restored sleep in ${waited}s"
        else
            result FAIL 5 "$fake: still running after ${waited}s"
        fi
        clear_fakes
        pause 2
        stop_session
    done
fi

if wants 6; then
    echo
    echo "Test 6: Revoke (1 min)"
    echo "   Menu bar cup > Settings > Revoke, then type your password."
    press_enter "Press Enter when it's done."
    [ -z "$dry" ] || [ "$fault" = 6 ] || sim_setup=0
    session=1
    if has_setup; then
        result FAIL 6 "the sudoers rule or the failsafe LaunchAgent is still there"
    elif out=$(cli for 5m --lid 2>&1); then
        result FAIL 6 "a lid session still started after Revoke"
    else
        verdict 6 "rule and failsafe are gone, and a lid session answers: $out" [ "${out#*Set up lid mode first}" != "$out" ]
    fi
    stop_session
    echo "   To keep using lid mode: Settings > Set Up."
fi

echo
[ "$failed" = 0 ] && echo "All passed." || echo "Something failed (see above)."
[ -n "$dry" ] || echo "Saved to $results. Copy the lines into plan.md."
exit "$failed"
