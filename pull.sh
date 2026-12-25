#!/bin/bash
# Met à jour le projet pendant qu'Xcode reste ouvert.
# Xcode verrouille .git/index.lock dès que le contrôle de source est actif.
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd)"

# Coupe le contrôle de source d'Xcode pour qu'il lâche le dépôt.
# La clé dépend de la version ; on écrit celles qui existent.
for key in \
  IDESourceControlEnableSourceControl \
  IDESourceControlEnableSourceControl_7_1 \
  IDESourceControlEnableSourceControl_10_0 \
  IDESourceControlEnableSourceControl_15_0 \
  IDESourceControlEnableSourceControl_16_0 \
  IDESourceControlEnableSourceControl_26_0
do
  defaults write com.apple.dt.Xcode "$key" -bool NO 2>/dev/null || true
done

release_lock() {
  local lock=".git/index.lock"
  [[ -e "$lock" ]] || return 0
  local pids comm
  pids="$(lsof -t "$lock" 2>/dev/null || true)"
  for pid in $pids; do
    comm="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    case "$comm" in
      *Xcode.app/Contents/MacOS/Xcode*) ;;
      *git*|*Git*) kill "$pid" 2>/dev/null || true ;;
    esac
  done
  sleep 0.3
  rm -f "$lock"
}

release_lock
for _ in 1 2 3 4 5; do
  if git pull --ff-only origin main; then
    exit 0
  fi
  release_lock
  sleep 0.5
done
echo "Le pull a échoué. Relance ./pull.sh dans quelques secondes." >&2
exit 1
