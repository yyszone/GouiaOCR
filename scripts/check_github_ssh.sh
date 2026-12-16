#!/usr/bin/env bash
set -u

check() {
  local title="$1" host="$2" port="$3" output
  echo "[GouiaOCR] Testing ${title}..."
  if [[ -n "$port" ]]; then
    output="$(ssh -T -o BatchMode=yes -o ConnectTimeout=6 -o ConnectionAttempts=1 -p "$port" "git@$host" 2>&1 || true)"
  else
    output="$(ssh -T -o BatchMode=yes -o ConnectTimeout=6 -o ConnectionAttempts=1 "git@$host" 2>&1 || true)"
  fi
  if grep -Eqi "successfully authenticated" <<<"$output"; then
    echo "[GouiaOCR] OK: ${title} is ready."
    return 0
  fi
  echo "[GouiaOCR] Not ready: ${title}"
  [[ -n "$output" ]] && sed 's/^/  /' <<<"$output"
  return 1
}

ok=0
check "GitHub SSH port 22" github.com "" && ok=1
if (( ! ok )); then
  check "GitHub SSH port 443" ssh.github.com 443 && ok=1
fi

if (( ok )); then
  echo "[GouiaOCR] Run: GOUIAOCR_GIT_TRANSPORT=ssh make native"
  exit 0
fi

cat <<'HELP'

Configure an SSH key first (do not share the private key):
  ssh-keygen -t ed25519 -C "your-email@example.com"
  cat ~/.ssh/id_ed25519.pub

Add the displayed PUBLIC key at GitHub -> Settings -> SSH and GPG keys.
Then test again:
  ssh -T git@github.com
  # or, when port 22 is blocked:
  ssh -T -p 443 git@ssh.github.com

HELP
exit 1
