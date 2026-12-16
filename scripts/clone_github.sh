#!/usr/bin/env bash
set -Eeuo pipefail

repo="${1:?repo URL required}"
dest="${2:?destination required}"
tag="${3:-}"
transport="${GOUIAOCR_GIT_TRANSPORT:-https}"
mkdir -p "$(dirname "$dest")"

if [[ -d "$dest/.git" ]]; then
  echo "[GouiaOCR] Source already exists: $dest"
  exit 0
fi
rm -rf "$dest"

# Keep clones shallow and pinned to the requested tag. SSH mode tries GitHub's
# standard SSH endpoint (22) and its documented 443 endpoint before HTTPS
# mirrors. A 443 clone uses ssh.github.com, not the normal github.com host.
repo_path="${repo#https://github.com/}"
repo_path="${repo_path#http://github.com/}"
urls=()
ssh_443_urls=()
https_urls=()

if [[ "$transport" == "ssh" ]]; then
  urls+=("git@github.com:${repo_path}")
  ssh_443_urls+=("git@ssh.github.com:${repo_path}")
elif [[ "$transport" != "https" && "$transport" != "auto" ]]; then
  echo "[GouiaOCR] Invalid GOUIAOCR_GIT_TRANSPORT=$transport (use ssh, https or auto)" >&2
  exit 2
fi

if [[ -n "${GOUIAOCR_GITHUB_PROXY:-}" ]]; then
  https_urls+=("${GOUIAOCR_GITHUB_PROXY%/}/$repo")
fi
https_urls+=(
  "https://ghfast.top/$repo"
  "https://ghproxy.net/$repo"
  "https://gitclone.com/github.com/${repo_path}"
  "$repo"
)

clone_one() {
  local url="$1" ssh_cmd="${2:-}"
  local args=(clone --depth 1 --single-branch)
  [[ -n "$tag" ]] && args+=(--branch "$tag")
  echo "[GouiaOCR] Cloning: $url"
  if [[ -n "$ssh_cmd" ]]; then
    GIT_SSH_COMMAND="$ssh_cmd" git "${args[@]}" "$url" "$dest"
  else
    git "${args[@]}" "$url" "$dest"
  fi
}

for url in "${urls[@]}"; do
  if clone_one "$url"; then exit 0; fi
  rm -rf "$dest"
done

for url in "${ssh_443_urls[@]}"; do
  if clone_one "$url" "ssh -p 443 -o ConnectTimeout=12 -o StrictHostKeyChecking=accept-new"; then exit 0; fi
  rm -rf "$dest"
done

for url in "${https_urls[@]}"; do
  if clone_one "$url"; then exit 0; fi
  rm -rf "$dest"
done

echo "[GouiaOCR] ERROR: unable to clone $repo." >&2
if [[ "$transport" == "ssh" ]]; then
  echo "Check: ssh -T git@github.com or ssh -T -p 443 git@ssh.github.com" >&2
fi
echo "You can set GOUIAOCR_GITHUB_PROXY or GOUIAOCR_GIT_TRANSPORT=https and retry." >&2
exit 1
