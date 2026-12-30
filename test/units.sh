#!/bin/bash
# Tests the systemd stand-in (units.py). Run it inside the image as `user`, with an empty XDG_RUNTIME_DIR.
fail=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
r() { systemd-run --user --quiet "$@"; }
log() { journalctl --user -u "$1"; }
gone() { for _ in $(seq 60); do pgrep -f "$1" >/dev/null || return 0; sleep 0.1; done; return 1; }

export FOO=bar DISPLAY=:5 CLAUDE_CODE_SESSION_ID=abc
cd /tmp
r --unit=env1 -E DISPLAY=:101 -E FOO -d --expand-environment=no -- bash -c 'echo "$DISPLAY|$FOO|${CLAUDE_CODE_SESSION_ID:-none}|$PWD"; echo '"'"'${literal}'"'"'; exit 3'
sleep 1
ok "environment, folder and literal text" '[[ "$(log env1)" == $'"'"':101|bar|none|/tmp\n${literal}'"'"' ]]'
ok "an ended unit is inactive" '! systemctl --user is-active -q env1'

# As t3os-space does it: a slice with several units, and an app that goes to the background.
r --slice=t3os-space-7.slice --unit=s7x -- sleep 7001
r --slice=t3os-space-7.slice --unit=s7app --property=ExitType=cgroup -- bash -c 'setsid -f sleep 7002; (setsid sleep 7003 &) ; exit 0'
r --slice=t3os-space-70.slice --unit=s70 -- sleep 7004
sleep 1.5
ok "an app stays after its first process ends" 'pgrep -f "^sleep 7002" >/dev/null && pgrep -f "^sleep 7003" >/dev/null'
ok "is-active" 'systemctl --user is-active -q s7app'
systemctl --user stop t3os-space-7.slice
ok "stopping a slice stops its daemons too" 'gone "^sleep 700[123]"'
ok "slice 7 is not slice 70" 'pgrep -f "^sleep 7004" >/dev/null'
systemctl --user stop 't3os-space-*.slice'
ok "a pattern stops all slices" 'gone "^sleep 7004"'

r --unit=main1 -- bash -c 'setsid -f sleep 7005; sleep 0.3'
ok "without ExitType=cgroup the rest stops with the first process" 'sleep 1; gone "^sleep 7005"'
r --unit=stubborn -- bash -c 'trap "" TERM; while :; do sleep 0.2; done # marker7006'
sleep 0.5; s=$SECONDS; systemctl --user stop stubborn
ok "a process that ignores TERM is killed" 'gone marker7006 && ((SECONDS - s < 10))'
ok "a missing command is an error" '! r -- /no/such/program 2>/dev/null'
r --unit=dup -- sleep 7007
ok "a name can run only once" '! r --unit=dup -- sleep 7007 2>/dev/null'
ok "show" '[[ "$(systemctl --user show dup -p ActiveState --value)" == active ]]'
systemctl --user stop dup
ok "--scope keeps stdin, output and exit code" '[[ "$(echo hi | systemd-run --user --scope -q -- bash -c "cat; exit 4"; echo $?)" == $'"'"'hi\n4'"'"' ]]'
ok "--wait gives the exit code" '! r --wait -- false && r --wait -- true'
ok "a timer is refused" '! systemd-run --user --on-calendar=hourly true 2>/dev/null'
ok "our caller's pipe closes" '[[ "$(timeout 5 bash -c "systemd-run --user --quiet --unit=pipe1 -- sleep 7008 | cat"; echo $?)" == 0 ]]'
systemctl --user stop pipe1
ok "no records left" '[[ -z "$(ls "$XDG_RUNTIME_DIR/t3os-units")" ]]'
ok "no zombies" '! ps -eo stat,args | grep -E "^Z.*(sleep|bash)"'
exit $fail
