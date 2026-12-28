#!/usr/bin/env bash
flutter_cmd=("${FLUTTER:-flutter}")
if [ -z "${FLUTTER:-}" ] && command -v fvm >/dev/null; then
  flutter_cmd=(fvm flutter)
fi
