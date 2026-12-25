#!/bin/bash
# Enregistre l'équipe de signature une fois. Git ne touche plus ce fichier.
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd)"
team="$(security find-identity -p codesigning -v 2>/dev/null | sed -n 's/.*(\([A-Z0-9]\{10\}\)).*/\1/p' | head -1 || true)"
if [[ -z "${team}" ]]; then
  echo "Aucun certificat trouvé. Choisis SAFOUAN ALIOUI une fois dans Xcode, puis relance ./sign.sh." >&2
  exit 1
fi
printf 'DEVELOPMENT_TEAM = %s\n' "$team" > Signing.xcconfig
echo "Équipe ${team} enregistrée. Elle reste après les prochains pull."
