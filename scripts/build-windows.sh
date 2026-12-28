#!/usr/bin/env bash
# usage: scripts/build-windows.sh [--sign <certificate subject>] [extra flutter args...]
#   SIGNTOOL_SUBJECT_NAME in the environment works the same as --sign.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/flutter-env.sh

SUBJECT="${SIGNTOOL_SUBJECT_NAME:-}"
TIMESTAMP_URL="${SIGNTOOL_TIMESTAMP_URL:-http://timestamp.comodoca.com/?td=sha256}"
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --sign) SUBJECT="${2:?--sign needs the certificate subject name}"; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done

RELEASE="build/windows/x64/runner/Release"
SERVICE="build/windows/service"

find_signtool() {
  if command -v signtool.exe >/dev/null; then command -v signtool.exe; return; fi
  ls -d "/c/Program Files (x86)/Windows Kits/10/bin/"10.*/x64/signtool.exe 2>/dev/null | sort -V | tail -1
}

find_iscc() {
  if command -v ISCC.exe >/dev/null; then command -v ISCC.exe; return; fi
  for p in "/c/Program Files (x86)/Inno Setup 6/ISCC.exe" \
           "${LOCALAPPDATA:+$(cygpath -u "$LOCALAPPDATA")/Programs/Inno Setup 6/ISCC.exe}"; do
    if [ -n "$p" ] && [ -x "$p" ]; then echo "$p"; return; fi
  done
}

if [ -n "$SUBJECT" ]; then
  SIGNTOOL="$(find_signtool)"
  [ -n "$SIGNTOOL" ] || { echo "!! signtool.exe not found — install the Windows SDK" >&2; exit 1; }
  SIGN_ARGS=(sign /n "$SUBJECT" /fd sha256 /td sha256 /tr "$TIMESTAMP_URL" /as)
fi

ISCC="$(find_iscc)"
[ -n "$ISCC" ] || { echo "!! ISCC.exe not found — install Inno Setup 6" >&2; exit 1; }

"${flutter_cmd[@]}" pub get
"${flutter_cmd[@]}" build windows --release "${args[@]+"${args[@]}"}"

python scripts/verify-native.py "$RELEASE"

if [ -n "$SUBJECT" ]; then
  echo ">> signing binaries as \"$SUBJECT\""
  unsigned=()
  while IFS= read -r -d '' f; do
    w="$(cygpath -w "$f")"
    if ! MSYS_NO_PATHCONV=1 "$SIGNTOOL" verify /pa /q "$w" >/dev/null 2>&1; then
      unsigned+=("$w")
    fi
  done < <(find "$RELEASE" "$SERVICE" -type f \( -iname '*.exe' -o -iname '*.dll' \) -print0)
  if [ ${#unsigned[@]} -gt 0 ]; then
    printf '   %s\n' "${unsigned[@]}"
    MSYS_NO_PATHCONV=1 "$SIGNTOOL" "${SIGN_ARGS[@]}" "${unsigned[@]}"
  fi
fi

version="$(awk '/^version:/ {print $2}' pubspec.yaml | cut -d+ -f1)"
iscc_args=("windows\\installer\\Anoya.iss" "/DAppVersion=$version")
if [ -n "$SUBJECT" ]; then
  sign_cmd="\$q$(cygpath -w "$SIGNTOOL")\$q"
  for a in "${SIGN_ARGS[@]}"; do
    case "$a" in *' '*) sign_cmd+=" \$q$a\$q" ;; *) sign_cmd+=" $a" ;; esac
  done
  iscc_args+=("/DSign" "/Sanoya=$sign_cmd \$f")
fi
echo ">> installer $version"
MSYS_NO_PATHCONV=1 "$ISCC" "${iscc_args[@]}"

if [ -n "$SUBJECT" ]; then
  for f in build/windows/installer/*.exe; do
    MSYS_NO_PATHCONV=1 "$SIGNTOOL" verify /pa "$(cygpath -w "$f")"
  done
fi
ls -la build/windows/installer
