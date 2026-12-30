#!/bin/bash
# Creates the private vast.ai template.
#   template/create.sh --print <image:tag>     shows the request and sends nothing
#   template/create.sh <image:tag>             creates it
# The API key comes from VAST_API_KEY or ~/.config/vastai/vast_api_key (make one at
# https://cloud.vast.ai/manage-keys/). For a private image, also set REGISTRY_USER and
# REGISTRY_TOKEN: vast.ai stores them in the template.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
print=0; [[ ${1:-} == --print ]] && { print=1; shift; }
image=${1:?usage: create.sh [--print] <image:tag>}
[[ $image == *:* ]] || { echo "give the tag too: $image:<tag>" >&2; exit 1; }

# No -p: only SSH is public. amd64: t3os's tools have no ARM builds. cpu_ram is in MB.
body=$(jq -n --arg image "${image%:*}" --arg tag "${image##*:}" --arg name "${TEMPLATE_NAME:-t3os agent box}" \
  --rawfile onstart "$here/onstart.sh" --rawfile readme "$here/README.template.md" \
  --arg user "${REGISTRY_USER:-}" --arg token "${REGISTRY_TOKEN:-}" --argjson disk "${DISK_GB:-64}" '
  {name: $name, image: $image, tag: $tag, env: "", onstart: $onstart,
   desc: "Claude Code, Codex, T3 Code and agent screens from t3os, in a GPU container. SSH only.",
   runtype: "ssh", use_ssh: true, ssh_direct: true, jup_direct: false, use_jupyter_lab: false,
   extra_filters: {verified: {eq: true}, external: {eq: false}, rentable: {eq: true}, rented: {eq: false},
     cpu_arch: {eq: "amd64"}, cpu_ram: {gte: 16000}, cpu_cores_effective: {gte: 4}, direct_port_count: {gte: 1},
     inet_down: {gte: 200}, disk_space: {gte: $disk}},
   recommended_disk_space: $disk, readme: $readme, readme_visible: true, private: true}
  + if $token == "" then {} else
      {docker_login_repo: ($image | split("/")[0]), docker_login_user: $user, docker_login_pass: $token} end')
if ((print)); then jq 'if .docker_login_pass then .docker_login_pass = "[hidden]" else . end' <<<"$body"; exit; fi

key=${VAST_API_KEY:-$(cat ~/.config/vastai/vast_api_key 2>/dev/null || true)}
[[ -n $key ]] || { echo "no API key: set VAST_API_KEY" >&2; exit 1; }
# The key goes through a file descriptor, because ps shows the command line.
answer=$(curl -sS -m 60 -H @<(printf 'Authorization: Bearer %s' "$key") -H 'Content-Type: application/json' \
  --data-binary @- https://console.vast.ai/api/v0/template/ <<<"$body")
if [[ $(jq -r '.success // false' <<<"$answer" 2>/dev/null) == true ]]; then
  jq -r '.template | "created: \(.name)\nhash:    \(.hash_id)\nopen:    https://cloud.vast.ai/templates/"' <<<"$answer"
else
  echo "vast.ai said no: $answer" >&2; exit 1
fi
