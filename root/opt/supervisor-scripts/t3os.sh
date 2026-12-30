#!/bin/bash
# Runs one t3os service under supervisor. On a t3os PC these are systemd user units.
utils=/opt/supervisor-scripts/utils
. "$utils/logging.sh"
. "$utils/environment.sh"

tool_path="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/go/bin:$HOME/.local/share/vite-plus/bin:$HOME/.local/share/pnpm/bin:$HOME/.bun/bin:$HOME/.opencode/bin:$HOME/.vite-plus/bin"
export PATH="$tool_path:$PATH" SHELL=/bin/bash LANG=${LANG:-C.UTF-8}
# Electron apps have Chrome's sandbox problem too, see google-chrome-stable.
unshare -Ur true 2>/dev/null || export ELECTRON_DISABLE_SANDBOX=1
hard=$(ulimit -Hn); [[ $hard == unlimited || $hard -gt 65536 ]] && hard=65536; ulimit -Sn "$hard"
umask 022
cd "$HOME" || exit 1

wait_for() { # <socket>
  for _ in $(seq 300); do [[ -S $1 ]] && return 0; sleep 0.2; done
  echo "no $1 after 60 s"; exit 1
}

# Can Xvnc use the GPU here? Ask a test screen for a hardware renderer.
test_gpu() {
  local gpu pid ok=1 out
  gpu=$(ls /dev/dri/renderD* 2>/dev/null | head -n 1)
  [[ -n $gpu && ${T3OS_GPU_SCREENS:-auto} != off ]] || { echo "screens render on the CPU"; return; }
  /usr/bin/Xvnc :98 -localhost -rfbport 5998 -SecurityTypes None -rendernode "$gpu" & pid=$!
  for _ in $(seq 50); do [[ -S /tmp/.X11-unix/X98 ]] && break; sleep 0.1; done
  out=$(DISPLAY=:98 timeout 10 glxinfo -B 2>&1) && grep -q 'Accelerated: yes' <<<"$out" && kill -0 "$pid" 2>/dev/null && ok=0
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  if ((ok == 0)); then sudo -n touch /run/t3os/gpu-screens; echo "screens render on the GPU ($gpu)"
  else echo "screens render on the CPU: the test on $gpu failed"; fi
}

case $1 in
  dbus)
    rm -f "$XDG_RUNTIME_DIR/bus"
    exec dbus-daemon --session --nofork --nopidfile --address="unix:path=$XDG_RUNTIME_DIR/bus" ;;
  display)
    [[ -e $XDG_RUNTIME_DIR/gpu-tested ]] || { test_gpu; touch "$XDG_RUNTIME_DIR/gpu-tested"; }
    args=(:99 -geometry 1440x900 -depth 24 -localhost -rfbport 5999 -SecurityTypes VncAuth
      -PasswordFile "$HOME/.config/t3os/vncpasswd" -AlwaysShared -desktop "$(uname -n)")
    gpu=$(ls /dev/dri/renderD* 2>/dev/null | head -n 1)
    exec /usr/local/bin/Xvnc "${args[@]}" ${gpu:+-rendernode "$gpu"} ;;
  wm) wait_for /tmp/.X11-unix/X99; DISPLAY=:99 exec openbox --config-file /etc/xdg/t3os/openbox-rc.xml ;;
  panel) wait_for /tmp/.X11-unix/X99; sleep 1; DISPLAY=:99 exec /usr/local/lib/t3os/panel main ;;
  # The GPU test comes first, or the first agent screen could miss the GPU.
  spaced) wait_for /tmp/.X11-unix/X99; exec python3 /usr/local/bin/t3os-space daemon ;;
  t3code)
    # Only on localhost. T3 Code prints a pairing code at its start, so its output goes to a
    # private file and not to the log that vast.ai shows.
    echo "T3 Code on localhost:3773, log in ~/.t3/userdata/logs/serve.log"
    umask 077; exec t3 serve --host 127.0.0.1 --port 3773 --no-browser >"$HOME/.t3/userdata/logs/serve.log" 2>&1 ;;
  update-agents)
    # t3os does this each hour. Not at the start, when the instance has enough to do.
    while sleep $((3600 + RANDOM % 300)); do [[ ${T3OS_UPDATE_AGENTS:-1} == 0 ]] || /usr/local/bin/t3os-update-agents; done ;;
  *) echo "unknown service $1"; exit 1 ;;
esac
