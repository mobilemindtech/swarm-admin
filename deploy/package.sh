#!/usr/bin/env bash
# Builds a release of swarm-adm: dist/swarm-adm-<version>.tar.gz, with the
# backend, its Tcl dependencies (backend/.tcl, from tclp install), the SPA
# built with fullLinkJS and the installer. On the server:
#
#   tar xzf swarm-adm-<version>.tar.gz
#   sudo ./swarm-adm-<version>/deploy/install.sh swarm-adm-<version>.tar.gz
#
# Usage: deploy/package.sh [--skip-frontend] [--out DIR]

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT="$ROOT/dist"
FRONTEND=1

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-frontend) FRONTEND=0 ;;
    --out) OUT="$2"; shift ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

say() { echo "::> $*"; }
die() { echo "error: $*" >&2; exit 1; }

cd "$ROOT"
[ -d backend/.tcl/trails ] || die "backend/.tcl missing: run 'tclp install' in backend/"

# version: date + commit (+dirty when the tree has changes)
COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo nogit)
DIRTY=""
if [ -n "$(git status --porcelain -- backend frontend deploy 2>/dev/null)" ]; then DIRTY="-dirty"; fi
VERSION="$(date +%Y%m%d%H%M%S)-$COMMIT$DIRTY"
NAME="swarm-adm-$VERSION"

if [ "$FRONTEND" = 1 ]; then
  say "frontend: sbt fullLinkJS (copies main.js to backend/public/assets/js)"
  (cd frontend && sbt -batch fullLinkJS)
fi
[ -f backend/public/assets/js/main.js ] || die "backend/public/assets/js/main.js missing: build the frontend"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
DEST="$STAGE/$NAME"
mkdir -p "$DEST/deploy"

say "backend"
cp -a backend/app.tcl backend/tclp.yaml backend/app backend/public backend/bin "$DEST/"
cp -a backend/.tcl "$DEST/.tcl"
[ -f backend/deps.tcl ] && cp -a backend/deps.tcl "$DEST/"
# nothing of the development machine
rm -rf "$DEST/var" "$DEST/public/assets/js/"*.map
find "$DEST" \( -name '*.log' -o -name '.DS_Store' -o -name '.git' -o -name '.idea' \) -prune -exec rm -rf {} +

cp -a deploy/install.sh deploy/swarm-adm.service deploy/env.example deploy/swarm-adm "$DEST/deploy/"
echo "$VERSION" > "$DEST/VERSION"

mkdir -p "$OUT"
tar -C "$STAGE" -czf "$OUT/$NAME.tar.gz" "$NAME"
( cd "$OUT" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256" )
say "release: $OUT/$NAME.tar.gz ($(du -h "$OUT/$NAME.tar.gz" | cut -f1))"
[ -n "$DIRTY" ] && say "warning: built from a tree with uncommitted changes"
exit 0
