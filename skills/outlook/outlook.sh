#!/usr/bin/env bash
# Run outlook.ps1 with Windows PowerShell from WSL or Git Bash.
# Values of path options (-BodyFile, -Attach, -SaveAttachments) are converted
# to Windows paths; -Attach takes a ';'-separated list.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if command -v wslpath >/dev/null 2>&1; then
  topath() { wslpath -w "$1"; }
elif command -v cygpath >/dev/null 2>&1; then
  topath() { cygpath -w "$1"; }
else
  echo '{"success":false,"error":"outlook needs Windows: run it from WSL, Git Bash or PowerShell"}' >&2
  exit 2
fi

if ! command -v powershell.exe >/dev/null 2>&1; then
  echo '{"success":false,"error":"powershell.exe not found on PATH"}' >&2
  exit 2
fi

args=()
convert=""
for a in "$@"; do
  if [[ -n "$convert" ]]; then
    if [[ "$convert" == "list" ]]; then
      out=""
      IFS=';' read -ra parts <<<"$a"
      for p in "${parts[@]}"; do
        [[ -z "$p" ]] && continue
        out+="${out:+;}$(topath "$p")"
      done
      args+=("$out")
    else
      args+=("$(topath "$a")")
    fi
    convert=""
    continue
  fi
  case "${a,,}" in
    -bodyfile|-saveattachments|-saveto) convert="one" ;;
    -attach) convert="list" ;;
  esac
  args+=("$a")
done

exec powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
  -File "$(topath "$here/outlook.ps1")" "${args[@]}"
