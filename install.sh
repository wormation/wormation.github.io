#!/bin/sh
# Start a private, single-user Wormation stack with Docker Compose.
#
#   curl -fsSL https://wormation.com/install.sh | sh
#
# Settings live in ~/.wormation/quickstart, data in a Docker volume. Running
# this again keeps both. It never upgrades, resets or removes an installation.
# The script arrives on stdin, so nothing here may read from it.
#
# "check && check || fail" is intended throughout: fail always exits.
# shellcheck disable=SC2015,SC2329

set -u

REPOSITORY=https://github.com/wormation/wormation
IMAGES=ghcr.io/wormation/wormation
DOCS=https://docs.wormation.com/wormation/latest/setup/install-docker.html
FIRST_VERSION=v0.64.0 # first release with a Compose checksum
PROJECT=wormation-quickstart
VOLUME=${PROJECT}_pgdata
ASSET=compose.production.yml
DEFAULT_PORT=8000
WAIT_SECONDS=300 # the first start applies all database migrations

STEP=
STAGE=
LOCK=
KEPT=
DIR=

# --- Output: progress and errors on stderr, the final summary on stdout ------

setup_output() {
  BOLD='' TEAL='' GREEN='' YELLOW='' RED='' RESET=''
  O_BOLD='' O_TEAL='' O_RESET=''
  OK='[ok]' ARROW='->' O_ARROW='->' DOT='/'
  color=yes
  if [ -n "${NO_COLOR:-}" ] || [ "${TERM:-dumb}" = dumb ]; then color=no; fi
  utf8=no
  case ${LC_ALL:-${LC_CTYPE:-${LANG:-}}} in
    *[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*) [ "${TERM:-dumb}" = dumb ] || utf8=yes ;;
  esac
  esc=$(printf '\033')
  if [ -t 2 ]; then
    if [ "$color" = yes ]; then
      BOLD="${esc}[1m" TEAL="${esc}[36m" GREEN="${esc}[32m"
      YELLOW="${esc}[33m" RED="${esc}[31m" RESET="${esc}[0m"
    fi
    if [ "$utf8" = yes ]; then OK='✓' ARROW='→' DOT='·'; fi
  fi
  if [ -t 1 ]; then
    if [ "$color" = yes ]; then O_BOLD="${esc}[1m" O_TEAL="${esc}[36m" O_RESET="${esc}[0m"; fi
    if [ "$utf8" = yes ]; then O_ARROW='→'; fi
  fi
}

say() { printf '%s\n' "$*" >&3; }
done_step() { say "  ${GREEN}${OK}${RESET}  ${TEAL}$1/4${RESET}  $2"; }
working() { say "       ${ARROW} $*"; }
warn() { say "  ${YELLOW}Warning:${RESET} $*"; }

# fail MESSAGE [REMEDY...]
fail() {
  say ''
  say "${RED}Error${RESET}${STEP:+ in step $STEP}: $1"
  shift
  for line in "$@"; do say "  $line"; done
  if [ -n "$KEPT" ]; then
    say "  Your settings and data remain in place ($DIR)."
  else
    say '  No Wormation installation was created or changed.'
  fi
  exit 1
}

usage() {
  cat <<'HELP'
Start a private Wormation stack on this computer with Docker Compose.

Usage:
  curl -fsSL https://wormation.com/install.sh | sh
  curl -fsSL https://wormation.com/install.sh | sh -s -- [options]
  sh install.sh [options]

Options:
  --version vX.Y.Z  Install this stable release instead of the latest one
  --port PORT       Local port of the Admin UI, 1024-65535 (default 8000)
  --help            Show this help

Settings are stored in ~/.wormation/quickstart. Run the command again to resume
or check an installation. It does not upgrade or reset an existing one.
HELP
}

# --- Small helpers -----------------------------------------------------------

have() { command -v "$1" >/dev/null 2>&1; }

sha256() { # reads stdin
  if have sha256sum; then sha256sum; else shasum -a 256; fi | cut -c 1-64
}

valid_version() {
  case $1 in *[!v0-9.]*) return 1 ;; esac
  printf '%s\n' "$1" | grep -Eqx 'v(0|[1-9][0-9]{0,5})(\.(0|[1-9][0-9]{0,5})){2}'
}

valid_port() {
  case $1 in '' | *[!0-9]* | 0* | ??????*) return 1 ;; esac
  [ "$1" -ge 1024 ] && [ "$1" -le 65535 ]
}

older_than() { # older_than vA.B.C vX.Y.Z
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) if (x[i] + 0 != y[i] + 0) exit !(x[i] + 0 < y[i] + 0)
    exit 1
  }'
}

exists() { [ -e "$1" ] || [ -L "$1" ]; }

# A real path of the expected type that belongs to this user and that nobody
# else can write to. A link could redirect secrets or let others replace them.
safe_path() { # safe_path d|f PATH
  [ ! -L "$2" ] && [ "-$1" = "-$(path_type "$2")" ] || return 1
  [ -n "$(find "$2" -prune -user "$(id -u)" ! -perm -020 ! -perm -002 2>/dev/null)" ]
}

path_type() {
  if [ -d "$1" ]; then echo d; elif [ -f "$1" ]; then echo f; else echo other; fi
}

cleanup() {
  trap '' INT TERM HUP
  if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
  if [ -n "$LOCK" ]; then rm -rf "$LOCK"; fi
  # Only succeeds if this run created the directory and left nothing in it.
  if [ -n "${ROOT_CREATED:-}" ]; then rmdir "$ROOT" 2>/dev/null; fi
}

interrupted() {
  say ''
  say "Interrupted${STEP:+ in step $STEP}. Run the same command again to continue."
  if [ -n "$KEPT" ]; then say "  Your settings and data remain in place ($DIR)."; fi
  exit 130
}

# --- Step 1: check the host ---------------------------------------------------

parse_options() {
  REQUESTED_VERSION='' REQUESTED_PORT=''
  while [ $# -gt 0 ]; do
    case $1 in
      --help | -h) usage; exit 0 ;;
      --version | --port)
        [ $# -ge 2 ] || fail "$1 needs a value." 'Run with --help for the options.'
        if [ "$1" = --version ]; then
          [ -z "$REQUESTED_VERSION" ] || fail '--version was given more than once.'
          valid_version "$2" || fail '--version must be a stable release such as v1.2.3.'
          REQUESTED_VERSION=$2
        else
          [ -z "$REQUESTED_PORT" ] || fail '--port was given more than once.'
          valid_port "$2" || fail '--port must be a number from 1024 to 65535.'
          REQUESTED_PORT=$2
        fi
        shift 2
        ;;
      *) fail "Unknown option: $1" 'Run with --help for the options.' ;;
    esac
  done
  if [ -n "$REQUESTED_VERSION" ] && older_than "$REQUESTED_VERSION" "$FIRST_VERSION"; then
    fail "This installer supports $FIRST_VERSION and later." "For older releases see $DOCS"
  fi
}

check_platform() {
  WSL=no
  machine=$(uname -m)
  case $machine in
    x86_64 | amd64) CPU=x86-64 ;;
    arm64 | aarch64) CPU=arm64 ;;
    *) CPU=$machine ;;
  esac
  case $(uname -s) in
    Darwin) HOST=macOS ;;
    Linux)
      HOST=Linux
      release=$(uname -r)
      case $release in
        *WSL2* | *microsoft-standard*) WSL=yes HOST='WSL 2' ;;
        *[Mm]icrosoft*) WSL=1 HOST='WSL 1' ;;
      esac
      ;;
    MINGW* | MSYS* | CYGWIN*) HOST=Windows ;;
    *) HOST=$(uname -s) ;;
  esac
  say "${BOLD}Wormation${RESET}  ${TEAL}/${RESET}  Local setup  ($HOST $DOT $CPU)"
  say ''
  case $HOST in
    Windows) fail 'This shell runs on Windows itself.' \
      'Install a WSL 2 distribution (wsl --install) and Docker Desktop, open the' \
      'distribution, for example Ubuntu, and run the command there.' ;;
    'WSL 1') fail 'WSL 1 cannot run the Linux containers.' \
      'In PowerShell run: wsl --set-version <distribution> 2' \
      'Then enable it in Docker Desktop: Settings > Resources > WSL integration.' ;;
    macOS | Linux | 'WSL 2') ;;
    *) fail "$HOST is not supported." 'Use macOS, Linux or Windows 11 with WSL 2.' ;;
  esac
  case $CPU in x86-64 | arm64) ;; *) fail "The CPU type $CPU is not supported." 'Use an x86-64 or ARM64 computer.' ;; esac
  if [ "$WSL" = yes ] && [ "$CPU" != x86-64 ]; then
    fail 'Windows on ARM is not supported.' "See $DOCS"
  fi
}

check_tools() {
  have docker || case $HOST in
    macOS) fail 'Docker is not installed.' 'Install and start Docker Desktop: https://docs.docker.com/desktop/setup/install/mac-install/' ;;
    'WSL 2') fail 'Docker is not available in this WSL distribution.' \
      'Start Docker Desktop, open Settings > Resources > WSL integration and' \
      'enable this distribution. Then open a new terminal.' ;;
    *) fail 'Docker is not installed.' 'Install Docker Engine with Compose: https://docs.docker.com/engine/install/' ;;
  esac
  missing=
  for tool in curl openssl awk sed grep find mktemp cut tail sort id; do
    have "$tool" || missing="$missing $tool"
  done
  have sha256sum || have shasum || missing="$missing sha256sum"
  [ -z "$missing" ] || fail "Required tools are missing:$missing" 'Install them with your package manager and try again.'
  if [ "$HOST" = Linux ]; then
    case $(command -v docker) in
      /snap/*) fail 'Docker from Snap cannot read hidden folders in your home directory.' \
        'Install Docker Engine from https://docs.docker.com/engine/install/' ;;
    esac
  fi
}

# Exported variables win over .env and would silently change the stack.
check_environment() {
  found=$(awk 'BEGIN { for (name in ENVIRON)
    if (name ~ /^(POSTGRES_|WORMATION_)/ ||
        name ~ /^COMPOSE_(FILE|PROJECT_NAME|PROFILES|ENV_FILES|DISABLE_ENV_FILE|PATH_SEPARATOR|PROJECT_DIRECTORY)$/)
      print name }' | sort | tr '\n' ' ')
  [ -z "$found" ] || fail 'Your shell exports settings that would override this installation.' \
    "Run this first, then try again: unset ${found% }"
}

check_docker() {
  endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null) ||
    fail 'The active Docker context cannot be read.' 'Check it with: docker context ls'
  case $endpoint in
    unix://*) ;;
    *) fail 'Docker points to another computer or a network address.' \
      'Unset DOCKER_HOST or switch to a local engine: docker context use default' ;;
  esac
  if ! server=$(docker version --format '{{.Server.Os}}/{{.Server.Arch}}' 2>&1); then
    case $server in
      *'permission denied'*) fail 'You may not access the Docker engine.' \
        'Add your user to the docker group, sign out and in again:' \
        "https://docs.docker.com/engine/install/linux-postinstall/" ;;
    esac
    case $HOST in
      macOS) fail 'Docker is not running.' 'Start Docker Desktop, wait until it is ready and try again.' ;;
      'WSL 2') fail 'Docker is not running or not connected to this distribution.' \
        'Start Docker Desktop and check Settings > Resources > WSL integration.' ;;
      *) fail 'Docker is not running.' 'Start it, for example with: sudo systemctl start docker' ;;
    esac
  fi
  case $server in
    linux/amd64 | linux/arm64) ;;
    windows/*) fail 'Docker runs Windows containers.' 'Switch Docker Desktop to Linux containers.' ;;
    *) fail "The Docker engine platform $server is not supported." 'Use a Linux engine on x86-64 or ARM64.' ;;
  esac
  if [ -n "${DOCKER_DEFAULT_PLATFORM:-}" ] && [ "$DOCKER_DEFAULT_PLATFORM" != "$server" ]; then
    fail "DOCKER_DEFAULT_PLATFORM does not match your engine ($server)." 'Run: unset DOCKER_DEFAULT_PLATFORM'
  fi
  docker compose version >/dev/null 2>&1 ||
    fail 'Docker Compose v2 is missing.' 'Install the plugin: https://docs.docker.com/compose/install/'
  options=$(docker compose up --help 2>/dev/null)
  case $options in
    *--wait-timeout*) ;;
    *) fail 'This Docker Compose version is too old.' 'Update Docker Desktop or the Compose plugin.' ;;
  esac
}

# --- Managed installation -----------------------------------------------------

compose() {
  docker compose --project-name "$PROJECT" --project-directory "$DIR" \
    --env-file "$DIR/.env" -f "$DIR/compose.yaml" "$@"
}

state() { sed -n "s/^$1=//p" "$DIR/install.state"; }

write_state() { # write_state DIRECTORY PHASE
  printf 'format=1\nversion=%s\nport=%s\ncompose_sha256=%s\nsettings_sha256=%s\nphase=%s\n' \
    "$VERSION" "$PORT" "$COMPOSE_SHA" "$SETTINGS_SHA" "$2" > "$1/install.state.new" &&
    mv -f "$1/install.state.new" "$1/install.state"
}

record() { # record PHASE
  PHASE=$1
  write_state "$DIR" "$1" || fail 'The installation state cannot be saved.' 'Check free disk space and try again.'
}

# Settings that must not change behind the installer's back. The port has its
# own check. Other settings, such as disabling first setup, are yours to edit.
settings_sha() {
  grep -E '^[[:space:]]*(export[[:space:]]+)?(COMPOSE_|POSTGRES_|WORMATION_CREDENTIALS_|WORMATION_OIDC_KEY_DIRECTORY|WORMATION_HTTP_BIND)' "$1" | sha256
}

env_port() { sed -n 's/^WORMATION_HTTP_PORT=//p' "$DIR/.env"; }

write_port() {
  sed "s/^WORMATION_HTTP_PORT=.*/WORMATION_HTTP_PORT=$PORT/" "$DIR/.env" > "$DIR/.env.new" &&
    mv -f "$DIR/.env.new" "$DIR/.env" || fail 'The port cannot be saved.' 'Check free disk space and try again.'
}

lock() {
  case ${HOME:-} in
    /*) ;;
    *) fail 'HOME is not set to an absolute path.' 'Set HOME to your home directory and try again.' ;;
  esac
  home=$(cd "$HOME" 2>/dev/null && pwd -P) || fail 'Your home directory does not exist.' 'Check the HOME variable.'
  ROOT=$home/.wormation
  DIR=$ROOT/quickstart
  if ! exists "$ROOT"; then
    mkdir "$ROOT" 2>/dev/null && ROOT_CREATED=yes
  fi
  safe_path d "$ROOT" ||
    fail "$ROOT is not a private folder of your user." 'It must not be a link or writable by others. Check it with: ls -ld ~/.wormation'
  if ! mkdir "$ROOT/quickstart.lock" 2>/dev/null; then
    ROOT_CREATED=
    fail 'Another installer is running, or an earlier one was stopped abruptly.' \
      'If no installer is running: rm -r ~/.wormation/quickstart.lock'
  fi
  LOCK=$ROOT/quickstart.lock
  STAGE=$(mktemp -d "$ROOT/.quickstart.XXXXXX") || fail 'No temporary folder can be created.' 'Check free disk space.'
}

containers() { docker ps -a --filter "label=com.docker.compose.project=$PROJECT" "$@"; }

have_volume() { docker volume inspect "$VOLUME" >/dev/null 2>&1; }

# Nothing with our project name may exist before this installation started it.
refuse_foreign_resources() {
  names=$(containers --format '{{.Names}}') || fail 'Docker containers cannot be listed.' 'Check: docker ps'
  [ -z "$names" ] || fail "Containers of another \"$PROJECT\" installation exist." \
    'They may belong to another user or a removed folder. Check:' \
    "docker ps -a --filter label=com.docker.compose.project=$PROJECT"
  if have_volume; then
    fail "The database volume $VOLUME exists, but its settings are missing." \
      'Restore ~/.wormation/quickstart from your backup to use this data.' \
      'This installer never deletes a volume.'
  fi
  if docker network inspect "${PROJECT}_default" >/dev/null 2>&1; then
    fail "The Docker network ${PROJECT}_default already exists." "Check it with: docker network inspect ${PROJECT}_default"
  fi
}

# Containers left by this folder are fine, those of any other folder are not.
refuse_foreign_containers() {
  containers --format '{{.Label "com.docker.compose.project.working_dir"}}' > "$STAGE/owners" ||
    fail 'Docker containers cannot be listed.' 'Check: docker ps'
  while IFS= read -r owner; do
    resolved=$(cd "$owner" 2>/dev/null && pwd -P)
    [ "$resolved" = "$DIR" ] || fail "Containers of another \"$PROJECT\" installation exist." \
      "Check: docker ps -a --filter label=com.docker.compose.project=$PROJECT"
  done < "$STAGE/owners"
}

load_installation() {
  KEPT=yes
  safe_path d "$DIR" || fail "$DIR is not a private folder of your user." 'Check it with: ls -ld ~/.wormation/quickstart'
  restore='Restore the folder from your backup, or manage it directly with docker compose.'
  for file in install.state compose.yaml .env; do
    exists "$DIR/$file" || fail "$DIR/$file is missing." "$restore"
    safe_path f "$DIR/$file" || fail "$DIR/$file is not a private file of your user." "$restore"
  done
  safe_path d "$DIR/oidc" || fail "$DIR/oidc is missing or not a private folder." "$restore"
  for file in compose.override.yaml compose.override.yml docker-compose.override.yml docker-compose.override.yaml; do
    ! exists "$DIR/$file" || fail "$file changes this installation." 'Manage it directly with docker compose, or move the file away.'
  done

  VERSION=$(state version) PORT=$(state port) PHASE=$(state phase)
  COMPOSE_SHA=$(state compose_sha256) SETTINGS_SHA=$(state settings_sha256)
  case $PHASE in prepared | starting | initialized | ready) known=yes ;; *) known=no ;; esac
  if [ "$(state format)" != 1 ] || [ $known = no ] || ! valid_version "$VERSION" || ! valid_port "$PORT"; then
    fail "$DIR/install.state is damaged or from a newer installer." "$restore"
  fi
  [ "$(sha256 < "$DIR/compose.yaml")" = "$COMPOSE_SHA" ] ||
    fail 'compose.yaml was changed since the installation.' "$restore"
  [ "$(settings_sha "$DIR/.env")" = "$SETTINGS_SHA" ] ||
    fail 'The database, key or network settings in .env were changed or are missing.' "$restore"
  if [ -n "$REQUESTED_VERSION" ] && [ "$REQUESTED_VERSION" != "$VERSION" ]; then
    fail "$VERSION is already installed. This command does not change versions." "To upgrade, follow $DOCS#_upgrade_to_a_new_release"
  fi
  if [ -n "$REQUESTED_PORT" ] && [ "$REQUESTED_PORT" != "$PORT" ]; then
    [ "$PHASE" != ready ] || fail "This installation already uses port $PORT." 'Run the command without --port.'
    PORT=$REQUESTED_PORT
    record "$PHASE"
  fi
  if [ "$(env_port)" != "$PORT" ]; then
    [ "$PHASE" != ready ] || fail 'WORMATION_HTTP_PORT in .env was changed.' "Set it back to $PORT, or manage the stack directly with docker compose."
    write_port
  fi

  if [ "$PHASE" = prepared ]; then
    refuse_foreign_resources
  else
    refuse_foreign_containers
    # An earlier run may have stopped before it could record the new database.
    if [ "$PHASE" = starting ] && have_volume; then record initialized; fi
    case $PHASE in
      initialized | ready) have_volume || fail "The database volume $VOLUME is missing." \
        'Your flows and accounts were stored there. Restore it from a backup:' \
        'https://docs.wormation.com/wormation/latest/setup/backup-restore.html' ;;
    esac
  fi
}

# Any answer means that another program listens. Docker makes the final check.
check_port() {
  if [ -n "$KEPT" ] && [ -n "$(compose ps --status running -q admin-ui 2>/dev/null)" ]; then return; fi
  curl -q -s --noproxy '*' --max-time 3 -o /dev/null "http://127.0.0.1:$PORT/"
  [ $? -eq 7 ] || port_in_use
}

port_in_use() {
  if [ "${PHASE:-}" = ready ]; then
    fail "Port $PORT is in use." 'Stop the other service and try again.'
  fi
  other=8001
  if [ "$PORT" -ge 8001 ] && [ "$PORT" -lt 65535 ]; then other=$((PORT + 1)); fi
  fail "Port $PORT is in use." "Stop the other service or retry with --port $other." \
    "Example: curl -fsSL https://wormation.com/install.sh | sh -s -- --port $other"
}

# --- Step 2: fetch one release --------------------------------------------------

https() { curl -fsS --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 15 --max-time 120 "$@"; }

resolve_version() {
  VERSION=$REQUESTED_VERSION
  [ -z "$VERSION" ] || return 0
  # GitHub redirects this page to the tag. Unlike its API, it has no low rate limit.
  location=$(https -o /dev/null -w '%{redirect_url}' "$REPOSITORY/releases/latest" 2>/dev/null) ||
    fail 'The latest release cannot be found.' 'Check your connection to github.com and try again.'
  VERSION=${location#"$REPOSITORY/releases/tag/"}
  valid_version "$VERSION" || fail 'GitHub did not report a stable release.' 'Try again later or choose one with --version vX.Y.Z.'
  ! older_than "$VERSION" "$FIRST_VERSION" ||
    fail "The latest release $VERSION does not support this installer yet." "It needs $FIRST_VERSION or later. See $DOCS"
}

download() { # download NAME
  https --proto-redir '=https' -L -o "$STAGE/$1" "$REPOSITORY/releases/download/$VERSION/$1" 2>/dev/null
  code=$?
  [ $code -ne 22 ] || fail "Release $VERSION has no file $1." "Check $REPOSITORY/releases"
  [ $code -eq 0 ] || fail "The download of $1 failed." 'Check your connection to github.com and try again.'
}

fetch_release() {
  resolve_version
  working "Downloading the Compose file for $VERSION"
  download "$ASSET"
  download "$ASSET.sha256"
  [ "$(awk 'END { print NR }' "$STAGE/$ASSET.sha256")" = 1 ] &&
    grep -Eqx '[0-9a-f]{64}  compose\.production\.yml' "$STAGE/$ASSET.sha256" ||
    fail "The checksum file of $VERSION is not valid." 'Try again. If this persists, report it on GitHub.'
  COMPOSE_SHA=$(cut -c 1-64 "$STAGE/$ASSET.sha256")
  [ "$(sha256 < "$STAGE/$ASSET")" = "$COMPOSE_SHA" ] ||
    fail "The Compose file does not match the checksum of $VERSION." 'Try again. If this persists, report it on GitHub.'

  mkdir "$STAGE/new" "$STAGE/new/oidc" && mv "$STAGE/$ASSET" "$STAGE/new/compose.yaml" ||
    fail 'The release files cannot be saved.' 'Check free disk space and try again.'
  staged_compose config --images > "$STAGE/images" 2>/dev/null ||
    fail "Docker Compose cannot read the file of $VERSION." 'Update Docker Desktop or the Compose plugin.'
  actual=$(grep -v '^postgres:[0-9][0-9.]*$' "$STAGE/images" | sort)
  expected=$(printf '%s\n' "$IMAGES-admin-ui:$VERSION" "$IMAGES-server:$VERSION" "$IMAGES-worker:$VERSION")
  [ "$actual" = "$expected" ] ||
    fail "The Compose file does not use the images of $VERSION." 'Report this on GitHub.'
}

# Reads the new Compose file without any real setting.
staged_compose() {
  POSTGRES_PASSWORD=unused docker compose --project-name "$PROJECT" --project-directory "$STAGE/new" \
    --env-file /dev/null -f "$STAGE/new/compose.yaml" "$@"
}

# --- Step 3: private settings ----------------------------------------------------

pull_images() { # pull_images COMPOSE_FUNCTION
  working 'Downloading container images. This can take several minutes.'
  number=0
  for service in postgres server worker admin-ui; do
    number=$((number + 1))
    working "Image $number of 4: $service"
    if ! "$1" pull --quiet "$service" > "$STAGE/log" 2>&1; then
      show_log
      fail "The $service image cannot be downloaded." 'Check your connection to ghcr.io and docker.io, and free disk space. Then try again.'
    fi
  done
}

create_settings() {
  password=$(openssl rand -hex 32) && printf '%s\n' "$password" | grep -Eqx '[0-9a-f]{64}' ||
    fail 'No database password can be generated.' 'Check: openssl rand -hex 32'
  # The worker writes the key inside its own container, so the host's user IDs
  # and file sharing do not matter. No log driver may keep a copy.
  # shellcheck disable=SC2016
  keys=$(docker run --rm --pull never --network none --log-driver none --entrypoint sh "$IMAGES-worker:$VERSION" -ec '
    file=$(mktemp -d)/key
    wormation-worker credentials keygen --private-key-file "$file"
    cat "$file"' 2>/dev/null) || fail 'The worker image cannot create credential keys.' 'Check that Docker can start containers: docker run --rm hello-world'
  public=$(printf '%s\n' "$keys" | sed -n 1p)
  private=$(printf '%s\n' "$keys" | sed -n 2p)
  for key in "$public" "$private"; do
    printf '%s\n' "$key" | grep -Eqx '[0-9a-f]{64}' || fail 'The worker image returned an unexpected key.' 'Report this on GitHub.'
  done
  cat > "$STAGE/new/.env" <<SETTINGS || fail 'The settings cannot be saved.' 'Check free disk space and try again.'
# Created by the Wormation installer. Keep this file private and back it up
# separately from the database: it holds the only copy of the private key.
COMPOSE_PROJECT_NAME=$PROJECT
POSTGRES_USER=wormation
POSTGRES_DB=wormation
POSTGRES_PASSWORD=$password
WORMATION_CREDENTIALS_PUBLIC_KEY=$public
WORMATION_CREDENTIALS_PRIVATE_KEY=$private
WORMATION_OIDC_KEY_DIRECTORY=./oidc
WORMATION_HTTP_BIND=127.0.0.1
WORMATION_HTTP_PORT=$PORT
WORMATION_BOOTSTRAP_ADMIN_EMAIL=
WORMATION_BOOTSTRAP_ADMIN_PASSWORD=
# Set to false before you allow access from other computers.
WORMATION_ALLOW_FIRST_ADMIN_SETUP=true
SETTINGS
  unset password private keys key
  # The server's own user reads this empty folder through the mount.
  chmod 755 "$STAGE/new/oidc" && chmod 600 "$STAGE/new/.env" &&
    SETTINGS_SHA=$(settings_sha "$STAGE/new/.env") && write_state "$STAGE/new" prepared &&
    ! exists "$DIR" && mv "$STAGE/new" "$DIR" ||
    fail 'The settings cannot be saved.' 'Check free disk space and try again.'
  PHASE=prepared KEPT=yes
}

# --- Step 4: start and verify -----------------------------------------------------

# Last lines of a Docker message, without any line that repeats a secret.
show_log() {
  if [ -f "$DIR/.env" ]; then secrets=$DIR/.env; else secrets=/dev/null; fi
  awk -v secrets="$secrets" 'BEGIN {
      while ((getline line < secrets) > 0)
        if (line ~ /^(POSTGRES_PASSWORD|WORMATION_CREDENTIALS_PRIVATE_KEY)=./) { sub(/^[^=]*=/, "", line); hide[line] }
    }
    { for (value in hide) if (index($0, value)) next; print "       | " $0 }' "$STAGE/log" | tail -n 5 >&3
}

fail_start() {
  fail "$1" 'Check the services and their logs:' \
    'cd ~/.wormation/quickstart && docker compose ps -a' \
    'docker compose logs --tail 50 server worker postgres' \
    'Then run the installer again to resume.'
}

worker_state() {
  id=$(compose ps -a -q worker 2>/dev/null) && [ -n "$id" ] &&
    docker inspect --format '{{.State.Status}} {{.State.StartedAt}}' "$id" 2>/dev/null
}

start_stack() {
  if [ "$PHASE" = prepared ]; then record starting; fi
  if [ "$PHASE" != ready ]; then
    warn 'Until you create the administrator, anyone who can open the'
    say '  address on this computer could claim the installation.'
  fi
  working "Starting the services. This can take up to $((WAIT_SECONDS / 60)) minutes."
  compose up -d --wait --wait-timeout "$WAIT_SECONDS" > "$STAGE/log" 2>&1
  result=$?
  if [ "$PHASE" = starting ] && have_volume; then record initialized; fi
  if [ $result -ne 0 ]; then
    if grep -Eiq 'port is already allocated|address already in use|ports are not available' "$STAGE/log"; then port_in_use; fi
    show_log
    fail_start "The services did not become ready."
  fi

  # The worker has no health check: it must stay up instead of restarting.
  before=$(worker_state)
  sleep 3
  after=$(worker_state)
  case $after in running\ *) ;; *) fail_start 'The worker is not running.' ;; esac
  [ "$before" = "$after" ] || fail_start 'The worker keeps restarting.'

  [ "$(compose port admin-ui 80 2>/dev/null)" = "127.0.0.1:$PORT" ] ||
    fail_start "The Admin UI is not published on 127.0.0.1:$PORT only."
  attempt=0
  until curl -q -fs --noproxy '*' --max-time 5 -o /dev/null "http://127.0.0.1:$PORT/"; do
    attempt=$((attempt + 1))
    [ $attempt -lt 15 ] || fail_start "The Admin UI does not answer on port $PORT."
    sleep 1
  done
}

summary() { # summary FIRST_RUN
  printf '\n%s\n' "${O_BOLD}Ready${O_RESET}  ${O_ARROW}  ${O_TEAL}http://127.0.0.1:$PORT${O_RESET}"
  if [ "$1" = yes ]; then
    printf '%s\n' 'Open the link now and select Create administrator.' 'Keep this address private until you sign in.'
  else
    printf '%s\n' 'Open the link and select Create administrator or sign in.'
  fi
  if [ "$WSL" = yes ]; then printf '%s\n' 'The link also works in your Windows browser.'; fi
  cat <<'COMMANDS'

  Stop    cd ~/.wormation/quickstart && docker compose stop
  Start   cd ~/.wormation/quickstart && docker compose up -d --wait
  Back up ~/.wormation/quickstart/.env. It holds the key to your credentials.
COMMANDS
}

main() {
  umask 077
  exec 3>&2 # errors stay visible while a command's own stderr is redirected
  setup_output
  parse_options "$@"
  trap cleanup EXIT
  trap interrupted INT TERM HUP

  STEP=1/4
  check_platform
  check_tools
  check_environment
  check_docker
  lock
  first=yes
  if exists "$DIR"; then
    load_installation
    case $PHASE in initialized | ready) first=no ;; esac
  else
    PHASE='' PORT=${REQUESTED_PORT:-$DEFAULT_PORT}
    refuse_foreign_resources
  fi
  check_port
  done_step 1 'Docker and Compose ready'

  STEP=2/4
  if [ -n "$KEPT" ]; then
    done_step 2 "Kept the installed release $VERSION"
    STEP=3/4
    compose config --images > "$STAGE/images" 2>/dev/null || fail 'Docker Compose cannot read the installed settings.' 'Check: cd ~/.wormation/quickstart && docker compose config --quiet'
    while IFS= read -r image; do
      if ! docker image inspect "$image" >/dev/null 2>&1; then pull_images compose; break; fi
    done < "$STAGE/images"
    done_step 3 'Kept your settings and keys'
  else
    fetch_release
    done_step 2 "Verified Compose file for $VERSION"
    STEP=3/4
    pull_images staged_compose
    create_settings
    done_step 3 'Created private settings in ~/.wormation/quickstart'
  fi

  STEP=4/4
  start_stack
  if [ "$PHASE" != ready ]; then record ready; fi
  done_step 4 'Started PostgreSQL, server, worker and Admin UI'
  summary "$first"
}

# Nothing runs before this block, and an incomplete download cannot parse it.
{
  main "$@" </dev/null
  exit
}
