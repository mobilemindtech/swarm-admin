#!/usr/bin/env bash
# Installs or updates swarm-adm from a release of deploy/package.sh.
#
#   sudo ./install.sh [swarm-adm-<version>.tar.gz | DIR]   install or update
#   sudo ./install.sh --rollback                          back to the previous release
#
# Without an argument, installs the release this script is in. The same
# command installs the first time and updates later:
#
#   1. checks tclsh9.0, the Tcl packages, docker and curl;
#   2. creates the user swarm-adm (group docker) and the directories;
#   3. first time: /etc/swarm-adm/swarm-adm.env from env.example, with a
#      new AUTH_SECRET, and stops so DB_PASSWORD... can be filled in;
#   4. copies the release to /opt/swarm-adm/releases/<version>;
#   5. update: dump of the database to /var/lib/swarm-adm/backups;
#   6. applies the migrations of the new release;
#   7. points /opt/swarm-adm/current to it, (re)starts the service and waits
#      for /healthcheck; when it does not answer, goes back to the previous
#      release (the migrations stay: the dump of step 5 undoes them);
#   8. keeps the last 5 releases.
#
# Options:
#   --no-backup     no dump before the migrations
#   --keep N        releases to keep (5)
#   --force         install again a version already installed
#   --no-systemd    no unit and no service (tests; prints how to run it)
#
# Directories (environment): SWARM_ADM_HOME=/opt/swarm-adm,
# SWARM_ADM_ETC=/etc/swarm-adm, SWARM_ADM_DATA=/var/lib/swarm-adm,
# SWARM_ADM_USER=swarm-adm, SWARM_ADM_BIN=/usr/local/bin.

set -euo pipefail

HOME_DIR=${SWARM_ADM_HOME:-/opt/swarm-adm}
ETC_DIR=${SWARM_ADM_ETC:-/etc/swarm-adm}
DATA_DIR=${SWARM_ADM_DATA:-/var/lib/swarm-adm}
SVC_USER=${SWARM_ADM_USER:-swarm-adm}
BIN_DIR=${SWARM_ADM_BIN:-/usr/local/bin}
ENV_FILE="$ETC_DIR/swarm-adm.env"
UNIT=/etc/systemd/system/swarm-adm.service
PACKAGES="tjit Thread logger yaml json tdbc tdbc::mysql http tls"

BACKUP=1
KEEP=5
FORCE=0
SYSTEMD=1
ROLLBACK=0
SRC=""
SRC_ARG=""

say()  { echo "::> $*"; }
warn() { echo "warning: $*" >&2; }
die()  { echo "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --no-backup) BACKUP=0 ;;
    --keep) KEEP="$2"; shift ;;
    --force) FORCE=1 ;;
    --no-systemd) SYSTEMD=0 ;;
    --rollback) ROLLBACK=1 ;;
    -h|--help) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) SRC="$1"; SRC_ARG="$1" ;;
  esac
  shift
done
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "--keep: a number from 1"

ROOT=0
[ "$(id -u)" = 0 ] && ROOT=1
if [ "$ROOT" = 0 ]; then
  # without root only a test install: the user of the service is who runs it
  [ "$SYSTEMD" = 0 ] || die "run with sudo (or --no-systemd, for a test install)"
  [ "$SVC_USER" = "$(id -un)" ] || die "without root, SWARM_ADM_USER must be $(id -un)"
fi

# ---- helpers

TMP=$(mktemp -d)
DEST=""
SWITCHED=0
# a release copied but not made current is removed: another run can install it
cleanup() {
  rm -rf "$TMP"
  if [ -n "$DEST" ] && [ "$SWITCHED" = 0 ]; then rm -rf "$DEST" "$DEST.tmp"; fi
}
trap cleanup EXIT

# the release of current, or "" (readlink -f answers even without the link)
current_release() {
  [ -L "$HOME_DIR/current" ] && readlink -e "$HOME_DIR/current" || true
}

tclsh_bin() { command -v tclsh9.0 || command -v tclsh9 || true; }

env_value() {  # the value of KEY in the env file
  sed -n "s/^[[:space:]]*$1[[:space:]]*=//p" "$ENV_FILE" | tail -1 | tr -d '\r'
}

# runs the command swarm-adm of a release (as the user of the service)
release_cmd() {
  local rel=$1; shift
  SWARM_ADM_HOME="$HOME_DIR" SWARM_ADM_ETC="$ETC_DIR" SWARM_ADM_DATA="$DATA_DIR" \
    SWARM_ADM_USER="$SVC_USER" SWARM_ADM_RELEASE="$rel" \
    bash "$rel/deploy/swarm-adm" "$@"
}

health_url() {
  local host port
  host=$(env_value HOST); port=$(env_value PORT)
  case "$host" in ''|0.0.0.0|'*'|::) host=127.0.0.1 ;; esac
  echo "http://$host:${port:-5151}/healthcheck"
}

wait_health() {  # 0 when /healthcheck answers 200 in 40 s
  local url i
  url=$(health_url)
  for i in $(seq 1 40); do
    if curl -fsS -m 2 -o /dev/null "$url" 2>/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}

restart_service() {
  systemctl daemon-reload
  systemctl enable --quiet swarm-adm
  systemctl restart swarm-adm
}

switch_to() {  # points current to a release, atomically
  ln -sfn "$1" "$HOME_DIR/current.new"
  mv -T "$HOME_DIR/current.new" "$HOME_DIR/current"
}

releases() { ls -1d "$HOME_DIR"/releases/*/ 2>/dev/null | sed 's:/$::' | sort; }

# ---- rollback

if [ "$ROLLBACK" = 1 ]; then
  cur=$(current_release)
  [ -n "$cur" ] || die "nothing installed in $HOME_DIR"
  prev=$(releases | awk -v c="$cur" '$0 == c { print p; exit } { p = $0 }')
  [ -n "$prev" ] || die "no release before $(basename "$cur")"
  say "rollback: $(basename "$cur") -> $(basename "$prev")"
  warn "the database is not rolled back: if the newer release migrated it, restore a dump of $DATA_DIR/backups"
  switch_to "$prev"
  if [ "$SYSTEMD" = 1 ]; then
    restart_service
    wait_health || die "the service does not answer at $(health_url): journalctl -u swarm-adm"
    say "running $(basename "$prev")"
  fi
  exit 0
fi

# ---- 1. the release and the checks

if [ -z "$SRC" ]; then
  SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
elif [ -f "$SRC" ]; then
  if [ -f "$SRC.sha256" ]; then
    (cd "$(dirname "$SRC")" && sha256sum -c --quiet "$(basename "$SRC").sha256") || die "checksum of $SRC does not match"
  fi
  tar -xzf "$SRC" -C "$TMP"
  SRC=$(ls -1d "$TMP"/swarm-adm-*/ 2>/dev/null | head -1)
  SRC=${SRC%/}
  [ -n "$SRC" ] || die "not a release of swarm-adm"
fi
SRC=$(cd "$SRC" && pwd)
[ -f "$SRC/app.tcl" ] && [ -f "$SRC/VERSION" ] && [ -d "$SRC/.tcl" ] || die "$SRC is not a release (deploy/package.sh)"
VERSION=$(cat "$SRC/VERSION")
[[ "$VERSION" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid version: $VERSION"
say "swarm-adm $VERSION"

TCLSH=$(tclsh_bin)
[ -n "$TCLSH" ] || die "tclsh9.0 not found"
cat > "$TMP/check.tcl" <<'EOF'
set ::auto_path [linsert $::auto_path 0 [lindex $argv 0]]
set missing {}
foreach p [lrange $argv 1 end] {
  if {[catch {package require $p}]} { lappend missing $p }
}
puts $missing
EOF
missing=$("$TCLSH" "$TMP/check.tcl" "$SRC/.tcl" $PACKAGES 2>/dev/null || echo "?")
[ -z "$missing" ] || die "Tcl packages missing: $missing"
command -v curl >/dev/null || [ "$SYSTEMD" = 0 ] || die "curl not found (the check of /healthcheck)"
command -v docker >/dev/null || warn "docker (the CLI) not found: stack deploy and docker login need it"

# ---- 2. user and directories

if [ "$ROOT" = 1 ]; then
  if ! id "$SVC_USER" >/dev/null 2>&1; then
    say "user $SVC_USER"
    useradd --system --user-group --home-dir "$DATA_DIR" --no-create-home \
      --shell /usr/sbin/nologin "$SVC_USER"
  fi
  if getent group docker >/dev/null; then
    id -nG "$SVC_USER" | tr ' ' '\n' | grep -qx docker || usermod -aG docker "$SVC_USER"
  else
    warn "no group docker: $SVC_USER cannot reach the docker socket"
  fi
fi

mkdir -p "$HOME_DIR/releases" "$ETC_DIR" "$DATA_DIR"/{stacks,logs,backups}
if [ "$ROOT" = 1 ]; then
  chown root:root "$HOME_DIR" "$HOME_DIR/releases"
  chown root:"$SVC_USER" "$ETC_DIR"; chmod 750 "$ETC_DIR"
  chown -R "$SVC_USER":"$SVC_USER" "$DATA_DIR"; chmod 750 "$DATA_DIR"
fi

# ---- 3. configuration

if [ ! -f "$ENV_FILE" ]; then
  say "configuration: $ENV_FILE"
  secret=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
  env_token=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
  sed -e "s|^AUTH_SECRET=.*|AUTH_SECRET=$secret|" \
      -e "s|^ENV_TOKEN=.*|ENV_TOKEN=$env_token|" \
      -e "s|/var/lib/swarm-adm|$DATA_DIR|g" "$SRC/deploy/env.example" > "$ENV_FILE"
  chmod 640 "$ENV_FILE"
  [ "$ROOT" = 1 ] && chown root:"$SVC_USER" "$ENV_FILE"
else
  # keys of the new env.example that the file does not have
  new=$(grep -oE '^#?[A-Z_][A-Z0-9_]*=' "$SRC/deploy/env.example" | tr -d '#=' | sort -u |
        while read -r k; do grep -qE "^#?[[:space:]]*$k=" "$ENV_FILE" || echo "$k"; done | tr '\n' ' ')
  [ -z "$new" ] || warn "settings of this version not in $ENV_FILE: $new(see $SRC/deploy/env.example)"
fi

for k in DB_PASSWORD AUTH_SECRET; do
  if [ -z "$(env_value $k)" ]; then
    echo
    echo "Fill in $k (and check the other settings) in $ENV_FILE, then run again:"
    echo "  sudo $0 $SRC_ARG"
    exit 3
  fi
done

# ---- 4. copy

PREV=$(current_release)
if [ -e "$HOME_DIR/releases/$VERSION" ]; then
  [ "$FORCE" = 1 ] || die "$VERSION is installed already (--force to install it again)"
  [ "$PREV" != "$HOME_DIR/releases/$VERSION" ] || die "$VERSION is the current release: install another one or use --rollback"
  rm -rf "$HOME_DIR/releases/$VERSION"
fi
DEST="$HOME_DIR/releases/$VERSION"
say "copy to $DEST"
cp -a "$SRC" "$DEST.tmp"
rm -rf "$DEST.tmp/var"
if [ "$ROOT" = 1 ]; then
  # read only for the service
  chown -R root:root "$DEST.tmp"
  chmod -R go-w,o-rwx "$DEST.tmp"
  chgrp -R "$SVC_USER" "$DEST.tmp"
  chmod -R g+rX "$DEST.tmp"
fi
mv "$DEST.tmp" "$DEST"
chmod 755 "$DEST/app.tcl" "$DEST/deploy/"*.sh "$DEST/deploy/swarm-adm" "$DEST"/bin/*.tcl

# ---- 5. dump

if [ -n "$PREV" ] && [ "$BACKUP" = 1 ]; then
  if command -v mysqldump >/dev/null; then
    dump="$DATA_DIR/backups/$(env_value DB_NAME)-$(date +%Y%m%d%H%M%S)-before-$VERSION.sql.gz"
    say "dump: $dump"
    # the password by the environment, not by the arguments (ps shows them)
    MYSQL_PWD=$(env_value DB_PASSWORD) mysqldump --single-transaction --routines \
      -h "$(env_value DB_HOST)" -P "$(env_value DB_PORT)" -u "$(env_value DB_USER)" \
      "$(env_value DB_NAME)" | gzip > "$dump.tmp" || { rm -f "$dump.tmp"; die "dump failed (--no-backup to skip it)"; }
    mv "$dump.tmp" "$dump"
    chmod 600 "$dump"
    [ "$ROOT" = 1 ] && chown "$SVC_USER":"$SVC_USER" "$dump"
    ls -1t "$DATA_DIR"/backups/*.sql.gz 2>/dev/null | tail -n +11 | xargs -r rm -f
  else
    warn "mysqldump not found: migrating without a dump"
  fi
fi

# ---- 6. migrations

say "migrations"
if ! release_cmd "$DEST" migrate; then
  echo "error: the migrations of $VERSION failed; the current release was not changed." >&2
  [ -n "$PREV" ] && echo "       A migration may have been applied in part: see 'swarm-adm migrate status' and the dump." >&2
  exit 1
fi

# ---- 7. switch and start

switch_to "$DEST"
SWITCHED=1
if [ "$ROOT" = 1 ]; then
  install -m 755 "$DEST/deploy/swarm-adm" "$BIN_DIR/swarm-adm.tmp"
  sed -i -e "s|\${SWARM_ADM_HOME:-/opt/swarm-adm}|\${SWARM_ADM_HOME:-$HOME_DIR}|" \
         -e "s|\${SWARM_ADM_ETC:-/etc/swarm-adm}|\${SWARM_ADM_ETC:-$ETC_DIR}|" \
         -e "s|\${SWARM_ADM_DATA:-/var/lib/swarm-adm}|\${SWARM_ADM_DATA:-$DATA_DIR}|" \
         -e "s|\${SWARM_ADM_USER:-swarm-adm}|\${SWARM_ADM_USER:-$SVC_USER}|" "$BIN_DIR/swarm-adm.tmp"
  mv "$BIN_DIR/swarm-adm.tmp" "$BIN_DIR/swarm-adm"
fi

if [ "$SYSTEMD" = 1 ]; then
  sed -e "s|@HOME@|$HOME_DIR|g" -e "s|@USER@|$SVC_USER|g" -e "s|@TCLSH@|$TCLSH|g" \
      -e "s|@ETC@|$ETC_DIR|g" -e "s|@DATA@|$DATA_DIR|g" "$DEST/deploy/swarm-adm.service" > "$UNIT.tmp"
  mv "$UNIT.tmp" "$UNIT"
  say "service: restart"
  restart_service
  if ! wait_health; then
    journalctl -u swarm-adm -n 30 --no-pager >&2 || true
    if [ -n "$PREV" ]; then
      echo "error: $VERSION does not answer at $(health_url): back to $(basename "$PREV")" >&2
      switch_to "$PREV"
      restart_service
      wait_health || echo "error: $(basename "$PREV") does not answer either" >&2
      echo "       the migrations of $VERSION stay; the dump of before them is in $DATA_DIR/backups" >&2
    else
      echo "error: the service does not answer at $(health_url): journalctl -u swarm-adm" >&2
    fi
    exit 1
  fi
  say "running at $(health_url | sed 's:/healthcheck$::')"
else
  say "installed (no systemd). To run it:"
  echo "  cd $HOME_DIR/current && set -a && . $ENV_FILE && set +a && HOME=$DATA_DIR $TCLSH ./app.tcl prod"
fi

# ---- 8. old releases

cur=$(current_release)
releases | head -n -"$KEEP" | while read -r d; do
  [ "$d" = "$cur" ] || [ "$d" = "$PREV" ] || { say "removing old release $(basename "$d")"; rm -rf "$d"; }
done

if [ -z "$PREV" ]; then
  echo
  echo "First install. Next steps:"
  echo "  sudo swarm-adm user add admin@example.com -roles admin   # user of the SPA (asks the password)"
  echo "  sudo swarm-adm user add cloud4s -roles cli               # user of the cloud4s CLI"
  echo "  sudo swarm-adm aws-check -project <codebuild project>    # access to the AWS"
  echo "  sudo swarm-adm import -json <dump of codebuild-app>      # apps of the codebuild-app (-dry-run first)"
fi
exit 0
