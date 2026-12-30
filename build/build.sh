#!/bin/bash
# The build steps of the image, one per Dockerfile layer. Runs as root during the build only.
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
user=user # vast.ai's own non-root account, with sudo and with your SSH keys
home=/home/$user
src=/opt/t3os-src
apt=(apt-get -y --no-install-recommends)
tool_path='export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/go/bin:$HOME/.local/share/vite-plus/bin:$HOME/.local/share/pnpm/bin:$HOME/.bun/bin:$HOME/.opencode/bin:$HOME/.vite-plus/bin:$PATH"'

as_user() {
  env -i -C "$home" HOME="$home" USER="$user" LOGNAME="$user" SHELL=/bin/bash LANG=C.UTF-8 PATH="$PATH" \
    T3CODE_CHANNEL="${T3CODE_CHANNEL:-stable}" runuser -u "$user" -- bash -c "set -euo pipefail; umask 022; $tool_path; $1"
}
retry() { "$@" || { echo "retrying in 10 s: $*" >&2; sleep 10; "$@"; }; }
clean() { apt-get clean; rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*; }

# t3os itself, at a fixed commit. Only what makes sense in a container goes into the image:
# no kernel, boot, disk, Wi-Fi, firewall or watchdog files.
source_() {
  mkdir -p "$src"
  retry curl -fsSL -o /tmp/t3os.tar.gz "https://codeload.github.com/pingdotgg/t3os/tar.gz/$1"
  tar -xzf /tmp/t3os.tar.gz --strip-components=1 -C "$src"
  local r=$src/stick/root f
  for f in etc/gtk-3.0 etc/gtk-4.0 etc/tmux.conf etc/xdg/t3os usr/local/bin/{google-chrome,t3os,t3os-space,t3os-update-agents} \
    usr/local/lib/t3os/{agent-shell.sh,desktop_mcp.py,wait_button.py,panel,release,packages.sh} usr/local/sbin/t3os-desktop-setup \
    usr/local/share/{applications,fonts/t3os,themes/t3os,t3os} usr/share/glib-2.0/schemas/90_t3os.gschema.override; do
    mkdir -p "/$(dirname "$f")"
    cp -RT "$r/$f" "/$f"
  done
  install -m 755 "$src/bin/t3os-doctor" /usr/local/bin/t3os-doctor
  install -D -m 755 "$src/stick/install-linux-user.sh" /usr/local/share/t3os/install-linux-user.sh
  install -D -m 644 "$src/LICENSE" /usr/local/share/t3os/LICENSE
  chmod 755 /usr/local/bin/{google-chrome,t3os,t3os-space,t3os-update-agents} /usr/local/sbin/t3os-desktop-setup \
    /usr/local/lib/t3os/{panel,release}
  mkdir -p /etc/t3os /var/lib/t3os
  cp "$r/etc/t3os/AGENTS.md" /etc/t3os/AGENTS.md # t3os-desktop-setup reads it. finish replaces it
  printf 'T3OS_USER=%s\nT3OS_INSTALL_PING=0\n' "$user" >/etc/t3os/settings
  local version stage
  version=$(sed -n 's/^version=//p' "$src/VERSION") stage=$(sed -n 's/^stage=//p' "$src/VERSION")
  # "modified": this is not a t3os PC, and a report about it must say so.
  jq -cn --arg v "$version" --arg s "$stage" --arg c "$1" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{time: $t, version: $v, stage: $s, commit: $c, modified: true, build: "vast.ai container"}' >/var/lib/t3os/history.jsonl
  rm -f /tmp/t3os.tar.gz
}

packages() {
  # shellcheck source=/dev/null
  . /usr/local/lib/t3os/packages.sh
  local keep=() p
  # avahi needs a local network and iw needs a Wi-Fi card.
  for p in "${base_packages[@]}"; do [[ $p == avahi-daemon || $p == iw ]] || keep+=("$p"); done
  add_github_source
  apt-get update
  "${apt[@]}" install "${keep[@]}" "${electron_packages[@]}" "${rust_packages[@]}" openssh-client procps psmisc dbus-daemon
  ln -sf /usr/bin/fdfind /usr/local/bin/fd
  # Tailscale stays off until you give it a key. See README.md.
  retry bash -c 'set -o pipefail; curl -fsSL https://tailscale.com/install.sh | sh'
  clean
}

# t3os's own setup: Xvnc, openbox, the bar, Chrome, and the settings of Claude Code and Codex.
desktop() {
  for g in render video kvm; do getent group "$g" >/dev/null || groupadd -r "$g"; done
  apt-get update
  retry /usr/local/sbin/t3os-desktop-setup
  clean
}

tools() {
  local rc=$home/.bashrc
  # First line: Ubuntu's .bashrc returns early for `ssh host command`.
  grep -Fxq "$tool_path" "$rc" || sed -i "1i $tool_path" "$rc"
  retry as_user 'command -v vp >/dev/null || { script=$(curl -fsSL https://vite.plus) && bash <<<"$script"; }'
  retry as_user 'command -v uv >/dev/null || { script=$(curl -fsSL https://astral.sh/uv/install.sh) && UV_NO_MODIFY_PATH=1 sh <<<"$script"; }'
  apt-get update # tig comes from apt
  retry as_user 'bash /usr/local/share/t3os/install-linux-user.sh'
  # Playwright's system libraries. It needs root, and node is in the home folder of the user.
  as_user 'sudo -n env "PATH=$PATH" npx -y playwright@latest install-deps chromium'
  as_user 'rm -rf ~/.npm/_cacache ~/.bun/install/cache ~/.cache/pip'
  clean
}

agents() {
  retry as_user 'curl -fsSL https://downloads.claude.ai/claude-code-releases/bootstrap.sh | bash -s latest'
  retry as_user 'curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh'
  retry as_user 'curl -fsSL https://t3.codes/install.sh | sh'
  clean
}

finish() {
  chmod 755 /usr/local/bin/{Xvnc,google-chrome-stable,systemd-run,systemctl,journalctl,t3os-connect} \
    /usr/local/lib/t3os/units.py /usr/local/sbin/t3os-boot /opt/supervisor-scripts/t3os.sh
  # t3os's Chrome wrapper calls Chrome by its full path. Send it through ours, for the sandbox.
  sed -i 's|exec /usr/bin/google-chrome-stable|exec /usr/local/bin/google-chrome-stable|' /usr/local/bin/google-chrome
  grep -q /usr/local/bin/google-chrome-stable /usr/local/bin/google-chrome
  # Write the settings again, now from our manifest. Everything that it installs is there.
  /usr/local/sbin/t3os-desktop-setup
  # The desktop tools for both agents. By hand: `claude mcp add` would also write an ID, and
  # then all instances would share it.
  as_user 'umask 077; mkdir -p ~/.codex ~/.config/t3os
    [ -s ~/.claude.json ] && jq "del(.userID, .machineID, .anonymousId)" ~/.claude.json >~/.claude.json.new || echo "{}" >~/.claude.json.new
    jq ".mcpServers.desktop = {type: \"stdio\", command: \"/usr/bin/python3\", args: [\"/usr/local/lib/t3os/desktop_mcp.py\"], env: {}}" ~/.claude.json.new >~/.claude.json
    rm ~/.claude.json.new
    grep -q "^\[mcp_servers.desktop\]" ~/.codex/config.toml 2>/dev/null || printf "\n[mcp_servers.desktop]\ncommand = \"/usr/bin/python3\"\nargs = [\"/usr/local/lib/t3os/desktop_mcp.py\"]\ndefault_tools_approval_mode = \"approve\"\n" >>~/.codex/config.toml'
  # Nothing in the image may be a login, a password or an ID.
  rm -rf "$home/.t3/userdata" "$home/.config/t3os/vncpasswd" "$home/.config/t3os/vnc-password" \
    "$home/.claude/.credentials.json" "$home/.codex/auth.json" /var/lib/tailscale/*
  # t3os-boot makes one for each instance. Empty, not deleted: D-Bus wants the file.
  : >/etc/machine-id
  ln -sfn /etc/machine-id /var/lib/dbus/machine-id
  rm -rf "$src" /opt/t3os-build
  clean
}

step=$1; shift
[[ $step == source ]] && step=source_
"$step" "$@"
