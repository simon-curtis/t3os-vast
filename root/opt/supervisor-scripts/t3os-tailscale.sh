#!/bin/bash
# Tailscale in userspace mode, because the container has no /dev/net/tun. It runs only with a
# TAILSCALE_AUTHKEY, or when this instance joined before.
utils=/opt/supervisor-scripts/utils
. "$utils/logging.sh"
. "$utils/environment.sh"
state=/var/lib/tailscale
if [[ -z ${TAILSCALE_AUTHKEY:-} && ! -s $state/tailscaled.state ]]; then
  echo "Tailscale is off: no TAILSCALE_AUTHKEY"
  sleep 6
  exit 0
fi
mkdir -p "$state" /run/tailscale
tailscaled --tun=userspace-networking --statedir="$state" --socket=/run/tailscale/tailscaled.sock &
daemon=$!
trap 'kill $daemon; wait $daemon' TERM INT
for _ in $(seq 50); do [[ -S /run/tailscale/tailscaled.sock ]] && break; sleep 0.2; done
(
  up=(tailscale up --operator=user --hostname="${TAILSCALE_HOSTNAME:-t3os-vast-${CONTAINER_ID:-$(uname -n)}}" --timeout=60s)
  if [[ -n ${TAILSCALE_AUTHKEY:-} ]]; then
    (umask 077; printf %s "$TAILSCALE_AUTHKEY" >/run/t3os/ts-key) # not on the command line, where ps shows it
    up+=(--auth-key=file:/run/t3os/ts-key)
  fi
  "${up[@]}" && tailscale serve --bg --tcp 5999 tcp://localhost:5999 >/dev/null && echo "joined the tailnet, screen on port 5999"
  rm -f /run/t3os/ts-key
)
wait $daemon
