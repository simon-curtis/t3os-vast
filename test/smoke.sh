#!/bin/bash
# Starts the image the way vast.ai does in SSH mode, and checks what an agent needs.
#   test/smoke.sh <docker|podman command> <image>
# The limits are Docker's defaults, which vast.ai uses: no user namespaces, no systemd.
set -uo pipefail
read -ra engine <<<"$1"; image=$2
here=$(cd "$(dirname "$0")" && pwd)
name=t3os-smoke-$$
sec=(); [[ -n ${SECCOMP:-} ]] && sec=(--security-opt "seccomp=$SECCOMP")
caps=(--cap-drop=all); for c in CHOWN DAC_OVERRIDE FOWNER FSETID KILL SETGID SETUID SETPCAP NET_BIND_SERVICE NET_RAW SYS_CHROOT MKNOD AUDIT_WRITE SETFCAP; do caps+=(--cap-add="$c"); done
e() { "${engine[@]}" "$@"; }
trap 'e rm -f "$name" >/dev/null 2>&1; rm -rf "$results"' EXIT
fail=0
as_user() { e exec -u user -e HOME=/home/user "$name" bash -ic "$1" 2>/dev/null; }
root() { e exec "$name" bash -c "$1" 2>&1; }
ok() { local out; if out=$("${@:2}" 2>&1); then echo "ok   $1"; else echo "FAIL $1: $(tail -c 400 <<<"$out")"; fail=1; fi; }
# Independent checks run side by side. `finish` prints their results in order.
results=$(mktemp -d); count=0
bg() { count=$((count + 1)); (fail=0; ok "$@" >"$results/$(printf %03d $count)"; exit $fail) & jobs+=($!); }
finish() { local j; for j in "${jobs[@]}"; do wait "$j" || fail=1; done; jobs=(); cat "$results"/*; rm -f "$results"/*; }
jobs=()
until_ok() { for _ in $(seq "$1"); do "${@:2}" >/dev/null 2>&1 && return 0; sleep 1; done; "${@:2}"; }

e run -d --name "$name" "${sec[@]}" "${caps[@]}" --shm-size=1g --entrypoint bash -e VAST_TCP_PORT_22=22222 -e PUBLIC_IPADDR=192.0.2.1 \
  "$image" -c "$(cat "$here/../template/onstart.sh")" >/dev/null || exit 1

# In a container that never started, because Claude writes an ID at its first start.
ok "no logins or IDs in the image" e run --rm --network none --entrypoint bash "$image" -c 'cd /home/user; ! grep -q userID .claude.json &&
  [ ! -s /etc/machine-id ] && [ -z "$(find / -xdev \( -name auth.json -o -name .credentials.json -o -name "ssh_host_*" -o -name tailscaled.state -o -name vncpasswd -path "/home/*" \) -size +0 2>/dev/null)" ]'

running() { root 'supervisorctl status' | grep -cE '^(t3os-(dbus|display|wm|panel|spaced|update-agents)|t3code) +RUNNING' | grep -qx 7; }
checks() {
  ok "$1: all 7 services run" until_ok 90 running
  ok "$1: T3 Code answers on localhost" until_ok 60 root 'curl -fsS -o /dev/null http://127.0.0.1:3773/'
  ok "$1: the agent screen service answers" until_ok 30 as_user 't3os-space list'
}
checks start
bg "the container blocks user namespaces, as vast.ai does" root '! unshare -Ur true 2>/dev/null'
bg "nothing but SSH listens in public" root '! ss -Hltn | awk "{print \$4}" | grep -vE "^(127\.|\[::1\]|.*:22$)"'
bg "services run as user, not as root" root '[ "$(ps -o user= -C Xvnc | sort -u)" = user ]'
bg "sudo without a password" as_user 'sudo -n true'
bg "tools in a login shell" as_user 'for t in claude codex t3 node npx bun pnpm uv go cargo rg fd jq gh just lazygit delta magick ffmpeg nvidia-smi; do [ $t = nvidia-smi ] || command -v $t >/dev/null || { echo "no $t"; exit 1; }; done'
bg "tools in ssh host command" root 'sed -n 1p /home/user/.bashrc | grep -q local/bin'
bg "agents start" as_user 'claude --version && codex --version && t3 --version'
bg "both agents have the desktop tools" as_user 'jq -e .mcpServers.desktop ~/.claude.json && codex mcp get desktop'
bg "the instance has its own machine ID" root '[ "$(wc -c </etc/machine-id)" = 33 ]'
bg "VNC password is private" root '[ "$(stat -c %a /home/user/.config/t3os/vncpasswd)" = 600 ]'
bg "headless Chrome takes a screenshot" as_user 'cd /tmp && timeout 60 google-chrome --headless --screenshot=/tmp/h.png "data:text/html,<h1>hi" && [ -s /tmp/h.png ]'
bg "Playwright runs its own Chromium" as_user 'mkdir -p /tmp/pw && cd /tmp/pw && npm init -y && npm i playwright && node -e "require(\"playwright\").chromium.launch().then(async b=>{const p=await b.newPage();await p.setContent(\"<b>x</b>\");console.log(await p.title());await b.close()})"'
# The desktop tools themselves, as an agent uses them.
e exec -i -u user -e HOME=/home/user -e CLAUDE_CODE_SESSION_ID=smoke-1 "$name" bash -c 'cat >/tmp/mcp.py' <"$here/mcp.py"
bg "desktop tools: screen, Chrome, screenshot, cleanup" root 'cd /tmp && timeout 100 runuser -u user -- env HOME=/home/user XDG_RUNTIME_DIR=/run/user/1001 CLAUDE_CODE_SESSION_ID=smoke-1 python3 /tmp/mcp.py'
e exec -i "$name" bash -c 'cat >/tmp/units.sh; chmod 755 /tmp/units.sh' <"$here/units.sh"
bg "systemd stand-in" root 'install -d -o user -m 700 /tmp/xdg; runuser -u user -- env HOME=/home/user XDG_RUNTIME_DIR=/tmp/xdg /tmp/units.sh'
finish
[[ -z ${SHOTS:-} ]] || { mkdir -p "$SHOTS"; for f in agent.png main.png; do e exec "$name" cat "/tmp/$f" >"$SHOTS/$f"; done; }

pw=$(root 'cat /home/user/.config/t3os/vnc-password')
e restart -t 20 "$name" >/dev/null
checks "after a stop and start"
ok "the VNC password stays" test "$pw" = "$(root 'cat /home/user/.config/t3os/vnc-password')"
((fail == 0)) || { echo "--- last log lines"; e logs --tail 60 "$name" 2>&1; }
exit $fail
