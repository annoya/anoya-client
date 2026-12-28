#!/usr/bin/env bash
# usage: scripts/build.sh [macos|ios] [run|build] [extra flutter args...]
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/flutter-env.sh

platform="${1:-macos}"; shift || true
action="${1:-run}"; case "${1:-}" in run|build) shift || true;; *) action="run";; esac
case "$platform" in macos|ios) ;; *) echo "usage: build.sh [macos|ios] [run|build]"; exit 2;; esac

scripts/ensure-native.py apple

# Flutter's project migrations can undo the build-phase cycle fix; reapply it.
if [ "$platform" = ios ]; then
  CP="$(ls -d /opt/homebrew/Cellar/cocoapods/*/libexec 2>/dev/null | head -1 || true)"
  if [ -n "$CP" ]; then
    env GEM_HOME="$CP" GEM_PATH="$CP" ruby ios/scripts/fix_build_phase_cycle.rb 2>/dev/null | grep -v Ignoring || true
  else
    echo ">> warning: CocoaPods not found under Homebrew; skipping the build-phase cycle fix" >&2
  fi
fi

target=macos
[ "$platform" = ios ] && target=ios
echo ">> flutter $action ($platform)"
if [ "$action" = build ]; then
  exec "${flutter_cmd[@]}" build "$target" "$@"
else
  exec "${flutter_cmd[@]}" run -d "$target" "$@"
fi
