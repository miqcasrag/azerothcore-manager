#!/usr/bin/env bash

set -o pipefail

# ============================================================
# azerothcore-manager.sh
#
# A single-file tool for running an AzerothCore WotLK
# server with Playerbots on Docker, organized into seven sections:
#   server    start/stop/restart, status/logs, backup/restore, configure
#   modules   optional modules + Playerbots/AH Bot config
#   sleep     idle-pause monitor + instant-wake proxy
#   backup    scheduled automatic backups + rclone remote copy
#   account   accounts: create, list, search, username, password, GM level
#   network   realmlist address configuration
#   setup     install, update, rebuild and uninstall AzerothCore
#
# Everything lives in this one file, name-spaced into sections to
# avoid collisions (see the section markers below), sharing one
# copy of the common helper functions (colours,
# header/success/error/warning/info, pause/confirm, check_core,
# check_docker, compose, get_db_password, etc.) that each section
# uses.
#
# Usage:
#   ./azerothcore-manager.sh                     interactive top-level menu
#   ./azerothcore-manager.sh server  [args...]   -> the server section's own commands
#   ./azerothcore-manager.sh modules [args...]   -> the modules section's own commands
#   ./azerothcore-manager.sh sleep   [args...]   -> the sleep section's own commands
#   ./azerothcore-manager.sh backup  [args...]   -> the backup section's own commands
#   ./azerothcore-manager.sh account [args...]   -> the account section's own commands
#   ./azerothcore-manager.sh network [args...]   -> the network section's own commands
#   ./azerothcore-manager.sh setup   [args...]   -> the setup section's own commands
#
# Each section takes its own subcommands -- e.g.:
#   ./azerothcore-manager.sh sleep enable
#   ./azerothcore-manager.sh backup run --quiet
#   ./azerothcore-manager.sh account create Someone
#   ./azerothcore-manager.sh network show
# ============================================================

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# The script file itself (symlinks resolved) and the arguments it was
# started with -- used by the self-update to swap the file and re-open it.
SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
SCRIPT_ARGS=("$@")
CORE_DIR="$SCRIPT_DIR/azerothcore-wotlk"

# ============================================================
# Colours
# ============================================================

if [[ -t 1 ]]; then
    RESET="\033[0m"
    BOLD="\033[1m"
    DIM="\033[2m"
    GREEN="\033[32m"
    RED="\033[31m"
    YELLOW="\033[33m"
    CYAN="\033[36m"
else
    RESET=""
    BOLD=""
    DIM=""
    GREEN=""
    RED=""
    YELLOW=""
    CYAN=""
fi

# ============================================================
# Shared helpers (one copy, used by every section)
# ============================================================

clear_screen() {
    clear 2>/dev/null || true
}

header() {
    clear_screen

    echo
    echo -e "${BOLD}${1:-AzerothCore Server}${RESET}"
    echo "────────────────────────────────────────"
    echo
}

success() { echo -e "${GREEN}✓${RESET} $1"; }

error()   { echo -e "${RED}✗${RESET} $1"; }

warning() { echo -e "${YELLOW}!${RESET} $1"; }

info()    { echo -e "${CYAN}›${RESET} $1"; }

pause() {
    echo
    read -r -p "Press Enter to continue..."
}

confirm() {
    local answer
    read -r -p "$1 [y/N]: " answer
    [[ "$answer" =~ ^[Yy]$ ]]
}

check_core() {

    if [[ ! -d "$CORE_DIR" ]]; then
        error "AzerothCore is not installed."
        return 1
    fi

    if [[ ! -d "$CORE_DIR/.git" ]]; then
        error "AzerothCore directory is not a Git repository."
        return 1
    fi

    if [[ ! -f "$CORE_DIR/docker-compose.yml" ]]; then
        error "docker-compose.yml not found."
        return 1
    fi

    return 0
}

check_docker() {

    if ! command -v docker >/dev/null 2>&1; then
        error "Docker is not installed."
        return 1
    fi

    if ! docker info >/dev/null 2>&1; then

        if docker info 2>&1 | grep -qi "permission denied"; then

            error "Docker is installed, but this user can't talk to it."
            info "Fix it once (then Docker works without sudo):"
            echo
            echo "  sudo usermod -aG docker \$USER"
            echo "  newgrp docker   # or just log out and back in"
            echo

        else

            error "The Docker daemon isn't running or isn't reachable."
            info "Try: sudo systemctl start docker"

        fi

        return 1

    fi

    if ! docker compose version >/dev/null 2>&1; then
        error "Docker Compose is not installed."
        return 1
    fi

    return 0
}

env_get_value() {
    # $1 = key. Prints its value from the core's .env, or nothing.
    [[ -f "$CORE_DIR/.env" ]] || return 0
    grep -E "^$1=" "$CORE_DIR/.env" 2>/dev/null | tail -n1 | cut -d= -f2-
}

env_set_value() {
    # $1 = key, $2 = value (no | or newlines). Replaces or appends.
    local env="$CORE_DIR/.env"
    touch "$env"
    if grep -qE "^$1=" "$env"; then
        sed -i "s|^$1=.*\$|$1=$2|" "$env"
    else
        echo "$1=$2" >> "$env"
    fi
}

env_db_password() {
    # The root password the compose file gives the database: the one
    # in .env, or AzerothCore's built-in default.
    local pw
    pw="$(env_get_value DOCKER_DB_ROOT_PASSWORD)"
    echo "${pw:-password}"
}

sql_clean() {
    # Strips ' and \ so a value can't break out of a SQL string.
    local v="${1//\'/}"
    echo "${v//\\/}"
}

sleep_mark_activity() {
    # Resets the AutoSleep idle timer (used when the server is
    # (re)started so it isn't paused mid-startup).
    date +%s > "$SCRIPT_DIR/.sleep-last-activity" 2>/dev/null || true
    rm -f "$SCRIPT_DIR/.sleep-since" "$SCRIPT_DIR/.sleep-ollama-stopped" 2>/dev/null || true
}

compose() {

    (
        cd "$CORE_DIR" || exit 1
        docker compose "$@"
    )
}

get_db_password() {

    compose exec -T \
        ac-database \
        printenv MYSQL_ROOT_PASSWORD \
        2>/dev/null
}

# ============================================================
# Linux distribution
#
# Three families are supported, derivatives included through
# ID_LIKE: Debian (Ubuntu, Mint, Pop!_OS, Raspberry Pi OS...),
# Fedora (RHEL, Rocky, Alma, CentOS...) and Arch (Manjaro,
# EndeavourOS...). OS_RELEASE_FILE is only there for testing.
# ============================================================

OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
APT_UPDATED=0

os_release_value() {
    # $1 = key (ID, ID_LIKE, VERSION_CODENAME...). Prints its value.
    [[ -r "$OS_RELEASE_FILE" ]] || return 0
    ( . "$OS_RELEASE_FILE" 2>/dev/null; eval "printf '%s' \"\${$1:-}\"" )
}

distro_family() {

    # Prints debian / fedora / arch, or unknown.

    local word
    for word in $(os_release_value ID) $(os_release_value ID_LIKE); do
        case "$word" in
            debian|ubuntu|raspbian)        echo "debian"; return ;;
            fedora|rhel|centos)            echo "fedora"; return ;;
            arch|archlinux)                echo "arch";   return ;;
        esac
    done

    echo "unknown"
}

# ============================================================
# sudo
#
# sudo is asked for only right before an operation that needs it,
# always saying what for, and once per operation: the first
# ensure_sudo_cached of an operation asks, the rest find the
# password cached and stay silent. Unattended runs (systemd units,
# "backup run --quiet", the AutoSleep monitor and proxy) never call
# it: they must not sit waiting for a password.
# ============================================================

ensure_sudo_cached() {

    # $1 = what needs it, e.g. "Enabling AutoBackup (installing its
    # systemd timer)". Returns 1 when sudo can't be had, so the caller
    # stops before changing anything.

    local reason="$1"

    [[ "$EUID" -eq 0 ]] && return 0

    if ! command -v sudo >/dev/null 2>&1; then
        error "$reason needs administrator rights, but sudo is not installed."
        case "$(distro_family)" in
            fedora|arch)
                info "As root: install sudo, then add your user to the wheel group:"
                echo "    usermod -aG wheel ${USER:-$(whoami)}"
                ;;
            *)
                info "As root: install sudo (apt install sudo), then add your user to the sudo group:"
                echo "    usermod -aG sudo ${USER:-$(whoami)}"
                ;;
        esac
        info "Log out and back in, then try again."
        return 1
    fi

    sudo -n true 2>/dev/null && return 0

    info "$reason needs administrator rights (sudo)."

    if ! sudo -v; then
        error "No administrator rights (sudo) -- cancelled, nothing was changed."
        return 1
    fi

    return 0
}

pkg_name() {
    # $1 = package name as on Debian -> the name on this distro.
    case "$(distro_family):$1" in
        arch:python3)     echo "python" ;;
        fedora:iproute2)  echo "iproute" ;;
        *)                echo "$1" ;;
    esac
}

pkg_hint() {

    # $@ = packages (Debian names). Prints the command to install
    # them here, for messages.

    local -a names=()
    local p
    for p in "$@"; do names+=("$(pkg_name "$p")"); done

    case "$(distro_family)" in
        fedora) echo "sudo dnf install ${names[*]}" ;;
        arch)   echo "sudo pacman -S ${names[*]}" ;;
        debian) echo "sudo apt install ${names[*]}" ;;
        *)      echo "install the package: ${names[*]}" ;;
    esac
}

pkg_install() {

    # $@ = packages (Debian names). Installs them with this distro's
    # package manager.

    local -a names=()
    local p
    for p in "$@"; do names+=("$(pkg_name "$p")"); done

    if [[ "$(distro_family)" != "unknown" ]]; then
        ensure_sudo_cached "Installing ${names[*]}" || return 1
    fi

    case "$(distro_family)" in
        debian)
            if [[ "$APT_UPDATED" -eq 0 ]]; then
                sudo apt-get update || return 1
                APT_UPDATED=1
            fi
            sudo apt-get install -y "${names[@]}"
            ;;
        fedora)
            sudo dnf install -y "${names[@]}"
            ;;
        arch)
            # No -y: syncing only the package list without upgrading
            # is a partial upgrade, which Arch doesn't support.
            sudo pacman -S --needed --noconfirm "${names[@]}" || {
                info "If a package wasn't found, update the system first (sudo pacman -Syu) and retry."
                return 1
            }
            ;;
        *)
            error "Unsupported distribution -- install these yourself: ${names[*]}"
            return 1
            ;;
    esac
}

# ============================================================
# Firewall (firewalld / ufw)
#
# Ports Docker publishes skip the host firewall, but a program
# running on the host itself -- the AutoSleep proxy -- does not.
# ============================================================

open_host_port() {

    # $1 = TCP port. Offers to open it when firewalld or ufw is on.

    local port="$1"

    if command -v firewall-cmd >/dev/null 2>&1 &&
       systemctl is-active --quiet firewalld 2>/dev/null; then

        ensure_sudo_cached "Checking port ${port}/tcp in firewalld" || return 0
        sudo firewall-cmd --quiet --query-port="${port}/tcp" 2>/dev/null && return 0

        warning "firewalld is on and port ${port}/tcp is closed: players couldn't connect."
        confirm "Open ${port}/tcp in firewalld?" || return 0

        if sudo firewall-cmd --quiet --permanent --add-port="${port}/tcp" &&
           sudo firewall-cmd --quiet --reload; then
            success "Port ${port}/tcp opened in firewalld."
        else
            error "Could not open it. Run: sudo firewall-cmd --permanent --add-port=${port}/tcp && sudo firewall-cmd --reload"
        fi
        return 0
    fi

    if command -v ufw >/dev/null 2>&1 &&
       systemctl is-active --quiet ufw 2>/dev/null &&
       ensure_sudo_cached "Checking port ${port}/tcp in ufw" &&
       sudo ufw status 2>/dev/null | grep -q "^Status: active"; then

        sudo ufw status 2>/dev/null | grep -qE "^${port}(/tcp)?[[:space:]]+ALLOW" && return 0

        warning "ufw is on and port ${port}/tcp isn't allowed: players couldn't connect."
        confirm "Allow ${port}/tcp in ufw?" || return 0

        if sudo ufw allow "${port}/tcp" >/dev/null; then
            success "Port ${port}/tcp allowed in ufw."
        else
            error "Could not allow it. Run: sudo ufw allow ${port}/tcp"
        fi
    fi

    return 0
}

# ============================================================
# SELinux (Fedora family)
#
# Docker CE from Docker's repository runs with SELinux support off,
# so nothing is needed there. When the daemon does enforce it
# (Fedora's own moby-engine, or "selinux-enabled": true), the
# containers can't read the server's folders unless they carry the
# container_file_t label.
# ============================================================

selinux_prepare_core_dir() {

    command -v getenforce >/dev/null 2>&1 || return 0
    [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]] || return 0
    docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q "selinux" || return 0

    stat -c '%C' "$CORE_DIR" 2>/dev/null | grep -q "container_file_t" && return 0

    ensure_sudo_cached "Labelling $CORE_DIR for SELinux (so the containers can use it)" || return 1

    info "SELinux: labelling $CORE_DIR so the containers can use it..."

    if command -v semanage >/dev/null 2>&1 &&
       sudo semanage fcontext -a -t container_file_t "${CORE_DIR}(/.*)?" 2>/dev/null; then
        sudo restorecon -R "$CORE_DIR" && { success "SELinux label set."; return 0; }
    fi

    # No semanage (or the rule exists): label in place. New files
    # inherit it from their folder.
    if sudo chcon -R -t container_file_t "$CORE_DIR"; then
        success "SELinux label set."
        return 0
    fi

    error "Could not set the SELinux label on $CORE_DIR."
    info "Run: sudo chcon -R -t container_file_t \"$CORE_DIR\""
    return 1
}

check_python() {

    if ! command -v python3 >/dev/null 2>&1; then
        error "python3 is required for this but not installed."
        echo
        echo "  $(pkg_hint python3)"
        echo
        return 1
    fi

    return 0
}

check_database_running() {

    if ! compose ps --status running --services 2>/dev/null | grep -qx "ac-database"; then
        error "ac-database is not running."
        info "Start the server first."
        return 1
    fi

    return 0
}

generate_srp6() {

    # $1 = username, $2 = password. Prints "<salt_hex> <verifier_hex>".
    # Implements AzerothCore's documented SRP6 verifier algorithm
    # (https://www.azerothcore.org/wiki/account#verifier):
    #   h1 = SHA1("USERNAME:PASSWORD")
    #   h2 = SHA1(salt || h1)          (salt, h1 as raw bytes)
    #   verifier = (g ^ h2) % N        (h2 as little-endian integer)
    # g and N are WoW's fixed SRP6 parameters.

    SRP_USER="$1" SRP_PASS="$2" python3 - << 'PY'
import hashlib
import os

username = os.environ["SRP_USER"].upper()
password = os.environ["SRP_PASS"].upper()

N = int("894B645E89E1535BBDAD5B8B290650530801B18EBFBF5E8FAB3C82872A3E9BB7", 16)
g = 7

salt = os.urandom(32)
h1 = hashlib.sha1(f"{username}:{password}".encode()).digest()
h2 = hashlib.sha1(salt + h1).digest()
h2_int = int.from_bytes(h2, byteorder="little")
verifier_int = pow(g, h2_int, N)
verifier = verifier_int.to_bytes(32, byteorder="little")

print(salt.hex(), verifier.hex())
PY
}

clean_module_sql_duplicates() {

    check_core || return 1

    [[ -d "$CORE_DIR/modules" ]] || return 0

    local module_dir
    local db
    local base
    local file
    local dest
    local cleaned=0

    for module_dir in "$CORE_DIR"/modules/*/; do

        [[ -d "$module_dir" ]] || continue

        for db in auth characters world; do

            for base in \
                "${module_dir}data/sql/${db}/base" \
                "${module_dir}sql/${db}/base"; do

                [[ -d "$base" ]] || continue

                for file in "$base"/*.sql; do

                    [[ -f "$file" ]] || continue

                    dest="$CORE_DIR/data/sql/custom/db_${db}/$(basename "$file")"

                    if [[ -f "$dest" ]]; then
                        rm -f -- "$dest"
                        cleaned=1
                    fi

                done

            done

        done

    done

    if [[ "$cleaned" -eq 1 ]]; then
        success "Removed custom/ SQL files that duplicate module-provided SQL."
        info "Modules are auto-imported by AzerothCore from their own directory."
    fi

    return 0
}

# ============================================================
# SECTION: server
# ============================================================

# ============================================================
# AzerothCore Server
# ============================================================

BACKUP_DIR="$SCRIPT_DIR/backups"

CORE_REPO="https://github.com/mod-playerbots/azerothcore-wotlk.git"
CORE_BRANCH="Playerbot"

PLAYERBOTS_REPO="https://github.com/mod-playerbots/mod-playerbots.git"
PLAYERBOTS_BRANCH="master"

DOCKER_UID="1000"
DOCKER_GID="1000"


# ============================================================
# UI
# ============================================================

















# ============================================================
# Docker
# ============================================================





is_container_paused() {

    local service="$1"

    compose ps \
        --status paused \
        --services 2>/dev/null |
    grep -qx "$service"
}

# ============================================================
# Core validation
# ============================================================



# ============================================================
# Timezone
# ============================================================

get_timezone() {

    local timezone=""

    if command -v timedatectl >/dev/null 2>&1; then

        timezone="$(
            timedatectl show \
                --value \
                --property=Timezone \
                2>/dev/null
        )"

    fi

    if [[ -z "$timezone" ]] && [[ -f /etc/timezone ]]; then
        timezone="$(cat /etc/timezone)"
    fi

    [[ -z "$timezone" ]] && timezone="UTC"

    echo "$timezone"
}

configure_timezone() {

    local timezone

    timezone="$(get_timezone)"

    touch "$CORE_DIR/.env"

    if grep -q '^TZ=' "$CORE_DIR/.env"; then

        sed -i \
            "s|^TZ=.*$|TZ=$timezone|" \
            "$CORE_DIR/.env"

    else

        echo "TZ=$timezone" >> "$CORE_DIR/.env"

    fi

    success "Timezone: $timezone"
}

# ============================================================
# Directories
# ============================================================

prepare_directories() {

    check_core || return 1

    mkdir -p \
        "$CORE_DIR/data/sql/custom/db_auth" \
        "$CORE_DIR/data/sql/custom/db_characters" \
        "$CORE_DIR/data/sql/custom/db_world" \
        "$CORE_DIR/data/sql/custom/db_playerbots" \
        "$CORE_DIR/env/dist/etc/modules" \
        "$CORE_DIR/env/dist/logs" \
        "$CORE_DIR/volumes/database" \
        "$CORE_DIR/volumes/client-data" \
        "$BACKUP_DIR"

    # volumes/ isn't in AzerothCore's .gitignore: keep git from seeing
    # it as local changes (that would block Setup > Update).
    if [[ -d "$CORE_DIR/.git/info" ]] && ! grep -qx '/volumes/' "$CORE_DIR/.git/info/exclude" 2>/dev/null; then
        echo '/volumes/' >> "$CORE_DIR/.git/info/exclude"
    fi

    success "Directories ready."
}

configure_database_env() {

    # The database and SOAP ports are published on 127.0.0.1 only (the
    # script reaches the database through docker, never that port).
    # Values already in .env are kept.

    [[ -n "$(env_get_value DOCKER_DB_EXTERNAL_PORT)" ]] || env_set_value DOCKER_DB_EXTERNAL_PORT "127.0.0.1:3306"
    [[ -n "$(env_get_value DOCKER_SOAP_EXTERNAL_PORT)" ]] || env_set_value DOCKER_SOAP_EXTERNAL_PORT "127.0.0.1:7878"

    chmod 600 "$CORE_DIR/.env" 2>/dev/null

    success "Database ports 3306/7878 published on 127.0.0.1 only."

}

# ============================================================
# Permissions
#
# Docker AzerothCore containers use UID:GID 1000:1000.
#
# IMPORTANT:
# Run chown from INSIDE azerothcore-wotlk.
# ============================================================

fix_permissions() {

    check_core || return 1

    # volumes/database is left alone: it belongs to the MySQL user
    # inside ac-database, and changing it under a running database
    # breaks it. volumes/ollama belongs to ac-ollama (root) the same way.

    # Nothing to change: no sudo.
    local wrong
    if wrong="$(cd "$CORE_DIR" && find . \( -path ./volumes/database -o -path ./volumes/ollama \) -prune -o \
            \( ! -uid "$DOCKER_UID" -o ! -gid "$DOCKER_GID" \) -print -quit 2>/dev/null)" &&
       [[ -z "$wrong" ]]; then
        success "Permissions OK: ${DOCKER_UID}:${DOCKER_GID}"
        return 0
    fi

    ensure_sudo_cached "Fixing file ownership in $CORE_DIR for Docker" || return 1

    info "Fixing AzerothCore permissions..."
    echo

    (
        cd "$CORE_DIR" || exit 1

        sudo chown "${DOCKER_UID}:${DOCKER_GID}" . &&
        sudo find . -mindepth 1 \( -path ./volumes/database -o -path ./volumes/ollama \) -prune -o \
            -exec chown -h "${DOCKER_UID}:${DOCKER_GID}" {} +
    )

    local result=$?

    if [[ "$result" -eq 0 ]]; then
        success "Permissions fixed: ${DOCKER_UID}:${DOCKER_GID}"
    else
        error "Failed to fix permissions."
    fi

    return "$result"
}

# ============================================================
# Playerbots module
# ============================================================

get_playerbots_dir() {
    echo "$CORE_DIR/modules/mod-playerbots"
}

check_playerbots_module() {

    local module

    module="$(get_playerbots_dir)"

    if [[ ! -d "$module" ]]; then
        error "mod-playerbots is not installed."
        return 1
    fi

    if [[ ! -d "$module/.git" ]]; then
        error "mod-playerbots is not a Git repository."
        return 1
    fi

    return 0
}

# ============================================================
# Playerbots SQL discovery
#
# Current mod-playerbots layout:
#
# data/sql/playerbots/base/
#
# This is the SQL used by the Playerbots database.
# ============================================================

get_playerbots_sql_dir() {

    local module

    module="$(get_playerbots_dir)"

    if [[ -d "$module/data/sql/playerbots/base" ]]; then
        echo "$module/data/sql/playerbots/base"
        return 0
    fi

    return 1
}

check_playerbots_sql() {

    local sql_dir

    sql_dir="$(get_playerbots_sql_dir 2>/dev/null || true)"

    if [[ -z "$sql_dir" ]]; then

        error "Playerbots database SQL directory not found."
        echo
        echo "Expected:"
        echo
        echo "  $CORE_DIR/modules/mod-playerbots/data/sql/playerbots/base/"
        echo

        return 1
    fi

    local count

    count="$(
        find "$sql_dir" \
            -maxdepth 1 \
            -type f \
            -name '*.sql' \
            2>/dev/null |
        wc -l
    )"

    if [[ "$count" -eq 0 ]]; then
        error "Playerbots SQL directory is empty."
        return 1
    fi

    success "Playerbots SQL found: $count files."

    return 0
}

# ============================================================
# Module SQL duplicate cleanup
#
# AzerothCore's dbimport already auto-discovers and applies
# module SQL directly from each module's own directory:
#
#   modules/<name>/data/sql/<db>/base   (current layout)
#   modules/<name>/sql/<db>/base        (legacy layout)
#
# It is NOT necessary, and actively harmful, to also copy
# those files into data/sql/custom/db_<db>/, because dbimport
# orders/keys updates by filename only, regardless of which
# directory they come from. The same filename existing in both
# the module dir AND custom/ triggers:
#
#   "Duplicate filename ... occurred. Because updates are
#    ordered by their filenames, every name needs to be
#    unique!"
#
# This function cleans up any such duplicates for EVERY module
# directory found under modules/ (Playerbots, plus anything
# installed there by the Modules section), since the same bug can hit
# any module that follows this layout. It only removes a custom/
# file when a module directory provides a file with the exact
# same name, so genuine custom SQL you placed yourself is left
# untouched -- unlike a blanket "wipe custom/" approach.
# ============================================================



# ============================================================
# Playerbots SQL for standard AC databases
#
# Kept as a thin wrapper (same name/interface used throughout
# the script) around the generic duplicate cleanup above, so
# every existing call site keeps working unchanged.
# ============================================================

install_playerbots_standard_sql() {

    check_core || return 1
    check_playerbots_module || return 1

    clean_module_sql_duplicates

    return 0
}

# ============================================================
# Playerbots database
# ============================================================



wait_for_database() {

    local password
    local tries=0

    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        error "Could not read MYSQL_ROOT_PASSWORD."
        return 1
    fi

    info "Waiting for database..."

    while true; do

        if compose exec -T \
            ac-database \
            mysql \
            -uroot \
            -p"$password" \
            -e "SELECT 1;" \
            >/dev/null 2>&1; then

            success "Database is ready."
            return 0

        fi

        sleep 2

        tries=$((tries + 1))

        if [[ "$tries" -ge 60 ]]; then
            error "Database did not become ready in time."
            return 1
        fi

    done
}


database_has_tables() {

    local database="$1"
    local password

    password="$(get_db_password)"

    [[ -z "$password" ]] && return 1

    local count

    count="$(
        compose exec -T \
            ac-database \
            mysql \
            -uroot \
            -p"$password" \
            -Nse \
            "SELECT COUNT(*) FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA='$database';" \
            2>/dev/null
    )"

    [[ "$count" =~ ^[0-9]+$ ]] || return 1

    (( count > 0 ))
}

create_playerbots_database() {

    check_core || return 1
    check_docker || return 1

    local password

    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        error "Could not read database root password."
        return 1
    fi

    info "Ensuring acore_playerbots exists..."

    if ! compose exec -T \
        ac-database \
        mysql \
        -uroot \
        -p"$password" \
        -e "CREATE DATABASE IF NOT EXISTS acore_playerbots CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"; then

        error "Failed to create acore_playerbots."
        return 1
    fi

    success "acore_playerbots database exists."

    return 0
}

# ============================================================
# Direct Playerbots database import
#
# This is the important fallback/fix.
#
# The worldserver expects:
#
# /azerothcore/modules/mod-playerbots/data/sql/playerbots/base/
#
# If the Docker auto-updater does not see that directory,
# we populate acore_playerbots ourselves BEFORE starting
# ac-worldserver.
# ============================================================

import_playerbots_database() {

    check_core || return 1
    check_docker || return 1
    check_playerbots_module || return 1
    check_playerbots_sql || return 1

    create_playerbots_database || return 1
    wait_for_database || return 1

    local sql_dir
    sql_dir="$(get_playerbots_sql_dir)"

    local password
    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        error "Could not read database password."
        return 1
    fi

    # --------------------------------------------------------
    # If the database already has tables, do not destroy it.
    # The AzerothCore updater can handle future updates.
    # --------------------------------------------------------

    if database_has_tables "acore_playerbots"; then

        success "acore_playerbots already contains tables."
        return 0

    fi

    echo
    warning "acore_playerbots is empty."
    info "Importing Playerbots base SQL..."
    echo

    local count=0
    local file
    local filename

    # --------------------------------------------------------
    # Import every base SQL file in deterministic order.
    # --------------------------------------------------------

    while IFS= read -r file; do

        [[ -f "$file" ]] || continue

        filename="$(basename "$file")"

        printf "  %-55s " "$filename"

        if compose exec -T \
            ac-database \
            mysql \
            -uroot \
            -p"$password" \
            acore_playerbots \
            < "$file" \
            >/dev/null 2>&1; then

            echo -e "${GREEN}OK${RESET}"
            count=$((count + 1))

        else

            echo -e "${RED}FAILED${RESET}"
            echo
            error "Playerbots SQL import failed:"
            echo "  $file"
            echo

            return 1

        fi

    done < <(
        find "$sql_dir" \
            -maxdepth 1 \
            -type f \
            -name '*.sql' \
            -print |
        sort
    )

    echo

    if [[ "$count" -eq 0 ]]; then
        error "No Playerbots SQL files were imported."
        return 1
    fi

    if ! database_has_tables "acore_playerbots"; then
        error "acore_playerbots is still empty after import."
        return 1
    fi

    success "Playerbots database populated: $count SQL files."

    return 0
}

prepare_playerbots_database() {

    check_core || return 1
    check_docker || return 1

    create_playerbots_database || return 1

    # The direct import is deliberately done before worldserver.
    import_playerbots_database || return 1

    return 0
}

# ============================================================
# Playerbots configuration
# ============================================================

update_conf_from_dist() {

    # $1 = fresh .conf.dist, $2 = existing .conf to update.
    #
    # Rebuilds the .conf using the fresh .conf.dist as the
    # structural base -- its layout, comments, option order, and
    # any new options the repo added all come through -- then
    # walks every key the .dist defines and, wherever the admin's
    # existing .conf also has that key, puts the admin's current
    # value in place of the .dist's default. A key the repo removed
    # is simply absent from the result; a key the repo added keeps
    # the .dist's default, ready to tune. A backup of the previous
    # .conf is kept alongside it as .conf.bak before the rewrite.
    #
    # Done with awk on purpose: config values can hold any text
    # (prompt templates with | & \ and quotes), and awk prints
    # them back verbatim, whereas a sed substitution would choke
    # on or mangle them. The result is written into the existing
    # file (not moved over it) so its permissions/owner survive.
    #
    # Known limitation: if a key was renamed upstream (not just
    # added/removed), its old value isn't carried over to the new
    # name automatically -- there's no reliable way to detect
    # "X became Y" from the files alone. Check the changelog after
    # an update that changes many keys, just in case.

    local dist_file="$1"
    local conf_file="$2"

    [[ -f "$dist_file" ]] || return 1

    if [[ ! -f "$conf_file" ]]; then
        cp "$dist_file" "$conf_file"
        echo 0
        return 0
    fi

    cp -f "$conf_file" "${conf_file}.bak"

    local tmp_file count_file
    tmp_file="$(mktemp)"
    count_file="$(mktemp)"

    awk -v count_file="$count_file" '
        NR == FNR {
            if ($0 ~ /^[A-Za-z0-9_.]+[[:space:]]*=/) {
                key = $0
                sub(/[[:space:]]*=.*/, "", key)
                val = $0
                sub(/^[A-Za-z0-9_.]+[[:space:]]*=[[:space:]]*/, "", val)
                old[key] = val
                # mod-playerbots renamed AiPlayerbot.* to Playerbots.*
                # (Oct 2026): carry the old values over to the new names.
                if (key ~ /^AiPlayerbot\./) {
                    nk = key
                    sub(/^AiPlayerbot\./, "Playerbots.", nk)
                    ren[nk] = val
                }
            }
            next
        }
        {
            if ($0 ~ /^[A-Za-z0-9_.]+[[:space:]]*=/) {
                key = $0
                sub(/[[:space:]]*=.*/, "", key)
                if (key in old) {
                    print key " = " old[key]
                    restored++
                    next
                }
                if (key in ren) {
                    print key " = " ren[key]
                    restored++
                    next
                }
            }
            print
        }
        END { print restored + 0 > count_file }
    ' "$conf_file" "$dist_file" > "$tmp_file"

    cat "$tmp_file" > "$conf_file"
    cat "$count_file"

    rm -f "$tmp_file" "$count_file"

    report_conf_key_changes "${conf_file}.bak" "$dist_file" "$conf_file" >&2

    return 0
}

report_conf_key_changes() {

    # $1 = previous .conf (the .bak), $2 = fresh .conf.dist,
    # $3 = .conf name (for display). Informational only: lists the
    # keys the update added and the ones it dropped, so a renamed
    # key (one gone + one new) is easy to spot. Names only, capped
    # so long files don't flood the screen.

    local old_file="$1" dist_file="$2" conf_file="$3"
    local limit=10 line kind key
    local -a added=() removed=()

    while IFS= read -r line; do
        kind="${line%% *}"
        key="${line#* }"
        if [[ "$kind" == "+" ]]; then
            added+=("$key")
        else
            removed+=("$key")
        fi
    done < <(
        awk '
            NR == FNR {
                if ($0 ~ /^[A-Za-z0-9_.]+[[:space:]]*=/) {
                    k = $0; sub(/[[:space:]]*=.*/, "", k)
                    sub(/^AiPlayerbot\./, "Playerbots.", k)
                    if (!(k in a)) { a[k] = 1; ao[++an] = k }
                }
                next
            }
            {
                if ($0 ~ /^[A-Za-z0-9_.]+[[:space:]]*=/) {
                    k = $0; sub(/[[:space:]]*=.*/, "", k)
                    if (!(k in b)) { b[k] = 1; bo[++bn] = k }
                }
            }
            END {
                for (i = 1; i <= bn; i++) if (!(bo[i] in a)) print "+ " bo[i]
                for (i = 1; i <= an; i++) if (!(ao[i] in b)) print "- " ao[i]
            }
        ' "$old_file" "$dist_file"
    )

    [[ ${#added[@]} -eq 0 && ${#removed[@]} -eq 0 ]] && return 0

    local name i n
    name="$(basename "$conf_file")"

    if [[ ${#added[@]} -gt 0 ]]; then
        info "$name: ${#added[@]} new option(s) (default value kept):"
        n=${#added[@]}
        for ((i = 0; i < n && i < limit; i++)); do
            echo "      + ${added[$i]}"
        done
        [[ $n -gt $limit ]] && echo "      ... and $((n - limit)) more"
    fi

    if [[ ${#removed[@]} -gt 0 ]]; then
        warning "$name: ${#removed[@]} option(s) no longer in the repo (dropped):"
        n=${#removed[@]}
        for ((i = 0; i < n && i < limit; i++)); do
            echo "      - ${removed[$i]}"
        done
        [[ $n -gt $limit ]] && echo "      ... and $((n - limit)) more"
    fi

    if [[ ${#added[@]} -gt 0 && ${#removed[@]} -gt 0 ]]; then
        info "A dropped option plus a new one with a similar name may be a rename --"
        info "if so, copy the old value over. Previous file: $(basename "$old_file")"
    fi

    return 0
}

playerbots_prefix() {

    # $1 = a playerbots.conf (or .dist). mod-playerbots renamed every
    # setting from AiPlayerbot.* to Playerbots.* (October 2026), and a
    # current build IGNORES old-prefix keys. So what counts is the
    # installed module's own template: its prefix is the one that
    # works. Only without a template does the file itself decide.

    local conf="$1" dist
    dist="$(playerbots_module_dist)"
    [[ -n "$dist" ]] || dist="$conf"

    if grep -qE '^AiPlayerbot\.' "$dist" 2>/dev/null &&
       ! grep -qE '^Playerbots\.' "$dist" 2>/dev/null; then
        echo "AiPlayerbot"
    else
        echo "Playerbots"
    fi
}

playerbots_module_dist() {
    # The installed mod-playerbots' template, if there is one.
    local f
    for f in "$CORE_DIR/modules/mod-playerbots/conf/playerbots.conf.dist" \
             "$CORE_DIR/env/dist/etc/modules/playerbots.conf.dist"; do
        [[ -f "$f" ]] && { echo "$f"; return; }
    done
}

playerbots_conf_outdated() {
    # $1 = playerbots.conf. True when the module uses Playerbots.* but
    # the file still has AiPlayerbot.* keys (which it ignores).
    [[ "$(playerbots_prefix "$1")" == "Playerbots" ]] &&
        grep -qE '^AiPlayerbot\.' "$1" 2>/dev/null
}

fix_playerbots_conf_prefix() {

    # $1 = playerbots.conf. Offers to rebuild it from the current
    # template, carrying the old AiPlayerbot.* values over to the new
    # Playerbots.* names (update_conf_from_dist does the mapping).

    local conf="$1" dist restored
    playerbots_conf_outdated "$conf" || return 0

    dist="$(playerbots_module_dist)"
    [[ -n "$dist" ]] || return 0

    echo
    warning "playerbots.conf still has old AiPlayerbot.* settings. This mod-playerbots"
    warning "uses Playerbots.* and IGNORES the old ones: they run on their defaults."

    if confirm "Rebuild playerbots.conf from the current template, keeping your values?"; then
        restored="$(update_conf_from_dist "$dist" "$conf")"
        success "playerbots.conf rebuilt ($restored value(s) kept; previous file: playerbots.conf.bak)."
    else
        info "Left as is. Setup > Update also rebuilds it."
    fi
}

prepare_playerbots_config() {

    check_core || return 1
    check_playerbots_module || return 1

    local config_dir="$CORE_DIR/env/dist/etc/modules"
    local source="$CORE_DIR/modules/mod-playerbots"

    mkdir -p "$config_dir"

    local dist_file=""

    if [[ -f "$source/conf/playerbots.conf.dist" ]]; then

        dist_file="$source/conf/playerbots.conf.dist"

    elif [[ -f "$source/playerbots.conf.dist" ]]; then

        dist_file="$source/playerbots.conf.dist"

    elif [[ -f "$source/etc/modules/playerbots.conf.dist" ]]; then

        dist_file="$source/etc/modules/playerbots.conf.dist"

    fi

    if [[ -z "$dist_file" ]]; then

        warning "playerbots.conf.dist not found."
        warning "The module may generate/use its configuration automatically."

        return 0
    fi

    cp -f \
        "$dist_file" \
        "$config_dir/playerbots.conf.dist"

    if [[ ! -f "$config_dir/playerbots.conf" ]]; then

        cp -f \
            "$dist_file" \
            "$config_dir/playerbots.conf"

        # Installed disabled by default -- the admin turns it on
        # deliberately (edit playerbots.conf: Playerbots.Enabled = 1)
        # once ready, instead of 500 random bots populating the
        # world right after the first start.
        local pb_prefix
        pb_prefix="$(playerbots_prefix "$config_dir/playerbots.conf")"

        sed -i \
            "s|^${pb_prefix}\.Enabled[[:space:]]*=.*\$|${pb_prefix}.Enabled = 0|" \
            "$config_dir/playerbots.conf"

        success "Playerbots configuration created (disabled by default)."
        info "Enable it in: $config_dir/playerbots.conf (${pb_prefix}.Enabled = 1)"

    else

        local restored
        restored="$(update_conf_from_dist "$dist_file" "$config_dir/playerbots.conf")"

        success "Playerbots configuration rebuilt from the updated template ($restored existing option(s) restored)."
        info "Previous version backed up to: $config_dir/playerbots.conf.bak"

    fi

    return 0
}

# ============================================================
# Docker Compose override (Playerbots)
#
# ac-worldserver needs the host "modules/" directory mounted
# inside the container at runtime so it can read the module's
# SQL/config/data files that are NOT baked into the compiled
# binary during "docker compose build":
#
#   services:
#     ac-worldserver:
#       volumes:
#         - ./modules:/azerothcore/modules:ro
#
# Docker Compose merges any docker-compose.override.yml placed
# next to docker-compose.yml automatically -- no extra flags
# needed. This is the official mod-playerbots setup step:
# https://github.com/mod-playerbots/mod-playerbots/wiki/Installation-Guide
# ============================================================

PLAYERBOTS_OVERRIDE_MARKER="# managed-by: azerothcore-manager.sh (playerbots modules mount + TZ)"

write_playerbots_docker_override() {

    check_core || return 1

    local override_file="$CORE_DIR/docker-compose.override.yml"
    local timezone

    timezone="$(get_timezone)"

    if [[ -f "$override_file" ]]; then

        if grep -q "azerothcore/modules" "$override_file" &&
           grep -q "TZ=" "$override_file" &&
           grep -q "volumes/database" "$override_file"; then
            return 0
        fi

        warning "docker-compose.override.yml already exists but is incomplete."
        echo
        echo "  $override_file"
        echo

        if ! grep -q "azerothcore/modules" "$override_file"; then

            warning "Add this manually under services > ac-worldserver > volumes:"
            echo
            echo "      - ./modules:/azerothcore/modules:ro"
            echo

        fi

        if ! grep -q "TZ=" "$override_file"; then

            warning "Add this manually under environment for ac-worldserver, ac-authserver and ac-database:"
            echo
            echo "      - TZ=$timezone"
            echo

        fi

        if ! grep -q "volumes/database" "$override_file"; then

            warning "Add this manually so the database and client data live under this"
            warning "folder instead of a Docker-managed volume elsewhere:"
            echo
            echo "  services:"
            echo "    ac-database:"
            echo "      volumes:"
            echo "        - ./volumes/database:/var/lib/mysql"
            echo "    ac-worldserver:"
            echo "      volumes:"
            echo "        - ./volumes/client-data:/azerothcore/env/dist/data/:ro"
            echo "    ac-client-data-init:"
            echo "      volumes:"
            echo "        - ./volumes/client-data:/azerothcore/env/dist/data"
            echo

        fi

        return 1

    fi

    cat > "$override_file" << EOF
$PLAYERBOTS_OVERRIDE_MARKER
services:
  ac-worldserver:
    volumes:
      - ./modules:/azerothcore/modules:ro
      - ./volumes/client-data:/azerothcore/env/dist/data/:ro
    environment:
      - TZ=$timezone
  ac-authserver:
    environment:
      - TZ=$timezone
  ac-database:
    volumes:
      - ./volumes/database:/var/lib/mysql
    environment:
      - TZ=$timezone
  ac-client-data-init:
    volumes:
      - ./volumes/client-data:/azerothcore/env/dist/data
EOF

    success "docker-compose.override.yml created (mounts modules/, sets TZ=$timezone,"
    info "and keeps the database + client data under this folder's volumes/)."

    return 0
}

# ============================================================
# Docker module visibility
# ============================================================

check_playerbots_docker_visibility() {

    check_core || return 1
    check_docker || return 1

    if [[ ! -d "$CORE_DIR/modules/mod-playerbots" ]]; then
        error "mod-playerbots does not exist on the host."
        return 1
    fi

    # Auto-create/repair the override before checking, so a
    # missing file never blocks the start on its own.
    write_playerbots_docker_override

    info "Checking Playerbots visibility inside Docker..."

    local result

    result="$(
        compose run \
            --rm \
            --no-deps \
            --entrypoint /bin/sh \
            ac-worldserver \
            -c 'test -d /azerothcore/modules/mod-playerbots/data/sql/playerbots/base && echo OK' \
            2>/dev/null
    )"

    if echo "$result" | grep -q "OK"; then

        success "Playerbots SQL is visible inside ac-worldserver."
        return 0

    fi

    echo
    error "Playerbots SQL is NOT visible inside ac-worldserver."
    echo

    warning "Docker must mount the host modules directory into:"
    echo
    echo "  /azerothcore/modules"
    echo

    warning "Your docker-compose.override.yml should contain:"
    echo
    echo "services:"
    echo "  ac-worldserver:"
    echo "    volumes:"
    echo "      - ./modules:/azerothcore/modules:ro"
    echo "    environment:"
    echo "      - TZ=$(get_timezone)"
    echo

    return 1
}

# ============================================================
# Build / Rebuild
# ============================================================

# ------------------------------------------------------------
# Module compatibility fixes
#
# Local fixes for known build breaks between a module and the
# current mod-playerbots. Applied right before every build (run_build)
# and undone before that module is updated, so "git pull --ff-only"
# still works. Each fix only acts when the break is really there:
# once the module's author catches up, it does nothing.
# ------------------------------------------------------------

CITY_LIFE_COMPAT_FILE="src/CityLifeQuesting.cpp"

# AzerothCore #28578 (in the Playerbot core since 2026-12-04) moved
# the spell cooldowns from Player (HasSpellCooldown,
# GetSpellCooldownDelay, ModifySpellCooldown...) to
# Unit::GetSpellHistory(). Modules not yet updated get the new calls.
# module|file, one per line.
SPELL_HISTORY_COMPAT_FILES="mod-ollama-chat|src/mod-ollama-chat_handler.cpp
mod-playerbots-city-life|src/CityLifeHumanBehavior.cpp
mod-individual-progression|src/vanillaScripts/instance_molten_core.cpp"

apply_spell_history_compat() {

    [[ -f "$CORE_DIR/src/server/game/Spells/SpellHistory.h" ]] || return 0

    local name rel f

    while IFS="|" read -r name rel; do

        f="$CORE_DIR/modules/$name/$rel"
        [[ -f "$f" ]] || continue
        grep -qE -- '->(HasSpellCooldown|GetSpellCooldownDelay|ModifySpellCooldown)\(' "$f" || continue

        sed -i -E \
            -e 's/if \(uint32 [A-Za-z_]+ = ([A-Za-z_][A-Za-z0-9_]*)->GetSpellCooldownDelay\(/if (\1->GetSpellHistory()->HasCooldown(/g' \
            -e 's/([A-Za-z_][A-Za-z0-9_]*)->HasSpellCooldown\(/\1->GetSpellHistory()->HasCooldown(/g' \
            -e 's/([A-Za-z_][A-Za-z0-9_]*)->ModifySpellCooldown\(/\1->GetSpellHistory()->ModifyCooldown(/g' \
            "$f"

        # Added after the file's last #include.
        if ! grep -q '#include "SpellHistory.h"' "$f"; then
            local last
            last="$(grep -n '^#include ' "$f" | tail -n1 | cut -d: -f1)"
            [[ -n "$last" ]] && sed -i "${last}a #include \"SpellHistory.h\"" "$f"
        fi

        info "$name: compatibility fix applied for the new spell cooldown API."

    done <<< "$SPELL_HISTORY_COMPAT_FILES"
}

apply_module_compat_patches() {

    apply_spell_history_compat

    # mod-playerbots-city-life: mod-playerbots moved IsQuestWorthDoing /
    # IsQuestCapableDoing out of NewRpgBaseAction into the
    # NewRpgHelpers namespace, now taking (bot, quest).
    local f="$CORE_DIR/modules/mod-playerbots-city-life/$CITY_LIFE_COMPAT_FILE"
    local h="$CORE_DIR/modules/mod-playerbots/src/Ai/World/Rpg/NewRpgHelpers.h"

    if [[ -f "$f" ]] && [[ -f "$h" ]] &&
       grep -q 'IsQuestWorthDoing(Player\* bot' "$h" &&
       grep -qE '(^|[^:A-Za-z_])IsQuestWorthDoing\(quest\)' "$f"; then

        sed -i -E \
            -e 's/(^|[^:A-Za-z_])IsQuestWorthDoing\(quest\)/\1NewRpgHelpers::IsQuestWorthDoing(bot, quest)/' \
            -e 's/(^|[^:A-Za-z_])IsQuestCapableDoing\(quest\)/\1NewRpgHelpers::IsQuestCapableDoing(bot, quest)/' \
            "$f"

        grep -q '#include "NewRpgHelpers.h"' "$f" ||
            sed -i 's/^#include "NewRpgBaseAction.h"$/#include "NewRpgBaseAction.h"\n#include "NewRpgHelpers.h"/' "$f"

        info "mod-playerbots-city-life: compatibility fix applied for the current mod-playerbots."
    fi
}

revert_module_compat_patches() {

    # $1 = module name. Puts back the files a fix touched.
    local d="$CORE_DIR/modules/$1" name rel
    local -a files=()

    [[ "$1" == "mod-playerbots-city-life" ]] && files+=("$CITY_LIFE_COMPAT_FILE")

    while IFS="|" read -r name rel; do
        [[ "$name" == "$1" ]] && files+=("$rel")
    done <<< "$SPELL_HISTORY_COMPAT_FILES"

    [[ -d "$d/.git" ]] || return 0

    for rel in "${files[@]}"; do
        if ! git -C "$d" diff --quiet -- "$rel" 2>/dev/null; then
            git -C "$d" checkout -- "$rel"
        fi
    done
}

run_build() {

    local operation="$1"

    apply_module_compat_patches

    local start_time
    local ticker_pid
    local result

    start_time="$(date +%s)"

    echo
    echo -e "${BOLD}${operation}${RESET}"
    echo "────────────────────────────────────────"
    echo

    (
        while true; do

            sleep 10

            local now
            local elapsed
            local minutes
            local seconds

            now="$(date +%s)"

            elapsed=$((now - start_time))

            minutes=$((elapsed / 60))
            seconds=$((elapsed % 60))

            echo -e \
                "${DIM}── ${CYAN}$(printf '%02d:%02d' "$minutes" "$seconds")${RESET}${DIM} elapsed ──${RESET}"

        done

    ) &

    ticker_pid=$!

    (
        cd "$CORE_DIR" || exit 1

        docker compose build
    )

    result=$?

    kill "$ticker_pid" 2>/dev/null
    wait "$ticker_pid" 2>/dev/null

    local end_time
    local total
    local total_minutes
    local total_seconds

    end_time="$(date +%s)"

    total=$((end_time - start_time))

    total_minutes=$((total / 60))
    total_seconds=$((total % 60))

    echo
    echo "────────────────────────────────────────"

    if [[ "$result" -eq 0 ]]; then
        success "$operation completed."
    else
        error "$operation failed."
    fi

    echo
    echo "Time: $(printf '%02d:%02d' "$total_minutes" "$total_seconds")"

    return "$result"
}


rebuild_server() {

    header

    check_core || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    echo "Rebuild"
    echo "────────────────────────────────────────"
    echo
    echo "Only the Docker images will be rebuilt."
    echo "Containers will NOT be started."
    echo

    if ! confirm "Continue?"; then
        return
    fi

    echo

    info "Synchronizing Playerbots SQL..."

    if ! install_playerbots_standard_sql; then
        error "Playerbots SQL preparation failed."
        pause
        return
    fi

    echo

    fix_permissions

    run_build "Rebuild"

    pause
}

# ============================================================
# ac-db-import status
# ============================================================

get_container_status() {

    local service="$1"

    compose ps -a \
        --format '{{.Service}}|{{.State}}|{{.Status}}' \
        2>/dev/null |
    grep "^${service}|" |
    head -n 1
}


wait_for_db_import() {

    local tries=0

    info "Waiting for database import..."

    while true; do

        local status

        status="$(get_container_status "ac-db-import")"

        if [[ -z "$status" ]]; then
            warning "ac-db-import is not present."
            return 0
        fi

        # Running
        if echo "$status" | grep -q '|running|'; then

            sleep 2

            tries=$((tries + 1))

            if [[ "$tries" -ge 180 ]]; then

                error "ac-db-import did not finish in time."
                echo

                compose logs --tail=100 ac-db-import

                return 1

            fi

            continue

        fi

        # Exited successfully
        if echo "$status" |
            grep -qE '\|exited\|.*\(0\)'; then

            success "ac-db-import completed."
            return 0

        fi

        # Failed
        if echo "$status" |
            grep -qE '\|exited\|.*\([1-9][0-9]*\)'; then

            error "ac-db-import failed."
            echo

            compose logs --tail=150 ac-db-import

            return 1

        fi

        sleep 2

        tries=$((tries + 1))

        if [[ "$tries" -ge 180 ]]; then

            error "Could not determine ac-db-import status."

            compose logs --tail=100 ac-db-import

            return 1

        fi

    done
}

# ============================================================
# Server startup
# ============================================================

start_server() {

    header

    check_core || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    echo "Start"
    echo "────────────────────────────────────────"
    echo

    # Paused by AutoSleep? Wake it first, and reset the idle timer so
    # it isn't put back to sleep in the middle of starting up.
    if is_container_paused "ac-worldserver" || is_container_paused "ac-authserver"; then
        compose unpause ac-worldserver ac-authserver >/dev/null 2>&1 || true
        compose unpause ac-llm-chatter-bridge >/dev/null 2>&1 || true
    fi
    sleep_mark_activity

    # Fedora family with SELinux enforced by Docker: label the folders
    # before the first container mounts them.
    selinux_prepare_core_dir

    # --------------------------------------------------------
    # Permissions
    # --------------------------------------------------------

    info "Checking Docker permissions..."

    if ! fix_permissions; then

        error "Could not fix permissions."
        pause
        return

    fi

    echo

    # --------------------------------------------------------
    # Playerbots module
    # --------------------------------------------------------

    if ! check_playerbots_module; then
        pause
        return
    fi

    # --------------------------------------------------------
    # Playerbots SQL
    # --------------------------------------------------------

    if ! check_playerbots_sql; then
        pause
        return
    fi

    echo

    info "Preparing Playerbots SQL for standard databases..."

    if ! install_playerbots_standard_sql; then

        error "Playerbots standard SQL preparation failed."
        pause
        return

    fi

    echo

    # --------------------------------------------------------
    # Playerbots config
    # --------------------------------------------------------

    info "Preparing Playerbots configuration..."

    if ! prepare_playerbots_config; then

        error "Playerbots configuration preparation failed."
        pause
        return

    fi

    echo

    # --------------------------------------------------------
    # Database
    # --------------------------------------------------------

    info "Starting database..."

    if ! compose up -d ac-database; then

        error "Failed to start ac-database."
        pause
        return

    fi

    echo

    if ! wait_for_database; then

        error "Database is not ready."
        pause
        return

    fi

    echo

    # --------------------------------------------------------
    # Official AC database import
    # --------------------------------------------------------

    # Safety net: no matter which flow got us here, make sure
    # custom/ doesn't contain a stale copy of any module's SQL
    # (Playerbots or otherwise), or dbimport aborts with
    # "Duplicate filename ... occurred".
    clean_module_sql_duplicates

    info "Starting AzerothCore database import..."

    if ! compose up -d ac-db-import; then

        error "Failed to start ac-db-import."
        pause
        return

    fi

    echo

    if ! wait_for_db_import; then

        echo
        warning "The database import failed."
        echo

        warning "Run:"
        echo
        echo "  cd \"$CORE_DIR\""
        echo "  docker compose logs ac-db-import"
        echo

        pause
        return

    fi

    echo

    # City Life's SQL couldn't go in when the module was installed
    # (database down or acore_world not created yet): do it now.
    if city_life_sql_pending; then
        install_city_life_sql "$CORE_DIR/modules/mod-playerbots-city-life"
        echo
    fi

    # --------------------------------------------------------
    # Playerbots database
    #
    # THIS MUST HAPPEN BEFORE WORLDserver.
    # --------------------------------------------------------

    info "Preparing acore_playerbots..."

    if ! prepare_playerbots_database; then

        error "Playerbots database preparation failed."
        echo

        warning "The worldserver will NOT be started."

        pause
        return

    fi

    echo

    # --------------------------------------------------------
    # Check Docker module visibility.
    #
    # This catches the exact:
    #
    # Directory "/azerothcore/modules/mod-playerbots/..."
    # not exist
    #
    # problem before worldserver is started.
    # --------------------------------------------------------

    if ! check_playerbots_docker_visibility; then

        error "Docker cannot see the Playerbots SQL directory."
        echo
        warning "The worldserver will NOT be started."

        pause
        return

    fi

    echo

    # --------------------------------------------------------
    # Start remaining services
    # --------------------------------------------------------

    info "Starting AzerothCore..."

    if ! compose up -d \
        ac-client-data-init \
        ac-authserver \
        ac-worldserver; then

        error "Docker Compose failed."
        pause
        return

    fi

    start_ollama_container
    start_llm_chatter_bridge

    echo

    sleep 5

    # --------------------------------------------------------
    # Detect worldserver crash
    # --------------------------------------------------------

    if ! compose ps \
        --status running \
        --services 2>/dev/null |
        grep -qx "ac-worldserver"; then

        echo
        error "ac-worldserver is not running."
        echo

        warning "Last worldserver log:"
        echo

        compose logs --tail=150 ac-worldserver

        echo
        pause
        return

    fi

    echo

    success "Server started."

    pause
}

# ============================================================
# Stop
# ============================================================

stop_server() {

    header

    check_core || {
        pause
        return
    }

    info "Stopping server..."

    if compose stop; then

        success "Server stopped."

    else

        error "Failed to stop server."

    fi

    pause
}

# ============================================================
# Restart
# ============================================================

restart_server() {

    header

    check_core || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    # Stop + the normal start (not "docker compose restart"): that
    # recreates the containers when a rebuild produced new images and
    # runs the database import, so new module SQL gets applied too.

    info "Restarting server..."

    compose unpause ac-worldserver ac-authserver >/dev/null 2>&1 || true

    if ! compose stop ac-llm-chatter-bridge ac-worldserver ac-authserver >/dev/null 2>&1; then
        compose stop ac-worldserver ac-authserver || {
            error "Failed to stop the server."
            pause
            return
        }
    fi

    start_server
}

# ============================================================
# Status
# ============================================================

status_server() {

    header

    check_core || {
        pause
        return
    }

    compose ps

    echo

    if database_has_tables "acore_playerbots"; then
        success "acore_playerbots: populated"
    else
        warning "acore_playerbots: empty or unavailable"
    fi

    pause
}

# ============================================================
# Logs
# ============================================================

logs_server() {

    check_core || return 1

    (
        cd "$CORE_DIR" || exit 1
        docker compose logs -f --tail=100
    )
}

# ============================================================
# Playerbots (required module -- other, optional modules are
# managed separately in the Modules section)
# ============================================================

install_playerbots() {

    check_core || return 1

    local target="$CORE_DIR/modules/mod-playerbots"

    if [[ -d "$target" ]]; then

        warning "mod-playerbots is already installed."
        return 0

    fi

    mkdir -p "$CORE_DIR/modules"

    info "Installing mod-playerbots..."
    echo

    git clone \
        --branch "$PLAYERBOTS_BRANCH" \
        "$PLAYERBOTS_REPO" \
        "$target"

    if [[ $? -eq 0 ]]; then

        success "mod-playerbots installed."
        return 0

    fi

    error "Failed to install mod-playerbots."

    return 1
}

# ============================================================
# Backup
# ============================================================

# ============================================================
# Configuration backup
#
# A small archive saved next to each database backup:
#   azerothcore-config-<timestamp>.tar.gz
# It holds the server/module .conf files, the list of installed
# modules with their exact commits (and whether each was enabled),
# and docker-compose.override.yml (for reference). Game data stays
# in the .sql backup; AutoSleep / AutoBackup settings are not saved.
# Setup > Install can restore it (see restore_config_choose).
# Contains secrets (database password, API keys): mode 600.
# ============================================================

CONFIG_BACKUP_FORMAT=1

config_git() {
    # $1 = repo dir, rest = git arguments. safe.directory so it also
    # works when the backup runs as root against a user-owned repo.
    local dir="$1"
    shift
    git -c safe.directory='*' -C "$dir" "$@"
}

config_module_state() {

    # $1 = module name. Prints 1 / 0 (its Enable flag) or "-" when the
    # module has none or it can't be read.

    local name="$1" key conf f value
    local etc="$CORE_DIR/env/dist/etc/modules"

    if [[ "$name" == "mod-playerbots" ]]; then
        conf="$etc/playerbots.conf"
        [[ -f "$conf" ]] || { echo "-"; return; }
        key="$(playerbots_prefix "$conf").Enabled"
    else
        key="$(module_enable_key "$name")"
        [[ -n "$key" ]] || { echo "-"; return; }
        conf=""
        for f in "$etc"/*.conf; do
            [[ -f "$f" ]] || continue
            if grep -qE "^${key//./\\.}[[:space:]]*=" "$f" 2>/dev/null; then
                conf="$f"
                break
            fi
        done
        [[ -n "$conf" ]] || { echo "-"; return; }
    fi

    value="$(read_key_value "$conf" "$key")"
    echo "${value:--}"
}

create_config_backup() {

    # $1 = timestamp (the same one as the matching .sql), $2 = 1 for
    # quiet. Returns 0 on success.

    local timestamp="$1" quiet="${2:-0}"
    local archive="$BACKUP_DIR/azerothcore-config-$timestamp.tar.gz"
    local stage etc="$CORE_DIR/env/dist/etc"

    [[ -d "$CORE_DIR" ]] || return 1

    mkdir -p "$BACKUP_DIR"
    stage="$(mktemp -d)"

    local db_backup="-"
    [[ -s "$BACKUP_DIR/azerothcore-players-$timestamp.sql" ]] && db_backup="azerothcore-players-$timestamp.sql"

    {
        echo "format=$CONFIG_BACKUP_FORMAT"
        echo "created=$(date '+%F %T')"
        echo "timezone=$(get_timezone)"
        echo "db_backup=$db_backup"
        echo "core=$(config_git "$CORE_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null)|$(config_git "$CORE_DIR" rev-parse HEAD 2>/dev/null)"

        local d name repo branch commit
        for d in "$CORE_DIR"/modules/*/; do
            [[ -d "$d/.git" ]] || continue
            name="$(basename "$d")"
            repo="$(config_git "$d" remote get-url origin 2>/dev/null | sed -E 's#//[^/@]*@#//#')"
            branch="$(config_git "$d" rev-parse --abbrev-ref HEAD 2>/dev/null)"
            commit="$(config_git "$d" rev-parse HEAD 2>/dev/null)"
            echo "module=$name|$repo|$branch|$commit|$(config_module_state "$name")"
        done
    } > "$stage/manifest.txt"

    # .conf files (worldserver, authserver, modules/*), keeping their paths.
    mkdir -p "$stage/etc"
    if [[ -d "$etc" ]]; then
        (
            cd "$etc" &&
            # .conf files, plus the Breaking News text/HTML (mod-breaking-news-override).
            find . -type f \( -name '*.conf' -o -name 'breakingnews.txt' -o -name 'breakingnews.html' \) -print0 |
                xargs -0 -r cp --parents -t "$stage/etc"
        )
    fi

    [[ -f "$CORE_DIR/docker-compose.override.yml" ]] &&
        cp "$CORE_DIR/docker-compose.override.yml" "$stage/docker-compose.override.yml"

    if (umask 077; tar -czf "$archive" -C "$stage" .) 2>/dev/null && [[ -s "$archive" ]]; then

        chmod 600 "$archive" 2>/dev/null
        rm -rf "$stage"

        if declare -F backup_log_message >/dev/null && [[ "$quiet" == "1" ]]; then
            backup_log_message "Config backup created: $(basename "$archive") ($(du -h "$archive" | cut -f1))"
        fi

        [[ "$quiet" == "1" ]] || success "Configuration backup: $(basename "$archive") ($(du -h "$archive" | cut -f1))"
        return 0

    fi

    rm -rf "$stage"
    rm -f "$archive"

    if declare -F backup_log_message >/dev/null && [[ "$quiet" == "1" ]]; then
        backup_log_message "Config backup FAILED."
    fi

    [[ "$quiet" == "1" ]] || warning "Configuration backup failed (the database backup is fine)."
    return 1
}

backup_databases() {

    header

    check_core || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    if ! compose ps \
        --status running \
        --services 2>/dev/null |
        grep -qx "ac-database"; then

        error "Database container is not running."
        pause
        return

    fi

    local password

    password="$(get_db_password)"

    if [[ -z "$password" ]]; then

        error "Could not read database password."
        pause
        return

    fi

    mkdir -p "$BACKUP_DIR"

    local timestamp
    local backup_file

    timestamp="$(date +%F_%H-%M-%S)"

    backup_file="$BACKUP_DIR/azerothcore-players-$timestamp.sql"

    info "Creating database backup..."
    echo

    compose exec -T \
        ac-database \
        mysqldump \
        --databases acore_auth acore_characters acore_playerbots \
        --single-transaction \
        --routines \
        --triggers \
        -uroot \
        -p"$password" \
        > "$backup_file"

    local result=$?
    chmod 600 "$backup_file" 2>/dev/null

    if [[ "$result" -eq 0 ]]; then

        success "Backup completed."

        echo
        echo "  $backup_file"

        echo
        create_config_backup "$timestamp"

    else

        error "Backup failed."

        rm -f "$backup_file"

    fi

    pause
}

# ============================================================
# Restore
# ============================================================

restore_databases() {

    header

    check_core || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    local backup_dir="$BACKUP_DIR"

    if [[ ! -d "$backup_dir" ]]; then

        error "No backup directory found."
        pause
        return

    fi

    mapfile -t backups < <(
        find "$backup_dir" \
            -maxdepth 1 \
            -type f \
            -name 'azerothcore-*.sql' \
            -printf '%f\n' |
        sort -r
    )

    if [[ ${#backups[@]} -eq 0 ]]; then

        error "No backups found."
        pause
        return

    fi

    echo "Restore"
    echo "────────────────────────────────────────"
    echo

    local i=1

    for backup in "${backups[@]}"; do

        echo "  $i  $backup"

        i=$((i + 1))

    done

    echo
    echo "  0  Back"
    echo

    read -r -p "Select backup: " choice

    [[ "$choice" == "0" ]] && return

    if ! [[ "$choice" =~ ^[0-9]+$ ]]; then

        error "Invalid selection."
        pause
        return

    fi

    local index=$((choice - 1))

    if (( index < 0 || index >= ${#backups[@]} )); then

        error "Invalid selection."
        pause
        return

    fi

    local selected="$backup_dir/${backups[$index]}"

    echo
    warning "This will overwrite the current databases."
    echo

    if ! confirm "Continue?"; then
        return
    fi

    if ! compose ps --status running --services 2>/dev/null | grep -qx "ac-database"; then
        error "ac-database is not running. Start the server (or the database) first."
        pause
        return
    fi

    local password

    password="$(get_db_password)"

    if [[ -z "$password" ]]; then

        error "Could not read database password."
        pause
        return

    fi

    # The worldserver keeps characters in memory and would write them
    # back over the restored data: stop it (and authserver) first.
    local was_running=0

    if compose ps --status running --services 2>/dev/null | grep -qxE "ac-worldserver|ac-authserver" ||
       is_container_paused "ac-worldserver"; then
        was_running=1
        info "Stopping ac-worldserver and ac-authserver during the restore..."
        compose unpause ac-worldserver ac-authserver >/dev/null 2>&1 || true
        compose stop ac-llm-chatter-bridge >/dev/null 2>&1 || true
        compose stop ac-worldserver ac-authserver >/dev/null 2>&1
    fi

    info "Restoring database..."

    compose exec -T \
        ac-database \
        mysql \
        -uroot \
        -p"$password" \
        < "$selected"

    local result=$?

    if [[ "$result" -eq 0 ]]; then
        success "Restore completed."
    else
        error "Restore failed."
    fi

    if [[ "$was_running" -eq 1 ]]; then
        info "The server was stopped for the restore -- use Start to bring it back."
    fi

    pause
}

# ============================================================
# Update Core
# ============================================================

update_core() {

    header

    echo "Update"
    echo "────────────────────────────────────────"
    echo

    # The main menu's background check uses git too: let it finish.
    update_check_wait

    # First the script itself: if it updates, it re-opens and comes
    # back here (AC_SELF_UPDATED set) to carry on.
    if [[ -n "${AC_SELF_UPDATED:-}" ]]; then
        unset AC_SELF_UPDATED
        success "Script updated."
    else
        self_update_run
    fi
    echo

    check_core || {
        pause
        return
    }

    check_docker || {
        pause
        return
    }

    # --------------------------------------------------------
    # What's new: AzerothCore + mod-playerbots (asked together,
    # they go hand in hand), then each module, one by one.
    # --------------------------------------------------------

    info "Checking for updates..."

    local failed=() order=() uptodate=() accepted=() declined=()
    local -A count=()
    local name dir ref n rc

    mapfile -t failed < <(update_fetch_repos "$UPDATE_FETCH_TIMEOUT")

    while IFS="|" read -r name dir ref; do
        order+=("$name")
        in_list "$name" "${failed[@]}" && continue
        n="$(git -C "$dir" rev-list --count "HEAD..$ref" 2>/dev/null)"
        if [[ ! "$n" =~ ^[0-9]+$ ]]; then
            failed+=("$name")
            continue
        fi
        count[$name]="$n"
        [[ "$n" -eq 0 ]] && uptodate+=("$(update_label "$name")")
    done < <(update_repos)

    # ac-ollama (LLM modules): a Docker image, checked on Docker Hub.
    local ollama_new=0 ollama_remote="" ollama_locals=""

    if ollama_container_configured; then
        ollama_locals="$(ollama_local_digests)"
        if [[ -n "$ollama_locals" ]]; then
            if ollama_remote="$(ollama_remote_digest)" && [[ -n "$ollama_remote" ]]; then
                UPDATE_OLLAMA_REMOTE="$ollama_remote"
                if grep -qxF "$ollama_remote" <<< "$ollama_locals"; then
                    uptodate+=("$OLLAMA_CONTAINER")
                else
                    ollama_new=1
                fi
            else
                failed+=("$OLLAMA_CONTAINER")
            fi
        fi
    fi

    echo

    [[ "${#uptodate[@]}" -gt 0 ]] && echo "Up to date: $(join_by ", " "${uptodate[@]}")"

    for name in "${failed[@]}"; do
        warning "$(update_label "$name") -- couldn't check (no connection, or too slow)"
    done

    local core_n="${count[core]:-0}" pb_n="${count[mod-playerbots]:-0}"
    local do_core=0 do_pb=0 do_ollama=0 what=""

    # Local changes in AzerothCore's own files: say so now and leave
    # it out, rather than cancelling everything after the questions.
    # (volumes/, .env and the override aren't part of the repo.)
    if [[ "$core_n" -gt 0 ]] &&
       [[ -n "$(git -C "$CORE_DIR" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
        echo
        warning "AzerothCore has $core_n new changes, but its files have local changes:"
        echo
        git -C "$CORE_DIR" status --short --untracked-files=no
        echo
        info "AzerothCore is left out of this update so they aren't overwritten."
        core_n=0
    fi

    if [[ "$core_n" -gt 0 && "$pb_n" -gt 0 ]]; then
        what="AzerothCore and mod-playerbots"
    elif [[ "$core_n" -gt 0 ]]; then
        what="AzerothCore"
    elif [[ "$pb_n" -gt 0 ]]; then
        what="mod-playerbots"
    fi

    if [[ -n "$what" ]]; then
        echo
        [[ "$core_n" -gt 0 ]] &&
            update_show_changes "AzerothCore ($CORE_BRANCH branch)" "$CORE_DIR" "origin/$CORE_BRANCH"
        [[ "$pb_n" -gt 0 ]] &&
            update_show_changes "mod-playerbots" "$CORE_DIR/modules/mod-playerbots" "@{u}"
        echo
        update_ask "$what" update_list_core_pb "$core_n" "$pb_n"
        rc=$?
        [[ "$rc" -eq 2 ]] && return
        if [[ "$rc" -eq 0 ]]; then
            [[ "$core_n" -gt 0 ]] && do_core=1
            [[ "$pb_n" -gt 0 ]] && do_pb=1
        fi
    fi

    for name in "${order[@]}"; do
        [[ "$name" == "core" || "$name" == "mod-playerbots" ]] && continue
        [[ "${count[$name]:-0}" -gt 0 ]] || continue
        echo
        update_show_changes "$name" "$CORE_DIR/modules/$name" "@{u}"
        echo
        update_ask "$name" update_list_all "$name" "$CORE_DIR/modules/$name" "@{u}"
        rc=$?
        [[ "$rc" -eq 2 ]] && return
        if [[ "$rc" -eq 0 ]]; then
            accepted+=("$name")
        else
            declined+=("$name")
        fi
    done

    if [[ "$ollama_new" -eq 1 ]]; then
        echo
        ollama_show_update "$ollama_remote"
        echo
        update_ask "$OLLAMA_CONTAINER" ollama_release_notes "$OLLAMA_OLD_VERSION" "$OLLAMA_NEW_VERSION"
        rc=$?
        [[ "$rc" -eq 2 ]] && return
        [[ "$rc" -eq 0 ]] && do_ollama=1
    fi

    if [[ "$do_core" -eq 0 && "$do_pb" -eq 0 && "${#accepted[@]}" -eq 0 ]]; then
        echo
        if [[ "$do_ollama" -eq 1 ]]; then
            # Only ac-ollama: no build, no server restart.
            update_ollama_container || true
        elif [[ -n "$what" || "${#declined[@]}" -gt 0 || "$ollama_new" -eq 1 ]]; then
            info "Nothing was updated."
        elif [[ "${#failed[@]}" -eq 0 ]]; then
            success "Everything is up to date."
        fi
        pause
        return
    fi

    # Anything that changes code means a rebuild at the end.
    local code_changed=0

    # ac-ollama is only updated when asked above, not per LLM module.
    local OLLAMA_UPDATED=1

    if [[ "$do_core" -eq 1 ]]; then

        echo

        # ----------------------------------------------------
        # Safety: require clean working tree (tracked files only;
        # volumes/, .env and the override aren't part of the repo).
        # ----------------------------------------------------

        if [[ -n "$(git -C "$CORE_DIR" status --porcelain --untracked-files=no)" ]]; then

            warning "AzerothCore working tree contains local changes."
            echo
            git -C "$CORE_DIR" status --short --untracked-files=no
            echo

            error "Update cancelled to avoid overwriting local changes."

            pause
            return

        fi

        info "Updating AzerothCore..."

        if ! git -C "$CORE_DIR" merge --ff-only \
            "origin/$CORE_BRANCH"; then

            error "Failed to update AzerothCore."
            pause
            return

        fi

        success "AzerothCore updated."
        code_changed=1

    fi

    # --------------------------------------------------------
    # Playerbots
    # --------------------------------------------------------

    if [[ "$do_pb" -eq 1 ]]; then

        echo
        info "Updating mod-playerbots..."

        local pb_before
        pb_before="$(git -C "$CORE_DIR/modules/mod-playerbots" rev-parse HEAD 2>/dev/null)"

        if ! git -C \
            "$CORE_DIR/modules/mod-playerbots" \
            pull --ff-only; then

            error "Failed to update mod-playerbots."
            pause
            return

        fi

        [[ "$(git -C "$CORE_DIR/modules/mod-playerbots" rev-parse HEAD 2>/dev/null)" != "$pb_before" ]] && code_changed=1

        success "mod-playerbots updated."

    fi

    # --------------------------------------------------------
    # Other modules (core -> mod-playerbots -> the rest)
    # --------------------------------------------------------

    for name in "${accepted[@]}"; do
        echo
        do_update_one "$name"
    done

    [[ "${#accepted[@]}" -gt 0 ]] && clean_module_sql_duplicates

    # ac-ollama, if asked (no build needed for it).
    if [[ "$do_ollama" -eq 1 ]]; then
        echo
        update_ollama_container || true
    fi

    if [[ ( "$do_core" -eq 1 || "$do_pb" -eq 1 ) && "${#declined[@]}" -gt 0 ]]; then
        echo
        if [[ "${#declined[@]}" -eq 1 ]]; then
            warning "You updated ${what} but not ${declined[0]}: if the build fails, update it too."
        else
            warning "You updated ${what} but not $(join_by ", " "${declined[@]}"): if the build fails, update them too."
        fi
    fi

    # --------------------------------------------------------
    # Synchronize SQL/config
    # --------------------------------------------------------

    echo
    info "Synchronizing Playerbots SQL..."

    if ! install_playerbots_standard_sql; then

        error "Failed to synchronize Playerbots SQL."
        pause
        return

    fi

    prepare_playerbots_config

    # --------------------------------------------------------
    # Permissions
    # --------------------------------------------------------

    echo
    fix_permissions

    # --------------------------------------------------------
    # Rebuild
    # --------------------------------------------------------

    [[ "$MODULES_CHANGED" -eq 1 ]] && code_changed=1

    if [[ "$code_changed" -eq 0 ]]; then
        echo
        success "Everything was already up to date -- no rebuild needed."
        pause
        return
    fi

    echo
    info "Rebuilding..."

    run_build "Rebuild"

    local result=$?
    MODULES_CHANGED=0

    echo

    if [[ "$result" -eq 0 ]]; then

        success "Update completed successfully."

        if compose ps --status running --services 2>/dev/null | grep -qx "ac-worldserver" ||
           is_container_paused "ac-worldserver"; then
            info "The server is still running the previous build -- Restart it to use the new one."
        else
            info "Start the server to use the new build."
        fi

    else

        error "Update completed, but rebuild failed."
        warning "The server keeps the previous build until a rebuild succeeds."

    fi

    pause
}

# ============================================================
# Dependencies
# ============================================================

install_dependencies() {

    if command -v docker >/dev/null 2>&1 &&
       docker --version 2>/dev/null | grep -qi "podman"; then
        error "'docker' here is Podman's compatibility wrapper (podman-docker)."
        info "This server needs Docker itself. Remove the wrapper, then run Install again:"
        echo
        echo "  sudo dnf remove podman-docker"
        echo
        return 1
    fi

    if command -v git >/dev/null 2>&1 &&
       command -v docker >/dev/null 2>&1 &&
       docker compose version >/dev/null 2>&1; then

        success "Dependencies ready."
        return 0

    fi

    local family
    family="$(distro_family)"

    if [[ "$family" == "unknown" ]]; then
        error "Automatic install supports Debian, Fedora and Arch (and their derivatives)."
        info "Install Git, Docker and the Docker Compose plugin yourself, then run Install again."
        return 1
    fi

    local -a missing=()
    command -v git >/dev/null 2>&1 || missing+=("git")
    if ! command -v docker >/dev/null 2>&1; then
        missing+=("Docker")
    elif ! docker compose version >/dev/null 2>&1; then
        missing+=("Docker Compose")
    fi

    local what
    what="$(printf '%s, ' "${missing[@]}")"
    ensure_sudo_cached "Installing ${what%, }" || return 1

    info "Installing dependencies..."

    # --------------------------------------------------------
    # Git
    # --------------------------------------------------------

    if ! command -v git >/dev/null 2>&1; then
        pkg_install git || { error "Could not install Git."; return 1; }
    fi

    # --------------------------------------------------------
    # Docker (from Docker's own repository; on Arch, from Arch's)
    # --------------------------------------------------------

    if ! command -v docker >/dev/null 2>&1; then

        if ! "install_docker_${family}"; then
            error "Docker could not be installed."
            return 1
        fi

        ensure_sudo_cached "Adding your user to the docker group" || return 1
        sudo systemctl enable --now docker >/dev/null 2>&1 || true
        sudo usermod -aG docker "$USER"

        warning "Your user was added to the docker group."
        warning "Log out and back in before using Docker without sudo."

        return 1

    fi

    # --------------------------------------------------------
    # Docker Compose
    # --------------------------------------------------------

    if ! docker compose version >/dev/null 2>&1; then
        case "$family" in
            arch) pkg_install docker-compose ;;
            *)    pkg_install docker-compose-plugin ;;
        esac
    fi

    success "Dependencies ready."
}

install_docker_debian() {

    # Docker's apt repository. Derivatives (Mint, Pop!_OS...) use the
    # Ubuntu or Debian release they're based on.

    local id repo codename
    id="$(os_release_value ID)"

    case "$id" in
        debian|ubuntu|raspbian)
            repo="$id"
            codename="$(os_release_value VERSION_CODENAME)"
            ;;
        *)
            if [[ -n "$(os_release_value UBUNTU_CODENAME)" ]]; then
                repo="ubuntu"
                codename="$(os_release_value UBUNTU_CODENAME)"
            elif [[ -n "$(os_release_value DEBIAN_CODENAME)" ]]; then
                repo="debian"
                codename="$(os_release_value DEBIAN_CODENAME)"
            else
                repo="debian"
                codename="$(os_release_value VERSION_CODENAME)"
            fi
            ;;
    esac

    # Docker has no Raspbian repository for Trixie: Debian's works.
    [[ "$repo" == "raspbian" && "$codename" == "trixie" ]] && repo="debian"

    if [[ -z "$codename" ]]; then
        error "Could not tell which $repo release this is (no codename in /etc/os-release)."
        return 1
    fi

    info "Docker repository: download.docker.com/linux/$repo ($codename)"

    pkg_install ca-certificates curl || return 1

    ensure_sudo_cached "Adding Docker's apt repository" || return 1
    sudo install -m 0755 -d /etc/apt/keyrings || return 1
    sudo curl -fsSL "https://download.docker.com/linux/${repo}/gpg" \
        -o /etc/apt/keyrings/docker.asc || return 1
    sudo chmod a+r /etc/apt/keyrings/docker.asc

    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${repo} ${codename} stable" |
        sudo tee /etc/apt/sources.list.d/docker.list >/dev/null

    APT_UPDATED=0
    pkg_install docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin
}

install_docker_fedora() {

    # Docker's dnf repository: Fedora's for Fedora, RHEL's for RHEL,
    # CentOS's for the other rebuilds (Rocky, Alma...).

    local repo
    case "$(os_release_value ID)" in
        fedora) repo="fedora" ;;
        rhel)   repo="rhel" ;;
        *)      repo="centos" ;;
    esac

    local url="https://download.docker.com/linux/${repo}/docker-ce.repo"
    info "Docker repository: $url"

    ensure_sudo_cached "Adding Docker's dnf repository" || return 1
    sudo dnf install -y dnf-plugins-core || return 1

    if command -v dnf5 >/dev/null 2>&1; then
        sudo dnf config-manager addrepo --overwrite --from-repofile="$url" || return 1
    else
        sudo dnf config-manager --add-repo "$url" || return 1
    fi

    pkg_install docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin
}

install_docker_arch() {

    # Arch's own packages (Docker has no Arch repository).

    pkg_install docker docker-compose docker-buildx
}

# ============================================================
# Install
# ============================================================

# ============================================================
# Configuration restore (used by Setup > Install)
#
# Flow: restore_config_choose (pick a saved configuration from a
# local file or from the cloud, review it) -> the install pins the
# core/Playerbots to the saved commits -> restore_config_apply
# (modules + .conf files + bridge service) -> restore_config_notes.
# ============================================================

RESTORE_DIR=""
RESTORE_ARCHIVE=""
RESTORE_DB_FILE=""
RESTORE_REMOTE=""
RESTORE_MODE="exact"
RESTORE_SKIP=" "
RESTORE_FAILED=()
RESTORE_INSTALLED=()
RESTORE_OLLAMA_DONE=0
RESTORE_OLLAMA_DISABLED=()

manifest_get() {
    grep -m1 "^$1=" "$RESTORE_DIR/manifest.txt" 2>/dev/null | cut -d= -f2-
}

manifest_modules() {
    grep '^module=' "$RESTORE_DIR/manifest.txt" 2>/dev/null | cut -d= -f2-
}

valid_manifest_module() {
    # $1 name  $2 repo  $3 branch  $4 commit
    [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] &&
    [[ "$2" =~ ^(https://|git@)[A-Za-z0-9._/:@-]+$ ]] &&
    [[ "$3" =~ ^[A-Za-z0-9._/-]+$ ]] &&
    [[ "$4" =~ ^[0-9a-f]{7,40}$ ]]
}

pin_repo_to_commit() {

    # $1 = repo dir, $2 = branch, $3 = commit. Puts the branch at the
    # commit (not a detached HEAD, so a later Update can still fast-
    # forward it). Returns 1 if the commit isn't in the repo.

    local dir="$1" branch="$2" commit="$3"

    config_git "$dir" cat-file -e "${commit}^{commit}" 2>/dev/null || return 1

    if [[ "$branch" == "HEAD" ]] || [[ -z "$branch" ]]; then
        config_git "$dir" checkout -q "$commit" 2>/dev/null
        return $?
    fi

    config_git "$dir" checkout -q -B "$branch" "$commit" 2>/dev/null || return 1
    config_git "$dir" branch -q --set-upstream-to="origin/$branch" "$branch" 2>/dev/null || true
    return 0
}

# ============================================================
# rclone helpers
# ============================================================

RCLONE_DEFAULT_FOLDER="AzerothCore-Backups"
RCLONE_PICKED=""

rclone_run() {

    # rclone reads every RCLONE_* environment variable as one of its own
    # settings (RCLONE_TIMEOUT=60 breaks it), and this script's own
    # settings share that prefix. So rclone always runs without any
    # RCLONE_* variable in its environment.

    local -a drop=()
    local v

    for v in $(compgen -e); do
        [[ "$v" == RCLONE_* ]] && drop+=(-u "$v")
    done

    env "${drop[@]}" rclone "$@"
}

rclone_run_timeout() {

    # $1 = seconds, then rclone's arguments. The time limit comes from
    # timeout(1), never from an RCLONE_* setting.

    local secs="$1" v
    local -a drop=()
    shift

    for v in $(compgen -e); do
        [[ "$v" == RCLONE_* ]] && drop+=(-u "$v")
    done

    timeout "$secs" env "${drop[@]}" rclone "$@"
}

rclone_pick_remote() {

    # Numbered list of the configured remotes, then the folder. The
    # remote saved in RCLONE_REMOTE (or the only one) is the default,
    # taken with Enter. Sets RCLONE_PICKED="remote:folder"; returns 1
    # on Back or a wrong choice.

    local -a remotes=()
    local saved_name="" saved_folder="" def="" i choice name folder def_folder

    RCLONE_PICKED=""

    mapfile -t remotes < <(rclone_run listremotes 2>/dev/null | sed 's/:$//' | grep -v '^$')

    if [[ ${#remotes[@]} -eq 0 ]]; then
        error "No rclone remotes configured."
        return 1
    fi

    if [[ "$RCLONE_REMOTE" == *:* ]]; then
        saved_name="${RCLONE_REMOTE%%:*}"
        saved_folder="${RCLONE_REMOTE#*:}"
    else
        saved_name="$RCLONE_REMOTE"
    fi

    for i in "${!remotes[@]}"; do
        [[ -n "$saved_name" && "${remotes[$i]}" == "$saved_name" ]] && def=$((i + 1))
    done
    [[ -z "$def" && ${#remotes[@]} -eq 1 ]] && def=1

    echo
    echo "rclone remotes:"
    echo
    for i in "${!remotes[@]}"; do
        echo "  $((i + 1))  ${remotes[$i]}"
    done
    echo
    echo "  0  Back"
    echo

    read -r -p "Select${def:+ [$def]}: " choice || return 1
    choice="${choice:-$def}"

    [[ -z "$choice" || "$choice" == "0" ]] && return 1

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#remotes[@]} )); then
        error "Invalid selection."
        return 1
    fi

    name="${remotes[$((choice - 1))]}"

    def_folder="$RCLONE_DEFAULT_FOLDER"
    [[ "$name" == "$saved_name" && -n "$saved_folder" ]] && def_folder="$saved_folder"

    read -r -p "Folder [$def_folder]: " folder || return 1
    folder="${folder:-$def_folder}"
    folder="${folder#/}"
    folder="${folder%/}"

    RCLONE_PICKED="${name}:${folder}"
    return 0
}

rclone_error_text() {

    # stdin = rclone's stderr. Prints its last ERROR lines without the
    # date in front (or its last lines, when none says ERROR).

    local text lines
    text="$(cat)"

    lines="$(grep -E 'ERROR|CRITICAL|Failed' <<< "$text" | tail -n 3)"
    [[ -n "$lines" ]] || lines="$(grep -v '^[[:space:]]*$' <<< "$text" | tail -n 3)"

    sed -E 's#^[0-9]{4}/[0-9]{2}/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} ##' <<< "$lines"
}

rclone_remote_exists() {
    # $1 = "remote:folder" (or "remote"). True when rclone has the remote.
    local name="${1%%:*}"
    [[ "$1" == *:* ]] || return 1
    rclone_run listremotes 2>/dev/null | grep -qxF "${name}:"
}

restore_config_pick_local() {

    local archives name size

    while true; do

        echo
        mapfile -t archives < <(
            find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-config-*.tar.gz' \
                -printf '%f\n' 2>/dev/null | sort -r
        )

        if [[ ${#archives[@]} -eq 0 ]]; then

            warning "No configuration backups found in:"
            echo "  $BACKUP_DIR"
            echo
            info "Copy a file named azerothcore-config-<date>.tar.gz into that folder,"
            info "then refresh."
            echo
            echo "  1  Refresh"
            echo
            echo "  0  Back"
            echo

            read -r -p "Select: " choice || exit 0
            case "$choice" in
                1) continue ;;
                0) return 1 ;;
                *) error "Invalid selection." ;;
            esac
            continue

        fi

        local i=1
        for name in "${archives[@]}"; do
            size="$(du -h "$BACKUP_DIR/$name" | cut -f1)"
            echo "  $i  $name  ($size)"
            i=$((i + 1))
        done

        echo
        echo "  r  Refresh"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        if [[ "$choice" == "0" ]]; then
            return 1
        elif [[ "$choice" == "r" ]] || [[ "$choice" == "R" ]]; then
            continue
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#archives[@]} )); then
            RESTORE_ARCHIVE="$BACKUP_DIR/${archives[$((choice - 1))]}"
            RESTORE_REMOTE=""
            return 0
        else
            error "Invalid selection."
        fi

    done
}

restore_config_pick_cloud() {

    if ! command -v rclone >/dev/null 2>&1; then

        warning "rclone is not installed."

        if confirm "Install it now?"; then
            install_rclone
        fi

        command -v rclone >/dev/null 2>&1 || { error "rclone is still not available."; return 1; }

    fi

    if [[ -z "$(rclone_run listremotes 2>/dev/null)" ]]; then

        warning "rclone has no remotes configured yet."

        if confirm "Run rclone's setup wizard now?"; then
            rclone_run config
        fi

        [[ -n "$(rclone_run listremotes 2>/dev/null)" ]] || { error "No rclone remote available."; return 1; }

    fi

    rclone_pick_remote || return 1

    local remote="$RCLONE_PICKED"

    echo
    info "Looking for configuration backups in $remote ..."

    local raw errfile
    errfile="$(mktemp)"
    if ! raw="$(rclone_run_timeout 60 lsf "$remote" --files-only --format "tsp" --separator "|" 2>"$errfile")"; then
        error "Could not list $remote. rclone says:"
        rclone_error_text < "$errfile" | sed 's/^/    /'
        rm -f "$errfile"
        return 1
    fi
    rm -f "$errfile"

    local -a items
    mapfile -t items < <(
        awk -F'|' '$3 ~ /^azerothcore-config-.*\.tar\.gz$/' <<< "$raw" | sort -t'|' -k3 -r
    )

    if [[ ${#items[@]} -eq 0 ]]; then
        warning "No azerothcore-config-*.tar.gz files in $remote."
        return 1
    fi

    local i=1 item t s n
    echo
    for item in "${items[@]}"; do
        IFS="|" read -r t s n <<< "$item"
        echo "  $i  $n  ($(numfmt --to=iec "$s" 2>/dev/null || echo "$s B"), $t)"
        i=$((i + 1))
    done

    echo
    echo "  0  Back"
    echo

    local choice
    read -r -p "Select: " choice || exit 0

    [[ "$choice" == "0" ]] && return 1

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#items[@]} )); then
        error "Invalid selection."
        return 1
    fi

    IFS="|" read -r t s n <<< "${items[$((choice - 1))]}"

    mkdir -p "$BACKUP_DIR"

    info "Downloading $n ..."

    if ! rclone_run copyto "${remote%/}/$n" "$BACKUP_DIR/$n" 2>/dev/null || [[ ! -s "$BACKUP_DIR/$n" ]]; then
        error "Download failed."
        rm -f "$BACKUP_DIR/$n"
        return 1
    fi

    chmod 600 "$BACKUP_DIR/$n" 2>/dev/null
    success "Saved to $BACKUP_DIR/$n"

    RESTORE_ARCHIVE="$BACKUP_DIR/$n"
    RESTORE_REMOTE="$remote"
    return 0
}

restore_config_load() {

    # $1 = archive. Extracts it, shows what it contains and asks how to
    # restore it. Leaves RESTORE_DIR set on success, empty otherwise.

    local archive="$1" stage

    RESTORE_DIR=""
    RESTORE_MODE="exact"
    RESTORE_SKIP=" "

    if tar -tzf "$archive" 2>/dev/null | grep -qE '(^/|(^|/)\.\.(/|$))'; then
        error "That archive contains unsafe paths -- not using it."
        return 1
    fi

    stage="$(mktemp -d)"

    if ! (umask 077; tar -xzf "$archive" -C "$stage" --no-same-owner) 2>/dev/null ||
       [[ ! -f "$stage/manifest.txt" ]]; then
        error "Not a valid configuration backup (manifest.txt missing)."
        rm -rf "$stage"
        return 1
    fi

    RESTORE_DIR="$stage"

    local fmt
    fmt="$(manifest_get format)"

    if ! [[ "$fmt" =~ ^[0-9]+$ ]] || (( fmt > CONFIG_BACKUP_FORMAT )); then
        error "This backup was made by a newer version of the script (format ${fmt:-?}) -- can't read it."
        rm -rf "$stage"
        RESTORE_DIR=""
        return 1
    fi

    echo
    echo "Configuration backup"
    echo "────────────────────────────────────────"
    info "Created      : $(manifest_get created)"
    info "Database file: $(manifest_get db_backup)"

    local core_branch core_commit
    IFS="|" read -r core_branch core_commit <<< "$(manifest_get core)"
    info "Core         : $core_branch @ ${core_commit:0:9}"
    echo

    local -a names=()
    local line name repo branch commit state label n=0

    echo "  Modules"
    while IFS= read -r line; do

        [[ -z "$line" ]] && continue
        IFS="|" read -r name repo branch commit state <<< "$line"

        if ! valid_manifest_module "$name" "$repo" "$branch" "$commit"; then
            warning "Ignoring a module entry with unexpected values: ${name:-?}"
            continue
        fi

        case "$state" in
            1) label="enabled" ;;
            0) label="disabled" ;;
            *) label="no enable flag" ;;
        esac

        if [[ "$name" == "mod-playerbots" ]]; then
            echo "     -  $name  (required)  ${commit:0:9}  $label"
        else
            n=$((n + 1))
            names+=("$name")
            local note=""
            find_module "$name" >/dev/null 2>&1 || note="  (not in this script's module list)"
            echo "    $n  $name  ${commit:0:9}  $label${note}"
            echo "         $repo"
        fi

    done < <(manifest_modules)

    echo
    info "The repositories above will be cloned and compiled -- check they're yours."
    echo

    echo "  Versions"
    echo "    1  Exact versions from the backup (recommended)"
    echo "    2  Latest versions"
    echo

    local choice
    read -r -p "Select [1]: " choice

    case "$choice" in
        2) RESTORE_MODE="latest" ;;
        *) RESTORE_MODE="exact" ;;
    esac

    if [[ ${#names[@]} -gt 0 ]]; then

        local skip_input skip_n
        read -r -p "Modules to NOT reinstall (numbers separated by spaces, Enter = none): " skip_input

        for skip_n in $skip_input; do
            if [[ "$skip_n" =~ ^[0-9]+$ ]] && (( skip_n >= 1 && skip_n <= ${#names[@]} )); then
                RESTORE_SKIP+="${names[$((skip_n - 1))]} "
            fi
        done

    fi

    echo

    if ! confirm "Use this backup (${RESTORE_MODE} versions) for the restore?"; then
        rm -rf "$stage"
        RESTORE_DIR=""
        return 1
    fi

    # Fetch the matching database backup if it's in the cloud but not here.
    local db
    db="$(manifest_get db_backup)"
    RESTORE_DB_FILE="$db"

    if [[ -n "$RESTORE_REMOTE" ]] && [[ "$db" != "-" ]] && [[ ! -s "$BACKUP_DIR/$db" ]]; then

        if rclone_run lsf "$RESTORE_REMOTE" --files-only 2>/dev/null | grep -qx "$db"; then

            info "Downloading its database backup ($db)..."
            if rclone_run copyto "${RESTORE_REMOTE%/}/$db" "$BACKUP_DIR/$db" 2>/dev/null && [[ -s "$BACKUP_DIR/$db" ]]; then
                chmod 600 "$BACKUP_DIR/$db" 2>/dev/null
                success "Saved to $BACKUP_DIR/$db"
            else
                rm -f "$BACKUP_DIR/$db"
                warning "Download failed -- copy it into $BACKUP_DIR yourself before the database step."
            fi

        else
            warning "The matching database backup ($db) isn't on that remote."
        fi

    fi

    return 0
}

restore_config_choose() {

    # Restore mode of Install: a backup MUST be chosen (no skip).
    # Returns 1 only if the user goes Back to the Install menu.

    RESTORE_DIR=""
    RESTORE_FAILED=()
    RESTORE_INSTALLED=()

    local choice

    while true; do

        echo
        echo "Where is the backup?"
        echo
        echo "  1  A file in the backups folder"
        echo "  2  The cloud (rclone)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) restore_config_pick_local || continue ;;
            2) restore_config_pick_cloud || continue ;;
            0) return 1 ;;
            *) error "Invalid selection."; continue ;;
        esac

        # Loaded and confirmed, and its database backup is here ->
        # done. Otherwise pick again: nothing is installed without both.
        restore_config_load "$RESTORE_ARCHIVE" && [[ -n "$RESTORE_DIR" ]] || continue
        restore_database_select && return 0

        rm -rf "$RESTORE_DIR"
        RESTORE_DIR=""

    done
}

restore_database_select() {

    # Restore mode, before anything is installed: makes sure the
    # database backup is in the backups folder. Uses the .sql the
    # configuration backup names, or one picked from the folder.
    # Sets RESTORE_DB_FILE. Returns 1 on Back (pick another backup).

    local db="${RESTORE_DB_FILE:-}"
    local -a sqls
    local choice

    while true; do

        if [[ -n "$db" ]] && [[ "$db" != "-" ]] && [[ -s "$BACKUP_DIR/$db" ]]; then
            RESTORE_DB_FILE="$db"
            success "Database backup: $db"
            return 0
        fi

        mapfile -t sqls < <(
            find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-*.sql' -size +0 \
                -printf '%f\n' 2>/dev/null | sort -r
        )

        echo
        if [[ -n "$RESTORE_DB_FILE" ]] && [[ "$RESTORE_DB_FILE" != "-" ]]; then
            warning "Its database backup is not in $BACKUP_DIR:"
            echo "  $RESTORE_DB_FILE"
        else
            warning "This configuration backup has no database backup linked to it."
        fi
        info "Copy it into that folder and refresh, or pick another one."
        info "Nothing is installed until a database backup is available."
        echo

        local i=1 name
        for name in "${sqls[@]}"; do
            echo "  $i  $name"
            i=$((i + 1))
        done
        [[ ${#sqls[@]} -gt 0 ]] && echo
        echo "  r  Refresh"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        if [[ "$choice" == "0" ]]; then
            return 1
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#sqls[@]} )); then
            db="${sqls[$((choice - 1))]}"
        elif [[ "$choice" != "r" ]] && [[ "$choice" != "R" ]]; then
            error "Invalid selection."
        fi

    done
}

restore_database_required() {

    # Restore mode, after the build: imports RESTORE_DB_FILE (checked
    # by restore_database_select before installing).

    local db="$RESTORE_DB_FILE"

    if [[ ! -s "$BACKUP_DIR/$db" ]]; then
        error "The database backup is gone from $BACKUP_DIR: $db"
        info "Copy it back into that folder."
        return 1
    fi

    echo
    info "Restoring the database from $db ..."
    info "Starting the database container..."

    selinux_prepare_core_dir
    compose up -d ac-database

    echo

    if ! wait_for_database; then
        error "Could not bring up the database to restore into."
        return 1
    fi

    local password
    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        error "Could not read the database password."
        return 1
    fi

    if compose exec -T ac-database mysql -uroot -p"$password" < "$BACKUP_DIR/$db"; then
        success "Database restored ($db)."
        return 0
    fi

    error "Database restore failed."
    return 1
}

restore_config_pin_core() {

    [[ -n "$RESTORE_DIR" ]] || return 0
    [[ "$RESTORE_MODE" == "exact" ]] || return 0

    local core_branch core_commit
    IFS="|" read -r core_branch core_commit <<< "$(manifest_get core)"

    [[ "$core_commit" =~ ^[0-9a-f]{7,40}$ ]] || return 0

    if pin_repo_to_commit "$CORE_DIR" "$CORE_BRANCH" "$core_commit"; then
        success "Core pinned to ${core_commit:0:9}."
    else
        warning "Core commit ${core_commit:0:9} not found -- using the latest $CORE_BRANCH."
    fi
}

restore_config_pin_playerbots() {

    [[ -n "$RESTORE_DIR" ]] || return 0
    [[ "$RESTORE_MODE" == "exact" ]] || return 0

    local line name repo branch commit state

    while IFS= read -r line; do

        IFS="|" read -r name repo branch commit state <<< "$line"
        [[ "$name" == "mod-playerbots" ]] || continue
        [[ "$commit" =~ ^[0-9a-f]{7,40}$ ]] || return 0

        if pin_repo_to_commit "$CORE_DIR/modules/mod-playerbots" "$PLAYERBOTS_BRANCH" "$commit"; then
            success "mod-playerbots pinned to ${commit:0:9}."
        else
            warning "mod-playerbots commit ${commit:0:9} not found -- using the latest."
        fi

        return 0

    done < <(manifest_modules)
}

restore_config_apply() {

    [[ -n "$RESTORE_DIR" ]] || return 0

    echo
    info "Restoring the saved configuration..."
    echo

    # --- Modules ----------------------------------------------

    local line name repo branch commit state target

    while IFS= read -r line; do

        [[ -z "$line" ]] && continue
        IFS="|" read -r name repo branch commit state <<< "$line"

        valid_manifest_module "$name" "$repo" "$branch" "$commit" || continue
        [[ "$name" == "mod-playerbots" ]] && continue

        # A module this script no longer offers can't be managed here.
        if ! module_offered "$name"; then
            warning "Skipping $name: this script no longer offers it."
            RESTORE_FAILED+=("$name (no longer offered)")
            continue
        fi

        if [[ "$RESTORE_SKIP" == *" $name "* ]]; then
            info "Skipping $name (as requested)."
            continue
        fi

        target="$CORE_DIR/modules/$name"

        if [[ -d "$target" ]]; then
            RESTORE_INSTALLED+=("$name")
            continue
        fi

        info "Installing $name..."

        local clone_ok=0
        if [[ "$branch" == "HEAD" ]]; then
            git clone "$repo" "$target" && clone_ok=1
        else
            git clone --branch "$branch" "$repo" "$target" && clone_ok=1
        fi

        if [[ "$clone_ok" -ne 1 ]]; then
            error "Could not clone $name."
            RESTORE_FAILED+=("$name")
            continue
        fi

        if [[ "$RESTORE_MODE" == "exact" ]]; then
            if pin_repo_to_commit "$target" "$branch" "$commit"; then
                success "$name pinned to ${commit:0:9}."
            else
                warning "$name: commit ${commit:0:9} not found -- using the latest $branch."
            fi
        else
            success "$name installed (latest)."
        fi

        RESTORE_INSTALLED+=("$name")

    done < <(manifest_modules)

    clean_module_sql_duplicates

    # --- .conf files ------------------------------------------

    local etc="$CORE_DIR/env/dist/etc"
    local -A dist_for=()
    local d dist f

    for d in "$CORE_DIR"/modules/*/; do
        [[ -d "$d" ]] || continue
        while IFS= read -r dist; do
            [[ -n "$dist" ]] && dist_for["$(basename "${dist%.dist}")"]="$dist"
        done < <(find_dist_files "$d")
    done

    for dist in "$etc"/modules/*.conf.dist; do
        [[ -f "$dist" ]] || continue
        [[ -n "${dist_for[$(basename "${dist%.dist}")]:-}" ]] || dist_for["$(basename "${dist%.dist}")"]="$dist"
    done

    mkdir -p "$etc/modules"

    local rel dest base restored copied=0 skipped=0

    if [[ -d "$RESTORE_DIR/etc" ]]; then

        while IFS= read -r -d '' f; do

            rel="${f#"$RESTORE_DIR/etc/"}"
            dest="$etc/$rel"
            base="$(basename "$rel")"

            if [[ "$rel" == modules/* ]]; then

                if [[ -z "${dist_for[$base]:-}" ]]; then
                    skipped=$((skipped + 1))
                    continue
                fi

                cp "$f" "$dest"
                restored="$(update_conf_from_dist "${dist_for[$base]}" "$dest")"
                rm -f "$dest.bak"
                copied=$((copied + 1))

            else

                mkdir -p "$(dirname "$dest")"
                cp "$f" "$dest"
                copied=$((copied + 1))

            fi

        done < <(find "$RESTORE_DIR/etc" -type f \( -name '*.conf' -o -name 'breakingnews.txt' -o -name 'breakingnews.html' \) -print0)

    fi

    success "Settings restored: $copied file(s)."
    [[ "$skipped" -gt 0 ]] && info "$skipped module .conf file(s) skipped (module not installed)."

    # --- Docker override: bridge service ----------------------

    # Settings from older versions point to Ollama on the host; the
    # server now uses its own container (ac-ollama).
    ollama_fix_old_urls >/dev/null

    if [[ -d "$CORE_DIR/modules/mod-llm-chatter" ]]; then
        add_llm_chatter_bridge_service || true

        # The saved .conf has the old install's database password.
        local llm_conf="$etc/modules/mod_llm_chatter.conf"
        if [[ -f "$llm_conf" ]] && grep -q '^LLMChatter.Database.Password' "$llm_conf"; then
            conf_set_value "$llm_conf" "LLMChatter.Database.Password" "$(env_db_password)"
        fi
    fi

    # AutoSleep / AutoBackup settings are not part of the backup.
    # Archives made by older versions may still hold them under
    # script/; they are ignored.

    return 0
}

restore_setup_ollama() {

    # After a restore: mod-ollama-chat / mod-llm-chatter came back with
    # their settings, but Ollama and the model live on this machine,
    # not in the backup. Offers to set them up now. Sets
    # RESTORE_OLLAMA_DONE=1 when everything is ready. When it isn't
    # (declined or failed), the modules are left installed but
    # disabled -- listed in RESTORE_OLLAMA_DISABLED -- so they don't
    # fill the logs with connection errors.

    RESTORE_OLLAMA_DONE=0
    RESTORE_OLLAMA_DISABLED=()

    local oc_conf="" llm_conf="" model llm_model="" who="" models=""

    if [[ " ${RESTORE_INSTALLED[*]} " == *" mod-ollama-chat "* ]]; then
        oc_conf="$(ollama_chat_conf_path)"
        who="mod-ollama-chat"
        model="$(read_key_value "$oc_conf" "OllamaChat.Model")"
        models="${model//\"/}"
    fi

    # mod-llm-chatter only needs Ollama when it's set to use it (it can
    # also use a cloud provider, whose key is in the restored .conf).
    if [[ " ${RESTORE_INSTALLED[*]} " == *" mod-llm-chatter "* ]]; then
        llm_conf="$(llm_chatter_conf_path)"
        if [[ "$(read_key_value "$llm_conf" "LLMChatter.Provider")" == "ollama" ]]; then
            who="${who:+$who and }mod-llm-chatter"
            llm_model="$(read_key_value "$llm_conf" "LLMChatter.Model")"
            llm_model="${llm_model//\"/}"
            [[ -n "$llm_model" && "$llm_model" != "$models" ]] && models="${models:+$models, }$llm_model"
        else
            llm_conf=""
        fi
    fi

    [[ -n "$who" ]] || return 0

    # Same question as everywhere, but Enter means yes: the backup
    # had the module working.
    local verb="was" answer
    [[ "$who" == *" and "* ]] && verb="were"

    echo
    answer="n"
    read -r -p "$who $verb installed: set up Ollama and the model (${models:-from the .conf}) now? [Y/n] " answer
    if ! [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]; then
        restore_disable_ollama_modules "$oc_conf" "$llm_conf"
        return 0
    fi

    echo

    local ok=1

    if [[ -n "$oc_conf" ]]; then
        ollama_chat_ensure_ready "$oc_conf" || ok=0
        model="$(read_key_value "$oc_conf" "OllamaChat.Model")"
        model="${model//\"/}"
        if [[ "$ok" -eq 1 ]] && [[ -n "$model" ]] && ! ollama_has_model "$model"; then
            ok=0
        fi
    fi

    if [[ -n "$llm_conf" ]] && [[ "$ok" -eq 1 ]]; then
        ollama_container_up || ok=0
        ollama_fix_old_urls >/dev/null
        if [[ "$ok" -eq 1 ]] && [[ -n "$llm_model" ]] && ! ollama_has_model "$llm_model"; then
            info "Pulling $llm_model..."
            ollama_pull_model "$llm_model" || { warning "ollama pull $llm_model failed."; ok=0; }
        fi
    fi

    if [[ "$ok" -eq 1 ]]; then
        RESTORE_OLLAMA_DONE=1
        success "Ollama ready for $who."
    else
        warning "Ollama isn't fully set up."
        restore_disable_ollama_modules "$oc_conf" "$llm_conf"
    fi
}

restore_disable_ollama_modules() {

    # $1 = mod-ollama-chat conf, $2 = mod-llm-chatter conf (either may
    # be empty). Turns off the ones that are on.

    local oc_conf="$1" llm_conf="$2"

    if [[ -n "$oc_conf" ]] && [[ "$(read_key_value "$oc_conf" "OllamaChat.Enable")" == "1" ]]; then
        conf_set_value "$oc_conf" "OllamaChat.Enable" 0
        RESTORE_OLLAMA_DISABLED+=("mod-ollama-chat")
    fi

    if [[ -n "$llm_conf" ]] && [[ "$(read_key_value "$llm_conf" "LLMChatter.Enable")" == "1" ]]; then
        conf_set_value "$llm_conf" "LLMChatter.Enable" 0
        RESTORE_OLLAMA_DISABLED+=("mod-llm-chatter")
    fi

    if [[ ${#RESTORE_OLLAMA_DISABLED[@]} -gt 0 ]]; then
        info "Disabled until Ollama is set up: ${RESTORE_OLLAMA_DISABLED[*]}."
    fi
}

restore_config_notes() {

    [[ -n "$RESTORE_DIR" ]] || return 0

    echo
    echo "Restore summary"
    echo "────────────────────────────────────────"

    if [[ ${#RESTORE_INSTALLED[@]} -gt 0 ]]; then
        success "Modules: ${RESTORE_INSTALLED[*]}"
    fi

    if [[ ${#RESTORE_FAILED[@]} -gt 0 ]]; then
        warning "Could NOT be installed: ${RESTORE_FAILED[*]}"
        info "Install them later from Modules (the repository or commit may be gone)."
    fi

    echo
    info "Still to do by hand:"
    echo "    - Start the server, then set up AutoSleep and AutoBackup again (their menus)."

    local m
    for m in mod-ollama-chat mod-llm-chatter; do
        [[ " ${RESTORE_INSTALLED[*]} " == *" $m "* ]] || continue
        [[ "${RESTORE_OLLAMA_DONE:-0}" == "1" ]] && continue
        if [[ " ${RESTORE_OLLAMA_DISABLED[*]:-} " == *" $m "* ]]; then
            echo "    - $m: installed DISABLED (Ollama not set up). Modules >"
            echo "      $m > Configure, then Enable/Disable."
        elif [[ "$m" == "mod-ollama-chat" ]] || [[ "$(read_key_value "$(llm_chatter_conf_path)" "LLMChatter.Provider")" == "ollama" ]]; then
            echo "    - $m: Modules > $m > Configure (sets up the ac-ollama"
            echo "      container and the model)."
        fi
    done

    if [[ " ${RESTORE_INSTALLED[*]} " == *" mod-playerbots-city-life "* ]]; then
        echo "    - mod-playerbots-city-life: its SQL is applied on the first Start."
    fi

    if [[ " ${RESTORE_INSTALLED[*]} " == *" mod-ah-bot-plus "* ]]; then
        echo "    - mod-ah-bot-plus: its character comes back with the database backup."
    fi

    if command -v rclone >/dev/null 2>&1; then
        :
    else
        echo "    - rclone is not installed here: AutoBackup > Remote backup, if you use it."
    fi

    rm -rf "$RESTORE_DIR"
    RESTORE_DIR=""
}

install_server() {

    header

    echo "Install"
    echo "────────────────────────────────────────"
    echo

    if [[ -d "$CORE_DIR" ]]; then

        warning "AzerothCore already exists."
        echo
        echo "  $CORE_DIR"

        pause
        return

    fi

    local install_mode=""

    while [[ -z "$install_mode" ]]; do

        echo "  1  New install"
        echo "  2  Restore from a backup"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " install_mode || exit 0

        case "$install_mode" in
            1)
                install_mode="new"
                ;;
            2)
                install_mode="restore"
                echo
                info "Restore reinstalls your modules and settings from a configuration"
                info "backup (azerothcore-config-<date>.tar.gz), then its database backup."
                if ! restore_config_choose; then
                    install_mode=""
                    echo
                fi
                ;;
            0)
                return
                ;;
            *)
                error "Invalid selection."
                install_mode=""
                echo
                ;;
        esac

    done

    echo

    if ! install_dependencies; then

        pause
        return

    fi

    info "Cloning AzerothCore..."
    echo
    echo "  Repository: $CORE_REPO"
    echo "  Branch:     $CORE_BRANCH"
    echo

    git clone \
        --branch "$CORE_BRANCH" \
        "$CORE_REPO" \
        "$CORE_DIR"

    if [[ $? -ne 0 ]]; then

        error "Failed to clone AzerothCore."

        pause
        return

    fi

    success "AzerothCore cloned."
    restore_config_pin_core

    echo

    configure_timezone
    configure_database_env
    prepare_directories

    echo

    info "Installing mod-playerbots..."
    echo

    if ! install_playerbots; then

        error "Playerbot installation failed."

        pause
        return

    fi

    restore_config_pin_playerbots

    echo

    info "Preparing Docker Compose override for Playerbots..."

    write_playerbots_docker_override

    echo

    info "Preparing Playerbots SQL..."

    if ! check_playerbots_sql; then

        error "Playerbots SQL is missing."

        pause
        return

    fi

    install_playerbots_standard_sql

    echo

    info "Preparing Playerbots configuration..."

    prepare_playerbots_config

    restore_config_apply

    echo

    # --------------------------------------------------------
    # Permissions BEFORE Docker build/import.
    # --------------------------------------------------------

    info "Fixing Docker permissions..."

    if ! fix_permissions; then

        error "Permission setup failed."

        pause
        return

    fi

    echo

    # --------------------------------------------------------
    # Build
    # --------------------------------------------------------

    info "Starting initial Docker build..."
    echo

    run_build "Build"

    local result=$?

    echo

    if [[ "$result" -ne 0 ]]; then

        error "Installation failed during build."
        echo
        info "Install only runs on a clean folder. Removing this unfinished install"
        info "lets you run it again (your backups in $BACKUP_DIR are kept)."

        if confirm "Remove the unfinished install now?"; then
            remove_core_dir && success "Removed. Run Install again."
        else
            info "Kept. To try again later: Setup > Uninstall, then Install."
        fi

        pause
        return

    fi

    success "Docker build completed."

    echo

    # --------------------------------------------------------
    # Restore mode: the database backup (no skip)
    # --------------------------------------------------------

    if [[ "$install_mode" == "restore" ]]; then

        mkdir -p "$BACKUP_DIR"

        until restore_database_required; do
            echo
            confirm "Try the database restore again?" && continue
            warning "The server is installed, but WITHOUT your database."
            info "Restore it with Server > Restore before starting the server:"
            echo "  $BACKUP_DIR/$RESTORE_DB_FILE"
            break
        done

        echo

    fi

    [[ "$install_mode" == "restore" ]] && restore_setup_ollama

    restore_config_notes

    # --------------------------------------------------------
    # Start
    # --------------------------------------------------------

    if confirm "Start the server now?"; then

        start_server

    else

        echo
        info "Server remains OFFLINE."
        info "Use Start when you want to run AzerothCore."

        pause

    fi
}

# ============================================================
# Uninstall
# ============================================================

# ============================================================
# Uninstall
# ============================================================

cleanup_sleep_backup_services() {

    # The Sleep and Backup sections install systemd services
    # against this install. Leaving them running after an
    # uninstall just means broken loops (nothing left to
    # pause/back up), so remove them as part of the uninstall.

    local units=(
        ac-manager-sleep-proxy.service
        ac-manager-sleep.service
        ac-manager-backup.timer
        ac-manager-backup.service
    )

    local found=()
    local unit

    for unit in "${units[@]}"; do
        [[ -f "/etc/systemd/system/$unit" ]] && found+=("$unit")
    done

    [[ ${#found[@]} -eq 0 ]] && return 0

    echo
    info "Also stopping and removing Sleep/Backup section services for this server:"
    for unit in "${found[@]}"; do
        echo "    - $unit"
    done

    ensure_sudo_cached "Removing the AutoSleep/AutoBackup systemd services" || return 1

    for unit in "${found[@]}"; do
        sudo systemctl disable --now "$unit" 2>/dev/null || true
        sudo rm -f "/etc/systemd/system/$unit"
    done

    sudo systemctl daemon-reload

    success "Sleep/Backup services stopped and removed."

    return 0
}

human_age() {

    # $1 = epoch seconds. Prints "5 min", "3 h" or "2 days" ago.

    local now diff
    now="$(date +%s)"
    diff=$((now - $1))
    (( diff < 0 )) && diff=0

    if (( diff < 3600 )); then
        echo "$((diff / 60)) min ago"
    elif (( diff < 86400 )); then
        echo "$((diff / 3600)) h ago"
    else
        echo "$((diff / 86400)) day(s) ago"
    fi
}

show_last_backups_before_delete() {

    # Shown before anything is deleted: the newest backup actually on
    # disk, and the newest one actually on the rclone remote (queried
    # live, not taken from the log), so it's clear what survives.

    local newest="" size mtime
    local newest_name=""

    echo "Last backups"
    echo "────────────────────────────────────────"

    # --- Local -------------------------------------------------

    if [[ -d "$BACKUP_DIR" ]]; then
        newest="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-*.sql' -size +0 2>/dev/null | sort -r | head -n1)"
    fi

    if [[ -n "$newest" ]]; then

        newest_name="$(basename "$newest")"
        size="$(du -h "$newest" | cut -f1)"
        mtime="$(stat -c %Y "$newest" 2>/dev/null)"

        info "Local : $newest_name  ($size, $(date -d "@$mtime" '+%Y-%m-%d %H:%M' 2>/dev/null), $(human_age "$mtime"))"
        echo "        in $BACKUP_DIR"
        echo "        (this folder is NOT deleted by uninstall)"

    else

        warning "Local : no backups found in $BACKUP_DIR"

    fi

    local newest_cfg=""
    [[ -d "$BACKUP_DIR" ]] &&
        newest_cfg="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-config-*.tar.gz' -size +0 2>/dev/null | sort -r | head -n1)"

    if [[ -n "$newest_cfg" ]]; then
        info "Config: $(basename "$newest_cfg")  (modules + settings, restorable from Setup > Install)"
    else
        warning "Config: no configuration backup yet (Server > Backup creates one)."
    fi

    # --- Remote ------------------------------------------------

    if [[ -z "${RCLONE_REMOTE:-}" ]]; then

        warning "Remote: not configured -- there is no copy outside this machine."

    elif ! command -v rclone >/dev/null 2>&1; then

        warning "Remote: $RCLONE_REMOTE is configured but rclone is not installed -- can't check it."

    else

        local raw rc listing remote_latest remote_time remote_size remote_name

        raw="$(rclone_run_timeout 30 lsf "$RCLONE_REMOTE" --files-only --format "tsp" --separator "|" 2>/dev/null)"
        rc=$?

        listing="$(awk -F'|' '$3 ~ /^azerothcore-.*\.sql$/' <<< "$raw" | sort -t'|' -k3 -r)"

        if [[ "$rc" -ne 0 ]]; then

            warning "Remote: could not query $RCLONE_REMOTE (offline or not authorized?) -- not verified."

            local logged
            logged="$(grep "Uploaded to remote:" "$LOG_FILE" 2>/dev/null | tail -n1)"
            [[ -n "$logged" ]] && echo "        last upload in the log (not verified): $logged"

        elif [[ -z "$listing" ]]; then

            warning "Remote: $RCLONE_REMOTE is reachable but has no backups."

        else

            remote_latest="$(head -n1 <<< "$listing")"
            IFS="|" read -r remote_time remote_size remote_name <<< "$remote_latest"

            info "Remote: $remote_name  ($(numfmt --to=iec "$remote_size" 2>/dev/null || echo "${remote_size} B"), $remote_time)"
            echo "        at $RCLONE_REMOTE  (verified now)"

            if [[ -n "$newest_name" ]] && [[ "$remote_name" != "$newest_name" ]]; then
                if grep -q "|$newest_name\$" <<< "$listing"; then
                    echo "        the newest local backup is also on the remote."
                else
                    warning "The newest local backup ($newest_name) is NOT on the remote."
                fi
            elif [[ -n "$newest_name" ]]; then
                echo "        it matches the newest local backup."
            fi

        fi

    fi

    echo
}

remove_core_dir() {

    # Deletes the AzerothCore folder. Files created by the database
    # container may belong to another user, so if a plain delete
    # leaves anything behind, retry with sudo. Only reports success
    # when the folder is really gone.

    rm -rf -- "$CORE_DIR" 2>/dev/null

    if [[ -e "$CORE_DIR" ]]; then
        warning "Some files couldn't be deleted as your user (they belong to the containers)."
        ensure_sudo_cached "Removing the root-owned files in $CORE_DIR" &&
            sudo rm -rf -- "$CORE_DIR"
    fi

    if [[ -e "$CORE_DIR" ]]; then
        error "Could not delete $CORE_DIR. Remove it manually: sudo rm -rf \"$CORE_DIR\""
        return 1
    fi

    return 0
}

remove_uninstall_images() {

    # $1 = compose project name, then the images. Removes each one; an
    # image another container still uses (another program's) is kept --
    # no force.

    local project="$1" image n_removed=0
    shift

    [[ $# -eq 0 ]] && return 0

    info "Removing the Docker images..."

    for image in "$@"; do
        [[ -z "$image" ]] && continue
        docker image inspect "$image" >/dev/null 2>&1 || continue
        if docker rmi "$image" >/dev/null 2>&1; then
            n_removed=$((n_removed + 1))
        else
            info "  Kept $image (another container uses it)."
        fi
    done

    # Untagged leftovers of this server's builds only (other programs'
    # images are never touched).
    if [[ -n "$project" ]]; then
        docker image prune -f --filter "label=com.docker.compose.project=$project" >/dev/null 2>&1 || true
    fi

    success "$n_removed Docker image(s) removed."
    return 0
}

uninstall_server() {

    update_check_wait   # the main menu's check uses git in these folders

    # Always a full removal (server files, database, client data).
    # First it offers a final database + configuration backup; then the
    # DELETE confirmation. The backups/ folder is never touched.

    header

    check_core || {
        pause
        return
    }

    echo "Uninstall"
    echo "────────────────────────────────────────"
    echo

    # --- Final backup (asked) -------------------------------

    local backup_ok=0 answer

    read -r -p "Make a final backup (database + configuration) first? [Y/n] " answer || exit 0

    if [[ -z "$answer" || "$answer" =~ ^[Yy] ]]; then

        echo
        info "Final backup into:"
        echo "    $BACKUP_DIR"
        echo

        if check_docker >/dev/null 2>&1; then

            if ! compose ps --status running --services 2>/dev/null | grep -qx "ac-database"; then
                info "Starting the database for the backup..."
                compose up -d ac-database >/dev/null 2>&1
                wait_for_database >/dev/null 2>&1
            fi

            do_backup 0 && backup_ok=1

        fi

        echo

        if [[ "$backup_ok" -ne 1 ]]; then

            error "The final backup failed."
            echo

            if ! confirm "Continue with the uninstall WITHOUT a final backup?"; then
                info "Nothing was deleted."
                pause
                return
            fi

            echo

        fi

    else

        warning "No final backup: the existing backups in $BACKUP_DIR are kept."
        echo

    fi

    show_last_backups_before_delete

    echo
    warning "This will permanently delete:"
    echo "    - The AzerothCore server files (source, config, docker-compose)"
    echo "    - The ENTIRE DATABASE (all accounts, characters, guilds, mail, everything)"
    echo "    - The client data and Ollama models (volumes/)"
    echo "    - Its Docker images (AzerothCore, MySQL, Ollama)"
    echo

    local confirm_word

    read -r -p "Type DELETE to confirm: " confirm_word || exit 0

    if [[ "$confirm_word" != "DELETE" ]]; then
        warning "Not confirmed. Nothing was deleted."
        [[ "$backup_ok" -eq 1 ]] && info "The backup just made stays in $BACKUP_DIR."
        pause
        return
    fi

    # --- Removal --------------------------------------------

    echo

    # Asked once, before anything is removed: the services live in
    # /etc/systemd and the database files belong to the containers.
    ensure_sudo_cached "Uninstalling (removing services and root-owned files)" || { pause; return; }

    cleanup_sleep_backup_services

    # The images the server's containers use (built AzerothCore ones,
    # mysql, ollama), listed before the compose files are gone.
    local -a images=()
    local project
    mapfile -t images < <(compose config --images 2>/dev/null | sort -u)
    project="$(compose config 2>/dev/null | awk '/^name:/ {print $2; exit}')"

    compose down --volumes 2>/dev/null || true

    remove_uninstall_images "$project" "${images[@]}"

    remove_core_dir || { pause; return; }

    echo
    success "AzerothCore completely removed."
    [[ "$backup_ok" -eq 1 ]] && info "The final backup is in $BACKUP_DIR (Setup > Install can restore it)."

    pause
}

# ============================================================
# Main menu
# ============================================================

# ============================================================
# Configure
# ============================================================

configure_server() {

    while true; do

        header
        echo "Configure"
        echo "────────────────────────────────────────"
        echo

        echo "  1  Realm (name, type, MOTD)"
        echo
        echo "  2  Change performance (CPU threads, visibility)"
        echo "  3  Change creatures (health, damage, behaviour)"
        echo "  4  Change XP rates"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) realm_menu ;;
            2) perf_menu ;;
            3) creatures_menu ;;
            4) xp_rates_menu ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

# ------------------------------------------------------------
# XP rates (worldserver.conf)
# ------------------------------------------------------------

XP_RATE_KEYS=(
    "Rate.XP.Kill|Killing creatures"
    "Rate.XP.Quest|Quests"
    "Rate.XP.Quest.DF|Dungeon Finder (LFG) quests"
    "Rate.XP.Explore|Discovering new areas"
    "Rate.XP.Pet|Hunter pets"
)

worldserver_conf_path() {
    echo "$CORE_DIR/env/dist/etc/worldserver.conf"
}

xp_rate_default() {

    # $1 = key. The default comes from worldserver.conf.dist (the
    # file shipped with the server); falls back to 1.

    local dist="$CORE_DIR/env/dist/etc/worldserver.conf.dist" value=""

    [[ -f "$dist" ]] && value="$(read_key_value "$dist" "$1")"

    echo "${value:-1}"
}

valid_xp_rate() {
    [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

show_xp_rates() {

    # $1 = worldserver.conf. Prints the notes table: each rate, what
    # it affects, the current value and the default.

    local conf="$1" entry key label current default

    printf "  %-18s %-30s %8s %9s\n" "Setting" "Applies to" "Current" "Default"
    echo "  ──────────────────────────────────────────────────────────────"

    for entry in "${XP_RATE_KEYS[@]}"; do

        IFS="|" read -r key label <<< "$entry"

        current="$(read_key_value "$conf" "$key")"
        default="$(xp_rate_default "$key")"

        printf "  %-18s %-30s %8s %9s\n" "$key" "$label" "${current:-?}" "$default"

    done

    echo
}

set_xp_rate() {

    # $1 = conf, $2 = key, $3 = value.
    conf_set_value "$1" "$2" "$3"
}

xp_rates_menu() {

    while true; do

        header
        echo "Change XP rates"
        echo "────────────────────────────────────────"
        echo

        local conf
        conf="$(worldserver_conf_path)"

        if [[ ! -f "$conf" ]]; then
            error "worldserver.conf not found at: $conf"
            info "It's created the first time the server starts. Start the server"
            info "once (Server > Start), then come back here."
            pause
            return 1
        fi

        info "Notes"
        echo "  - Each value is a multiplier: 1 = default (normal XP), 2 = double,"
        echo "    0.5 = half, 0 = no XP from that source."
        echo "  - Battleground XP rates are separate and are not changed here."
        echo "  - Applies on the next worldserver restart (Server > Restart)."
        echo "  - Option 2 multiplies every rate by a factor, keeping the differences"
        echo "    between them (e.g. x2 turns 1 / 2 / 0.5 into 2 / 4 / 1)."
        echo "  - Option 4 puts every rate back to its default."
        echo

        show_xp_rates "$conf"

        echo "  1  Set all rates to one value"
        echo "  2  Multiply all rates by a factor"
        echo "  3  Set a single rate"
        echo
        echo "  4  Reset all to default"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in

            1)
                local value entry key
                read -r -p "New value for all rates (e.g. 2): " value

                if ! valid_xp_rate "$value"; then
                    error "Enter a plain number (e.g. 1, 2, 0.5)."
                    pause
                    continue
                fi

                [[ "$value" == "0" ]] && warning "0 means no XP at all from these sources."

                if confirm "Set all XP rates to $value?"; then
                    for entry in "${XP_RATE_KEYS[@]}"; do
                        IFS="|" read -r key _ <<< "$entry"
                        set_xp_rate "$conf" "$key" "$value"
                    done
                    success "All XP rates set to $value."
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            2)
                local factor entry key current result
                read -r -p "Multiply all rates by (e.g. 2 = double, 0.5 = half): " factor

                if ! valid_xp_rate "$factor"; then
                    error "Enter a plain number (e.g. 2, 0.5)."
                    pause
                    continue
                fi

                [[ "$factor" == "0" ]] && warning "0 would set every rate to 0 (no XP at all)."

                if confirm "Multiply all XP rates by $factor?"; then
                    for entry in "${XP_RATE_KEYS[@]}"; do
                        IFS="|" read -r key _ <<< "$entry"
                        current="$(read_key_value "$conf" "$key")"
                        valid_xp_rate "$current" || current="$(xp_rate_default "$key")"
                        result="$(awk -v a="$current" -v b="$factor" 'BEGIN { printf "%.4f", a * b }' |
                                  sed -E 's/(\.[0-9]*[1-9])0+$/\1/; s/\.0+$//')"
                        set_xp_rate "$conf" "$key" "$result"
                        echo "  $key: $current -> $result"
                    done
                    success "XP rates multiplied by $factor."
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            3)
                local n i=1 entry key label value
                echo
                for entry in "${XP_RATE_KEYS[@]}"; do
                    IFS="|" read -r key label <<< "$entry"
                    echo "  $i  $key  ($label)"
                    i=$((i + 1))
                done
                echo
                read -r -p "Which one: " n

                if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#XP_RATE_KEYS[@]} )); then
                    error "Invalid selection."
                    pause
                    continue
                fi

                IFS="|" read -r key label <<< "${XP_RATE_KEYS[$((n - 1))]}"
                read -r -p "New value for $key [default $(xp_rate_default "$key")]: " value

                if ! valid_xp_rate "$value"; then
                    error "Enter a plain number (e.g. 1, 2, 0.5)."
                    pause
                    continue
                fi

                set_xp_rate "$conf" "$key" "$value"
                success "$key set to $value."
                warning "Restart ac-worldserver for the change to take effect."
                pause
                ;;

            4)
                local entry key
                if confirm "Reset all XP rates to their default?"; then
                    for entry in "${XP_RATE_KEYS[@]}"; do
                        IFS="|" read -r key _ <<< "$entry"
                        set_xp_rate "$conf" "$key" "$(xp_rate_default "$key")"
                    done
                    success "XP rates reset to default."
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            0) return ;;

            *)
                error "Invalid selection."
                sleep 1
                ;;

        esac

    done
}

# ------------------------------------------------------------
# Performance: CPU threads and visibility (worldserver.conf)
# ------------------------------------------------------------

# key|label|kind (threads or distance)
PERF_KEYS=(
    "MapUpdate.Threads|Map threads|threads"
    "CharacterDatabase.WorkerThreads|Character DB threads|threads"
    "Visibility.Distance.Continents|Visibility: world|distance"
    "Visibility.Distance.Instances|Visibility: dungeons|distance"
    "Visibility.Distance.BGArenas|Visibility: battlegrounds|distance"
)

perf_cpu_threads() {
    local n
    n="$(nproc 2>/dev/null)"
    [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) || n=1
    echo "$n"
}

perf_suggested() {

    # $1 = key. Suggested value for this machine: map threads about a
    # third of the CPU threads, between 2 and 4 (more spreads onto
    # efficiency cores and leaves less for the database and Ollama);
    # 2 character DB threads; the distances keep their default.

    local cpus s
    cpus="$(perf_cpu_threads)"

    case "$1" in
        MapUpdate.Threads)
            s=$(( cpus / 3 ))
            (( s < 2 )) && s=2
            (( s > 4 )) && s=4
            (( s > cpus )) && s="$cpus"
            echo "$s"
            ;;
        CharacterDatabase.WorkerThreads)
            (( cpus >= 2 )) && echo 2 || echo 1
            ;;
        *)
            xp_rate_default "$1"
            ;;
    esac
}

perf_min_visibility() {

    # $1 = conf. The core needs at least the largest aggro radius
    # (45 yards) times Rate.Creature.Aggro, rounded up.

    local aggro
    aggro="$(read_key_value "$1" "Rate.Creature.Aggro")"
    [[ "$aggro" =~ ^[0-9]+(\.[0-9]+)?$ ]] || aggro=1
    awk -v a="$aggro" 'BEGIN { v = 45 * a; i = int(v); if (v > i) i++; print i }'
}

perf_check_value() {

    # $1 = conf, $2 = key, $3 = value. Prints why it's not valid, or
    # nothing when it is.

    local conf="$1" key="$2" value="$3" kind="" entry k cpus min

    for entry in "${PERF_KEYS[@]}"; do
        IFS="|" read -r k _ kind <<< "$entry"
        [[ "$k" == "$key" ]] && break
    done

    if ! [[ "$value" =~ ^[0-9]+$ ]]; then
        echo "Enter a whole number."
        return
    fi

    if [[ "$kind" == "threads" ]]; then
        cpus="$(perf_cpu_threads)"
        if (( value < 1 || value > cpus )); then
            echo "Use 1 to $cpus (this machine has $cpus CPU threads)."
        fi
    else
        min="$(perf_min_visibility "$conf")"
        if (( value < min || value > 250 )); then
            echo "Use $min to 250 yards."
        fi
    fi
}

show_perf_settings() {

    # $1 = conf. Current, default and suggested value of each setting.

    local conf="$1" entry key label current cpus flag=0

    cpus="$(perf_cpu_threads)"

    printf "  %-32s %-26s %7s %8s %10s\n" "Setting" "Applies to" "Current" "Default" "Suggested"
    echo "  ─────────────────────────────────────────────────────────────────────────────────────"

    for entry in "${PERF_KEYS[@]}"; do

        IFS="|" read -r key label _ <<< "$entry"

        current="$(read_key_value "$conf" "$key")"

        if [[ "$key" == *Threads ]] && [[ "$current" =~ ^[0-9]+$ ]] && (( current > cpus )); then
            current="${current}!"
            flag=1
        fi

        printf "  %-32s %-26s %7s %8s %10s\n" "$key" "$label" "${current:-?}" \
            "$(xp_rate_default "$key")" "$(perf_suggested "$key")"

    done

    echo

    if [[ "$flag" -eq 1 ]]; then
        warning "Marked with !: more threads than this machine has ($cpus). Use the suggested value."
        echo
    fi
}

perf_warn() {
    # $1 = key, $2 = value. Heads-up for values that cost a lot.
    if [[ "$1" == "Visibility.Distance.Continents" ]] && (( $2 > 100 )); then
        warning "Above 100 yards in the world, every player and bot tracks more around it:"
        warning "with many bots this raises the CPU load noticeably."
    fi
}

perf_menu() {

    local choice

    while true; do

        header
        echo "Change performance (CPU threads, visibility)"
        echo "────────────────────────────────────────"
        echo

        local conf
        conf="$(worldserver_conf_path)"

        if [[ ! -f "$conf" ]]; then
            error "worldserver.conf not found at: $conf"
            info "It's created the first time the server starts. Start the server"
            info "once (Server > Start), then come back here."
            pause
            return 1
        fi

        info "Notes"
        echo "  - Map threads: CPU cores that move creatures, bots and fights. More"
        echo "    helps with many bots; keep some cores free for the database and Ollama."
        echo "  - Character DB threads: background saves of characters (bots too)."
        echo "  - Visibility: how far (yards) players, bots and creatures are sent to"
        echo "    you. Higher costs CPU with many bots. Range $(perf_min_visibility "$conf")-250."
        echo "  - This machine has $(perf_cpu_threads) CPU threads."
        echo "  - Applies on the next worldserver restart (Server > Restart)."
        echo

        show_perf_settings "$conf"

        echo "  1  Set a single value"
        echo "  2  Apply suggested values"
        echo
        echo "  3  Reset all to default"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in

            1)
                local n i=1 entry key label value why
                echo
                for entry in "${PERF_KEYS[@]}"; do
                    IFS="|" read -r key label _ <<< "$entry"
                    printf "  %s  %-32s (%s)\n" "$i" "$key" "$label"
                    i=$((i + 1))
                done
                echo
                read -r -p "Which one: " n

                if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#PERF_KEYS[@]} )); then
                    error "Invalid selection."
                    pause
                    continue
                fi

                IFS="|" read -r key label _ <<< "${PERF_KEYS[$((n - 1))]}"
                read -r -p "New value for $key [default $(xp_rate_default "$key")]: " value

                why="$(perf_check_value "$conf" "$key" "$value")"
                if [[ -n "$why" ]]; then
                    error "$why"
                    pause
                    continue
                fi

                perf_warn "$key" "$value"
                conf_set_value "$conf" "$key" "$value"
                success "$key set to $value."
                warning "Restart ac-worldserver for the change to take effect."
                pause
                ;;

            2|3)
                local entry key current target changes=0
                local what="suggested values"
                [[ "$choice" == "3" ]] && what="defaults"

                echo
                for entry in "${PERF_KEYS[@]}"; do
                    IFS="|" read -r key _ _ <<< "$entry"
                    current="$(read_key_value "$conf" "$key")"
                    if [[ "$choice" == "2" ]]; then
                        target="$(perf_suggested "$key")"
                    else
                        target="$(xp_rate_default "$key")"
                    fi
                    if [[ "$current" != "$target" ]]; then
                        echo "  $key: ${current:-?} -> $target"
                        changes=$((changes + 1))
                    fi
                done

                if [[ "$changes" -eq 0 ]]; then
                    info "Everything already has the $what."
                    pause
                    continue
                fi

                echo
                if confirm "Apply the $what?"; then
                    for entry in "${PERF_KEYS[@]}"; do
                        IFS="|" read -r key _ _ <<< "$entry"
                        if [[ "$choice" == "2" ]]; then
                            conf_set_value "$conf" "$key" "$(perf_suggested "$key")"
                        else
                            conf_set_value "$conf" "$key" "$(xp_rate_default "$key")"
                        fi
                    done
                    success "Performance settings set to the $what."
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            0) return ;;

            *)
                error "Invalid selection."
                sleep 1
                ;;

        esac

    done
}

# ------------------------------------------------------------
# Creatures: health, damage and behaviour (worldserver.conf)
# ------------------------------------------------------------

# label|key prefix. Health = <prefix>.HP; damage = <prefix>.Damage
# and <prefix>.SpellDamage, always set together.
CREATURE_TYPES=(
    "Normal|Rate.Creature.Normal"
    "Elite|Rate.Creature.Elite.Elite"
    "Rare|Rate.Creature.Elite.RARE"
    "Rare elite|Rate.Creature.Elite.RAREELITE"
    "World boss|Rate.Creature.Elite.WORLDBOSS"
)

# key|label|kind (mult, yards or onoff)
CREATURE_BEHAVIOUR=(
    "Rate.Creature.Aggro|Detection range (x)|mult"
    "CreatureLeashRadius|Chase distance (yards)|yards"
    "CreatureFamilyAssistanceRadius|Others join the fight (yards)|yards"
    "CreatureFamilyFleeAssistanceRadius|Fleeing, find help (yards)|yards"
    "Creature.Instance.TeleportToUnreachableTarget|Dungeons: teleport to unreachable target|onoff"
)

creature_value() {
    # $1 = conf, $2 = key. Its value, or the default when it's missing.
    local v
    v="$(read_key_value "$1" "$2")"
    [[ -n "$v" ]] || v="$(xp_rate_default "$2")"
    echo "$v"
}

creature_onoff() {
    [[ "$1" == "1" ]] && echo "on" || echo "off"
}

show_creature_settings() {

    # $1 = conf. Health / damage per creature type, then behaviour.

    local conf="$1" entry label prefix hp dmg spell def_hp def_dmg def key kind cur mixed=0

    printf "  %-15s %7s %9s %9s\n" "Creature type" "Health" "Damage" "Default"
    echo "  ───────────────────────────────────────────"

    for entry in "${CREATURE_TYPES[@]}"; do

        IFS="|" read -r label prefix <<< "$entry"

        hp="$(creature_value "$conf" "$prefix.HP")"
        dmg="$(creature_value "$conf" "$prefix.Damage")"
        spell="$(creature_value "$conf" "$prefix.SpellDamage")"

        if [[ "$dmg" != "$spell" ]]; then
            dmg="${dmg}*"
            mixed=1
        fi

        def_hp="$(xp_rate_default "$prefix.HP")"
        def_dmg="$(xp_rate_default "$prefix.Damage")"
        def="$def_hp"
        [[ "$def_hp" != "$def_dmg" ]] && def="$def_hp / $def_dmg"

        printf "  %-15s %7s %9s %9s\n" "$label" "$hp" "$dmg" "$def"

    done

    if [[ "$mixed" -eq 1 ]]; then
        echo
        warning "* = melee and spell damage differ (set by hand). Setting the damage"
        warning "    here makes them equal again."
    fi

    echo
    printf "  %-40s %8s %9s\n" "Behaviour" "Current" "Default"
    echo "  ───────────────────────────────────────────────────────────"

    for entry in "${CREATURE_BEHAVIOUR[@]}"; do

        IFS="|" read -r key label kind <<< "$entry"

        cur="$(creature_value "$conf" "$key")"
        def="$(xp_rate_default "$key")"

        if [[ "$kind" == "onoff" ]]; then
            cur="$(creature_onoff "$cur")"
            def="$(creature_onoff "$def")"
        fi

        printf "  %-40s %8s %9s\n" "$label" "$cur" "$def"

    done

    echo
}

creature_valid_mult() {
    [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

creature_pick_type() {

    # Prints the chosen CREATURE_TYPES entry; returns 1 on a wrong choice.

    local i=1 entry label n

    echo >&2
    for entry in "${CREATURE_TYPES[@]}"; do
        IFS="|" read -r label _ <<< "$entry"
        echo "  $i  $label" >&2
        i=$((i + 1))
    done
    echo >&2

    read -r -p "Which one: " n

    if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#CREATURE_TYPES[@]} )); then
        return 1
    fi

    echo "${CREATURE_TYPES[$((n - 1))]}"
}

creature_set_damage() {
    # $1 = conf, $2 = prefix, $3 = value. Melee and spell damage.
    conf_set_value "$1" "$2.Damage" "$3"
    conf_set_value "$1" "$2.SpellDamage" "$3"
}

creature_bot_hint() {
    # $1 = value. Reminder when a multiplier goes past 1.3.
    awk -v v="$1" 'BEGIN { exit !(v > 1.3) }' &&
        warning "Above 1.3 groups of bots start dying much more often."
    return 0
}

creatures_menu() {

    local choice

    while true; do

        header
        echo "Change creatures (health, damage, behaviour)"
        echo "────────────────────────────────────────"
        echo

        local conf
        conf="$(worldserver_conf_path)"

        if [[ ! -f "$conf" ]]; then
            error "worldserver.conf not found at: $conf"
            info "It's created the first time the server starts. Start the server"
            info "once (Server > Start), then come back here."
            pause
            return 1
        fi

        info "Notes"
        echo "  - Health and damage are multipliers: 1 = normal, 1.5 = +50%."
        echo "    \"Damage\" changes melee and spell damage together."
        echo "  - Elite includes dungeon bosses. mod-autobalance already scales"
        echo "    dungeons: if you use it, leave Elite at 1."
        echo "  - Your bots fight these creatures too: raise them slowly (1.2-1.3)."
        echo "  - Applies on the next worldserver restart."
        echo

        show_creature_settings "$conf"

        echo "  1  Set health / damage for a creature type"
        echo "  2  Set health / damage for all creature types"
        echo "  3  Set a behaviour value"
        echo
        echo "  4  Reset all to default"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in

            1)
                local picked label prefix hp dmg new_hp new_dmg
                if ! picked="$(creature_pick_type)"; then
                    error "Invalid selection."
                    pause
                    continue
                fi
                IFS="|" read -r label prefix <<< "$picked"

                hp="$(creature_value "$conf" "$prefix.HP")"
                dmg="$(creature_value "$conf" "$prefix.Damage")"

                read -r -p "Health for $label [current $hp, default $(xp_rate_default "$prefix.HP")]: " new_hp
                read -r -p "Damage for $label [current $dmg, default $(xp_rate_default "$prefix.Damage")]: " new_dmg
                new_hp="${new_hp:-$hp}"
                new_dmg="${new_dmg:-$dmg}"

                if ! creature_valid_mult "$new_hp" || ! creature_valid_mult "$new_dmg"; then
                    error "Enter a plain number (e.g. 1, 1.2, 0.8)."
                    pause
                    continue
                fi

                conf_set_value "$conf" "$prefix.HP" "$new_hp"
                creature_set_damage "$conf" "$prefix" "$new_dmg"
                success "$label: health $new_hp, damage $new_dmg."
                creature_bot_hint "$new_hp"; creature_bot_hint "$new_dmg"
                warning "Restart ac-worldserver for the change to take effect."
                pause
                ;;

            2)
                local new_hp new_dmg entry label prefix hp dmg changes=0
                read -r -p "Health for all creature types [Enter = keep each]: " new_hp
                read -r -p "Damage for all creature types [Enter = keep each]: " new_dmg

                if { [[ -n "$new_hp" ]] && ! creature_valid_mult "$new_hp"; } ||
                   { [[ -n "$new_dmg" ]] && ! creature_valid_mult "$new_dmg"; }; then
                    error "Enter a plain number (e.g. 1, 1.2, 0.8)."
                    pause
                    continue
                fi

                echo
                for entry in "${CREATURE_TYPES[@]}"; do
                    IFS="|" read -r label prefix <<< "$entry"
                    hp="$(creature_value "$conf" "$prefix.HP")"
                    dmg="$(creature_value "$conf" "$prefix.Damage")"
                    if [[ -n "$new_hp" && "$hp" != "$new_hp" ]]; then
                        echo "  $label: health $hp -> $new_hp"; changes=$((changes + 1))
                    fi
                    if [[ -n "$new_dmg" && "$dmg" != "$new_dmg" ]]; then
                        echo "  $label: damage $dmg -> $new_dmg"; changes=$((changes + 1))
                    fi
                done

                if [[ "$changes" -eq 0 ]]; then
                    info "Nothing to change."
                    pause
                    continue
                fi

                echo
                if confirm "Apply?"; then
                    for entry in "${CREATURE_TYPES[@]}"; do
                        IFS="|" read -r label prefix <<< "$entry"
                        [[ -n "$new_hp" ]] && conf_set_value "$conf" "$prefix.HP" "$new_hp"
                        [[ -n "$new_dmg" ]] && creature_set_damage "$conf" "$prefix" "$new_dmg"
                    done
                    success "Health / damage set for all creature types."
                    [[ -n "$new_hp" ]] && creature_bot_hint "$new_hp"
                    [[ -n "$new_dmg" ]] && creature_bot_hint "$new_dmg"
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            3)
                local i=1 n entry key label kind cur def value vis
                echo
                for entry in "${CREATURE_BEHAVIOUR[@]}"; do
                    IFS="|" read -r _ label _ <<< "$entry"
                    echo "  $i  $label"
                    i=$((i + 1))
                done
                echo
                read -r -p "Which one: " n

                if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#CREATURE_BEHAVIOUR[@]} )); then
                    error "Invalid selection."
                    pause
                    continue
                fi

                IFS="|" read -r key label kind <<< "${CREATURE_BEHAVIOUR[$((n - 1))]}"
                cur="$(creature_value "$conf" "$key")"
                def="$(xp_rate_default "$key")"

                if [[ "$kind" == "onoff" ]]; then
                    [[ "$cur" == "1" ]] && value=0 || value=1
                    conf_set_value "$conf" "$key" "$value"
                    success "$label: $(creature_onoff "$value")."
                    warning "Restart ac-worldserver for the change to take effect."
                    pause
                    continue
                fi

                read -r -p "New value for $label [current $cur, default $def]: " value

                if [[ "$kind" == "yards" ]]; then
                    if ! [[ "$value" =~ ^[0-9]+$ ]] || (( value > 200 )); then
                        error "Enter whole yards from 0 to 200 (0 = off)."
                        pause
                        continue
                    fi
                    (( value > 60 )) &&
                        warning "Over 60 yards, your bots' pulls will drag in a lot of creatures."
                else
                    if ! creature_valid_mult "$value"; then
                        error "Enter a plain number (e.g. 1, 1.2, 0.8)."
                        pause
                        continue
                    fi
                    vis="$(creature_value "$conf" "Visibility.Distance.Continents")"
                    if [[ "$vis" =~ ^[0-9]+$ ]] &&
                       awk -v a="$value" -v v="$vis" 'BEGIN { exit !(45 * a > v) }'; then
                        warning "The world visibility ($vis yards) must be at least 45 x $value."
                        warning "Raise it in Change performance, or the server may refuse it."
                    fi
                fi

                conf_set_value "$conf" "$key" "$value"
                success "$key set to $value."
                warning "Restart ac-worldserver for the change to take effect."
                pause
                ;;

            4)
                local entry label prefix key k cur def changes=0
                local -a keys=()

                for entry in "${CREATURE_TYPES[@]}"; do
                    IFS="|" read -r _ prefix <<< "$entry"
                    keys+=("$prefix.HP" "$prefix.Damage" "$prefix.SpellDamage")
                done
                for entry in "${CREATURE_BEHAVIOUR[@]}"; do
                    IFS="|" read -r key _ _ <<< "$entry"
                    keys+=("$key")
                done

                echo
                for k in "${keys[@]}"; do
                    cur="$(creature_value "$conf" "$k")"
                    def="$(xp_rate_default "$k")"
                    if [[ "$cur" != "$def" ]]; then
                        echo "  $k: $cur -> $def"
                        changes=$((changes + 1))
                    fi
                done

                if [[ "$changes" -eq 0 ]]; then
                    info "Everything already has its default."
                    pause
                    continue
                fi

                echo
                if confirm "Reset these to their default?"; then
                    for k in "${keys[@]}"; do
                        conf_set_value "$conf" "$k" "$(xp_rate_default "$k")"
                    done
                    success "Creature settings reset to default."
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            0) return ;;

            *)
                error "Invalid selection."
                sleep 1
                ;;

        esac

    done
}

# ------------------------------------------------------------
# Realm: name, type and Message of the Day
#
# Where each one lives (checked in the core's code):
#   - name: acore_auth.realmlist.name (database; authserver picks it
#     up on its next realm-list refresh, no restart).
#   - type: GameType in worldserver.conf. The worldserver writes it to
#     realmlist.icon at every start, so editing the database alone is
#     undone; the rules (PvP flags, FFA) also come from GameType.
#     Needs a worldserver restart.
#   - MOTD: acore_auth.motd (text per realm id, -1 = every realm; the
#     realm's own row wins), plus optional per-language rows in
#     motd_localized. Read at worldserver start ('@' splits lines);
#     ".server set motd" in game changes it live.
# ------------------------------------------------------------

REALM_TYPES=(
    "0|Normal (PvE)"
    "1|PvP"
    "6|Roleplay (RP)"
    "8|Roleplay PvP (RP-PvP)"
    "16|Free-for-all PvP (FFA)"
)

realm_type_label() {
    local entry
    for entry in "${REALM_TYPES[@]}"; do
        [[ "${entry%%|*}" == "$1" ]] && { echo "${entry#*|}"; return; }
    done
    [[ "$1" == "4" ]] && { echo "Normal (PvE)"; return; }
    echo "type $1"
}

sql_escape() {
    # For a value inside '...': doubles \ and '. Keeps apostrophes.
    local v="$1"
    v="${v//\\/\\\\}"
    v="${v//\'/\'\'}"
    printf '%s' "$v"
}

realm_db_query() {
    # $1 = SQL. Tab-separated rows, no header.
    compose exec -T ac-database mysql -N -B -uroot -p"$REALM_DB_PASSWORD" \
        --default-character-set=utf8mb4 -e "$1" 2>/dev/null
}

realm_current_id() {
    local id
    id="$(read_key_value "$(worldserver_conf_path)" "RealmID" 2>/dev/null)"
    echo "${id:-1}"
}

realm_set_name() {

    local realm_id="$1" current new_name
    current="$(realm_db_query "SELECT name FROM acore_auth.realmlist WHERE id = ${realm_id};")"

    echo
    read -r -p "New realm name [${current}]: " new_name || exit 0

    if [[ -z "$new_name" ]]; then
        info "Name unchanged."
        return 0
    fi

    if (( ${#new_name} > 32 )); then
        error "Keep it to 32 characters or less."
        return 1
    fi

    if realm_db_query "UPDATE acore_auth.realmlist SET name = '$(sql_escape "$new_name")' WHERE id = ${realm_id};" >/dev/null &&
       [[ "$(realm_db_query "SELECT name FROM acore_auth.realmlist WHERE id = ${realm_id};")" == "$new_name" ]]; then
        success "Realm name: $new_name"
        info "The authserver picks it up on its next realm-list refresh (no restart);"
        info "log out to the realm list to see it."
    else
        error "Failed to update the realm name."
        return 1
    fi
}

realm_set_type() {

    local ws current choice
    ws="$(worldserver_conf_path)"

    if [[ ! -f "$ws" ]]; then
        error "worldserver.conf doesn't exist yet -- start the server once first."
        return 1
    fi

    current="$(read_key_value "$ws" "GameType")"
    current="${current:-0}"

    echo
    echo "Realm type"
    echo "────────────────────────────────────────"
    info "Sets the rules (PvP flagging, free-for-all) and the type shown in the"
    info "realm list. Stored as GameType in worldserver.conf."
    echo

    local i=1 entry mark
    for entry in "${REALM_TYPES[@]}"; do
        mark=""
        [[ "${entry%%|*}" == "$current" ]] && mark="  [current]"
        [[ "$current" == "4" && "${entry%%|*}" == "0" ]] && mark="  [current]"
        echo "  $i  ${entry#*|}$mark"
        i=$((i + 1))
    done
    echo
    echo "  0  Back"
    echo

    read -r -p "Select: " choice || exit 0

    [[ "$choice" == "0" || -z "$choice" ]] && return 0

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#REALM_TYPES[@]} )); then
        error "Invalid selection."
        return 1
    fi

    local value="${REALM_TYPES[$((choice - 1))]%%|*}"

    if [[ "$value" == "$current" ]]; then
        info "Type unchanged."
        return 0
    fi

    conf_set_value "$ws" "GameType" "$value"
    success "Realm type: $(realm_type_label "$value") (GameType = $value)."
    warning "Restart the server to apply it (the worldserver reads it only at start)."
}

realm_set_motd() {

    local realm_id="$1" current line
    current="$(realm_db_query "SELECT text FROM acore_auth.motd WHERE realmid = ${realm_id} OR realmid = -1 ORDER BY realmid DESC LIMIT 1;")"

    echo
    echo "Message of the Day"
    echo "────────────────────────────────────────"
    info "Shown in the chat window when a player enters the world."
    info "One line per message line; colours as |cffRRGGBBtext|r."
    info "Type a single dot (.) on a line to finish, or nothing first to keep it."
    echo

    if [[ -n "$current" ]]; then
        echo "Current:"
        tr '@' '\n' <<< "$current" | sed 's/^/    /'
        echo
    fi

    local -a lines=()
    local first=1

    while IFS= read -r -p "> " line; do
        if [[ "$first" -eq 1 ]] && [[ -z "$line" ]]; then
            info "MOTD unchanged."
            return 0
        fi
        first=0
        [[ "$line" == "." ]] && break
        lines+=("${line//@/}")
    done

    [[ ${#lines[@]} -gt 0 ]] || { info "MOTD unchanged."; return 0; }

    # '@' is the core's line separator.
    local text
    text="$(IFS='@'; echo "${lines[*]}")"

    if ! realm_db_query "REPLACE INTO acore_auth.motd (realmid, text) VALUES (${realm_id}, '$(sql_escape "$text")');" >/dev/null; then
        error "Failed to save the MOTD."
        return 1
    fi

    success "MOTD saved for realm ${realm_id}."

    # A translated MOTD for the player's client language wins over this one.
    local localized
    localized="$(realm_db_query "SELECT GROUP_CONCAT(locale) FROM acore_auth.motd_localized WHERE realmid = ${realm_id} OR realmid = -1;")"

    if [[ -n "$localized" ]] && [[ "$localized" != "NULL" ]]; then
        warning "There are translated MOTDs ($localized): clients in those languages see them instead."
        if confirm "Remove them, so everyone sees this one?"; then
            realm_db_query "DELETE FROM acore_auth.motd_localized WHERE realmid = ${realm_id} OR realmid = -1;" >/dev/null &&
                success "Translated MOTDs removed."
        fi
    fi

    info "Applies on the next worldserver start (Restart); in game a GM can use"
    info ".server set motd to change it live."
}

realm_menu() {

    header
    echo "Realm"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }

    if ! compose ps --status running --services 2>/dev/null | grep -qx "ac-database"; then
        error "ac-database is not running."
        info "Start the server first."
        pause
        return 1
    fi

    REALM_DB_PASSWORD="$(get_db_password)"

    if [[ -z "$REALM_DB_PASSWORD" ]]; then
        error "Could not read the database password."
        pause
        return 1
    fi

    local realm_id choice
    realm_id="$(realm_current_id)"

    while true; do

        header
        echo "Realm"
        echo "────────────────────────────────────────"
        echo

        local name type motd
        name="$(realm_db_query "SELECT name FROM acore_auth.realmlist WHERE id = ${realm_id};")"
        type="$(read_key_value "$(worldserver_conf_path)" "GameType" 2>/dev/null)"
        motd="$(realm_db_query "SELECT text FROM acore_auth.motd WHERE realmid = ${realm_id} OR realmid = -1 ORDER BY realmid DESC LIMIT 1;")"

        info "Realm id : $realm_id"
        info "Name     : ${name:-<not found>}"
        info "Type     : $(realm_type_label "${type:-0}")"
        info "MOTD     : ${motd//@/ | }"
        echo

        echo "  1  Name"
        echo "  2  Type (Normal, PvP, Roleplay...)"
        echo "  3  Message of the Day"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) realm_set_name "$realm_id"; pause ;;
            2) realm_set_type; pause ;;
            3) realm_set_motd "$realm_id"; pause ;;
            0) return ;;
            *) error "Invalid selection."; sleep 1 ;;
        esac

    done
}


print_server_status() {

    local running

    if [[ -d "$CORE_DIR" ]] &&
       [[ -f "$CORE_DIR/docker-compose.yml" ]]; then

        # One question to Docker Compose for both lines.
        running="$(compose ps --status running --services 2>/dev/null)"

        if grep -qx "ac-worldserver" <<< "$running"; then

            echo -e "Server      ${GREEN}● ONLINE${RESET}"

        elif is_container_paused "ac-worldserver"; then

            echo -e "Server      ${YELLOW}● SLEEPING${RESET}"

        else

            echo -e "Server      ${RED}● OFFLINE${RESET}"

        fi

        if grep -qx "ac-database" <<< "$running"; then

            echo -e "Database    ${GREEN}● ONLINE${RESET}"

        else

            echo -e "Database    ${RED}● OFFLINE${RESET}"

        fi

    else

        echo -e "Server      ${DIM}○ NOT INSTALLED${RESET}"

    fi
}

main_menu() {

    while true; do

        header

        print_server_status

        echo
        echo "  1  Start"
        echo "  2  Stop"
        echo "  3  Restart"
        echo "  4  Status"
        echo "  5  Logs"

        echo
        echo "  6  Backup"
        echo "  7  Restore"

        echo
        echo "  8  Configure"

        echo
        echo "  0  Back"

        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in

            1)
                start_server
                ;;

            2)
                stop_server
                ;;

            3)
                restart_server
                ;;

            4)
                status_server
                ;;

            5)
                logs_server
                ;;

            6)
                backup_databases
                ;;

            7)
                restore_databases
                ;;

            8)
                configure_server
                ;;

            0)

                clear_screen
                return
                ;;

            *)

                error "Invalid selection."
                sleep 1
                ;;

        esac

    done
}

# ============================================================
# Command line mode
# ============================================================

server_usage() {
    echo "Usage: $(basename "$0") server [start|stop|restart|status|logs|backup|restore|configure]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  start          start the server"
    echo "  stop           stop the server"
    echo "  restart        restart the server"
    echo "  status         show container status"
    echo "  logs           follow the live logs"
    echo "  backup         database backup + configuration archive"
    echo "  restore        restore a database backup"
    echo "  configure      realm (name, type, MOTD), XP rates"
}

manager_dispatch() {

    case "${1:-}" in

        -h|--help)
            server_usage
            ;;

        start)
            start_server
            ;;

        stop)
            stop_server
            ;;

        restart)
            restart_server
            ;;

        status)
            status_server
            ;;

        logs)
            logs_server
            ;;

        backup)
            backup_databases
            ;;

        restore)
            restore_databases
            ;;

        configure)
            configure_server
            ;;

        "")
            main_menu
            ;;

        *)
            error "Unknown command: $1"
            echo
            server_usage
            exit 1
            ;;

    esac
}

# ============================================================
# SECTION: setup
# ============================================================

# ============================================================
# AzerothCore Setup
#
# Install, update, rebuild and uninstall of AzerothCore itself,
# kept apart from the day-to-day server controls.
# ============================================================

setup_menu() {

    local choice rc just_updated=0 had_updates

    # Re-opened after the script updated itself from Setup > Update:
    # carry on with the update.
    if [[ -n "${AC_SELF_UPDATED:-}" ]]; then
        update_core
        update_check_refresh
        [[ -z "$UPDATE_SUMMARY" ]] && just_updated=1
    fi

    # Opened straight from the command line: start the check here.
    [[ -z "$UPDATE_CHECK_STATE" ]] && update_check_start

    while true; do

        update_check_poll

        header "AzerothCore Setup"

        if [[ -d "$CORE_DIR" ]] &&
           [[ -f "$CORE_DIR/docker-compose.yml" ]]; then
            echo -e "Status   ${GREEN}● installed${RESET}"
        else
            echo -e "Status   ${DIM}○ not installed${RESET}"
        fi

        update_status_line "Updates  " "$just_updated"

        echo
        echo "  1  Rebuild"
        echo
        echo "  2  Update"
        echo
        echo "  3  Install"
        echo "  4  Uninstall"
        echo
        echo "  0  Back"
        echo

        menu_read
        rc=$?
        [[ "$rc" -eq 1 ]] && exit 0
        [[ "$rc" -eq 2 ]] && continue
        choice="$MENU_CHOICE"

        just_updated=0
        had_updates="$UPDATE_SUMMARY"

        case "$choice" in

            1) rebuild_server ;;
            2)
                update_core
                update_check_refresh
                [[ -n "$had_updates" && -z "$UPDATE_SUMMARY" ]] && just_updated=1
                ;;
            3)
                install_server
                update_check_refresh
                ;;
            4)
                uninstall_server
                update_check_refresh
                ;;

            0)
                return
                ;;

            *)
                error "Invalid selection."
                sleep 1
                ;;

        esac

    done
}

setup_usage() {
    echo "Usage: $(basename "$0") setup [install|update|rebuild|uninstall]"
    echo
    echo "  (no argument)   interactive menu"
    echo "  install         install AzerothCore + Playerbots (can restore a saved configuration)"
    echo "  update          update this script, then AzerothCore + Playerbots, each module and ac-ollama (asks one by one)"
    echo "  rebuild         rebuild the Docker images"
    echo "  uninstall       offer a final backup, then remove everything (server, database, images)"
}

setup_dispatch() {

    case "${1:-menu}" in

        menu)
            setup_menu
            ;;

        install)
            install_server
            ;;

        update)
            update_core
            ;;

        rebuild)
            rebuild_server
            ;;

        uninstall)
            uninstall_server
            ;;

        -h|--help|help)
            setup_usage
            ;;

        *)
            error "Unknown setup command: $1"
            echo
            setup_usage
            exit 1
            ;;

    esac
}

# ============================================================
# SECTION: modules
# ============================================================

# ============================================================
# Modules section
#
# Installs, removes, updates, and configures optional AzerothCore
# modules.
#
# mod-playerbots is also listed here (it's shown first, since
# it's required for the install), but only for its status and its
# Configure menu (individual bot settings) -- its actual
# install/remove/update lifecycle
# stays entirely in the Setup section, since it's a required
# dependency, not optional.
#
# Installed/removed modules get picked up automatically by the
# docker-compose.override.yml the Setup section generates (it
# mounts the whole modules/ directory into ac-worldserver,
# regardless of what's inside it) -- this section only manages
# what's on disk under modules/. Installing, removing or updating a
# module triggers the (mandatory) rebuild automatically, unless it's
# postponed (see rebuild_if_modules_changed).
#
# Usage:
#   ./azerothcore-manager.sh modules                interactive menu
#   ./azerothcore-manager.sh modules list           show install status of every module
#   ./azerothcore-manager.sh modules install <n>    clone a module
#   ./azerothcore-manager.sh modules remove <n>     remove a module
#   ./azerothcore-manager.sh modules update [name]  update one module, or all installed ones
# ============================================================


# ============================================================
# Modules
#
# mod-playerbots is NOT in this array on purpose -- it's required
# for the install and is cloned/updated by the Setup section.
# It's handled separately (see "mod-playerbots" section below)
# and listed first in the menu, but only for status + Configure.
# ============================================================

MODULES=(
    "mod-ah-bot-plus|https://github.com/NathanHandley/mod-ah-bot-plus.git|master"
    "mod-autobalance|https://github.com/azerothcore/mod-autobalance.git|master"
    "mod-challenge-modes|https://github.com/ZhengPeiRu21/mod-challenge-modes.git|master"
    "mod-individual-progression|https://github.com/ZhengPeiRu21/mod-individual-progression.git|master"
    "mod-dungeon-clear|https://github.com/jrad7/mod-dungeon-clear.git|master"
    "mod-playerbots-city-life|https://github.com/vrzgames/mod-playerbots-city-life.git|main"
    "mod-llm-chatter|https://github.com/Hokken/mod-llm-chatter.git|master"
    "mod-ollama-chat|https://github.com/DustinHendrickson/mod-ollama-chat.git|main"
    "mod-breaking-news-override|https://github.com/azerothcore/mod-breaking-news-override.git|master"
)















# ============================================================
# Core validation
# ============================================================











modules_db_query() {
    # $1 = db root password, $2 = SQL (can be multiple ;-separated
    # statements). Prints tab-separated result rows, no headers.
    local password="$1"
    local sql="$2"

    compose exec -T ac-database \
        mysql -uroot -p"$password" -Nse "$sql" \
        2>/dev/null
}

find_module() {

    # Prints "name|repo|branch" for an exact name match, empty if
    # not found. Never matches mod-playerbots -- that one isn't in
    # the array and is out of scope for this script on purpose.
    local wanted="$1"
    local module name

    for module in "${MODULES[@]}"; do
        IFS="|" read -r name _ _ <<< "$module"
        if [[ "$name" == "$wanted" ]]; then
            echo "$module"
            return 0
        fi
    done

    return 1
}

# ============================================================
# SQL duplicate cleanup
#
# AzerothCore's dbimport fails with "Duplicate filename" if the
# same SQL file exists both inside a module's own directory AND
# in data/sql/custom/. This removes any such duplicates so a
# rebuild (Setup > Rebuild) doesn't choke on it.
# ============================================================



# ============================================================
# Install / remove / update
# ============================================================

# Set to 1 by do_install / do_remove / do_update_one when a module's
# code actually changed. The caller then runs the (mandatory) rebuild
# once via rebuild_if_modules_changed.
MODULES_CHANGED=0

rebuild_if_modules_changed() {

    # $1 = "ask" (menus: Enter = rebuild now, "n" = postpone) or
    # empty (rebuild straight away). The CLI flag --no-rebuild
    # sets MODULES_SKIP_REBUILD=1 to postpone without asking.

    if [[ "$MODULES_CHANGED" -ne 1 ]]; then
        info "No module code changed -- no rebuild needed."
        return 0
    fi

    local postpone=0 answer

    if [[ "${MODULES_SKIP_REBUILD:-0}" -eq 1 ]]; then
        postpone=1
    elif [[ "${1:-}" == "ask" ]]; then
        echo
        read -r -p "Rebuild now? (needed for the change to work) [Y/n]: " answer
        [[ "$answer" =~ ^[Nn]$ ]] && postpone=1
    fi

    if [[ "$postpone" -eq 1 ]]; then
        warning "Rebuild postponed. The change won't take effect until you run"
        warning "Setup > Rebuild (azerothcore-manager.sh setup rebuild)."
        return 0
    fi

    MODULES_CHANGED=0

    echo
    info "Module changes need a rebuild -- starting it now..."

    check_docker || return 1

    info "Synchronizing Playerbots SQL..."

    if ! install_playerbots_standard_sql; then
        error "Playerbots SQL preparation failed. Run Setup > Rebuild manually."
        return 1
    fi

    echo
    fix_permissions

    if run_build "Rebuild"; then
        success "Rebuild finished."
        info "Start (or restart) the server to run with the new build."
        return 0
    fi

    error "Rebuild failed. Fix the error above and run Setup > Rebuild."
    return 1
}

do_install() {

    local name="$1" repo="$2" branch="$3"
    local target="$CORE_DIR/modules/$name"

    update_check_wait   # the main menu's check uses git too

    if [[ -d "$target" ]]; then
        warning "$name is already installed."
        return 0
    fi

    # The two LLM chat modules replace the same bot chatter: with both,
    # bots would answer twice and Ollama would get double the load.
    local other="" why1="" why2=""
    case "$name" in
        mod-llm-chatter)   other="mod-ollama-chat" ;;
        mod-ollama-chat)   other="mod-llm-chatter" ;;
    esac
    why1="both modules replace the bots' chatter, so"
    why2="bots would reply twice and the LLM would get double the load."

    if [[ -n "$other" ]] && [[ -d "$CORE_DIR/modules/$other" ]]; then
        warning "$other is installed: $why1"
        warning "$why2"
        info "Remove $other first (recommended), or install both anyway."
        if ! confirm "Install $name alongside $other anyway?"; then
            info "Cancelled."
            return 1
        fi
    fi

    mkdir -p "$CORE_DIR/modules"

    info "Installing $name..."

    if git clone --branch "$branch" "$repo" "$target"; then

        success "$name installed."
        MODULES_CHANGED=1

        clean_module_sql_duplicates

        local key
        key="$(module_enable_key "$name")"

        if [[ -n "$key" ]]; then

            local conf
            conf="$(ensure_module_conf_containing_key "$target" "$key")"

            if [[ -n "$conf" ]]; then

                sed -i -E "s|^${key//./\\.}[[:space:]]*=.*\$|${key} = 0|" "$conf"

                info "Installed disabled by default ($key = 0)."
                info "Enable it from this module's menu (Enable / Disable) when ready."

            fi

        fi

        if [[ "$name" == "mod-playerbots-city-life" ]]; then
            install_city_life_sql "$target"
        fi

        if [[ "$name" == "mod-llm-chatter" ]]; then
            show_llm_chatter_notes
            if confirm "Install Ollama, the bridge and configure everything now?"; then
                setup_llm_chatter || warning "Setup incomplete -- re-run it from this module's menu (Configure)."
            else
                info "Skipped. Run Configure in this module's menu later."
            fi
        fi

        if [[ "$name" == "mod-breaking-news-override" ]]; then
            echo
            info "Shows a news panel on the character selection screen. Write it from"
            info "this module's Configure (an example text is set up now)."
            setup_breaking_news || true
        fi

        if [[ "$name" == "mod-ollama-chat" ]]; then
            show_ollama_chat_notes
            if confirm "Install Ollama, pull a model and configure everything now?"; then
                setup_ollama_chat || warning "Setup incomplete -- re-run it from this module's menu (Configure)."
            else
                info "Skipped. Run Configure in this module's menu later."
            fi
        fi

        return 0

    fi

    error "Failed to install $name."

    return 1
}

install_city_life_sql() {

    # mod-playerbots-city-life keeps all its SQL under data/sql/manual/
    # on purpose (the core's database import doesn't apply it), so it's
    # applied here, following the module's README:
    #   - base seeds (world_city_life.sql, world_pvp_life.sql) only when
    #     their tables don't exist yet -- they reset the data;
    #   - the additive files (locations, Custom, Fishing) always: the
    #     README says they can be rerun safely and keep customizations;
    #   - the Custom character tables into acore_characters.
    # world_city_life_quest_zones.sql is only for very old installs.
    #
    # $1 = module dir. If the database (or acore_world) isn't there
    # yet, it's left for Start, which calls this again.

    local target="$1" quiet="${2:-0}"
    local dir="$target/data/sql/manual"

    [[ -d "$dir" ]] || { warning "City Life SQL folder not found: $dir"; return 1; }

    if ! check_docker >/dev/null 2>&1 ||
       ! compose ps --status running --services 2>/dev/null | grep -qx "ac-database"; then
        info "City Life SQL: the database isn't running -- it's applied on the next Start."
        return 1
    fi

    local password
    password="$(get_db_password)"
    [[ -n "$password" ]] || { warning "City Life SQL: could not read the database password."; return 1; }

    city_life_q() {
        compose exec -T ac-database mysql -N -uroot -p"$password" -e "$1" 2>/dev/null
    }

    city_life_table() {
        [[ "$(city_life_q "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$1' AND TABLE_NAME='$2';")" == "1" ]]
    }

    if [[ -z "$(city_life_q "SHOW DATABASES LIKE 'acore_world';")" ]]; then
        info "City Life SQL: acore_world doesn't exist yet -- it's applied on the next Start."
        return 1
    fi

    local applied=0 failed=() f db

    city_life_apply() {
        # $1 = database, $2 = file name
        [[ -f "$dir/$2" ]] || return 0
        if compose exec -T ac-database mysql -uroot -p"$password" "$1" < "$dir/$2" 2>/dev/null; then
            applied=$((applied + 1))
            [[ "$quiet" == "1" ]] || success "  $2 -> $1"
        else
            failed+=("$2")
            error "  $2 -> $1 failed"
        fi
    }

    [[ "$quiet" == "1" ]] || info "Applying the City Life SQL (see its README, Installation)..."

    city_life_table acore_world city_life_hub || city_life_apply acore_world world_city_life.sql
    city_life_table acore_world pvp_life_zone || city_life_apply acore_world world_pvp_life.sql

    for f in world_city_life_locations.sql world_city_life_custom.sql \
             world_city_life_legendary_stormwind.sql world_city_life_fishing.sql \
             world_city_life_fishing_spacing.sql; do
        city_life_apply acore_world "$f"
    done

    # Only where the PvP tables exist (README step 3).
    city_life_table acore_world pvp_life_zone && city_life_apply acore_world world_pvp_life_locations.sql

    for f in characters_city_life_custom.sql characters_city_life_custom_bots.sql; do
        city_life_apply acore_characters "$f"
    done

    if [[ ${#failed[@]} -gt 0 ]]; then
        error "City Life SQL: ${#failed[@]} file(s) failed: ${failed[*]}"
        return 1
    fi

    success "City Life SQL applied ($applied file(s))."
    return 0
}

city_life_sql_pending() {
    # True when the module is installed but its base tables are missing.
    [[ -d "$CORE_DIR/modules/mod-playerbots-city-life" ]] || return 1
    local password
    password="$(get_db_password)"
    [[ -n "$password" ]] || return 1
    [[ "$(compose exec -T ac-database mysql -N -uroot -p"$password" -e \
        "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='acore_world' AND TABLE_NAME='city_life_hub';" 2>/dev/null)" != "1" ]]
}

# ============================================================
# mod-dungeon-clear
# ============================================================

dungeon_clear_conf_path() {
    ensure_module_conf_containing_key "$CORE_DIR/modules/mod-dungeon-clear" "DungeonClear.DungeonQueueFill.AutoClear"
}

dungeon_clear_finder_label() {

    # $1 = conf -> off / fill only / fill + auto-clear

    local fill auto
    fill="$(read_key_value "$1" "DungeonClear.DungeonQueueFill.Enable")"
    auto="$(read_key_value "$1" "DungeonClear.DungeonQueueFill.AutoClear")"

    if [[ "$fill" != "1" ]]; then
        echo "off"
    elif [[ "$auto" == "1" ]]; then
        echo "fill + auto-clear"
    else
        echo "fill only"
    fi
}

dungeon_clear_set_finder() {

    # $1 = conf. The Dungeon Finder bot fill (DungeonQueueFill.Enable)
    # and whether the tank then runs the dungeon by itself (AutoClear).

    local conf="$1" choice fill auto

    echo
    info "Dungeon Finder: when you queue, bots fill the roles your party is"
    info "missing and join through the normal \"Dungeon Found\" popup."
    info "It changes the Dungeon Finder for the whole realm."
    info "Now: $(dungeon_clear_finder_label "$conf")"
    echo
    echo "  1  Off                (default: the Dungeon Finder as usual)"
    echo "  2  Fill only          (the bots follow you and assist)"
    echo "  3  Fill + auto-clear  (once inside, the tank runs the dungeon by itself)"
    echo
    echo "  0  Back"
    echo

    read -r -p "Select: " choice || return 0

    case "$choice" in
        1) fill=0; auto=0 ;;
        2) fill=1; auto=0 ;;
        3) fill=1; auto=1 ;;
        0|"") return 0 ;;
        *) error "Invalid selection."; return 1 ;;
    esac

    conf_set_value "$conf" "DungeonClear.DungeonQueueFill.Enable" "$fill"
    conf_set_value "$conf" "DungeonClear.DungeonQueueFill.AutoClear" "$auto"

    if [[ "$fill" == "1" ]] &&
       [[ "$(read_key_value "$conf" "DungeonClear.Enable")" != "1" ]]; then
        warning "mod-dungeon-clear itself is disabled: turn it on with Enable/Disable."
    fi

    success "Dungeon Finder: $(dungeon_clear_finder_label "$conf") (applies on the next worldserver restart)."
}

dungeon_clear_configure_menu() {

    local conf choice

    while true; do

        header "AzerothCore Modules"
        echo "mod-dungeon-clear: Configure"
        echo "────────────────────────────────────────"
        echo

        conf="$(dungeon_clear_conf_path)"

        if [[ -z "$conf" ]]; then
            error "mod_dungeon_clear.conf could not be prepared (is the module installed?)."
            pause
            return 1
        fi

        info "Dungeon Finder: $(dungeon_clear_finder_label "$conf")"
        echo
        echo "  1  Dungeon Finder (bot fill, auto-clear)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) dungeon_clear_set_finder "$conf"; pause ;;
            0) return 0 ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

# ============================================================
# mod-llm-chatter
#
# LLM-generated bot chat. Unlike a plain module, it needs a
# separate Python "bridge" process that talks to the LLM, so
# installing it also sets up:
#   - Ollama in the ac-ollama container (local LLM) + a model,
#   - an ac-llm-chatter-bridge service in docker-compose.override.yml
#     (python:3.11-slim, mounts the module's tools/ and the config dir),
#   - mod_llm_chatter.conf (provider, model, Ollama URL, database).
# https://github.com/Hokken/mod-llm-chatter
# ============================================================

LLM_CHATTER_DEFAULT_MODEL="qwen3.5:4b"
LLM_CHATTER_BLOCK_START="  # >>> ac-llm-chatter-bridge (managed by azerothcore-manager.sh)"
LLM_CHATTER_BLOCK_END="  # <<< ac-llm-chatter-bridge"

conf_set_value() {

    # $1 = conf path, $2 = key, $3 = value. Replaces the first
    # "key = ..." line, or appends it if the key isn't there. Done
    # in awk through the environment so values holding | & \ or
    # quotes (passwords, prompts) are written back untouched.

    local conf="$1" key="$2" value="$3" tmp
    tmp="$(mktemp)"

    K="$key" V="$value" awk '
        BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"]; done = 0 }
        {
            if (!done && index($0, k) == 1) {
                rest = substr($0, length(k) + 1)
                if (rest ~ /^[ \t]*=/) {
                    print k " = " v
                    done = 1
                    next
                }
            }
            print
        }
        END { if (!done) print k " = " v }
    ' "$conf" > "$tmp" && cat "$tmp" > "$conf"

    rm -f "$tmp"
}

# ------------------------------------------------------------
# Ollama (ac-ollama container)
#
# Both LLM modules use Ollama from its own container, ac-ollama,
# added to docker-compose.override.yml between markers. No port is
# published: only the AzerothCore containers reach it, by name, on
# the ac-network. Models live in volumes/ollama (re-downloadable,
# so they are not part of the backups).
# ------------------------------------------------------------

OLLAMA_CONTAINER="ac-ollama"
OLLAMA_BASE_URL="http://ac-ollama:11434"
OLLAMA_BLOCK_START="  # >>> ac-ollama (managed by azerothcore-manager.sh)"
OLLAMA_BLOCK_END="  # <<< ac-ollama"

ollama_container_configured() {
    grep -qF "$OLLAMA_BLOCK_START" "$CORE_DIR/docker-compose.override.yml" 2>/dev/null
}

ollama() {

    # Runs the ollama CLI inside ac-ollama. With a terminal, pull
    # shows its progress bar.

    if [[ -t 0 && -t 1 ]]; then
        compose exec "$OLLAMA_CONTAINER" ollama "$@"
    else
        compose exec -T "$OLLAMA_CONTAINER" ollama "$@"
    fi
}

ollama_has_model() {
    # $1 = model tag.
    ollama list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$1"
}

add_ollama_service() {

    # Adds the ac-ollama service to docker-compose.override.yml (right
    # under "services:"), between markers.

    local override="$CORE_DIR/docker-compose.override.yml"

    [[ -f "$override" ]] || write_playerbots_docker_override || return 1
    ollama_container_configured && return 0

    if ! grep -q "^services:" "$override"; then
        error "No 'services:' block in docker-compose.override.yml."
        return 1
    fi

    local block
    block="$(cat << EOB
$OLLAMA_BLOCK_START
  $OLLAMA_CONTAINER:
    container_name: $OLLAMA_CONTAINER
    image: ollama/ollama:latest
    networks:
      - ac-network
    environment:
      - OLLAMA_CONTEXT_LENGTH=4096
    volumes:
      - ./volumes/ollama:/root/.ollama
    restart: unless-stopped
$OLLAMA_BLOCK_END
EOB
)"

    cp -f "$override" "$override.bak"

    BLOCK="$block" awk '
        { print }
        /^services:[[:space:]]*$/ && !added {
            print ENVIRON["BLOCK"]
            added = 1
        }
    ' "$override.bak" > "$override"

    success "docker-compose.override.yml: $OLLAMA_CONTAINER service added."
    return 0
}

remove_ollama_service() {

    # Removes ac-ollama (container and override block) once no LLM
    # module is left. Downloaded models stay in volumes/ollama.

    local override="$CORE_DIR/docker-compose.override.yml"

    ollama_container_configured || return 0

    if command -v docker >/dev/null 2>&1; then
        compose rm -sf "$OLLAMA_CONTAINER" >/dev/null 2>&1 || true
    fi

    cp -f "$override" "$override.bak"

    S="$OLLAMA_BLOCK_START" E="$OLLAMA_BLOCK_END" awk '
        BEGIN { s = ENVIRON["S"]; e = ENVIRON["E"]; skip = 0 }
        $0 == s { skip = 1; next }
        skip && $0 == e { skip = 0; next }
        !skip { print }
    ' "$override.bak" > "$override"

    success "$OLLAMA_CONTAINER removed from docker-compose.override.yml."
    info "Downloaded models stay in volumes/ollama (delete it to free the space)."
}

wait_for_ollama() {

    local i
    for i in $(seq 1 30); do
        compose exec -T "$OLLAMA_CONTAINER" ollama list >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

ollama_container_up() {

    # Makes sure ac-ollama exists, runs and answers. Returns 1 if not.

    add_ollama_service || return 1

    if ! compose ps --status running --services 2>/dev/null | grep -qx "$OLLAMA_CONTAINER"; then
        info "Starting $OLLAMA_CONTAINER (the first time it downloads the Ollama image)..."
        if ! compose up -d "$OLLAMA_CONTAINER"; then
            error "Could not start $OLLAMA_CONTAINER."
            return 1
        fi
    fi

    if ! wait_for_ollama; then
        error "Ollama is not answering in $OLLAMA_CONTAINER."
        info "Check: docker compose logs $OLLAMA_CONTAINER (in $CORE_DIR)"
        return 1
    fi

    return 0
}

update_ollama_container() {

    # Pulls the latest ollama/ollama image and recreates the container
    # if it was running.

    ollama_container_configured || return 0

    info "Updating Ollama ($OLLAMA_CONTAINER image)..."

    if ! compose pull "$OLLAMA_CONTAINER"; then
        warning "Could not pull the Ollama image."
        return 1
    fi

    if compose ps --status running --services 2>/dev/null | grep -qx "$OLLAMA_CONTAINER"; then
        compose up -d "$OLLAMA_CONTAINER" >/dev/null 2>&1 || true
    elif compose ps -a --services 2>/dev/null | grep -qx "$OLLAMA_CONTAINER"; then
        # Stopped (e.g. by AutoSleep, which later only starts it):
        # recreate it with the new image, without starting it.
        compose up --no-start "$OLLAMA_CONTAINER" >/dev/null 2>&1 || true
        info "$OLLAMA_CONTAINER is stopped: it uses the new version the next time it starts."
    fi

    success "Ollama image up to date."
    return 0
}

# --- New Ollama version? (Docker Hub, nothing downloaded) -------

OLLAMA_IMAGE_REPO="ollama/ollama"
OLLAMA_IMAGE_TAG="latest"

ollama_remote_digest() {
    # Prints the digest of ollama/ollama:latest on Docker Hub: an
    # anonymous token, then a HEAD request for the manifest (it
    # doesn't count as a download).
    local token

    command -v curl > /dev/null 2>&1 || return 1

    token="$(curl -fsS --max-time 15 \
        "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$OLLAMA_IMAGE_REPO:pull" 2>/dev/null |
        sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
    [[ -n "$token" ]] || return 1

    curl -fsSI --max-time 15 \
        -H "Authorization: Bearer $token" \
        -H "Accept: application/vnd.oci.image.index.v1+json" \
        -H "Accept: application/vnd.docker.distribution.manifest.list.v2+json" \
        -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
        -H "Accept: application/vnd.oci.image.manifest.v1+json" \
        "https://registry-1.docker.io/v2/$OLLAMA_IMAGE_REPO/manifests/$OLLAMA_IMAGE_TAG" 2>/dev/null |
        tr -d '\r' |
        sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: *//p' |
        grep -m 1 -E '^sha256:[0-9a-f]{64}$'
}

ollama_local_digests() {
    # Digests of the ollama/ollama:latest image on this machine.
    docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' \
        "$OLLAMA_IMAGE_REPO:$OLLAMA_IMAGE_TAG" 2>/dev/null | sed -n 's/^[^@]*@//p'
}

ollama_hub_versions() {
    # "digest version" for the recent version tags (0.14.0...) on
    # Docker Hub. Best effort: only used to show version numbers.
    local chunk name digest

    command -v curl > /dev/null 2>&1 || return 1

    curl -fsS --max-time 15 \
        "https://hub.docker.com/v2/repositories/$OLLAMA_IMAGE_REPO/tags?page_size=100&ordering=last_updated" 2>/dev/null |
        sed 's/{"creator"/\n&/g' |
        while IFS= read -r chunk || [[ -n "$chunk" ]]; do
            name="$(grep -o '"name":"[^"]*"' <<< "$chunk" | head -n 1 | cut -d'"' -f4)"
            digest="$(grep -o '"digest":"sha256:[0-9a-f]*"' <<< "$chunk" | tail -n 1 | cut -d'"' -f4)"
            [[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -n "$digest" ]] && echo "$digest $name"
        done
}

OLLAMA_OLD_VERSION=""
OLLAMA_NEW_VERSION=""

version_gt() {
    # True when version $1 is newer than $2 (0.40.21 > 0.40.9).
    [[ "$1" != "$2" ]] &&
        [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

ollama_clean_notes() {
    # Ollama's release notes (Markdown, stdin) made readable in a
    # terminal: no contributors list, changelog link, "by @user in
    # https://...", images, headings marks, bold or link syntax.
    sed -e 's/\r$//' \
        -e '/^#* *New Contributors/,$d' \
        -e '/Full Changelog/d' \
        -E \
        -e 's/<[^>]*>//g' \
        -e 's/ by @[A-Za-z0-9_-]+ in https?:[^ ]*$//' \
        -e 's/ in https:\/\/github\.com\/[^ ]*$//' \
        -e 's/!?\[([^]]*)\]\([^)]*\)/\1/g' \
        -e 's/\*\*//g' \
        -e 's/^#+ *//' \
        -e 's/^( *)\* /\1- /' |
        cat -s |
        sed -e '/./,$!d'
}

ollama_release_notes() {
    # "l" at ac-ollama's question. $1 = version installed (may be
    # empty), $2 = new version (may be empty: then the latest). Shows
    # GitHub's release notes of every version after $1 up to $2,
    # newest first, test versions (rc) left out. Returns 1 when
    # GitHub can't be reached.
    local old="$1" new="$2" json line tag="" pre="" body version notes shown=0
    local re_body='^"body": *"(([^"\\]|\\.)*)"'

    command -v curl > /dev/null 2>&1 || {
        warning "Couldn't get Ollama's release notes (curl is not installed)."
        return 1
    }

    json="$(curl -fsS --max-time 20 -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/ollama/ollama/releases?per_page=100" 2>/dev/null)"

    if [[ -z "$json" ]]; then
        warning "Couldn't get Ollama's release notes."
        return 1
    fi

    # One key per line, also if the JSON comes on a single line.
    json="${json//\"tag_name\":/$'\n'\"tag_name\":}"
    json="${json//\"prerelease\":/$'\n'\"prerelease\":}"
    json="${json//\"body\":/$'\n'\"body\":}"

    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in
            '"tag_name":'*)
                tag="${line#*:}"
                tag="${tag#*\"}"
                tag="${tag%%\"*}"
                tag="${tag#v}"
                pre=""
                ;;
            '"prerelease":'*)
                pre="${line#*:}"
                pre="${pre//[[:space:],]/}"
                pre="${pre:0:4}"
                ;;
            '"body":'*)
                [[ -n "$tag" && "$pre" != "true" && "$tag" =~ ^[0-9]+(\.[0-9]+)+$ ]] || continue
                version="$tag"
                tag=""
                # Releases come newest first.
                if [[ -z "$new" ]]; then
                    new="$version"
                fi
                version_gt "$version" "$new" && continue
                [[ -n "$old" ]] && ! version_gt "$version" "$old" && break
                if [[ "$line" =~ $re_body ]]; then
                    body="${BASH_REMATCH[1]}"
                    body="${body//\\\"/\"}"
                    body="${body//\\\//\/}"
                    notes="$(printf '%b' "$body" | strip_control | ollama_clean_notes)"
                else
                    notes=""
                fi
                echo -e "${BOLD}Ollama $version${RESET}"
                echo "────────────────────────────────────────"
                if [[ -n "${notes//[[:space:]]/}" ]]; then
                    printf '%s\n' "$notes"
                else
                    echo "(no notes for this version)"
                fi
                echo
                shown=$((shown + 1))
                # Version installed unknown: only the new one.
                [[ -z "$old" ]] && break
                ;;
        esac
    done <<< "$json"

    if [[ "$shown" -eq 0 ]]; then
        echo "(no release notes found for this version)"
    fi

    return 0
}

ollama_show_update() {
    # $1 = the new digest. "ac-ollama -- a new Ollama version is
    # available (0.13.5 → 0.14.0)", or without the numbers when
    # Docker Hub doesn't give them. Keeps them in OLLAMA_OLD_VERSION
    # and OLLAMA_NEW_VERSION (for the release notes).
    local remote="$1" versions old="" new="" d

    versions="$(ollama_hub_versions)"
    new="$(awk -v d="$remote" '$1 == d {print $2; exit}' <<< "$versions")"

    while IFS= read -r d; do
        [[ -n "$d" ]] || continue
        old="$(awk -v d="$d" '$1 == d {print $2; exit}' <<< "$versions")"
        [[ -n "$old" ]] && break
    done < <(ollama_local_digests)

    if [[ -z "$old" ]] && compose ps --status running --services 2>/dev/null | grep -qx "$OLLAMA_CONTAINER"; then
        old="$(ollama --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1)"
    fi

    OLLAMA_OLD_VERSION="$old"
    OLLAMA_NEW_VERSION="$new"

    if [[ -n "$old" && -n "$new" ]]; then
        echo "$OLLAMA_CONTAINER -- a new Ollama version is available ($old → $new)"
    elif [[ -n "$new" ]]; then
        echo "$OLLAMA_CONTAINER -- a new Ollama version is available ($new)"
    else
        echo "$OLLAMA_CONTAINER -- a new Ollama image is available"
    fi
}

ollama_pull_model() {

    # $1 = model. ollama pull in ac-ollama, and if it fails, offers to
    # update the Ollama image and try once more: newer model families
    # (qwen3.5, gemma4...) can't be pulled by an older Ollama.

    local model="$1"

    ollama pull "$model" && return 0

    echo
    warning "Could not download $model with Ollama $(ollama --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1)."
    info "Newer models need a recent Ollama. Updating its image often fixes"
    info "this; otherwise check the model name."

    confirm "Update Ollama and try again?" || return 1

    update_ollama_container || return 1
    compose up -d "$OLLAMA_CONTAINER" >/dev/null 2>&1 || true
    wait_for_ollama || { error "Ollama is not answering in $OLLAMA_CONTAINER."; return 1; }

    ollama pull "$model"
}

ollama_llm_in_use() {
    # True when an installed LLM module is enabled and set to Ollama.
    local conf
    if [[ -d "$CORE_DIR/modules/mod-ollama-chat" ]]; then
        conf="$CORE_DIR/env/dist/etc/modules/mod_ollama_chat.conf"
        [[ "$(read_key_value "$conf" "OllamaChat.Enable")" == "1" ]] && return 0
    fi
    if [[ -d "$CORE_DIR/modules/mod-llm-chatter" ]]; then
        conf="$CORE_DIR/env/dist/etc/modules/mod_llm_chatter.conf"
        [[ "$(read_key_value "$conf" "LLMChatter.Enable")" == "1" ]] &&
            [[ "$(read_key_value "$conf" "LLMChatter.Provider")" == "ollama" ]] && return 0
    fi
    return 1
}

start_ollama_container() {

    # Called after the server starts/restarts: brings ac-ollama up when
    # an LLM module needs it, and stops it otherwise.

    ollama_container_configured || return 0

    if ollama_llm_in_use; then
        if compose up -d "$OLLAMA_CONTAINER" >/dev/null 2>&1; then
            success "$OLLAMA_CONTAINER running."
        else
            warning "Could not start $OLLAMA_CONTAINER. Try: docker compose up -d $OLLAMA_CONTAINER"
        fi
    else
        compose stop "$OLLAMA_CONTAINER" >/dev/null 2>&1 || true
    fi

    return 0
}

ollama_fix_old_urls() {

    # Settings from older versions (Ollama on the host) point to
    # host.docker.internal. Rewrites them to ac-ollama. Returns 2 when
    # it changed something.

    local conf changed=0 url

    conf="$CORE_DIR/env/dist/etc/modules/mod_ollama_chat.conf"
    if [[ -f "$conf" ]]; then
        url="$(read_key_value "$conf" "OllamaChat.Url")"
        if [[ "$url" == *"host.docker.internal"* ]]; then
            conf_set_value "$conf" "OllamaChat.Url" "$OLLAMA_BASE_URL/api/generate"
            changed=1
        fi
    fi

    conf="$CORE_DIR/env/dist/etc/modules/mod_llm_chatter.conf"
    if [[ -f "$conf" ]]; then
        url="$(read_key_value "$conf" "LLMChatter.Ollama.BaseUrl")"
        if [[ "$url" == *"host.docker.internal"* ]]; then
            conf_set_value "$conf" "LLMChatter.Ollama.BaseUrl" "$OLLAMA_BASE_URL"
            changed=1
        fi
    fi

    # The old extra_hosts entry of ac-worldserver isn't needed anymore.
    if ollama_chat_host_configured; then
        remove_ollama_chat_worldserver_host >/dev/null
        changed=1
    fi

    if [[ "$changed" -eq 1 ]]; then
        success "Ollama settings moved to the $OLLAMA_CONTAINER container."
        return 2
    fi
    return 0
}

llm_chatter_bridge_configured() {
    grep -qF "$LLM_CHATTER_BLOCK_START" "$CORE_DIR/docker-compose.override.yml" 2>/dev/null
}

add_llm_chatter_bridge_service() {

    # Adds the bridge service to docker-compose.override.yml (right
    # under "services:"), between markers so it can be removed
    # cleanly later. Same service definition as the module's README,
    # minus its "dev" profile so a normal start brings it up.

    local override="$CORE_DIR/docker-compose.override.yml"
    local timezone

    if [[ ! -f "$override" ]]; then
        write_playerbots_docker_override || return 1
    fi

    if llm_chatter_bridge_configured; then
        return 0
    fi

    if ! grep -q "^services:" "$override"; then
        warning "No 'services:' block in docker-compose.override.yml. Add the"
        warning "ac-llm-chatter-bridge service from the module's README manually."
        return 1
    fi

    timezone="$(get_timezone)"

    local block
    block="$(cat << EOB
$LLM_CHATTER_BLOCK_START
  ac-llm-chatter-bridge:
    container_name: ac-llm-chatter-bridge
    image: python:3.11-slim
    networks:
      - ac-network
    working_dir: /app
    environment:
      - PYTHONUNBUFFERED=1
      - TZ=$timezone
    command: >
      bash -c "
        pip install --quiet -r /app/requirements.txt &&
        python llm_chatter_bridge.py --config /config/mod_llm_chatter.conf
      "
    volumes:
      - ./modules/mod-llm-chatter/tools:/app:ro
      - ./env/dist/etc/modules:/config:ro
    restart: unless-stopped
    depends_on:
      ac-database:
        condition: service_healthy
$LLM_CHATTER_BLOCK_END
EOB
)"

    cp -f "$override" "$override.bak"

    BLOCK="$block" awk '
        { print }
        /^services:[[:space:]]*$/ && !added {
            print ENVIRON["BLOCK"]
            added = 1
        }
    ' "$override.bak" > "$override"

    success "docker-compose.override.yml: ac-llm-chatter-bridge service added."
    return 0
}

remove_llm_chatter_bridge_service() {

    local override="$CORE_DIR/docker-compose.override.yml"

    llm_chatter_bridge_configured || return 0

    if command -v docker >/dev/null 2>&1; then
        compose rm -sf ac-llm-chatter-bridge >/dev/null 2>&1 || true
    fi

    cp -f "$override" "$override.bak"

    S="$LLM_CHATTER_BLOCK_START" E="$LLM_CHATTER_BLOCK_END" awk '
        BEGIN { s = ENVIRON["S"]; e = ENVIRON["E"]; skip = 0 }
        $0 == s { skip = 1; next }
        skip && $0 == e { skip = 0; next }
        !skip { print }
    ' "$override.bak" > "$override"

    success "ac-llm-chatter-bridge removed from docker-compose.override.yml."
    return 0
}

start_llm_chatter_bridge() {

    # Called after the server starts/restarts: brings the bridge
    # up when the module is installed AND enabled, and stops it
    # when it's disabled so it doesn't idle for nothing.

    [[ -d "$CORE_DIR/modules/mod-llm-chatter" ]] || return 0
    llm_chatter_bridge_configured || return 0

    local conf value
    conf="$CORE_DIR/env/dist/etc/modules/mod_llm_chatter.conf"
    value="$(read_key_value "$conf" "LLMChatter.Enable")"

    if [[ "$value" == "1" ]]; then
        info "Starting ac-llm-chatter-bridge..."
        if compose up -d ac-llm-chatter-bridge >/dev/null 2>&1; then
            success "ac-llm-chatter-bridge running."
            info "Logs: docker compose logs -f ac-llm-chatter-bridge (in $CORE_DIR)"
        else
            warning "Could not start ac-llm-chatter-bridge. Try: docker compose up -d ac-llm-chatter-bridge"
        fi
    else
        compose stop ac-llm-chatter-bridge >/dev/null 2>&1 || true
    fi

    return 0
}

show_llm_chatter_notes() {

    echo
    info "mod-llm-chatter generates bot chat with an LLM through a small Python"
    info "bridge. Setup runs Ollama in its own container (ac-ollama), adds the"
    info "bridge as a Docker service, pulls a model and fills mod_llm_chatter.conf."
    echo
    warning "Local models need real hardware: the module's author recommends a"
    warning "8B+ instruct model and warns that consumer hardware / a Raspberry Pi"
    warning "gives very slow replies. A cloud provider (Anthropic, OpenAI, Google,"
    warning "OpenRouter) is an alternative -- set it in mod_llm_chatter.conf."
    echo
}

# Basic local models offered by the Configure menu: tag|download|note.
# Sizes are Ollama's Q4 downloads; RAM in use is a bit more.
LLM_CHATTER_MODELS=(
    "qwen3.5:0.8b|1.0 GB|simple lines -- weak CPU"
    "gemma3:1b|0.8 GB|short chat, many languages -- weak CPU"
    "qwen3.5:2b|2.7 GB|good chat, many languages"
    "gemma4:e2b|4.6 GB|natural chat, many languages"
    "gemma3:4b|3.3 GB|natural chat, many languages"
    "qwen3.5:4b|3.4 GB|best balance, many languages"
    "qwen3.5:9b|6.6 GB|best replies, many languages -- GPU or strong CPU"
)

LLM_CHATTER_PICKED=""

llm_chatter_pick_model() {

    # $1 = current model. Sets LLM_CHATTER_PICKED (empty = Back).

    local current="$1" installed ram_gb choice
    installed="$(ollama list 2>/dev/null | awk 'NR>1 {print $1}')"
    ram_gb="$(awk '/^MemTotal:/ {printf "%.0f", $2/1048576}' /proc/meminfo 2>/dev/null)"

    LLM_CHATTER_PICKED=""

    while true; do

        echo
        echo "Local model"
        echo "────────────────────────────────────────"
        info "Bigger = better replies but slower. On CPU only (no GPU) an 8B"
        info "model can take minutes per reply; 4B or smaller keeps bots talking."
        [[ -n "$ram_gb" ]] && info "This machine has ${ram_gb} GB of RAM (shared with the server and its bots)."
        echo

        local i=1 entry tag size note mark
        for entry in "${LLM_CHATTER_MODELS[@]}"; do
            IFS="|" read -r tag size note <<< "$entry"
            mark=""
            grep -qx "$tag" <<< "$installed" && mark="installed"
            [[ "$tag" == "$current" ]] && mark="${mark:+$mark, }current"
            printf "  %s  %-18s %-7s  %s%s\n" "$i" "$tag" "$size" "$note" "${mark:+  [$mark]}"
            i=$((i + 1))
        done

        echo
        echo "  c  Other (type an Ollama model name)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select${current:+ [Enter = keep $current]}: " choice || exit 0

        if [[ -z "$choice" ]] && [[ -n "$current" ]]; then
            LLM_CHATTER_PICKED="$current"
            return 0
        elif [[ "$choice" == "0" ]]; then
            return 1
        elif [[ "$choice" == "c" ]] || [[ "$choice" == "C" ]]; then
            local custom
            read -r -p "Model name (e.g. mistral:7b): " custom || exit 0
            [[ -n "$custom" ]] || continue
            LLM_CHATTER_PICKED="$custom"
            return 0
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#LLM_CHATTER_MODELS[@]} )); then
            LLM_CHATTER_PICKED="${LLM_CHATTER_MODELS[$((choice - 1))]%%|*}"
            return 0
        fi

        error "Invalid selection."

    done
}

# Languages the module's bridge accepts for LLMChatter.Language
# (one for the whole server): code|label.
LLM_CHATTER_LANGUAGES=(
    "GB|English"
    "ES|Spanish"
    "FR|French"
    "DE|German"
    "PT|Portuguese"
    "RU|Russian"
    "KO|Korean"
)

client_locales() {
    # WoW 3.3.5a client locales for a language code.
    case "${1^^}" in
        GB|US) echo "enUS, enGB" ;;
        ES)    echo "esES, esMX" ;;
        FR)    echo "frFR" ;;
        DE)    echo "deDE" ;;
        RU)    echo "ruRU" ;;
        KO)    echo "koKR" ;;
        CN)    echo "zhCN, zhTW" ;;
        *)     echo "" ;;
    esac
}

llm_chatter_language_label() {
    local code="${1^^}" entry
    [[ "$code" == "US" ]] && code="GB"
    for entry in "${LLM_CHATTER_LANGUAGES[@]}"; do
        [[ "${entry%%|*}" == "$code" ]] && { echo "${entry#*|}"; return; }
    done
    echo "${1:-English}"
}

llm_chatter_set_language() {

    # $1 = conf file, $2 = code (optional: asks when empty).
    # Returns 1 on Back.

    local conf="$1" code="${2:-}" current choice
    current="$(read_key_value "$conf" "LLMChatter.Language")"
    current="${current:-GB}"

    if [[ -z "$code" ]]; then

        while true; do

            echo
            echo "Bot chat language"
            echo "────────────────────────────────────────"
            info "One language for every bot on the server. Zone, item and spell"
            info "names are kept as the server has them (not translated)."
            echo

            local i=1 entry c
            for entry in "${LLM_CHATTER_LANGUAGES[@]}"; do
                c="${entry%%|*}"
                # Code first: the names have multibyte letters, which
                # printf can't pad evenly.
                local mark=""
                if [[ "$c" == "${current^^}" ]] || { [[ "$c" == GB ]] && [[ "${current^^}" == US ]]; }; then
                    mark="  [current]"
                fi
                printf "  %s  %s  %s%s\n" "$i" "$c" "${entry#*|}" "$mark"
                i=$((i + 1))
            done
            echo
            echo "  0  Back"
            echo

            read -r -p "Select [Enter = keep $(llm_chatter_language_label "$current")]: " choice || exit 0

            if [[ -z "$choice" ]]; then
                code="${current^^}"
                break
            elif [[ "$choice" == "0" ]]; then
                return 1
            elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#LLM_CHATTER_LANGUAGES[@]} )); then
                code="${LLM_CHATTER_LANGUAGES[$((choice - 1))]%%|*}"
                break
            fi

            error "Invalid selection."

        done

    fi

    code="${code^^}"
    [[ "$code" == "US" ]] && code="GB"

    local entry ok=0
    for entry in "${LLM_CHATTER_LANGUAGES[@]}"; do
        [[ "${entry%%|*}" == "$code" ]] && ok=1
    done

    if [[ "$ok" -ne 1 ]]; then
        error "Unknown language code: $code (use GB, ES, FR, DE, PT, RU or KO)."
        return 1
    fi

    if [[ "$code" == "${current^^}" ]]; then
        info "Language unchanged: $(llm_chatter_language_label "$code")."
        return 0
    fi

    conf_set_value "$conf" "LLMChatter.Language" "$code"
    success "LLMChatter.Language = $code ($(llm_chatter_language_label "$code"))."

    if compose ps --status running --services 2>/dev/null | grep -qx "ac-llm-chatter-bridge"; then
        if compose restart ac-llm-chatter-bridge >/dev/null 2>&1; then
            success "Bridge restarted: bots now chat in $(llm_chatter_language_label "$code")."
        else
            warning "Restart the bridge to apply it: docker restart ac-llm-chatter-bridge"
        fi
    else
        info "Applies the next time the bridge starts (Start / Restart)."
    fi

    return 0
}

llm_chatter_conf_path() {
    ensure_module_conf_containing_key "$CORE_DIR/modules/mod-llm-chatter" "LLMChatter.Provider"
}

llm_chatter_configure_menu() {

    local conf choice

    while true; do

        header "AzerothCore Modules"
        echo "mod-llm-chatter: Configure"
        echo "────────────────────────────────────────"
        echo

        conf="$(llm_chatter_conf_path)"

        if [[ -n "$conf" ]]; then
            info "Model   : $(read_key_value "$conf" "LLMChatter.Model")  ($(read_key_value "$conf" "LLMChatter.Provider"))"
            info "Language: $(llm_chatter_language_label "$(read_key_value "$conf" "LLMChatter.Language")")"
            echo
        fi

        echo "  1  Model and Ollama setup"
        echo "  2  Language"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) echo; setup_llm_chatter; pause ;;
            2)
                if [[ -z "$conf" ]]; then
                    error "mod_llm_chatter.conf could not be prepared."
                else
                    llm_chatter_set_language "$conf"
                fi
                pause
                ;;
            0) return ;;
            *) error "Invalid selection."; sleep 1 ;;
        esac

    done
}

# ------------------------------------------------------------
# mod-ollama-chat
#
# https://github.com/DustinHendrickson/mod-ollama-chat
# Pure C++ (no bridge): the worldserver itself calls Ollama over
# HTTP. Its deps -- fmt (AzerothCore's own deps/fmt), bundled
# nlohmann/json and cpp-httplib -- need nothing extra in the Docker
# build. What it does need:
#   - Ollama in the ac-ollama container (shared with mod-llm-chatter:
#     ollama_container_up), reached by name on the ac-network.
#   - OllamaChat.Url pointing there (/api/generate).
#   - Playerbots' own chatter off (the module's README asks for it).
# Its character SQL (data/sql/characters/) is applied by the core's
# database import. AutoSleep: everything runs inside the
# worldserver, so pausing it pauses the module too -- nothing
# extra to pause or wake.
# ------------------------------------------------------------

OLLAMA_CHAT_BLOCK_START="    # >>> mod-ollama-chat (managed by azerothcore-manager.sh)"
OLLAMA_CHAT_BLOCK_END="    # <<< mod-ollama-chat"
OLLAMA_CHAT_DEFAULT_MODEL="qwen3.5:4b"

ollama_chat_conf_path() {
    ensure_module_conf_containing_key "$CORE_DIR/modules/mod-ollama-chat" "OllamaChat.Provider"
}

ollama_chat_host_configured() {
    local override="$CORE_DIR/docker-compose.override.yml"
    [[ -f "$override" ]] && grep -qxF "$OLLAMA_CHAT_BLOCK_START" "$override"
}

remove_ollama_chat_worldserver_host() {

    local override="$CORE_DIR/docker-compose.override.yml"

    ollama_chat_host_configured || return 0

    # Left by older versions (Ollama on the host); only the
    # worldserver's entry.
    cp -f "$override" "$override.bak"

    S="$OLLAMA_CHAT_BLOCK_START" E="$OLLAMA_CHAT_BLOCK_END" awk '
        BEGIN { s = ENVIRON["S"]; e = ENVIRON["E"]; skip = 0 }
        $0 == s { skip = 1; next }
        skip && $0 == e { skip = 0; next }
        !skip { print }
    ' "$override.bak" > "$override"

    success "ac-worldserver extra_hosts entry removed from docker-compose.override.yml."
}

disable_playerbots_chatter() {

    # $1 = module name (for the message), $2 = "auto" to apply without
    # asking. Turns off Playerbots' built-in chatter, which both LLM
    # modules replace. Returns 2 when it changed something.

    local pbconf="$CORE_DIR/env/dist/etc/modules/playerbots.conf" prefix k

    [[ -f "$pbconf" ]] || return 0

    fix_playerbots_conf_prefix "$pbconf"
    prefix="$(playerbots_prefix "$pbconf")"

    # Current mod-playerbots has 6 of these; GuildFeedback only
    # exists under the old AiPlayerbot.* prefix.
    local -a chatter_keys=(EnableBroadcasts RandomBotTalk RandomBotEmote
                           RandomBotSuggestDungeons EnableGreet
                           RandomBotSayWithoutMaster)
    [[ "$prefix" == "AiPlayerbot" ]] && chatter_keys+=(GuildFeedback)

    # Already all off? Nothing to do.
    local on=0
    for k in "${chatter_keys[@]}"; do
        [[ "$(read_key_value "$pbconf" "$prefix.$k")" == "0" ]] || on=1
    done
    [[ "$on" -eq 1 ]] || return 0

    if [[ "${2:-}" == "auto" ]]; then
        for k in "${chatter_keys[@]}"; do
            conf_set_value "$pbconf" "$prefix.$k" "0"
        done
        success "Fixed: Playerbots' built-in chatter turned off (playerbots.conf), as $1 needs."
        return 2
    fi

    echo
    info "$1 replaces the built-in bot chatter, so its README asks to turn"
    info "that off in playerbots.conf (${prefix}.*)."

    if confirm "Apply those ${#chatter_keys[@]} settings now?"; then
        for k in "${chatter_keys[@]}"; do
            conf_set_value "$pbconf" "$prefix.$k" "0"
        done
        success "playerbots.conf updated."
    fi
}

llm_language_name() {
    # English name of a language code, for prompts.
    case "${1^^}" in
        ES) echo "Spanish" ;; FR) echo "French" ;; DE) echo "German" ;;
        PT) echo "Portuguese" ;; RU) echo "Russian" ;; KO) echo "Korean" ;;
        CN) echo "Chinese" ;;
        *)  echo "English" ;;
    esac
}

OLLAMA_CHAT_LANG_PREFIX="Always write every chat reply in "
OLLAMA_CHAT_PLAYER_PREFIX="Always reply in the same language as the player's message."
OLLAMA_CHAT_WOW_NAMES="Keep World of Warcraft names (zones, items, spells, characters) exactly as given."

# Language options for mod-ollama-chat: code|label. The WoW 3.3.5a
# client languages (see client_locales); "Player's language" adds a
# default for when nobody wrote to the bots.
OLLAMA_CHAT_LANGUAGES=(
    "GB|English"
    "ES|Spanish"
    "FR|French"
    "DE|German"
    "RU|Russian"
    "KO|Korean"
    "CN|Chinese"
)

ollama_chat_current_language() {

    # What OllamaChat.SystemPrompt currently says: GB (empty), a fixed
    # code (ES, FR...), PLAYER-<code> (player's language, that
    # default), or "custom".

    local conf="$1" sp code
    sp="$(read_key_value "$conf" "OllamaChat.SystemPrompt")"
    sp="${sp#\"}"

    [[ -z "$sp" ]] && { echo "GB"; return; }

    # A previous version wrote Simplified / Traditional Chinese apart.
    sp="${sp//Simplified Chinese/Chinese}"
    sp="${sp//Traditional Chinese/Chinese}"

    if [[ "$sp" == "$OLLAMA_CHAT_PLAYER_PREFIX"* ]]; then
        for code in GB ES FR DE RU KO CN PT; do
            [[ "$sp" == *"reply in $(llm_language_name "$code")."* ]] && { echo "PLAYER-$code"; return; }
        done
        echo "PLAYER-GB"
        return
    fi

    for code in GB ES FR DE RU KO CN PT; do
        [[ "$sp" == "${OLLAMA_CHAT_LANG_PREFIX}$(llm_language_name "$code")"* ]] && { echo "$code"; return; }
    done

    echo "custom"
}

ollama_chat_lang_name() {
    # Label of a code from OLLAMA_CHAT_LANGUAGES (falls back to the
    # mod-llm-chatter labels for older values like PT).
    local entry
    for entry in "${OLLAMA_CHAT_LANGUAGES[@]}"; do
        [[ "${entry%%|*}" == "${1^^}" ]] && { echo "${entry#*|}"; return; }
    done
    llm_chatter_language_label "$1"
}

ollama_chat_language_label() {
    case "$1" in
        PLAYER-*) echo "Player's language (default $(ollama_chat_lang_name "${1#PLAYER-}"))" ;;
        custom)   echo "custom system prompt" ;;
        *)        ollama_chat_lang_name "$1" ;;
    esac
}

ollama_chat_pick_from() {

    # $1 = "current" code to mark, $2 = 1 to add "Player's language".
    # Prints the chosen code on stdout ("" = Back / keep); menu on stderr.

    local current="$1" with_player="$2" choice entry c i mark n
    n=${#OLLAMA_CHAT_LANGUAGES[@]}

    while true; do
        i=1
        for entry in "${OLLAMA_CHAT_LANGUAGES[@]}"; do
            c="${entry%%|*}"
            mark=""
            [[ "$c" == "$current" ]] && mark="  [current]"
            printf "  %s  %-9s (%s)%s\n" "$i" "${entry#*|}" "$(client_locales "$c")" "$mark" >&2
            i=$((i + 1))
        done
        if [[ "$with_player" == "1" ]]; then
            mark=""
            [[ "$current" == PLAYER-* ]] && mark="  [current]"
            echo >&2
            echo "  $i  Player's language$mark" >&2
        fi
        echo >&2
        echo "  0  Back" >&2
        echo >&2

        read -r -p "Select: " choice || exit 0

        if [[ "$choice" == "0" ]]; then
            return 1
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= n )); then
            echo "${OLLAMA_CHAT_LANGUAGES[$((choice - 1))]%%|*}"
            return 0
        elif [[ "$with_player" == "1" ]] && [[ "$choice" == "$((n + 1))" ]]; then
            echo "PLAYER"
            return 0
        fi

        error "Invalid selection."
    done
}

ollama_chat_set_language() {

    # $1 = conf, $2 = GB | ES | FR | DE | RU | PLAYER-<code> (optional:
    # asks). The module has no language setting and its prompts are
    # English; OllamaChat.SystemPrompt (sent with every request --
    # replies, random chatter, events, guild) tells the model which.

    local conf="$1" code="${2:-}" current sp name
    current="$(ollama_chat_current_language "$conf")"

    if [[ "$current" == "custom" ]]; then
        warning "OllamaChat.SystemPrompt has your own text; setting a language replaces it."
        confirm "Replace it?" || return 1
        current=""
    fi

    if [[ -z "$code" ]]; then

        echo
        echo "Bot chat language"
        echo "────────────────────────────────────────"
        info "The WoW 3.3.5a client languages. Sets OllamaChat.SystemPrompt, sent with"
        info "every request (replies, random chatter, events, guild). \"Player's"
        info "language\": bots answer in the language you write to them; when nobody"
        info "wrote to them (random chatter, events) they use a default you pick."
        info "Small models may slip into English now and then."
        echo

        code="$(ollama_chat_pick_from "$current" 1)" || return 1

        if [[ "$code" == "PLAYER" ]]; then
            echo
            echo "Default language (when nobody wrote to them: random chatter, events)"
            echo
            local def
            def="$(ollama_chat_pick_from "${current#PLAYER-}" 0)" || return 1
            code="PLAYER-$def"
        fi

    fi

    code="${code^^}"
    [[ "$code" == "US" ]] && code="GB"
    [[ "$code" == "PLAYER-US" ]] && code="PLAYER-GB"

    case "${code#PLAYER-}" in
        GB|ES|FR|DE|RU|KO|CN) ;;
        *) error "Unknown language: $code (use GB, ES, FR, DE, RU, KO, CN, or PLAYER-<one of them>)."; return 1 ;;
    esac

    name="$(llm_language_name "${code#PLAYER-}")"

    if [[ "$code" == PLAYER-* ]]; then
        sp="\"${OLLAMA_CHAT_PLAYER_PREFIX} When there is no player message, or its language is unclear, reply in ${name}. ${OLLAMA_CHAT_WOW_NAMES}\""
    elif [[ "$code" == "GB" ]]; then
        sp=""
    else
        sp="\"${OLLAMA_CHAT_LANG_PREFIX}${name}, even though these instructions are in English. ${OLLAMA_CHAT_WOW_NAMES}\""
    fi

    conf_set_value "$conf" "OllamaChat.SystemPrompt" "$sp"
    success "Bot chat language: $(ollama_chat_language_label "$code") (applies on the next worldserver restart)."
    return 0
}

ollama_chat_set_whispers() {

    # $1 = conf, $2 = 1/0 (optional: asks).

    local conf="$1" value="${2:-}" current
    current="$(read_key_value "$conf" "OllamaChat.EnableWhisperReplies")"

    if [[ -z "$value" ]]; then
        echo
        info "Whisper replies: bots answer your whispers (always, not by chance)."
        info "Playerbots still treats its own commands in whispers as commands."
        info "Now: $([[ "$current" == "1" ]] && echo on || echo off)"
        if confirm "Let bots answer whispers?"; then value=1; else value=0; fi
    fi

    conf_set_value "$conf" "OllamaChat.EnableWhisperReplies" "$value"
    success "OllamaChat.EnableWhisperReplies = $value (applies on the next worldserver restart)."
}

ollama_chat_roleplay_label() {

    # $1 = conf. "Off" / "Flavour" / "In character" / "Hard in character",
    # plus ", personalities" when those are on.

    local conf="$1" on level label pers
    on="$(read_key_value "$conf" "OllamaChat.Roleplay.Enable")"
    level="$(read_key_value "$conf" "OllamaChat.Roleplay.Strictness")"
    pers="$(read_key_value "$conf" "OllamaChat.EnableRPPersonalities")"

    if [[ "$on" != "1" ]]; then
        label="off"
    else
        case "$level" in
            0) label="flavour" ;;
            2) label="hard in character" ;;
            *) label="in character" ;;
        esac
    fi

    [[ "$pers" == "1" ]] && label="$label, personalities on"
    echo "$label"
}

ollama_chat_set_roleplay() {

    # $1 = conf. Roleplay mode (OllamaChat.Roleplay.*) and the bot
    # personalities (OllamaChat.EnableRPPersonalities). Only the two
    # switches are touched; the fine settings keep the module's values.

    local conf="$1" choice on level

    echo
    info "Roleplay mode: bots talk as their character instead of as a player."
    info "Now: $(ollama_chat_roleplay_label "$conf")"
    echo
    echo "  1  Off                (normal WoW player chat)"
    echo "  2  Flavour            (race and class voices only)"
    echo "  3  In character       (+ no out-of-world words, faction loyalty)"
    echo "  4  Hard in character  (+ in-world chatter topics; slower)"
    echo
    echo "  0  Back"
    echo

    read -r -p "Select: " choice || return 0

    case "$choice" in
        1) on=0; level="" ;;
        2) on=1; level=0 ;;
        3) on=1; level=1 ;;
        4) on=1; level=2 ;;
        0|"") return 0 ;;
        *) error "Invalid selection."; return 1 ;;
    esac

    conf_set_value "$conf" "OllamaChat.Roleplay.Enable" "$on"
    [[ -n "$level" ]] && conf_set_value "$conf" "OllamaChat.Roleplay.Strictness" "$level"

    if [[ "$level" == "1" || "$level" == "2" ]]; then
        info "Replies with out-of-world words (dps, aggro, lfg...) are dropped, so"
        info "bots stay silent rather than break character."
    fi
    if [[ "$level" == "2" ]]; then
        local model
        model="$(read_key_value "$conf" "OllamaChat.Model")"
        warning "Hard mode makes the model think before replies when it can (qwen3.5...)."
        warning "On CPU that is much slower; a non-thinking model avoids it (now: ${model:-?})."
    fi

    echo
    info "Personalities: each bot gets a fixed type (Gamer, Roleplayer, Pirate, Poet,"
    info "Scholar, Trickster...) that colours how it talks. Works with roleplay on or off."
    info "Now: $([[ "$(read_key_value "$conf" "OllamaChat.EnableRPPersonalities")" == "1" ]] && echo on || echo off)"
    if confirm "Give bots personalities?"; then
        conf_set_value "$conf" "OllamaChat.EnableRPPersonalities" 1
    else
        conf_set_value "$conf" "OllamaChat.EnableRPPersonalities" 0
    fi

    success "Roleplay: $(ollama_chat_roleplay_label "$conf") (applies on the next worldserver restart)."
}

# Activity levels for mod-ollama-chat: how often bots talk on their
# own, answer each other and comment on events. "Default" is exactly
# the module's own values, so it is also the way back. The steps are
# small on purpose: every line is one LLM request, and on CPU Ollama
# only manages a few per minute.
OLLAMA_CHAT_ACTIVITY_KEYS=(
    RandomChatterBotCommentChance MinRandomInterval MaxRandomInterval
    RandomChatterMaxBotsPerPlayer
    BotReplyChance.Say BotReplyChance.Channel BotReplyChance.Party BotReplyChance.Guild
    EventChatterBotCommentChance
    Cooldown.PerBotSeconds Cooldown.PerScopeSeconds RateLimit.ScopePerMinute
    BotConversation.RequireRecentHuman BotConversation.HumanWindowSeconds
    BotConversation.MaxChainDepth BotConversation.ChanceDecayPct
)
#                         chance min max bots say chan party guild event perbot scope /min human window depth decay
OLLAMA_CHAT_ACTIVITY_QUIETER="3 60 240 1 5 2 15 3 15 60 20 6 1 60 2 40"
OLLAMA_CHAT_ACTIVITY_DEFAULT="5 45 180 2 10 3 25 5 25 45 15 8 1 120 3 50"
OLLAMA_CHAT_ACTIVITY_LIVELY="8 40 150 2 15 5 30 8 30 40 12 8 1 300 3 60"
OLLAMA_CHAT_ACTIVITY_VERY="12 30 120 3 20 8 40 12 40 30 10 10 1 600 4 70"

ollama_chat_activity_values() {

    # $1 = quieter|default|lively|very -> the values, in key order.

    case "$1" in
        quieter) echo "$OLLAMA_CHAT_ACTIVITY_QUIETER" ;;
        default) echo "$OLLAMA_CHAT_ACTIVITY_DEFAULT" ;;
        lively)  echo "$OLLAMA_CHAT_ACTIVITY_LIVELY" ;;
        very)    echo "$OLLAMA_CHAT_ACTIVITY_VERY" ;;
    esac
}

ollama_chat_current_activity() {

    # $1 = conf -> quieter / default / lively / very / custom. A key
    # missing from the conf counts as the module's default value.

    local conf="$1" level i value
    local -a want defaults

    read -r -a defaults <<< "$OLLAMA_CHAT_ACTIVITY_DEFAULT"

    for level in default quieter lively very; do
        read -r -a want <<< "$(ollama_chat_activity_values "$level")"
        for i in "${!OLLAMA_CHAT_ACTIVITY_KEYS[@]}"; do
            value="$(read_key_value "$conf" "OllamaChat.${OLLAMA_CHAT_ACTIVITY_KEYS[$i]}")"
            [[ -z "$value" ]] && value="${defaults[$i]}"
            value="${value%.0}"
            [[ "$value" == "${want[$i]}" ]] || continue 2
        done
        echo "$level"
        return
    done

    echo "custom"
}

ollama_chat_activity_label() {

    case "$1" in
        quieter) echo "quieter" ;;
        default) echo "default" ;;
        lively)  echo "lively" ;;
        very)    echo "very lively" ;;
        *)       echo "custom values" ;;
    esac
}

ollama_chat_typing_label() {
    [[ "$(read_key_value "$1" "OllamaChat.EnableTypingSimulation")" == "1" ]] && echo on || echo off
}

ollama_chat_model_billions() {

    # $1 = model tag -> its size in billions of parameters as an
    # integer rounded up (qwen3.5:4b -> 4, qwen3.5:0.8b -> 1),
    # or nothing when the tag doesn't say.

    local size
    size="$(grep -oE ':[0-9]+(\.[0-9]+)?b' <<< "$1" | head -1 | tr -d ':b')"
    [[ -z "$size" ]] && return 0
    awk -v s="$size" 'BEGIN { i = int(s); if (s > i) i++; print i }'
}

ollama_chat_set_activity() {

    # $1 = conf. Writes one activity level. Default puts back exactly
    # the module's default values.

    local conf="$1" choice level current i model size
    local -a values

    current="$(ollama_chat_current_activity "$conf")"

    echo
    info "Activity: how often bots talk on their own, answer each other and"
    info "comment on events. Each line is one request to the model."
    info "Now: $(ollama_chat_activity_label "$current")"
    echo
    echo "  1  Quieter"
    echo "  2  Default      (mod-ollama-chat default)"
    echo "  3  Lively"
    echo "  4  Very lively  (best with a small model or a GPU)"
    echo
    echo "  0  Back"
    echo

    read -r -p "Select: " choice || return 0

    case "$choice" in
        1) level=quieter ;;
        2) level=default ;;
        3) level=lively ;;
        4) level=very ;;
        0|"") return 0 ;;
        *) error "Invalid selection."; return 1 ;;
    esac

    if [[ "$current" == "custom" ]]; then
        warning "Some of these settings were changed by hand; they will be replaced."
        confirm "Continue?" || return 0
    fi

    if [[ "$level" == "very" ]]; then
        model="$(read_key_value "$conf" "OllamaChat.Model")"
        size="$(ollama_chat_model_billions "$model")"
        if [[ -n "$size" ]] && (( size > 3 )); then
            warning "$model on CPU makes only a few lines a minute; Very lively may fill"
            warning "the queue and bring back timeouts. qwen3.5:2b or smaller fits it better."
            confirm "Use Very lively anyway?" || return 0
        fi
    fi

    read -r -a values <<< "$(ollama_chat_activity_values "$level")"
    for i in "${!OLLAMA_CHAT_ACTIVITY_KEYS[@]}"; do
        conf_set_value "$conf" "OllamaChat.${OLLAMA_CHAT_ACTIVITY_KEYS[$i]}" "${values[$i]}"
    done

    success "Activity: $(ollama_chat_activity_label "$level") (applies on the next worldserver restart)."
}

ollama_chat_set_typing() {

    # $1 = conf. Typing simulation on (1000 / 150 / 6000 ms) or off, which
    # also puts back the module's default timings.

    local conf="$1"

    echo
    info "Typing simulation: bots wait as if typing before the line appears, on top"
    info "of the time the model takes. On CPU the model is already slow, so"
    info "it is usually better off; with a GPU it feels more natural."
    info "Now: $(ollama_chat_typing_label "$conf")"
    if confirm "Enable typing simulation?"; then
        conf_set_value "$conf" "OllamaChat.EnableTypingSimulation" 1
        conf_set_value "$conf" "OllamaChat.TypingSimulationBaseDelay" 1000
        conf_set_value "$conf" "OllamaChat.TypingSimulationDelayPerChar" 150
        conf_set_value "$conf" "OllamaChat.TypingSimulationMaxDelay" 6000
    else
        # Off, with the module's default timings back in place.
        conf_set_value "$conf" "OllamaChat.EnableTypingSimulation" 0
        conf_set_value "$conf" "OllamaChat.TypingSimulationBaseDelay" 1000
        conf_set_value "$conf" "OllamaChat.TypingSimulationDelayPerChar" 250
        conf_set_value "$conf" "OllamaChat.TypingSimulationMaxDelay" 8000
    fi

    success "Typing simulation: $(ollama_chat_typing_label "$conf") (applies on the next worldserver restart)."
}

show_ollama_chat_notes() {
    echo
    info "mod-ollama-chat makes bots reply to chat (say, party, guild, general and,"
    info "if you want, whispers) and react to events with a local LLM. It runs inside"
    info "the worldserver. Setup runs Ollama in its own container (ac-ollama),"
    info "pulls a model and fills mod_ollama_chat.conf for you."
    echo
    warning "On CPU only, use a small model (4b or smaller)."
    echo
}

setup_ollama_chat() {

    local model="${1:-}" previous=""

    check_core || return 1
    check_docker || return 1

    if [[ ! -d "$CORE_DIR/modules/mod-ollama-chat" ]]; then
        error "mod-ollama-chat is not installed."
        return 1
    fi

    local conf
    conf="$(ollama_chat_conf_path)"

    if [[ -z "$conf" ]]; then
        error "mod_ollama_chat.conf could not be prepared."
        return 1
    fi

    # --- Ollama ------------------------------------------------

    ollama_container_up || return 1

    if [[ -z "$model" ]]; then
        local current
        current="$(read_key_value "$conf" "OllamaChat.Model")"
        [[ "$(read_key_value "$conf" "OllamaChat.Provider")" == "ollama" ]] || current=""
        previous="$current"
        current="${current:-$OLLAMA_CHAT_DEFAULT_MODEL}"
        llm_chatter_pick_model "$current" || { info "Nothing changed."; return 0; }
        model="$LLM_CHATTER_PICKED"
    fi

    if [[ ! "$model" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
        error "Invalid model name: $model"
        return 1
    fi

    info "Pulling model $model (this can take a while)..."

    if ! ollama_pull_model "$model"; then
        error "ollama pull failed."
        return 1
    fi

    if [[ -n "$previous" ]] && [[ "$previous" != "$model" ]] &&
       ollama_has_model "$previous" &&
       ! { [[ -d "$CORE_DIR/modules/mod-llm-chatter" ]] &&
           [[ "$(read_key_value "$(llm_chatter_conf_path)" "LLMChatter.Model")" == "$previous" ]]; }; then
        if confirm "Remove the previous model ($previous) to free disk space?"; then
            ollama rm "$previous" >/dev/null 2>&1 && success "$previous removed." ||
                warning "Could not remove it -- run: docker exec $OLLAMA_CONTAINER ollama rm $previous"
        fi
    fi

    # --- Module config ----------------------------------------

    conf_set_value "$conf" "OllamaChat.Provider" "ollama"
    conf_set_value "$conf" "OllamaChat.Model" "$model"
    conf_set_value "$conf" "OllamaChat.Url" "$OLLAMA_BASE_URL/api/generate"
    success "mod_ollama_chat.conf: provider ollama, model $model, URL via $OLLAMA_CONTAINER."

    ollama_fix_old_urls >/dev/null

    ollama_chat_set_language "$conf" || true
    ollama_chat_set_whispers "$conf"

    disable_playerbots_chatter "mod-ollama-chat"

    echo

    if confirm "Enable mod-ollama-chat now (OllamaChat.Enable = 1)?"; then
        conf_set_value "$conf" "OllamaChat.Enable" "1"
        success "OllamaChat.Enable = 1."
    else
        conf_set_value "$conf" "OllamaChat.Enable" "0"
        info "Left disabled. Enable it from the module's menu when ready."
    fi

    echo
    warning "If the module isn't compiled yet, it needs a rebuild; then Start (or"
    warning "Restart) the server so the worldserver picks up the new settings."

    return 0
}

ollama_chat_ensure_ready() {

    # $1 = conf. Checks everything mod-ollama-chat needs and fixes
    # what's missing, quietly when all is fine. Sets
    # OLLAMA_CHAT_NEEDS_RESTART=1 if a fix needs the worldserver
    # restarted (recreated). Returns 1 if Ollama can't be made to work.

    local conf="$1" url want_url model

    OLLAMA_CHAT_NEEDS_RESTART=0

    # 1. ac-ollama exists and answers.
    ollama_container_up || return 1

    # 2. Settings from older versions (Ollama on the host).
    ollama_fix_old_urls
    [[ $? -eq 2 ]] && OLLAMA_CHAT_NEEDS_RESTART=1

    # 3. Provider and URL.
    want_url="$OLLAMA_BASE_URL/api/generate"
    url="$(read_key_value "$conf" "OllamaChat.Url")"
    url="${url//\"/}"
    local provider
    provider="$(read_key_value "$conf" "OllamaChat.Provider")"
    provider="${provider//\"/}"
    if [[ "$provider" != "ollama" ]] || [[ "$url" != "$want_url" ]]; then
        conf_set_value "$conf" "OllamaChat.Provider" "ollama"
        conf_set_value "$conf" "OllamaChat.Url" "$want_url"
        success "Fixed: OllamaChat.Url = $want_url"
        OLLAMA_CHAT_NEEDS_RESTART=1
    fi

    # 4. The configured model is downloaded.
    model="$(read_key_value "$conf" "OllamaChat.Model")"
    model="${model//\"/}"
    if [[ -n "$model" ]] && ! ollama_has_model "$model"; then
        warning "The configured model ($model) isn't downloaded -- pulling it."
        ollama_pull_model "$model" || warning "ollama pull $model failed."
    fi

    # 5. Playerbots' own chatter off.
    disable_playerbots_chatter "mod-ollama-chat" auto
    [[ $? -eq 2 ]] && OLLAMA_CHAT_NEEDS_RESTART=1

    return 0
}

ollama_chat_change_model() {

    # Model only: pick, pull, write OllamaChat.Model. Ollama has to be
    # installed and running already (that's the full setup's job).

    local conf="$1" current model

    current="$(read_key_value "$conf" "OllamaChat.Model")"
    current="${current//\"/}"

    llm_chatter_pick_model "${current:-$OLLAMA_CHAT_DEFAULT_MODEL}" || { info "Nothing changed."; return 0; }
    model="$LLM_CHATTER_PICKED"

    if [[ ! "$model" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
        error "Invalid model name: $model"
        return 1
    fi

    if [[ "$model" == "$current" ]] && ollama_has_model "$model"; then
        info "Model unchanged: $model"
        return 0
    fi

    info "Pulling model $model (this can take a while)..."

    if ! ollama_pull_model "$model"; then
        error "ollama pull failed."
        return 1
    fi

    conf_set_value "$conf" "OllamaChat.Model" "$model"
    success "OllamaChat.Model = $model"

    # Offer to free the old one, unless mod-llm-chatter still uses it.
    if [[ -n "$current" ]] && [[ "$current" != "$model" ]] &&
       ollama_has_model "$current" &&
       ! { [[ -d "$CORE_DIR/modules/mod-llm-chatter" ]] &&
           [[ "$(read_key_value "$(llm_chatter_conf_path)" "LLMChatter.Model")" == "$current" ]]; }; then
        if confirm "Remove the previous model ($current) to free disk space?"; then
            ollama rm "$current" >/dev/null 2>&1 && success "$current removed." ||
                warning "Could not remove it -- run: docker exec $OLLAMA_CONTAINER ollama rm $current"
        fi
    fi

    return 0
}

# ------------------------------------------------------------
# mod-ollama-chat: Autopilot (experimental)
#
# The model plays the selected bots (quests, travel, trainers,
# groups). In a group with a real player it only picks combat
# actions: the player leads. Only the basics are offered here;
# everything else keeps the module's defaults.
# ------------------------------------------------------------

OLLAMA_CHAT_AUTOPILOT_MAX_SUGGESTED=5

ollama_chat_has_autopilot() {
    # True when the installed mod-ollama-chat has the autopilot.
    grep -q "^OllamaChat.Autopilot.Enable" \
        "$CORE_DIR/modules/mod-ollama-chat/conf/mod_ollama_chat.conf.dist" 2>/dev/null
}

ollama_chat_ap_get() {
    # $1 = conf, $2 = key suffix, $3 = default (when the key is missing).
    local v
    v="$(read_key_value "$1" "OllamaChat.Autopilot.$2")"
    v="${v//\"/}"
    echo "${v:-$3}"
}

ollama_chat_ap_onoff() {
    [[ "$1" == "0" ]] && echo "off" || echo "on"
}

ollama_chat_ap_requests_label() {
    case "$1" in
        0) echo "off" ;;
        2) echo "they obey" ;;
        *) echo "they decide" ;;
    esac
}

ollama_chat_autopilot_label() {

    # $1 = conf. One line for the Configure summary.

    local conf="$1" who=() max

    if [[ "$(ollama_chat_ap_get "$conf" Enable 0)" != "1" ]]; then
        echo "off"
        return
    fi

    [[ "$(ollama_chat_ap_get "$conf" Select.AltBots 0)" == "1" ]] && who+=("your bots")
    [[ "$(ollama_chat_ap_get "$conf" Select.RealPlayerGuilds 0)" == "1" ]] && who+=("your guild")
    [[ "$(ollama_chat_ap_get "$conf" Select.RandomBotPercent 0)" != "0" ]] &&
        who+=("$(ollama_chat_ap_get "$conf" Select.RandomBotPercent 0)% random")

    max="$(ollama_chat_ap_get "$conf" MaxEnrolled 0)"
    [[ "$max" == "0" ]] && max="no limit"

    local IFS=","
    echo "on (${who[*]:-only bots you pick}; max $max)"
}

ollama_chat_autopilot_menu() {

    # $1 = conf.

    local conf="$1" choice v

    if ! ollama_chat_has_autopilot; then
        echo
        error "This version of mod-ollama-chat has no autopilot."
        info "Update it first: Modules > mod-ollama-chat > Update (then restart)."
        return 1
    fi

    while true; do

        header "AzerothCore Modules"
        echo "mod-ollama-chat: Autopilot (experimental)"
        echo "────────────────────────────────────────"
        echo

        info "Notes"
        echo "  - The model plays the chosen bots: quests, travel, trainers, groups."
        echo "  - In a group with you, you lead: the model only picks their combat"
        echo "    actions. Out of the group they go on with their own plans."
        echo "  - Talk to them to ask for things (\"come here\", \"help me with the wolves\")."
        echo "  - Every bot that plans is extra work for the model: keep few on CPU."
        echo "  - One bot by hand: whisper it \"nc +autopilot\" (your own bots), or"
        echo "    .ollama autopilot on|off <bot> as GM."
        echo "  - Applies on the next worldserver restart."
        echo

        local max
        max="$(ollama_chat_ap_get "$conf" MaxEnrolled 0)"
        [[ "$max" == "0" ]] && max="no limit"

        printf "  1  %-30s [%s]\n" "Enable / Disable" "$(ollama_chat_ap_onoff "$(ollama_chat_ap_get "$conf" Enable 0)")"
        echo
        printf "  2  %-30s [%s]\n" "Your bots (alts, added bots)" "$(ollama_chat_ap_onoff "$(ollama_chat_ap_get "$conf" Select.AltBots 0)")"
        printf "  3  %-30s [%s]\n" "Bots in your guild" "$(ollama_chat_ap_onoff "$(ollama_chat_ap_get "$conf" Select.RealPlayerGuilds 0)")"
        printf "  4  %-30s [%s%%]\n" "Random bots" "$(ollama_chat_ap_get "$conf" Select.RandomBotPercent 0)"
        echo
        printf "  5  %-30s [%s]\n" "Max bots" "$max"
        printf "  6  %-30s [%s]\n" "Player requests" "$(ollama_chat_ap_requests_label "$(ollama_chat_ap_get "$conf" PlayerRequests 1)")"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || return 0

        case "$choice" in

            1)
                if [[ "$(ollama_chat_ap_get "$conf" Enable 0)" == "1" ]]; then
                    conf_set_value "$conf" "OllamaChat.Autopilot.Enable" 0
                    success "Autopilot off."
                else
                    conf_set_value "$conf" "OllamaChat.Autopilot.Enable" 1
                    success "Autopilot on."
                    if [[ "$(ollama_chat_ap_get "$conf" MaxEnrolled 0)" == "0" ]]; then
                        conf_set_value "$conf" "OllamaChat.Autopilot.MaxEnrolled" "$OLLAMA_CHAT_AUTOPILOT_MAX_SUGGESTED"
                        info "Max bots set to $OLLAMA_CHAT_AUTOPILOT_MAX_SUGGESTED to keep the CPU load low (option 5)."
                    fi
                    if [[ "$(ollama_chat_ap_get "$conf" Select.AltBots 0)" != "1" ]] &&
                       [[ "$(ollama_chat_ap_get "$conf" Select.RealPlayerGuilds 0)" != "1" ]] &&
                       [[ "$(ollama_chat_ap_get "$conf" Select.RandomBotPercent 0)" == "0" ]]; then
                        warning "No bots chosen yet (options 2-4): only bots you pick by hand will use it."
                    fi
                fi
                pause
                ;;

            2|3)
                local key="Select.AltBots"
                [[ "$choice" == "3" ]] && key="Select.RealPlayerGuilds"
                if [[ "$(ollama_chat_ap_get "$conf" "$key" 0)" == "1" ]]; then
                    conf_set_value "$conf" "OllamaChat.Autopilot.$key" 0
                else
                    conf_set_value "$conf" "OllamaChat.Autopilot.$key" 1
                fi
                ;;

            4)
                echo
                info "Share of random bots the model plays (0-100). The same bots stay"
                info "chosen; Max bots still caps the total."
                read -r -p "Random bots % [$(ollama_chat_ap_get "$conf" Select.RandomBotPercent 0)]: " v
                if [[ -n "$v" ]]; then
                    if [[ "$v" =~ ^[0-9]+$ ]] && (( v <= 100 )); then
                        conf_set_value "$conf" "OllamaChat.Autopilot.Select.RandomBotPercent" "$v"
                        success "Random bots: $v%."
                    else
                        error "Use a number from 0 to 100."
                    fi
                fi
                pause
                ;;

            5)
                echo
                info "Most bots the model plays at once (0 = no limit). On CPU only, keep"
                info "it around $OLLAMA_CHAT_AUTOPILOT_MAX_SUGGESTED: every bot asks the model for plans."
                read -r -p "Max bots [$(ollama_chat_ap_get "$conf" MaxEnrolled 0)]: " v
                if [[ -n "$v" ]]; then
                    if [[ "$v" =~ ^[0-9]+$ ]] && (( v <= 1000 )); then
                        conf_set_value "$conf" "OllamaChat.Autopilot.MaxEnrolled" "$v"
                        success "Max bots: $([[ "$v" == "0" ]] && echo "no limit" || echo "$v")."
                        [[ "$v" == "0" ]] && warning "No limit: with many bots chosen, the model can't keep up."
                    else
                        error "Use a number from 0 to 1000."
                    fi
                fi
                pause
                ;;

            6)
                echo
                echo "  1  Off           chat never changes what they do"
                echo "  2  They decide   they may agree or decline, in character"
                echo "  3  They obey     your requests go before their own plans"
                echo
                read -r -p "Select (Enter = keep): " v
                case "$v" in
                    1) conf_set_value "$conf" "OllamaChat.Autopilot.PlayerRequests" 0 ;;
                    2) conf_set_value "$conf" "OllamaChat.Autopilot.PlayerRequests" 1 ;;
                    3) conf_set_value "$conf" "OllamaChat.Autopilot.PlayerRequests" 2 ;;
                    "") ;;
                    *) error "Invalid selection."; pause ;;
                esac
                ;;

            0) return 0 ;;

            *) error "Invalid selection."; sleep 1 ;;

        esac

    done
}

ollama_chat_configure_menu() {

    local conf choice

    while true; do

        header "AzerothCore Modules"
        echo "mod-ollama-chat: Configure"
        echo "────────────────────────────────────────"
        echo

        conf="$(ollama_chat_conf_path)"

        if [[ -n "$conf" ]]; then
            local lang
            lang="$(ollama_chat_current_language "$conf")"
            info "Model   : $(read_key_value "$conf" "OllamaChat.Model")  ($(read_key_value "$conf" "OllamaChat.Provider"))"
            info "Language: $(ollama_chat_language_label "$lang")"
            info "Whispers: $([[ "$(read_key_value "$conf" "OllamaChat.EnableWhisperReplies")" == "1" ]] && echo on || echo off)"
            info "Roleplay: $(ollama_chat_roleplay_label "$conf")"
            info "Activity: $(ollama_chat_activity_label "$(ollama_chat_current_activity "$conf")")"
            info "Typing  : $(ollama_chat_typing_label "$conf")"
            ollama_chat_has_autopilot &&
                info "Autopilot: $(ollama_chat_autopilot_label "$conf")"
            echo
        fi

        echo "  1  Model"
        echo "  2  Language"
        echo "  3  Whisper replies"
        echo "  4  Roleplay"
        echo "  5  Activity"
        echo "  6  Typing simulation"
        echo
        echo "  7  Autopilot (experimental)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1|2|3|4|5|6|7)
                if [[ -z "$conf" ]]; then
                    error "mod_ollama_chat.conf could not be prepared."
                    pause
                    continue
                fi

                # Every option first checks the whole setup and fixes
                # whatever is missing (Ollama, connection, URL, model,
                # bot chatter), so there's no separate "full setup".
                echo
                if ! ollama_chat_ensure_ready "$conf"; then
                    pause
                    continue
                fi

                # Only ask for a restart when the settings really changed.
                local before after
                before="$(cksum < "$conf" 2>/dev/null)"

                case "$choice" in
                    1) ollama_chat_change_model "$conf" ;;
                    2) ollama_chat_set_language "$conf" ;;
                    3) ollama_chat_set_whispers "$conf" ;;
                    4) ollama_chat_set_roleplay "$conf" ;;
                    5) ollama_chat_set_activity "$conf" ;;
                    6) ollama_chat_set_typing "$conf" ;;
                    7) ollama_chat_autopilot_menu "$conf" ;;
                esac

                after="$(cksum < "$conf" 2>/dev/null)"

                if [[ "$before" != "$after" ]] || [[ "${OLLAMA_CHAT_NEEDS_RESTART:-0}" -eq 1 ]]; then
                    echo
                    info "Restart the server to apply it."
                    [[ "${OLLAMA_CHAT_NEEDS_RESTART:-0}" -eq 1 ]] &&
                        info "(Restart also recreates the worldserver with the fixes above.)"
                fi
                pause
                ;;
            0) return ;;
            *) error "Invalid selection."; sleep 1 ;;
        esac

    done
}

# ------------------------------------------------------------
# mod-breaking-news-override
#
# https://github.com/azerothcore/mod-breaking-news-override
# Shows a "Breaking News" panel on the character selection screen,
# sent through Warden (so Warden.Enabled = 1 is required; Windows
# clients only). The body comes from an HTML file:
#   - kept in env/dist/etc/ (mounted in the container at
#     /azerothcore/env/dist/etc), so the conf gets that absolute path;
#   - written by the script from plain text (breakingnews.txt next to
#     it), escaping [ ] ' \ as the module's README requires;
#   - only the client's SimpleHTML tags work (h1-h3, p, br, a, img)
#     plus WoW colour codes like |cffff6f51text|r.
# BreakingNews.Cache = 0 so a change shows at the next login, no
# reload needed.
# ------------------------------------------------------------

BN_HTML_NAME="breakingnews.html"
BN_TEXT_NAME="breakingnews.txt"
BN_CONTAINER_ETC="/azerothcore/env/dist/etc"

bn_conf_path() {
    ensure_module_conf_containing_key "$CORE_DIR/modules/mod-breaking-news-override" "BreakingNews.HtmlPath"
}

bn_html_file() { echo "$CORE_DIR/env/dist/etc/$BN_HTML_NAME"; }
bn_text_file() { echo "$CORE_DIR/env/dist/etc/$BN_TEXT_NAME"; }

bn_escape() {
    # What the payload needs escaped: \ first, then ' [ ].
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\'/\\\'}"
    s="${s//[/\\[}"
    s="${s//]/\\]}"
    printf '%s' "$s"
}

bn_html_escape() {
    # Plain text -> HTML text (& < > only; colour codes stay as is).
    # sed, not ${//}: bash 5.2 gives & a special meaning there.
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

bn_build_html() {

    # breakingnews.txt -> breakingnews.html. Text format:
    #   "# text"  heading (h1), "## text" (h2), "### text" (h3)
    #   empty line  blank space (<br/>)
    #   anything else  a paragraph
    # Lines starting with "<" are copied as raw HTML.

    local txt html line out
    txt="$(bn_text_file)"
    html="$(bn_html_file)"

    [[ -f "$txt" ]] || return 1

    {
        echo "<html>"
        echo "<body>"
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            if [[ -z "$line" ]]; then
                echo "<br/>"
            elif [[ "$line" == "<"* ]]; then
                bn_escape "$line"; echo
            elif [[ "$line" =~ ^(#{1,3})[[:space:]]+(.*)$ ]]; then
                out="$(bn_escape "$(bn_html_escape "${BASH_REMATCH[2]}")")"
                echo "<h${#BASH_REMATCH[1]}>${out}</h${#BASH_REMATCH[1]}>"
            else
                out="$(bn_escape "$(bn_html_escape "$line")")"
                echo "<p>${out}</p>"
            fi
        done < "$txt"
        echo "</body>"
        echo "</html>"
    } > "$html"

    chmod 644 "$html" 2>/dev/null
    return 0
}

bn_write_example() {
    local name
    name="$(read_key_value "$(worldserver_conf_path)" "RealmName" 2>/dev/null)"
    cat > "$(bn_text_file)" <<TXT
# Welcome${name:+ to $name}!

|cffFF6F51Server news|r

Write your news here: events, updates, maintenance times...

Have fun!
TXT
}

bn_warden_check() {

    # The module sends the news through Warden.

    local ws value
    ws="$(worldserver_conf_path)"
    [[ -f "$ws" ]] || { info "Warden: worldserver.conf not created yet (it's on by default)."; return 0; }

    value="$(read_key_value "$ws" "Warden.Enabled")"

    if [[ "$value" == "0" ]]; then
        warning "Warden is off (Warden.Enabled = 0): the module needs it to send the news."
        if confirm "Turn Warden on in worldserver.conf?"; then
            conf_set_value "$ws" "Warden.Enabled" "1"
            success "Warden.Enabled = 1 (applies on the next worldserver restart)."
        fi
    fi
}

bn_apply_note() {
    if [[ "$(read_key_value "$1" "BreakingNews.Cache")" == "0" ]]; then
        info "Shows at the next login to the character screen (no restart needed)."
    else
        info "Cache is on: use .reload config in game (GM) or Restart to show it."
    fi
}

bn_edit_text() {

    # $1 = conf. Lets you write the news line by line.

    local conf="$1" txt line
    txt="$(bn_text_file)"

    echo
    echo "Write the news"
    echo "────────────────────────────────────────"
    info "One line per paragraph. \"# \" heading, \"## \" smaller heading, empty"
    info "line = blank space. Colours: |cffRRGGBBtext|r (e.g. |cffFF6F51red|r)."
    info "Type a single dot (.) on a line to finish, or nothing first to keep it."
    echo

    if [[ -f "$txt" ]]; then
        echo "Current text:"
        sed 's/^/    /' "$txt"
        echo
    fi

    local -a lines=()
    local first=1

    while IFS= read -r -p "> " line; do
        if [[ "$first" -eq 1 ]] && [[ -z "$line" ]]; then
            info "Kept the current text."
            return 0
        fi
        first=0
        [[ "$line" == "." ]] && break
        lines+=("$line")
    done

    [[ ${#lines[@]} -gt 0 ]] || { info "Nothing written -- kept the current text."; return 0; }

    printf '%s\n' "${lines[@]}" > "$txt"
    bn_build_html
    success "News saved: $(bn_html_file)"
    bn_apply_note "$conf"
}

bn_edit_title() {
    local conf="$1" current title
    current="$(read_key_value "$conf" "BreakingNews.Title")"
    current="${current//\"/}"
    read -r -p "Title [${current:-Breaking News}]: " title || exit 0
    [[ -n "$title" ]] || { info "Title unchanged."; return 0; }
    title="${title//\"/}"
    conf_set_value "$conf" "BreakingNews.Title" "\"$(bn_escape "$title")\""
    success "BreakingNews.Title = \"$title\""
    info "The title is read when the config loads: Restart or .reload config in game."
}

setup_breaking_news() {

    check_core || return 1

    if [[ ! -d "$CORE_DIR/modules/mod-breaking-news-override" ]]; then
        error "mod-breaking-news-override is not installed."
        return 1
    fi

    local conf
    conf="$(bn_conf_path)"
    [[ -n "$conf" ]] || { error "breakingnews.conf could not be prepared."; return 1; }

    mkdir -p "$CORE_DIR/env/dist/etc"

    [[ -f "$(bn_text_file)" ]] || bn_write_example
    bn_build_html

    conf_set_value "$conf" "BreakingNews.HtmlPath" "\"$BN_CONTAINER_ETC/$BN_HTML_NAME\""
    conf_set_value "$conf" "BreakingNews.Cache" "0"
    success "breakingnews.conf: news file $BN_CONTAINER_ETC/$BN_HTML_NAME, read at every login."

    bn_warden_check

    return 0
}

breaking_news_configure_menu() {

    local conf choice txt html

    setup_breaking_news >/dev/null || { pause; return; }

    while true; do

        header "AzerothCore Modules"
        echo "mod-breaking-news-override: Configure"
        echo "────────────────────────────────────────"
        echo

        conf="$(bn_conf_path)"
        txt="$(bn_text_file)"
        html="$(bn_html_file)"

        local title cache warden
        title="$(read_key_value "$conf" "BreakingNews.Title")"
        cache="$(read_key_value "$conf" "BreakingNews.Cache")"
        warden="$(read_key_value "$(worldserver_conf_path)" "Warden.Enabled" 2>/dev/null)"

        title="${title//\"/}"
        info "Title  : ${title//\\/}"
        info "News   : $html ($( [[ -f "$html" ]] && wc -c < "$html" || echo 0) bytes)"
        info "Read   : $([[ "$cache" == "0" ]] && echo "at every login" || echo "once at startup (cache on)")"
        info "Warden : $([[ "$warden" == "0" ]] && echo "OFF -- required, the news won't show" || echo "on")"
        info "Shown on the character selection screen (Windows clients)."
        echo

        echo "  1  Write the news"
        echo "  2  Change the title"
        echo "  3  Preview the text"
        echo "  4  Edit the text file in an editor"
        echo "  5  Reset to the example text"
        echo
        echo "  6  Read the news at every login / once at startup"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) bn_edit_text "$conf"; pause ;;
            2) echo; bn_edit_title "$conf"; pause ;;
            3)
                echo
                echo "Text ($txt):"
                sed 's/^/    /' "$txt"
                echo
                echo "HTML sent to the client ($html):"
                sed 's/^/    /' "$html"
                pause
                ;;
            4)
                "${EDITOR:-nano}" "$txt" 2>/dev/null || vi "$txt"
                bn_build_html && success "News rebuilt from the text file."
                bn_apply_note "$conf"
                pause
                ;;
            5)
                if confirm "Replace the current text with the example?"; then
                    bn_write_example && bn_build_html && success "Example text restored."
                fi
                pause
                ;;
            6)
                if [[ "$cache" == "0" ]]; then
                    conf_set_value "$conf" "BreakingNews.Cache" "1"
                    success "BreakingNews.Cache = 1: read once at startup (Restart / .reload config to refresh)."
                else
                    conf_set_value "$conf" "BreakingNews.Cache" "0"
                    success "BreakingNews.Cache = 0: read at every login."
                fi
                info "Applies on the next worldserver restart."
                pause
                ;;
            0) return ;;
            *) error "Invalid selection."; sleep 1 ;;
        esac

    done
}

setup_llm_chatter() {

    local model="${1:-}" previous=""

    check_core || return 1
    check_docker || return 1

    if [[ ! -d "$CORE_DIR/modules/mod-llm-chatter" ]]; then
        error "mod-llm-chatter is not installed."
        return 1
    fi

    local conf
    conf="$(ensure_module_conf_containing_key "$CORE_DIR/modules/mod-llm-chatter" "LLMChatter.Provider")"

    if [[ -z "$conf" ]]; then
        error "mod_llm_chatter.conf could not be prepared."
        return 1
    fi

    # --- Ollama ------------------------------------------------

    ollama_container_up || return 1

    if [[ -z "$model" ]]; then
        local current
        current="$(read_key_value "$conf" "LLMChatter.Model")"
        # The .dist ships a Claude model ID; only reuse a value that
        # looks like an Ollama tag we set earlier.
        if [[ "$(read_key_value "$conf" "LLMChatter.Provider")" != "ollama" ]]; then
            current=""
        fi
        previous="$current"
        current="${current:-$LLM_CHATTER_DEFAULT_MODEL}"
        llm_chatter_pick_model "$current" || { info "Nothing changed."; return 0; }
        model="$LLM_CHATTER_PICKED"
    fi

    if [[ ! "$model" =~ ^[A-Za-z0-9._:/-]+$ ]]; then
        error "Invalid model name: $model"
        return 1
    fi

    info "Pulling model $model (this can take a while)..."

    if ! ollama_pull_model "$model"; then
        error "ollama pull failed."
        return 1
    fi

    if ! ollama_has_model "$model"; then
        warning "The model doesn't show up under that exact name -- check: docker exec $OLLAMA_CONTAINER ollama list"
    fi

    # Switched models: offer to free the disk space of the old one.
    if [[ -n "$previous" ]] && [[ "$previous" != "$model" ]] &&
       ollama_has_model "$previous"; then
        if confirm "Remove the previous model ($previous) to free disk space?"; then
            ollama rm "$previous" >/dev/null 2>&1 && success "$previous removed." ||
                warning "Could not remove it -- run: docker exec $OLLAMA_CONTAINER ollama rm $previous"
        fi
    fi

    # --- Module config ----------------------------------------

    conf_set_value "$conf" "LLMChatter.Provider" "ollama"
    conf_set_value "$conf" "LLMChatter.Model" "$model"
    conf_set_value "$conf" "LLMChatter.Ollama.BaseUrl" "$OLLAMA_BASE_URL"

    # The bridge runs in its own container: it must reach the
    # database by its compose service name, not localhost.
    local password
    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        warning "Could not read the database password (is ac-database running?)."
        read -r -s -p "Database root password (Enter to set it manually later): " password
        echo
    fi

    conf_set_value "$conf" "LLMChatter.Database.Host" "ac-database"
    conf_set_value "$conf" "LLMChatter.Database.Port" "3306"
    conf_set_value "$conf" "LLMChatter.Database.User" "root"
    conf_set_value "$conf" "LLMChatter.Database.Name" "acore_characters"

    if [[ -n "$password" ]]; then
        conf_set_value "$conf" "LLMChatter.Database.Password" "$password"
    else
        warning "Set LLMChatter.Database.Password in $(basename "$conf") before enabling."
    fi

    success "$(basename "$conf"): provider ollama, model $model, database settings written."

    # --- Bridge service ---------------------------------------

    add_llm_chatter_bridge_service || true

    llm_chatter_set_language "$conf" || true

    # --- Built-in bot chatter (the module replaces it) ---------

    disable_playerbots_chatter "mod-llm-chatter"

    echo

    if confirm "Enable mod-llm-chatter now (LLMChatter.Enable = 1)?"; then
        conf_set_value "$conf" "LLMChatter.Enable" "1"
        success "LLMChatter.Enable = 1."
    else
        conf_set_value "$conf" "LLMChatter.Enable" "0"
        info "Left disabled. Enable it from the module's menu when ready."
    fi

    echo
    warning "If the module isn't compiled yet, it needs a rebuild; then Start (or"
    warning "Restart) the server -- that also starts the bridge when it's enabled."

    return 0
}

do_remove() {

    local name="$1"
    local target="$CORE_DIR/modules/$name"

    update_check_wait   # the main menu's check uses git too

    if [[ ! -d "$target" ]]; then
        warning "$name is not installed."
        return 1
    fi

    if [[ "$name" == "mod-llm-chatter" ]]; then
        remove_llm_chatter_bridge_service
    fi

    if [[ "$name" == "mod-ollama-chat" ]]; then
        remove_ollama_chat_worldserver_host
    fi

    rm -rf -- "$target"
    MODULES_CHANGED=1

    success "$name removed."

    # No LLM module left: ac-ollama isn't needed anymore.
    if [[ "$name" == "mod-ollama-chat" || "$name" == "mod-llm-chatter" ]] &&
       [[ ! -d "$CORE_DIR/modules/mod-ollama-chat" && ! -d "$CORE_DIR/modules/mod-llm-chatter" ]]; then
        remove_ollama_service
    fi

    return 0
}

# update_conf_from_dist() is shared with the Setup section above
# -- same function, used here for module .conf files instead of
# playerbots.conf.

update_module_configs() {

    # $1 = module directory. For every *.conf.dist the module
    # ships, rebuilds the matching .conf from the fresh template,
    # restoring the admin's current values into it (see
    # update_conf_from_dist). Only runs during an actual module
    # update -- never touched just for Enable/Disable checks.

    local module_dir="$1"
    local dist conf restored

    while IFS= read -r dist; do

        [[ -z "$dist" ]] && continue

        conf="$(ensure_conf_for_dist "$dist")"
        restored="$(update_conf_from_dist "$dist" "$conf")"

        if [[ "${restored:-0}" -gt 0 ]]; then
            info "$(basename "$conf"): rebuilt from the updated template ($restored existing option(s) restored)."
        fi

    done < <(find_dist_files "$module_dir")

    return 0
}

do_update_one() {

    local name="$1"
    local target="$CORE_DIR/modules/$name"

    update_check_wait   # the main menu's check uses git too

    if [[ ! -d "$target/.git" ]]; then
        warning "$name is not installed."
        return 1
    fi

    info "Updating $name..."

    local before after
    before="$(git -C "$target" rev-parse HEAD 2>/dev/null)"

    # Undo our local compatibility fix first (re-applied at the build).
    revert_module_compat_patches "$name"

    if git -C "$target" pull --ff-only; then
        after="$(git -C "$target" rev-parse HEAD 2>/dev/null)"
        [[ "$before" != "$after" ]] && MODULES_CHANGED=1
        success "$name updated."
        update_module_configs "$target"
        # New locations etc. come as additive SQL files.
        if [[ "$name" == "mod-playerbots-city-life" ]] && [[ "$before" != "$after" ]]; then
            install_city_life_sql "$target" || true
        fi
        # The LLM modules' Ollama (ac-ollama) is updated with them,
        # once per run when several are updated together.
        if [[ "$name" == "mod-ollama-chat" || "$name" == "mod-llm-chatter" ]] &&
           [[ "${OLLAMA_UPDATED:-0}" -eq 0 ]] && ollama_container_configured; then
            update_ollama_container || true
            [[ "${FUNCNAME[1]}" == "do_update_all" ]] && OLLAMA_UPDATED=1
        fi
        return 0
    fi

    error "Failed to update $name."

    return 1
}

do_update_all() {

    local module name updated=0
    local OLLAMA_UPDATED=0

    update_check_wait   # the main menu's check uses git too

    for module in "${MODULES[@]}"; do

        IFS="|" read -r name _ _ <<< "$module"

        if [[ -d "$CORE_DIR/modules/$name/.git" ]]; then
            do_update_one "$name"
            updated=1
            echo
        fi

    done

    if [[ "$updated" -eq 0 ]]; then
        warning "No modules are installed."
        return 0
    fi

    clean_module_sql_duplicates

    success "Module update completed."
    # update_core() rebuilds right after this on its own; the module
    # menu / CLI call rebuild_if_modules_changed instead.

    return 0
}

# ============================================================
# mod-playerbots (required -- listed for status/Configure only;
# install/remove/update stay in the Setup section)
# ============================================================

# Configurable settings (names without the prefix -- Playerbots. or
# AiPlayerbot., see playerbots_prefix). Fields:
#   group | name | label | type | min | max | note
# type: int / float / onoff (0/1, shown on/off) / mode:<a>,<b>,...
# (0, 1, 2... shown by name).
PLAYERBOTS_GROUPS=(
    "random|Population|count, levels, zones"
    "perf|Activity|bots online, active bots, movement"
    "reset|Level reset|bots start again at max level"
    "gear|Gear & Loot|quality limits, Need or Greed"
    "chat|Chat|talk, emotes, broadcasts"
)

PLAYERBOTS_SETTINGS=(
    "perf|DisabledWithoutRealPlayer|Bots only with a real player online|onoff|0|1|On = bots log in ~30 s after a real player logs in and log out ~300 s after the last one leaves. Off = they log in when the server starts."
    "perf|BotActiveAlone|Active bots with no players near (%)|int|0|100|Rough % of bots active with no real player nearby (they take turns). Bots in combat, dungeons, battlegrounds or your group are always active."
    "perf|DisableMoveSplinePath|Disable smooth movement paths|int|0|2|0 = enabled. 1 = disabled in battlegrounds/arenas only. 2 = disabled everywhere. Disabling makes movement more erratic but is needed for stuns, snares and roots to work on bots."
    "perf|MaxMovementSearchTime|Max movement path search time|int|1|1000|Higher gives better movement on slopes, at a CPU cost."

    "random|MinRandomBots|Random bots (minimum)|int|0|100000|Random bot count: what weighs most on the CPU. Keep it lower than or equal to the maximum. 0 and 0 = no random bots (they are kept, not deleted)."
    "random|MaxRandomBots|Random bots (maximum)|int|0|100000|Random bot count. Keep it higher than or equal to the minimum."
    "random|RandomBotCountMode|Bot count mode|mode:static,variable,scheduled|0|2|How the number of online bots moves between the minimum and the maximum. Static: fixed, rolled once at server start. Variable: re-rolled at random every 30 min - 2 h. Scheduled: follows the time of day (fewest bots at 5:00, most at 20:00)."
    "random|RandomBotMinLevel|Random bot level (minimum)|int|1|80|Lowest level of random bots."
    "random|RandomBotMaxLevel|Random bot level (maximum)|int|1|80|Highest level of random bots."
    "random|SyncLevelWithPlayers|Sync max level with online players|onoff|0|1|On = the bots' max level follows the highest real player online: the world grows with you."
    "random|RandomBotConcentrateInPlayerZone|Concentrate bots in players' zones|onoff|0|1|On = bots go to level-appropriate zones where a real player is. Best with \"Sync max level with online players\"."

    "reset|ResetBotLevel.Enabled|Reset level at max level|onoff|0|1|On = bots that reach \"Max level before reset\" start again at \"Reset to level\" (new gear, talents and levelling)."
    "reset|ResetBotLevel.MaxLevel|Max level before reset|int|2|80|Level at which bots are reset (60 suits a Vanilla world)."
    "reset|ResetBotLevel.ResetToLevel|Reset to level|int|1|79|Level they go back to (Death Knights never below 55)."
    "reset|ResetBotLevel.ResetChance|Reset chance (%)|int|0|100|% of the bots reaching that level that are reset; the rest stay at max level."
    "reset|ResetBotLevel.ScaledChance|Reset chance grows with level|onoff|0|1|On = the reset chance grows level by level, so not all of them are reset right at max level."
    "reset|ResetBotLevel.IgnoreGuildBotsWithRealPlayers|Skip reset in real players' guilds|onoff|0|1|On = bots in a guild led by a real player are never reset."

    "gear|RandomGearQualityLimit|Max gear quality|int|1|5|Highest quality bots get, on their own gear and with the autogear command (sets RandomGearQualityLimit and AutoGearQualityLimit together): 1 normal, 2 uncommon, 3 rare, 4 epic, 5 legendary."
    "gear|RandomGearScoreLimit|Max item level (random bots)|int|0|400|Highest item level random bots get at the max gear quality (one quality lower may go about 10% higher). 0 = no limit. WotLK: 200/213 = Naxxramas 10/25, 232/245 = Ulduar, 264 = Icecrown 25. TBC: 125 = Karazhan. Vanilla: 66 = Molten Core."
    "gear|RandomGearLoweringChance|Chance of less-optimized gear|float|0|1|Chance a random bot gets less-than-optimized gear. 0 = never, 1 = always."
    "gear|LimitGearExpansion|Limit gear by expansion|onoff|0|1|On = bots don't equip TBC gear until 61 or WotLK gear until 71."

    "gear|NeedRolls|Need rolls|bundle:LootNeedRollLevel=2/1,LootRollRecipe=1/0|0|1|On = bots roll Need on upgrades and new recipes (competing with you). Off = they never Need."
    "gear|LootGreedRollLevel|Greed rolls|onoff|0|1|On = bots roll Greed on other items they can use (sell...). Off = they pass."

    "chat|RandomBotTalk|Bots talk (say, yell, General, LFG)|onoff|0|1|Playerbots' own fixed phrases."
    "chat|RandomBotSayWithoutMaster|Bots without a master say lines|onoff|0|1|On = bots that aren't in a group with you talk as well."
    "chat|EnableBroadcasts|Broadcasts (loot, level-ups, LFG...)|onoff|0|1|Selling, looking for group, level-ups, loot... in General and Trade. No CPU cost."
    "chat|RandomBotSuggestDungeons|Bots suggest dungeons in chat|onoff|0|1|Bots propose dungeons in chat."
    "chat|RandomBotEmote|Bots emote|onoff|0|1|Bots wave, dance..."
    "chat|EnableGreet|Bots greet players when invited|onoff|0|1|Bots greet you when you invite them."
    "chat|GuildRepliesRate|Guild chat about events (%)|int|0|100|Chance (0-100) bots comment on events in guild chat."
    "chat|AnnounceConsumableUse|Whisper when eating/drinking|onoff|0|1|On = bots whisper you \"Eating [item] (85%)\"."
    "chat|EnableAutoTradeOnItemMention|Auto trade on item mention|onoff|0|1|On = saying \"food\", \"potion\", \"ammo\"... shows their inventory and opens a trade."
)

# Recommended values: option r in Configure applies the ones listed
# in PLAYERBOTS_RECOMMENDED_PERF together.
PLAYERBOTS_RECOMMENDED=(
    "DisabledWithoutRealPlayer|1"
    "DisableMoveSplinePath|1"
    "MaxMovementSearchTime|5"
    "AutoGearQualityLimit|3"
    "RandomGearQualityLimit|3"
    "RandomGearScoreLimit|213"
    "RandomGearLoweringChance|0.75"
    "LootNeedRollLevel|2"
    "LootGreedRollLevel|1"
    "LootRollRecipe|1"
    "SyncLevelWithPlayers|1"
    "RandomBotConcentrateInPlayerZone|1"
    "ResetBotLevel.Enabled|1"
    "ResetBotLevel.IgnoreGuildBotsWithRealPlayers|1"
)
PLAYERBOTS_RECOMMENDED_PERF=(
    DisabledWithoutRealPlayer DisableMoveSplinePath
    MaxMovementSearchTime AutoGearQualityLimit RandomGearQualityLimit
    RandomGearScoreLimit RandomGearLoweringChance
    LootNeedRollLevel LootGreedRollLevel
    LootRollRecipe
)

# Settings shown as one that set a second key too: shown|also-set.
PLAYERBOTS_LINKED=(
    "RandomGearQualityLimit|AutoGearQualityLimit"
)

playerbots_linked_key() {
    # $1 = setting name. Prints the key it also sets, if any.
    local entry name other
    for entry in "${PLAYERBOTS_LINKED[@]}"; do
        IFS="|" read -r name other <<< "$entry"
        [[ "$name" == "$1" ]] && { echo "$other"; return; }
    done
}

# A "bundle:" setting is one on/off switch over several keys, each
# written as key=on-value/off-value.
playerbots_bundle_state() {
    # $1 = bundle type, $2 = playerbots.conf, $3 = key prefix.
    # Prints on, off or custom.
    local part key values value on=1 off=1
    local -a parts=()
    IFS="," read -r -a parts <<< "${1#bundle:}"
    for part in "${parts[@]}"; do
        key="${part%%=*}" values="${part#*=}"
        value="$(read_key_value "$2" "$3.$key")"
        [[ "$value" == "${values%/*}" ]] || on=0
        [[ "$value" == "${values#*/}" ]] || off=0
    done
    if (( on )); then echo on; elif (( off )); then echo off; else echo custom; fi
}

playerbots_conf_path() {
    echo "$CORE_DIR/env/dist/etc/modules/playerbots.conf"
}

playerbots_recommended_value() {
    # $1 = setting name (no prefix). Prints its recommended value, if any.
    local entry name value
    for entry in "${PLAYERBOTS_RECOMMENDED[@]}"; do
        IFS="|" read -r name value <<< "$entry"
        [[ "$name" == "$1" ]] && { echo "$value"; return; }
    done
}

playerbots_default_value() {
    # $1 = playerbots.conf, $2 = setting name. The default comes from
    # playerbots.conf.dist next to it (the shipped file).
    local dist="${1}.dist" value=""
    [[ -f "$dist" ]] && value="$(read_key_value "$dist" "$(playerbots_prefix "$dist").$2")"
    echo "$value"
}

playerbots_display_value() {

    # $1 = raw value, $2 = type. on/off for switches.

    local value="$1" type="$2"

    case "$type" in
        mode:*)
            local -a modes=()
            IFS="," read -r -a modes <<< "${type#mode:}"
            if [[ "$value" =~ ^[0-9]+$ ]] && (( value < ${#modes[@]} )); then
                echo "${modes[$value]}"
            else
                echo "${value:-?}"
            fi
            ;;
        onoff)
            case "$value" in
                1) echo "on" ;;
                0) echo "off" ;;
                *) echo "${value:-?}" ;;
            esac
            ;;
        *)
            echo "${value:-?}"
            ;;
    esac
}

valid_playerbots_value() {

    # $1 = value, $2 = type, $3 = min, $4 = max.

    local value="$1" type="$2" min="$3" max="$4"

    if [[ "$type" == "float" ]]; then
        [[ "$value" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    else
        [[ "$value" =~ ^[0-9]+$ ]] || return 1
    fi

    awk -v v="$value" -v lo="$min" -v hi="$max" 'BEGIN { exit !(v + 0 >= lo + 0 && v + 0 <= hi + 0) }'
}

playerbots_group_entries() {
    # $1 = group. Prints its PLAYERBOTS_SETTINGS entries, one per line.
    local entry
    for entry in "${PLAYERBOTS_SETTINGS[@]}"; do
        [[ "${entry%%|*}" == "$1" ]] && echo "$entry"
    done
}

playerbots_llm_chat_on() {
    # Prints the LLM chat module that is installed and enabled, if any.
    local m conf key
    for m in mod-ollama-chat mod-llm-chatter; do
        [[ -d "$CORE_DIR/modules/$m" ]] || continue
        key="$(module_enable_key "$m")"
        conf="$(ensure_module_conf_containing_key "$CORE_DIR/modules/$m" "$key" 2>/dev/null)"
        [[ -n "$conf" ]] && [[ "$(read_key_value "$conf" "$key")" == "1" ]] && { echo "$m"; return; }
    done
}

show_playerbots_group() {

    # $1 = playerbots.conf, $2 = group. Numbered table: current
    # and default value.

    local conf="$1" group="$2" prefix entry name label type current default linked other i=1

    prefix="$(playerbots_prefix "$conf")"

    printf "  %-3s %-38s %9s %9s\n" "#" "Setting" "Current" "Default"
    echo "  ──────────────────────────────────────────────────────────────"

    while IFS= read -r entry; do

        IFS="|" read -r _ name label type _ <<< "$entry"

        current="$(playerbots_display_value "$(read_key_value "$conf" "$prefix.$name")" "$type")"
        linked="$(playerbots_linked_key "$name")"
        if [[ -n "$linked" ]]; then
            other="$(read_key_value "$conf" "$prefix.$linked")"
            [[ -n "$other" && "$other" != "$current" ]] && current="$current/$other"
        fi
        default="$(playerbots_default_value "$conf" "$name")"
        [[ -n "$default" ]] && default="$(playerbots_display_value "$default" "$type")"

        if [[ "$type" == bundle:* ]]; then
            current="$(playerbots_bundle_state "$type" "$conf" "$prefix")"
            default="off"
        fi

        printf "  %-3s %-38s %9s %9s\n" "$i" "$label" "$current" "${default:--}"
        i=$((i + 1))

        # The bot count stands apart from the other settings.
        [[ "$name" == "RandomBotCountMode" ]] && echo

    done < <(playerbots_group_entries "$group")

    echo
}

change_playerbots_setting() {

    # $1 = playerbots.conf, $2 = PLAYERBOTS_SETTINGS entry.

    local conf="$1" entry="$2"
    local prefix name label type min max note rec current default value other llm

    prefix="$(playerbots_prefix "$conf")"
    IFS="|" read -r _ name label type min max note <<< "$entry"

    current="$(read_key_value "$conf" "$prefix.$name")"
    default="$(playerbots_default_value "$conf" "$name")"
    rec="$(playerbots_recommended_value "$name")"

    echo
    if [[ "$type" == bundle:* ]]; then
        echo "  $label"        # not a key of its own
    else
        echo "  $label ($prefix.$name)"
    fi
    echo "  $note"

    # Bundles: one toggle over several keys.
    if [[ "$type" == bundle:* ]]; then

        local state part key values
        local -a parts=()
        state="$(playerbots_bundle_state "$type" "$conf" "$prefix")"
        IFS="," read -r -a parts <<< "${type#bundle:}"

        echo
        for part in "${parts[@]}"; do
            key="${part%%=*}" values="${part#*=}"
            # From on: back to the off values. From off or custom: on.
            [[ "$state" == "on" ]] && value="${values#*/}" || value="${values%/*}"
            conf_set_value "$conf" "$prefix.$key" "$value"
            echo "  $prefix.$key = $value"
        done

        success "$label: $([[ "$state" == "on" ]] && echo off || echo on)."
        warning "Restart ac-worldserver for the change to take effect."
        return 0
    fi

    # Switches: one toggle.
    if [[ "$type" == "onoff" ]]; then

        local on
        [[ "$current" == "1" ]] && on=0 || on=1

        # Turning Playerbots' chat on next to an LLM chat module.
        if [[ "$on" == "1" ]] && [[ "$name" =~ ^(RandomBotTalk|RandomBotSayWithoutMaster|EnableBroadcasts|RandomBotSuggestDungeons)$ ]]; then
            llm="$(playerbots_llm_chat_on)"
            if [[ -n "$llm" ]]; then
                echo
                warning "$llm is enabled and already gives the bots an AI voice."
                if [[ "$name" == "EnableBroadcasts" ]]; then
                    info "Automatic channel messages are fixed lines with no CPU cost: they can"
                    info "live next to the AI replies, though $llm suggests keeping them off."
                else
                    warning "With this on, bots would talk twice."
                fi
                confirm "Turn it on anyway?" || return 0
            fi
        fi

        # Level reset and DowngradeMaxLevelBot shouldn't run together.
        if [[ "$on" == "1" && "$name" == "ResetBotLevel.Enabled" ]] &&
           [[ "$(read_key_value "$conf" "$prefix.DowngradeMaxLevelBot")" == "1" ]]; then
            warning "DowngradeMaxLevelBot is on too: Playerbots says not to use both."
            if confirm "Turn DowngradeMaxLevelBot off?"; then
                conf_set_value "$conf" "$prefix.DowngradeMaxLevelBot" 0
            fi
        fi

        conf_set_value "$conf" "$prefix.$name" "$on"

        success "$label: $([[ "$on" == "1" ]] && echo on || echo off)."
        warning "Restart ac-worldserver for the change to take effect."
        return 0
    fi

    # Modes: pick one by number.
    if [[ "$type" == mode:* ]]; then

        local -a modes=()
        local m n choice
        IFS="," read -r -a modes <<< "${type#mode:}"

        echo
        for n in "${!modes[@]}"; do
            m="${modes[$n]}"
            printf "  %s  %-10s%s\n" "$((n + 1))" "$m" "$([[ "$current" == "$n" ]] && echo "  [current]")"
        done
        echo
        read -r -p "Select (Enter = keep): " choice

        if [[ -z "$choice" ]]; then
            warning "No change made."
            return 0
        fi
        if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#modes[@]} )); then
            error "Invalid selection."
            return 1
        fi

        conf_set_value "$conf" "$prefix.$name" "$((choice - 1))"
        success "$label: ${modes[$((choice - 1))]}."

        if [[ "$name" == "RandomBotCountMode" && "$choice" != "1" ]] &&
           [[ "$(read_key_value "$conf" "$prefix.MinRandomBots")" == "$(read_key_value "$conf" "$prefix.MaxRandomBots")" ]]; then
            warning "Minimum and maximum random bots are the same: the count won't change"
            warning "until you set them apart."
        fi

        warning "Restart ac-worldserver for the change to take effect."
        return 0
    fi

    echo "  Allowed: $type from $min to $max."
    echo "  Current: ${current:-?}   Default: ${default:--}${rec:+   Recommended: $rec}"
    other="$(playerbots_linked_key "$name")"
    [[ -n "$other" ]] && echo "  Also sets $prefix.$other (now: $(read_key_value "$conf" "$prefix.$other"))."
    echo

    read -r -p "New value (Enter = keep, d = default${rec:+, r = recommended}): " value

    case "$value" in
        "") warning "No change made."; return 0 ;;
        d|D)
            if [[ -z "$default" ]]; then
                error "Default value not available (playerbots.conf.dist missing)."
                return 1
            fi
            value="$default"
            ;;
        r|R)
            if [[ -z "$rec" ]]; then
                error "No recommended value for this setting."
                return 1
            fi
            value="$rec"
            ;;
    esac

    if ! valid_playerbots_value "$value" "$type" "$min" "$max"; then
        error "Invalid value. Allowed: $type from $min to $max."
        return 1
    fi

    # Pairs that must keep min <= max.
    local lo_key="" hi_key=""
    case "$name" in
        MinRandomBots|MaxRandomBots) lo_key="MinRandomBots"; hi_key="MaxRandomBots" ;;
        RandomBotMinLevel|RandomBotMaxLevel) lo_key="RandomBotMinLevel"; hi_key="RandomBotMaxLevel" ;;
        ResetBotLevel.ResetToLevel|ResetBotLevel.MaxLevel) lo_key="ResetBotLevel.ResetToLevel"; hi_key="ResetBotLevel.MaxLevel" ;;
    esac

    if [[ "$name" == "$lo_key" ]]; then
        other="$(read_key_value "$conf" "$prefix.$hi_key")"
        if [[ "$other" =~ ^[0-9]+$ ]] && (( value > other )); then
            error "$value is above $hi_key ($other). Change that one first."
            return 1
        fi
    elif [[ -n "$hi_key" && "$name" == "$hi_key" ]]; then
        other="$(read_key_value "$conf" "$prefix.$lo_key")"
        if [[ "$other" =~ ^[0-9]+$ ]] && (( value < other )); then
            error "$value is below $lo_key ($other). Change that one first."
            return 1
        fi
    fi

    conf_set_value "$conf" "$prefix.$name" "$value"
    success "$prefix.$name = $value."
    local linked
    linked="$(playerbots_linked_key "$name")"
    if [[ -n "$linked" ]]; then
        conf_set_value "$conf" "$prefix.$linked" "$value"
        success "$prefix.$linked = $value."
    fi
    warning "Restart ac-worldserver for the change to take effect."
    return 0
}

playerbots_group_menu() {

    # $1 = playerbots.conf, $2 = group code, $3 = title.

    local conf="$1" group="$2" title="$3" choice llm
    local -a entries=()

    mapfile -t entries < <(playerbots_group_entries "$group")

    while true; do

        header "AzerothCore Modules"
        echo "mod-playerbots: $title"
        echo "────────────────────────────────────────"
        echo

        info "Notes"
        echo "  - Pick a number to change a setting (on/off ones switch at once)."
        echo "  - Default comes from playerbots.conf.dist."
        echo "  - Changes apply on the next worldserver restart (Server > Restart)."
        case "$group" in
            random)
                echo "  - The bot count weighs most on the CPU."
                echo "  - \"Sync max level with online players\" + \"Concentrate bots in"
                echo "    players' zones\": bots of your level, around you, as you level up."
                ;;
            reset)
                echo "  - The other settings here only count when \"Reset level at max"
                echo "    level\" is on."
                ;;
            chat)
                echo "  - This is Playerbots' own chat: fixed phrases, no AI, no CPU cost."
                llm="$(playerbots_llm_chat_on)"
                [[ -n "$llm" ]] &&
                    { echo "  - $llm is enabled: bots already talk through it."
                      echo "    Turning talk on here makes them talk twice."; }
                ;;
        esac
        echo

        show_playerbots_group "$conf" "$group"

        echo "  1-${#entries[@]}  Change a setting"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || return 0

        case "$choice" in
            0) return 0 ;;
            *)
                if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#entries[@]} )); then
                    change_playerbots_setting "$conf" "${entries[$((choice - 1))]}"
                    pause
                else
                    error "Invalid selection."
                    sleep 1
                fi
                ;;
        esac

    done
}

playerbots_configure_menu() {

    local choice conf

    while true; do

        header "AzerothCore Modules"
        echo "mod-playerbots: Configure"
        echo "────────────────────────────────────────"
        echo

        if [[ ! -d "$CORE_DIR/modules/mod-playerbots" ]]; then
            error "mod-playerbots is not installed."
            info "It's installed automatically by azerothcore-manager.sh setup > Install."
            pause
            return 1
        fi

        conf="$(playerbots_conf_path)"

        if [[ ! -f "$conf" ]]; then
            error "playerbots.conf not found at: $conf"
            info "Run azerothcore-manager.sh setup > Install (or Update) first."
            pause
            return 1
        fi

        local i=1 entry code title what
        for entry in "${PLAYERBOTS_GROUPS[@]}"; do
            IFS="|" read -r code title what <<< "$entry"
            printf "  %s  %-13s (%s)\n" "$i" "$title" "$what"
            i=$((i + 1))
        done
        echo
        echo "  r  Apply recommended settings"
        echo "  d  Reset all to default"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in

            [1-9])
                if (( choice <= ${#PLAYERBOTS_GROUPS[@]} )); then
                    IFS="|" read -r code title what <<< "${PLAYERBOTS_GROUPS[$((choice - 1))]}"
                    playerbots_group_menu "$conf" "$code" "$title ($what)"
                else
                    error "Invalid selection."
                    sleep 1
                fi
                ;;

            r|R)
                local name prefix
                prefix="$(playerbots_prefix "$conf")"
                echo
                info "This sets:"
                for name in "${PLAYERBOTS_RECOMMENDED_PERF[@]}"; do
                    echo "    $prefix.$name = $(playerbots_recommended_value "$name")"
                done
                echo
                if confirm "Apply them?"; then
                    for name in "${PLAYERBOTS_RECOMMENDED_PERF[@]}"; do
                        conf_set_value "$conf" "$prefix.$name" "$(playerbots_recommended_value "$name")"
                    done
                    success "Recommended settings applied."
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            d|D)
                local name type prefix default current skipped=0 changes=0 k
                local -a keys=()
                prefix="$(playerbots_prefix "$conf")"

                for entry in "${PLAYERBOTS_SETTINGS[@]}"; do
                    IFS="|" read -r _ name _ type _ <<< "$entry"
                    if [[ "$type" == bundle:* ]]; then
                        local part
                        local -a parts=()
                        IFS="," read -r -a parts <<< "${type#bundle:}"
                        for part in "${parts[@]}"; do keys+=("${part%%=*}"); done
                        continue
                    fi
                    keys+=("$name")
                    k="$(playerbots_linked_key "$name")"
                    [[ -n "$k" ]] && keys+=("$k")
                done

                echo
                for k in "${keys[@]}"; do
                    default="$(playerbots_default_value "$conf" "$k")"
                    current="$(read_key_value "$conf" "$prefix.$k")"
                    if [[ -z "$default" ]]; then
                        skipped=1
                    elif [[ "$current" != "$default" ]]; then
                        echo "  $prefix.$k: ${current:-?} -> $default"
                        changes=$((changes + 1))
                    fi
                done

                if [[ "$changes" -eq 0 ]]; then
                    info "Everything already has its default."
                    [[ "$skipped" -eq 1 ]] && warning "Some defaults weren't available (playerbots.conf.dist missing or older)."
                    pause
                    continue
                fi

                echo
                if confirm "Reset these to their default?"; then
                    for k in "${keys[@]}"; do
                        default="$(playerbots_default_value "$conf" "$k")"
                        [[ -n "$default" ]] && conf_set_value "$conf" "$prefix.$k" "$default"
                    done
                    success "Settings reset to default."
                    [[ "$skipped" -eq 1 ]] && warning "Some defaults weren't available (playerbots.conf.dist missing or older) and were skipped."
                    warning "Restart ac-worldserver for the change to take effect."
                fi
                pause
                ;;

            0) return ;;

            *)
                error "Invalid selection."
                sleep 1
                ;;

        esac

    done
}

# ------------------------------------------------------------
# Delete random bots
#
# Playerbots deletes every random bot account (RNDBOT...) and its
# characters when the worldserver starts with DeleteRandomBotAccounts
# = 1, then shuts the worldserver down by itself. It has to go back to
# 0 at once, or each restart would repeat it.
# ------------------------------------------------------------

PLAYERBOTS_DELETE_TIMEOUT=1800

playerbots_bot_counts() {
    # Prints "<accounts> <characters>" of random bots, or nothing.
    local conf prefix accounts chars
    conf="$(playerbots_conf_path)"
    prefix="$(read_key_value "$conf" "$(playerbots_prefix "$conf").RandomBotAccountPrefix")"
    prefix="${prefix//\"/}"
    prefix="${prefix:-rndbot}"
    prefix="$(sql_escape "$prefix")"
    accounts="$(account_db_query "SELECT COUNT(*) FROM acore_auth.account WHERE username LIKE '${prefix}%';")"
    chars="$(account_db_query "SELECT COUNT(*) FROM acore_characters.characters c
                               JOIN acore_auth.account a ON a.id = c.account
                               WHERE a.username LIKE '${prefix}%';")"
    [[ "$accounts" =~ ^[0-9]+$ && "$chars" =~ ^[0-9]+$ ]] && echo "$accounts $chars"
}

playerbots_delete_bots() {

    header "AzerothCore Modules"
    echo "mod-playerbots: Delete random bots"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }

    local conf prefix counts before_acc="?" before_chars="?"
    conf="$(playerbots_conf_path)"

    if [[ ! -f "$conf" ]]; then
        error "playerbots.conf not found at: $conf"
        pause
        return 1
    fi

    prefix="$(playerbots_prefix "$conf")"

    # The deletion runs inside mod-playerbots: disabled, it never happens.
    if [[ "$(read_key_value "$conf" "$prefix.Enabled")" == "0" ]]; then
        error "mod-playerbots is disabled: the deletion runs inside it."
        info "Enable it first (option 1), then delete the random bots."
        pause
        return 1
    fi

    info "This deletes every random bot (accounts RNDBOT...) and its characters:"
    info "gear, mail, and the guilds and arena teams they lead."
    info "Kept: your accounts and characters, your own bots (alt / guild bots)"
    info "and the Auction House bot (ahbot)."
    info "Random bots in your group or guild are random bots too: they go as well."
    info "To just have no bots for a while, set the count to 0 in Configure >"
    info "Population instead: they are kept."
    echo

    # The database must be up (and awake) for the counts and the backup.
    compose unpause ac-worldserver ac-authserver >/dev/null 2>&1 || true
    if ! compose ps --status running --services 2>/dev/null | grep -qx "ac-database"; then
        info "Starting the database..."
        compose up -d ac-database >/dev/null 2>&1
        sleep 5
    fi

    db_password || true   # once, here: the counts run in $(...)
    counts="$(playerbots_bot_counts)"
    if [[ -n "$counts" ]]; then
        read -r before_acc before_chars <<< "$counts"
        info "Random bots now: $before_chars characters in $before_acc accounts."
        if [[ "$before_acc" == "0" ]]; then
            success "There are no random bots to delete."
            pause
            return 0
        fi
    fi
    echo

    local answer
    read -r -p "Make a backup first? [Y/n] " answer
    if [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]; then
        if ! do_backup 0; then
            error "The backup failed -- nothing was deleted."
            pause
            return 1
        fi
        echo
    fi

    read -r -p "Type DELETE to confirm: " answer
    if [[ "$answer" != "DELETE" ]]; then
        info "Cancelled. Nothing was deleted."
        pause
        return 0
    fi

    local after_choice cur_min cur_max new_min new_max
    echo
    echo "After deleting:"
    echo "  1  Create new random bots"
    echo "  2  No random bots           (sets the count to 0)"
    echo
    read -r -p "Select [1]: " after_choice
    after_choice="${after_choice:-1}"
    if [[ "$after_choice" != "1" && "$after_choice" != "2" ]]; then
        error "Invalid selection. Nothing was deleted."
        pause
        return 1
    fi

    if [[ "$after_choice" == "1" ]]; then
        cur_min="$(read_key_value "$conf" "$prefix.MinRandomBots")"
        cur_max="$(read_key_value "$conf" "$prefix.MaxRandomBots")"
        read -r -p "Random bots minimum [${cur_min:-?}]: " new_min
        read -r -p "Random bots maximum [${cur_max:-?}]: " new_max
        new_min="${new_min:-$cur_min}"
        new_max="${new_max:-$cur_max}"
        if ! [[ "$new_min" =~ ^[0-9]+$ && "$new_max" =~ ^[0-9]+$ ]] ||
           (( new_min > 100000 || new_max > 100000 )); then
            error "The count must be a number from 0 to 100000. Nothing was deleted."
            pause
            return 1
        fi
        if (( new_min > new_max )); then
            error "The minimum ($new_min) is above the maximum ($new_max). Nothing was deleted."
            pause
            return 1
        fi
    fi

    # --- Delete -----------------------------------------------------

    echo
    info "Stopping the worldserver..."
    compose stop ac-worldserver >/dev/null 2>&1 || true

    conf_set_value "$conf" "$prefix.DeleteRandomBotAccounts" 1

    local since done_ok=0 waited=0
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    info "Starting the worldserver to delete the random bots (this can take a few minutes)..."
    compose up -d ac-worldserver >/dev/null 2>&1

    while (( waited < PLAYERBOTS_DELETE_TIMEOUT )); do
        # AutoSleep may pause it while nobody is playing: keep it awake.
        compose unpause ac-worldserver >/dev/null 2>&1 || true
        if compose logs --since "$since" ac-worldserver 2>/dev/null |
           grep -q "Random bot accounts and data deleted"; then
            done_ok=1
            break
        fi
        sleep 5
        waited=$((waited + 5))
        (( waited % 60 == 0 )) && info "Still deleting... ($((waited / 60)) min)"
    done

    # Always back to 0 -- otherwise every start would delete again.
    conf_set_value "$conf" "$prefix.DeleteRandomBotAccounts" 0
    compose stop ac-worldserver >/dev/null 2>&1 || true

    if [[ "$done_ok" -ne 1 ]]; then
        error "The deletion didn't finish within $((PLAYERBOTS_DELETE_TIMEOUT / 60)) minutes."
        info "DeleteRandomBotAccounts is back to 0. Check the worldserver log"
        info "(Server > Logs), then start the server again."
        pause
        return 1
    fi

    success "Random bots deleted."

    if [[ "$after_choice" == "1" ]]; then
        conf_set_value "$conf" "$prefix.MinRandomBots" "$new_min"
        conf_set_value "$conf" "$prefix.MaxRandomBots" "$new_max"
        info "Random bots: minimum $new_min, maximum $new_max."
    else
        conf_set_value "$conf" "$prefix.MinRandomBots" 0
        conf_set_value "$conf" "$prefix.MaxRandomBots" 0
        info "Random bot count set to 0 (Configure > Population to change it)."
    fi

    counts="$(playerbots_bot_counts)"
    if [[ -n "$counts" && "$before_acc" != "?" ]]; then
        local after_acc after_chars
        read -r after_acc after_chars <<< "$counts"
        info "Deleted: $((before_chars - after_chars)) characters in $((before_acc - after_acc)) accounts."
    fi

    echo
    info "Starting the server again$([[ "$after_choice" == "1" ]] && echo " (new random bots are created on this start)")..."
    pause
    start_server
}

playerbots_detail_menu() {

    while true; do

        header "AzerothCore Modules"
        echo "mod-playerbots"
        echo "────────────────────────────────────────"
        echo

        if [[ -d "$CORE_DIR/modules/mod-playerbots" ]]; then
            echo -e "Status   ${GREEN}● installed${RESET} (required, managed by the Setup section)"
        else
            echo -e "Status   ${RED}○ not installed${RESET} (run azerothcore-manager.sh setup > Install)"
        fi

        echo
        local pb_conf pb_status
        pb_conf="$(playerbots_conf_path)"
        pb_status="$(enable_status_label "$(read_key_value "$pb_conf" "$(playerbots_prefix "$pb_conf").Enabled")")"
        echo -e "  1  Enable / Disable   [${pb_status}]"
        echo
        echo "  2  Configure"
        echo
        echo "  3  Delete random bots"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1)
                local conf
                conf="$(playerbots_conf_path)"
                if [[ ! -f "$conf" ]]; then
                    error "playerbots.conf not found at: $conf"
                    info "Run azerothcore-manager.sh setup > Install (or Update) first."
                    pause
                else
                    toggle_single_key "mod-playerbots" "$conf" "$(playerbots_prefix "$conf").Enabled"
                fi
                ;;
            2) playerbots_configure_menu ;;
            3) playerbots_delete_bots ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

module_offered() {
    # $1 = module name. True when it's in MODULES.
    local entry
    for entry in "${MODULES[@]}"; do
        [[ "${entry%%|*}" == "$1" ]] && return 0
    done
    return 1
}

module_is_experimental() {
    # Modules still in early development (alpha, quickly changing).
    case "$1" in
        mod-llm-chatter|mod-playerbots-city-life) return 0 ;;
        *) return 1 ;;
    esac
}

module_status() {

    printf "  %-2s %-30s " "1" "mod-playerbots"

    if [[ -d "$CORE_DIR/modules/mod-playerbots" ]]; then
        echo -e "${GREEN}● installed${RESET} (required)"
    else
        echo -e "${RED}○ not installed${RESET}"
    fi

    local number=2 module name

    for module in "${MODULES[@]}"; do

        IFS="|" read -r name _ _ <<< "$module"

        printf "  %-2s %-30s " "$number" "$name"

        local tag=""
        module_is_experimental "$name" && tag="  ${YELLOW}Experimental${RESET}"

        if [[ -d "$CORE_DIR/modules/$name" ]]; then
            echo -e "${GREEN}● installed${RESET}${tag:+    }${tag}"
        else
            echo -e "${DIM}○ not installed${RESET}${tag}"
        fi

        number=$((number + 1))

    done
}

# ============================================================
# Interactive menu
# ============================================================

# ============================================================
# Enable / Disable
#
# Only these modules actually have a working Enable/Enabled
# setting in their config -- the rest are always on once
# installed and can't be toggled via their .conf. mod-playerbots
# isn't in this map: it's handled separately (see the
# mod-playerbots section above), since its lifecycle stays with
# the Server section.
# ============================================================

module_enable_key() {
    # Prints the module's Enable key, or nothing if it doesn't
    # support one.
    case "$1" in
        mod-autobalance)             echo "AutoBalance.Enable.Global" ;;
        mod-challenge-modes)         echo "ChallengeModes.Enable" ;;
        mod-individual-progression)  echo "IndividualProgression.Enable" ;;
        mod-dungeon-clear)           echo "DungeonClear.Enable" ;;
        mod-llm-chatter)             echo "LLMChatter.Enable" ;;
        mod-ollama-chat)             echo "OllamaChat.Enable" ;;
        mod-breaking-news-override)  echo "BreakingNews.Enable" ;;
        *)                           echo "" ;;
    esac
}

read_key_value() {
    # $1 = conf path, $2 = key. Prints the trimmed current value, or nothing.
    [[ -f "$1" ]] || return
    grep -E "^${2//./\\.}[[:space:]]*=" "$1" 2>/dev/null |
        tail -n1 |
        sed -E 's/^[^=]+=[[:space:]]*//; s/[[:space:]]+$//'
}

enable_status_label() {
    # $1 = current raw value ("1" / "0" / anything else / empty).
    case "$1" in
        1) echo -e "${GREEN}Enabled${RESET}" ;;
        0) echo -e "${RED}Disabled${RESET}" ;;
        "") echo -e "${DIM}unknown${RESET}" ;;
        *) echo -e "${DIM}$1${RESET}" ;;
    esac
}

find_dist_files() {
    # $1 = module directory. Prints every *.conf.dist found under it,
    # except optional presets (e.g. mod-llm-chatter's conf/presets/),
    # which are alternative files to copy by hand, not loaded configs.
    find "$1" -maxdepth 3 -type f -name '*.conf.dist' \
        -not -path '*/presets/*' 2>/dev/null
}

ensure_conf_for_dist() {

    # $1 = path to a *.conf.dist file. Ensures the matching .conf
    # exists under env/dist/etc/modules/ (copied from .dist if
    # missing, existing one left untouched) and prints its path.

    local dist_file="$1"
    local config_dir="$CORE_DIR/env/dist/etc/modules"
    local base
    base="$(basename "$dist_file" .dist)"

    mkdir -p "$config_dir"

    [[ -f "$config_dir/$base" ]] || cp -f "$dist_file" "$config_dir/$base"

    echo "$config_dir/$base"
}

ensure_module_conf_containing_key() {

    # $1 = module directory, $2 = key to look for. Prints the path
    # of the .conf (already ensured to exist) that contains it.

    local module_dir="$1" key="$2"
    local dist conf

    while IFS= read -r dist; do

        [[ -z "$dist" ]] && continue

        conf="$(ensure_conf_for_dist "$dist")"

        if grep -qE "^${key//./\\.}[[:space:]]*=" "$conf" 2>/dev/null; then
            echo "$conf"
            return 0
        fi

    done < <(find_dist_files "$module_dir")

    return 1
}

toggle_single_key() {

    # $1 = title (for display), $2 = conf path, $3 = key.

    local title="$1" conf="$2" key="$3"
    local current

    current="$(
        grep -E "^${key//./\\.}[[:space:]]*=" "$conf" 2>/dev/null |
        tail -n1 |
        sed -E 's/^[^=]+=[[:space:]]*//; s/[[:space:]]+$//'
    )"

    header "AzerothCore Modules"
    echo "Enable / Disable: $title"
    echo "────────────────────────────────────────"
    echo
    echo "  $key = $current"
    echo

    local new_value

    if [[ "$current" == "1" ]]; then
        new_value="0"
    elif [[ "$current" == "0" ]]; then
        new_value="1"
    else
        read -r -p "Current value is '$current'. New value: " new_value
        if [[ -z "$new_value" ]]; then
            warning "No change made."
            pause
            return
        fi
    fi

    if confirm "Set $key = $new_value?"; then

        sed -i -E "s|^${key//./\\.}[[:space:]]*=.*\$|${key} = ${new_value}|" "$conf"

        success "$key set to $new_value."
        warning "Restart ac-worldserver for the change to take effect."

    fi

    pause
}

module_toggle_menu() {

    local name="$1"
    local key
    key="$(module_enable_key "$name")"

    if [[ -z "$key" ]]; then
        warning "$name doesn't support Enable/Disable via its config --"
        info "it's always on once installed."
        pause
        return
    fi

    if [[ ! -d "$CORE_DIR/modules/$name" ]]; then
        warning "$name is not installed."
        pause
        return
    fi

    local conf
    conf="$(ensure_module_conf_containing_key "$CORE_DIR/modules/$name" "$key")"

    if [[ -z "$conf" ]]; then
        error "Could not find '$key' in $name's config."
        pause
        return
    fi

    toggle_single_key "$name" "$conf" "$key"
}

module_detail_menu() {

    local name="$1" repo="$2" branch="$3"

    while true; do

        header "AzerothCore Modules"
        echo "$name"
        echo "────────────────────────────────────────"
        echo

        if [[ -d "$CORE_DIR/modules/$name" ]]; then
            echo -e "Status   ${GREEN}● installed${RESET}"
        else
            echo -e "Status   ${DIM}○ not installed${RESET}"
        fi

        if module_is_experimental "$name"; then
            echo -e "         ${YELLOW}Experimental${RESET}: early development, may be unstable or"
            echo "         change between updates."
        fi

        echo

        local next=1 enable_num="" install_num="" remove_num="" update_num="" configure_num="" key
        key="$(module_enable_key "$name")"

        local printed_top=0

        if [[ -n "$key" ]]; then

            enable_num=$next

            local status_label="${DIM}not installed${RESET}"

            if [[ -d "$CORE_DIR/modules/$name" ]]; then

                local conf cur
                conf="$(ensure_module_conf_containing_key "$CORE_DIR/modules/$name" "$key")"

                if [[ -n "$conf" ]]; then
                    cur="$(read_key_value "$conf" "$key")"
                    status_label="$(enable_status_label "$cur")"
                fi

            fi

            echo -e "  $next  Enable / Disable   [${status_label}]"
            next=$((next + 1))
            printed_top=1

        fi

        if [[ "$name" == "mod-ah-bot-plus" ]]; then

            [[ "$printed_top" -eq 1 ]] && echo

            configure_num=$next
            echo "  $next  Configure (auction house bot account/character)"
            next=$((next + 1))
            printed_top=1

        fi

        if [[ "$name" == "mod-llm-chatter" ]]; then

            [[ "$printed_top" -eq 1 ]] && echo

            configure_num=$next
            echo "  $next  Configure (Ollama, model, bridge service)"
            next=$((next + 1))
            printed_top=1

        fi

        if [[ "$name" == "mod-breaking-news-override" ]]; then

            [[ "$printed_top" -eq 1 ]] && echo

            configure_num=$next
            echo "  $next  Configure (news text, title, HTML)"
            next=$((next + 1))
            printed_top=1

        fi

        if [[ "$name" == "mod-ollama-chat" ]]; then

            [[ "$printed_top" -eq 1 ]] && echo

            configure_num=$next
            echo "  $next  Configure (model, language, roleplay, activity...)"
            next=$((next + 1))
            printed_top=1

        fi

        if [[ "$name" == "mod-dungeon-clear" ]]; then

            [[ "$printed_top" -eq 1 ]] && echo

            configure_num=$next
            echo "  $next  Configure (Dungeon Finder bot fill, auto-clear)"
            next=$((next + 1))
            printed_top=1

        fi

        [[ "$printed_top" -eq 1 ]] && echo

        update_num=$next
        echo "  $next  Update"
        next=$((next + 1))

        install_num=$next
        echo "  $next  Install"
        next=$((next + 1))

        remove_num=$next
        echo "  $next  Remove"
        next=$((next + 1))

        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        if [[ "$choice" == "0" ]]; then

            return

        elif [[ -n "$enable_num" ]] && [[ "$choice" == "$enable_num" ]]; then

            module_toggle_menu "$name"

        elif [[ "$choice" == "$install_num" ]]; then

            echo
            MODULES_CHANGED=0
            if confirm "Install $name?"; then
                do_install "$name" "$repo" "$branch" && rebuild_if_modules_changed ask
            fi
            pause

        elif [[ "$choice" == "$remove_num" ]]; then

            if [[ ! -d "$CORE_DIR/modules/$name" ]]; then
                warning "$name is not installed."
                pause
                continue
            fi
            echo
            warning "This will remove:"
            echo "  $CORE_DIR/modules/$name"
            echo
            MODULES_CHANGED=0
            if confirm "Continue?"; then
                do_remove "$name" && rebuild_if_modules_changed ask
            fi
            pause

        elif [[ "$choice" == "$update_num" ]]; then

            echo
            MODULES_CHANGED=0
            do_update_one "$name"
            clean_module_sql_duplicates
            rebuild_if_modules_changed ask
            pause

        elif [[ -n "$configure_num" ]] && [[ "$choice" == "$configure_num" ]]; then

            if [[ "$name" == "mod-llm-chatter" ]]; then
                llm_chatter_configure_menu
            elif [[ "$name" == "mod-ollama-chat" ]]; then
                ollama_chat_configure_menu
            elif [[ "$name" == "mod-breaking-news-override" ]]; then
                breaking_news_configure_menu
            elif [[ "$name" == "mod-dungeon-clear" ]]; then
                dungeon_clear_configure_menu
            else
                cmd_ahbot_setup
            fi

        else

            error "Invalid selection."
            sleep 1

        fi

    done
}

modules_menu() {

    while true; do

        header "AzerothCore Modules"

        check_core || { pause; return; }

        module_status

        local update_all_num=$(( ${#MODULES[@]} + 2 ))

        echo
        echo "  $update_all_num  Update all installed modules"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        if [[ "$choice" == "0" ]]; then

            return

        elif [[ "$choice" == "1" ]]; then

            playerbots_detail_menu

        elif [[ "$choice" == "$update_all_num" ]]; then

            header "AzerothCore Modules"
            echo "Update modules"
            echo "────────────────────────────────────────"
            echo
            MODULES_CHANGED=0
            do_update_all
            rebuild_if_modules_changed ask
            pause

        elif [[ "$choice" =~ ^[1-9][0-9]*$ ]] && (( choice >= 2 && choice <= ${#MODULES[@]} + 1 )); then

            local name repo branch
            IFS="|" read -r name repo branch <<< "${MODULES[$((choice - 2))]}"

            module_detail_menu "$name" "$repo" "$branch"

        else

            error "Invalid selection."
            sleep 1

        fi

    done
}

# ============================================================
# mod-ah-bot-plus setup
#
# Creates (or reuses) a dedicated account to act as the auction
# house seller and buyer, then -- once you've created a character named
# "Ahbot" on that account yourself, using the WoW client -- looks
# up its GUID and writes it into mod_ahbot.conf.
#
# Two steps, on purpose:
#   1. The account ("ahbot" / "ahbot") is created with direct SQL
#      using a real SRP6 verifier -- this is how every AzerothCore
#      web account panel does it, perfectly safe.
#   2. The CHARACTER is never created via SQL. Inserting a
#      character directly into the characters table was tried and
#      crashed the worldserver, so this script only searches for
#      one you've already created normally (log in with the
#      client, account "ahbot" / password "ahbot", create a
#      character named "Ahbot"). If it's not there yet, this just
#      tells you so and stops -- run it again after you've made it.
# ============================================================

AHBOT_ACCOUNT_NAME="ahbot"
AHBOT_ACCOUNT_PASSWORD="ahbot"
AHBOT_CHARACTER_NAME="Ahbot"



ensure_ahbot_account() {

    # Prints the account id on success (stdout), nothing on failure.

    local password="$1"
    local existing_id

    existing_id="$(modules_db_query "$password" \
        "SELECT id FROM acore_auth.account WHERE UPPER(username) = UPPER('${AHBOT_ACCOUNT_NAME}');")"

    if [[ "$existing_id" =~ ^[0-9]+$ ]]; then
        success "Account '${AHBOT_ACCOUNT_NAME}' already exists (id ${existing_id}) -- reusing it." >&2
        echo "$existing_id"
        return 0
    fi

    check_python || return 1

    local srp salt_hex verifier_hex
    srp="$(generate_srp6 "$AHBOT_ACCOUNT_NAME" "$AHBOT_ACCOUNT_PASSWORD")"
    salt_hex="${srp%% *}"
    verifier_hex="${srp##* }"

    if [[ -z "$salt_hex" ]] || [[ -z "$verifier_hex" ]] || [[ "$salt_hex" == "$verifier_hex" ]]; then
        error "Failed to generate account credentials." >&2
        return 1
    fi

    modules_db_query "$password" \
        "INSERT INTO acore_auth.account (username, salt, verifier, reg_mail, email, joindate)
         VALUES ('${AHBOT_ACCOUNT_NAME}', UNHEX('${salt_hex}'), UNHEX('${verifier_hex}'), '', '', NOW());" \
        >/dev/null

    existing_id="$(modules_db_query "$password" \
        "SELECT id FROM acore_auth.account WHERE UPPER(username) = UPPER('${AHBOT_ACCOUNT_NAME}');")"

    if [[ ! "$existing_id" =~ ^[0-9]+$ ]]; then
        error "Failed to create account." >&2
        return 1
    fi

    success "Account '${AHBOT_ACCOUNT_NAME}' created (id ${existing_id})." >&2
    echo "$existing_id"

    return 0
}

find_ahbot_character() {

    # $1 = account id. Prints the character guid, or nothing if it
    # doesn't exist yet. Never creates anything.

    local password="$1"
    local account_id="$2"

    modules_db_query "$password" \
        "SELECT guid FROM acore_characters.characters
         WHERE UPPER(name) = UPPER('${AHBOT_CHARACTER_NAME}') AND account = ${account_id};"
}

write_ahbot_config() {

    local guid="$1"
    local source="$CORE_DIR/modules/mod-ah-bot-plus"
    local config_dir="$CORE_DIR/env/dist/etc/modules"
    local dist_file="$source/conf/mod_ahbot.conf.dist"

    if [[ ! -f "$dist_file" ]]; then
        error "mod_ahbot.conf.dist not found at: $dist_file"
        return 1
    fi

    mkdir -p "$config_dir"

    cp -f "$dist_file" "$config_dir/mod_ahbot.conf.dist"

    if [[ ! -f "$config_dir/mod_ahbot.conf" ]]; then
        cp -f "$dist_file" "$config_dir/mod_ahbot.conf"
    fi

    local conf="$config_dir/mod_ahbot.conf"

    if grep -q '^AuctionHouseBot.GUIDs' "$conf"; then
        sed -i "s|^AuctionHouseBot.GUIDs.*\$|AuctionHouseBot.GUIDs = ${guid}|" "$conf"
    else
        echo "AuctionHouseBot.GUIDs = ${guid}" >> "$conf"
    fi

    if grep -q '^AuctionHouseBot.EnableSeller' "$conf"; then
        sed -i "s|^AuctionHouseBot.EnableSeller.*\$|AuctionHouseBot.EnableSeller = true|" "$conf"
    else
        echo "AuctionHouseBot.EnableSeller = true" >> "$conf"
    fi

    # The buyer bot buys players' auctions at fair prices, at a random
    # 5-60 minutes between looks and 1-2 auctions each time, so it
    # feels like a player, not a machine (the module reads "X:Y" as a
    # random range, never below 1).
    conf_set_value "$conf" "AuctionHouseBot.Buyer.Enabled" "true"
    conf_set_value "$conf" "AuctionHouseBot.MinutesBetweenBuyCycle" "5:60"
    conf_set_value "$conf" "AuctionHouseBot.Buyer.BuyCandidatesPerBuyCycle" "1:2"

    success "mod_ahbot.conf updated: GUIDs = ${guid}, EnableSeller = true, Buyer.Enabled = true"
    info "The buyer looks at the auction house every 5-60 minutes (random), 1-2 auctions each time."

    return 0
}

cmd_ahbot_setup() {

    header "AzerothCore Modules"

    echo "Configure mod-ah-bot-plus"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }

    if [[ ! -d "$CORE_DIR/modules/mod-ah-bot-plus" ]]; then
        error "mod-ah-bot-plus is not installed."
        info "Install it first: Install module > mod-ah-bot-plus."
        pause
        return 1
    fi

    local password
    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        error "Could not read the database password."
        pause
        return 1
    fi

    local account_id
    account_id="$(ensure_ahbot_account "$password")" || { pause; return 1; }

    echo

    local guid
    guid="$(find_ahbot_character "$password" "$account_id")"

    if [[ ! "$guid" =~ ^[0-9]+$ ]]; then

        warning "Character '${AHBOT_CHARACTER_NAME}' doesn't exist yet on account '${AHBOT_ACCOUNT_NAME}'."
        echo
        info "Next step (one-time, done manually):"
        info "  1. Log into the WoW client with:"
        info "       account:  ${AHBOT_ACCOUNT_NAME}"
        info "       password: ${AHBOT_ACCOUNT_PASSWORD}"
        info "  2. Create a character named '${AHBOT_CHARACTER_NAME}' (any race/class)."
        info "  3. Log out, then run Configure again to finish."
        pause
        return 0

    fi

    success "Character '${AHBOT_CHARACTER_NAME}' found (guid ${guid})."
    echo

    write_ahbot_config "$guid" || { pause; return 1; }

    echo
    success "mod-ah-bot-plus is configured."
    warning "Restart the server to apply it."

    pause
}

modules_usage() {
    echo "Usage: $(basename "$0") modules [list|install <name>|remove <name>|update [name]|ahbot|llmchatter [model]|llmlang [code]|ollamachat [model]] [--no-rebuild]"
    echo
    echo "  (no argument)   interactive menu"
    echo "  list            show install status of every module"
    echo "  install <name>  clone a module"
    echo "  remove <name>   remove a module"
    echo "  update [name]   update one module, or every installed module if omitted"
    echo "  ahbot           configure mod-ah-bot-plus (creates/reuses its account + character)"
    echo "  llmchatter [m]  install Ollama + bridge and configure mod-llm-chatter"
    echo "  llmlang [code]  bot chat language for mod-llm-chatter (GB ES FR DE PT RU KO)"
    echo "  ollamachat [m]  install Ollama and configure mod-ollama-chat"
    echo "  --no-rebuild    with install/remove/update: skip the automatic rebuild"
    echo
    echo "Available modules:"

    local module name
    for module in "${MODULES[@]}"; do
        IFS="|" read -r name _ _ <<< "$module"
        echo "  - $name"
    done
}

# ============================================================
# Entry point
# ============================================================

modules_dispatch() {

    # --no-rebuild (anywhere in the arguments): skip the automatic
    # rebuild after install / remove / update.

    local -a args=()
    local a
    MODULES_SKIP_REBUILD=0

    for a in "$@"; do
        if [[ "$a" == "--no-rebuild" ]]; then
            MODULES_SKIP_REBUILD=1
        else
            args+=("$a")
        fi
    done

    set -- "${args[@]}"

    case "${1:-menu}" in

        menu)
            modules_menu
            ;;

        ahbot)
            cmd_ahbot_setup
            ;;

        llmchatter)
            header "AzerothCore Modules"
            echo "Configure mod-llm-chatter"
            echo "────────────────────────────────────────"
            echo
            check_core || exit 1
            setup_llm_chatter "${2:-}"
            ;;

        ollamachat)
            header "AzerothCore Modules"
            echo "Configure mod-ollama-chat"
            echo "────────────────────────────────────────"
            echo
            check_core || exit 1
            setup_ollama_chat "${2:-}"
            ;;

        llmlang)
            check_core || exit 1
            local lconf
            lconf="$(llm_chatter_conf_path)"
            [[ -n "$lconf" ]] || { error "mod-llm-chatter is not installed."; exit 1; }
            llm_chatter_set_language "$lconf" "${2:-}"
            ;;

        list)
            check_core || exit 1
            header "AzerothCore Modules"
            module_status
            ;;

        install)

            check_core || exit 1

            if [[ -z "${2:-}" ]]; then
                error "Usage: $(basename "$0") modules install <name>"
                exit 1
            fi

            module="$(find_module "$2")" || {
                error "Unknown module: $2"
                exit 1
            }

            IFS="|" read -r name repo branch <<< "$module"
            MODULES_CHANGED=0
            do_install "$name" "$repo" "$branch" && rebuild_if_modules_changed
            ;;

        remove)

            check_core || exit 1

            if [[ -z "${2:-}" ]]; then
                error "Usage: $(basename "$0") modules remove <name>"
                exit 1
            fi

            find_module "$2" >/dev/null || {
                error "Unknown module: $2"
                exit 1
            }

            MODULES_CHANGED=0
            do_remove "$2" && rebuild_if_modules_changed
            ;;

        update)

            check_core || exit 1

            if [[ -n "${2:-}" ]]; then

                find_module "$2" >/dev/null || {
                    error "Unknown module: $2"
                    exit 1
                }

                MODULES_CHANGED=0
                do_update_one "$2"
                clean_module_sql_duplicates
                rebuild_if_modules_changed

            else

                MODULES_CHANGED=0
                do_update_all
                rebuild_if_modules_changed

            fi
            ;;

        -h|--help)
            modules_usage
            ;;

        *)
            error "Unknown command: $1"
            echo
            modules_usage
            exit 1
            ;;

    esac
}

# ============================================================
# SECTION: sleep
# ============================================================

# ============================================================
# Sleep section
#
# Freezes the AzerothCore
# containers when no players are connected and wakes them up
# instantly when a player tries to connect, to save resources on
# an idle server.
#
# Adapted from https://github.com/andymarden/azeroth-sleep for a
# Docker Compose install:
#
#   - "kill -STOP / kill -CONT" on bare processes becomes
#     "docker compose pause / unpause" on ac-worldserver and
#     ac-authserver (same cgroup-freezer mechanism under the hood).
#   - The idle-connection monitor is this same script, run in a
#     loop by a systemd service. Player activity is detected two
#     ways: (1) an established connection on our own proxy's
#     listen port, for the login/char-select phase, and (2)
#     querying the database directly for characters flagged
#     online, for in-world gameplay. Querying the DB sidesteps
#     every Docker networking quirk (userland-proxy vs
#     iptables-only publishing, IPv4/IPv6 dual-stack sockets) that
#     made watching the worldserver's TCP connections from the
#     host unreliable.
#   - The instant-thaw proxy is also this same script (a "proxy"
#     sub-command run by a second systemd service). It's a plain,
#     transparent TCP forward (socat) from the port players
#     actually connect to (3724) to the real ac-authserver, which
#     is moved to an internal-only port (3725) to make room. It
#     does not touch pause/unpause itself -- that stays entirely
#     in the monitor, which polls quickly for a connection attempt
#     on the proxy port while sleeping and unpauses within ~1-2s.
#     Keeping the proxy a single dumb forward (instead of chaining
#     a thaw script into the same data path) keeps the WoW
#     protocol traffic itself completely untouched.
#
# ac-database is left running so waking up is fast and doesn't
# need a fresh DB import.
#
# Usage:
#   ./azerothcore-manager.sh sleep                 interactive menu
#   ./azerothcore-manager.sh sleep enable          set everything up and start it
#   ./azerothcore-manager.sh sleep disable         stop + remove everything
#   ./azerothcore-manager.sh sleep status          show monitor/proxy/server status
#   ./azerothcore-manager.sh sleep wake            unpause the server now
#   ./azerothcore-manager.sh sleep configure       change timeouts/ports
#   ./azerothcore-manager.sh sleep monitor         run the idle-watch loop (used by systemd)
#   ./azerothcore-manager.sh sleep proxy           run the instant-wake proxy (used by systemd)
#   ./azerothcore-manager.sh sleep thaw            unpause quietly (used by the proxy)
# ============================================================


SLEEP_CONFIG_FILE="$SCRIPT_DIR/.ac-sleep.conf"
STATE_FILE="$SCRIPT_DIR/.sleep-last-activity"
SLEEP_SINCE_FILE="$SCRIPT_DIR/.sleep-since"
SLEEP_OLLAMA_STOPPED_FILE="$SCRIPT_DIR/.sleep-ollama-stopped"

SLEEP_SERVICE_NAME="ac-manager-sleep.service"
SLEEP_SERVICE_FILE="/etc/systemd/system/$SLEEP_SERVICE_NAME"

PROXY_SERVICE_NAME="ac-manager-sleep-proxy.service"
PROXY_SERVICE_FILE="/etc/systemd/system/$PROXY_SERVICE_NAME"

# Defaults, overridden by $SLEEP_CONFIG_FILE if it exists.
IDLE_TIMEOUT=300          # seconds of inactivity before pausing (5 min)
CHECK_INTERVAL=60         # how often the monitor checks (seconds)

# MySQL's default wait_timeout is 8h -- a sleep longer than that
# gets ac-worldserver/ac-authserver's idle DB connections closed
# by ac-database (which is never paused) before they wake up,
# causing slow or broken wake-ups. Rather than touching MySQL's
# config, the monitor just wakes the server on its own a bit
# before that mark, then lets the normal idle timeout put it back
# to sleep if nobody actually connects.
MAX_SLEEP_HOURS=7.5       # force a wake after this long asleep, even with no players

# When a player wakes the server, ac-worldserver is unpaused first and
# ac-authserver this many seconds later: the login waits a little, so
# the world server is ready when the client goes for the realm (else
# it can show the realm list and need a few "Accept"). 0 = both at
# once. Kept short: the client gives up on a login that takes too long.
LOGIN_WAIT=10
LOGIN_WAIT_MAX=25

PROXY_LISTEN_PORT=3724    # the port players actually connect to
PROXY_TARGET_PORT=3725    # internal port ac-authserver moves to, to make room for the proxy

detect_auth_port_from_env() {

    local env_file="$CORE_DIR/.env"

    [[ -f "$env_file" ]] || return

    # Prints just the port (a "127.0.0.1:3725" value gives 3725).
    local value
    value="$(grep -E '^DOCKER_AUTH_EXTERNAL_PORT=' "$env_file" 2>/dev/null |
        tail -n1 |
        cut -d= -f2-)"
    echo "${value##*:}"
}

[[ -f "$SLEEP_CONFIG_FILE" ]] && source "$SLEEP_CONFIG_FILE"















# ============================================================
# Docker helpers
# ============================================================





sleep_check_docker_boot_enabled() {

    if ! command -v systemctl >/dev/null 2>&1; then
        return 0
    fi

    if systemctl is-enabled --quiet docker 2>/dev/null; then
        return 0
    fi

    warning "docker.service is not enabled to start on boot."
    warning "After a reboot nothing will come back up (containers, monitor, or proxy)."
    info "Fix it with: sudo systemctl enable docker"

    return 1
}

check_dependencies() {

    if ! command -v ss >/dev/null 2>&1; then

        error "ss (from iproute2) is required but not installed."
        echo
        echo "  $(pkg_hint iproute2)"
        echo

        return 1

    fi

    return 0
}

check_proxy_dependencies() {

    if ! command -v socat >/dev/null 2>&1; then
        error "socat is required for the instant-wake proxy but not installed."
        return 1
    fi

    return 0
}

ensure_proxy_dependencies() {

    # Interactive variant (offers to auto-install) -- only safe to
    # call from a user-facing command, never from cmd_proxy itself
    # (that runs non-interactively under systemd).

    if command -v socat >/dev/null 2>&1; then
        return 0
    fi

    warning "socat is required for the instant-wake proxy but not installed."

    if [[ "$(distro_family)" == "unknown" ]]; then
        error "Can't auto-install it on this distribution. Install socat manually and retry."
        return 1
    fi

    if ! confirm "Install it now ($(pkg_hint socat))?"; then
        return 1
    fi

    echo

    if pkg_install socat; then
        success "socat installed."
        return 0
    fi

    error "Failed to install socat. Install it manually and retry."
    return 1
}





# Cached across calls within the same monitor process -- the root
# password doesn't change while ac-database keeps running, so
# there's no need to "docker exec printenv" every single cycle.
CACHED_DB_PASSWORD=""

MONITOR_DB_ID=""

PLAYERS_ONLINE_COUNT=""

players_online_query() {
    # $1 = DB root password. Puts the characters online in
    # PLAYERS_ONLINE_COUNT (empty on failure). Asks the ac-database
    # container directly (docker exec on its ID, kept in
    # MONITOR_DB_ID: lighter than docker compose every minute); if
    # that fails (e.g. the container was recreated), looks it up
    # again with compose. Called directly, not in $(...), so the ID
    # is kept between checks.
    local password="$1" sql
    sql="SELECT COUNT(*) FROM acore_characters.characters WHERE online = 1;"

    PLAYERS_ONLINE_COUNT=""

    if [[ -n "$MONITOR_DB_ID" ]]; then
        PLAYERS_ONLINE_COUNT="$(docker exec "$MONITOR_DB_ID" mysql -uroot -p"$password" -N -B -e "$sql" 2>/dev/null)"
        [[ "$PLAYERS_ONLINE_COUNT" =~ ^[0-9]+$ ]] && return 0
    fi

    MONITOR_DB_ID="$(compose ps -q ac-database 2>/dev/null | head -n 1)"
    if [[ -z "$MONITOR_DB_ID" ]]; then
        PLAYERS_ONLINE_COUNT=""
        return 1
    fi

    PLAYERS_ONLINE_COUNT="$(docker exec "$MONITOR_DB_ID" mysql -uroot -p"$password" -N -B -e "$sql" 2>/dev/null)"
    [[ "$PLAYERS_ONLINE_COUNT" =~ ^[0-9]+$ ]]
}

players_online() {

    # Sidesteps all Docker networking ambiguity (userland-proxy vs
    # iptables, IPv4 vs IPv6, container shell/tooling availability)
    # by asking the database directly for how many characters are
    # currently flagged online -- the same signal AzerothCore
    # itself relies on, updated the moment a character enters or
    # leaves the world.
    #
    # Puts the count in PLAYERS_ONLINE_COUNT, or -1 when it can't be
    # read. Called directly (not in $(...)) so the cached password
    # and container ID are kept between checks.

    if [[ -z "$CACHED_DB_PASSWORD" ]]; then
        CACHED_DB_PASSWORD="$(get_db_password)"
    fi

    if [[ -z "$CACHED_DB_PASSWORD" ]]; then
        PLAYERS_ONLINE_COUNT="-1"
        return
    fi

    players_online_query "$CACHED_DB_PASSWORD" && return

    # Could be a stale cached password (e.g. ac-database got
    # recreated) -- refresh once and retry before giving up.
    CACHED_DB_PASSWORD="$(get_db_password)"

    if [[ -n "$CACHED_DB_PASSWORD" ]] &&
       players_online_query "$CACHED_DB_PASSWORD"; then
        return
    fi

    PLAYERS_ONLINE_COUNT="-1"
}

check_services() {

    local defined missing=()
    defined="$(compose config --services 2>/dev/null)"

    if [[ -z "$defined" ]]; then
        warning "Could not read services from docker-compose.yml, skipping check."
        return 0
    fi

    for svc in ac-worldserver ac-authserver ac-database; do
        grep -qx "$svc" <<< "$defined" || missing+=("$svc")
    done

    if [[ ${#missing[@]} -gt 0 ]]; then

        warning "This install's docker-compose.yml doesn't define: ${missing[*]}"
        info "Sleep mode expects the standard AzerothCore service names"
        info "(ac-worldserver, ac-authserver, ac-database). Pausing/waking may not work."
        echo

        return 1

    fi

    return 0
}

ensure_auth_port_moved() {

    local env_file="$CORE_DIR/.env"
    local current mapped

    touch "$env_file"
    current="$(detect_auth_port_from_env)"

    if [[ "$current" == "$PROXY_TARGET_PORT" ]]; then
        return 0
    fi

    warning "ac-authserver is currently published on host port ${current:-3724}."
    warning "The instant-wake proxy needs port ${PROXY_LISTEN_PORT} for itself, so"
    warning "ac-authserver has to move to an internal-only port: ${PROXY_TARGET_PORT}."
    echo

    confirm "Set DOCKER_AUTH_EXTERNAL_PORT=127.0.0.1:${PROXY_TARGET_PORT} in .env and recreate ac-authserver now?" || return 1

    # 127.0.0.1 only: players must go through the proxy (that's what
    # wakes the server), not straight to the internal port.
    env_set_value DOCKER_AUTH_EXTERNAL_PORT "127.0.0.1:${PROXY_TARGET_PORT}"

    success "Updated .env: DOCKER_AUTH_EXTERNAL_PORT=127.0.0.1:${PROXY_TARGET_PORT}"
    info "Recreating ac-authserver with the new port mapping..."

    if ! compose up -d ac-authserver >/dev/null 2>&1; then
        error "Failed to recreate ac-authserver. Run manually: docker compose up -d ac-authserver"
        return 1
    fi

    mapped="$(compose port ac-authserver 3724 2>/dev/null | cut -d: -f2)"

    if [[ "$mapped" != "$PROXY_TARGET_PORT" ]]; then

        error "ac-authserver is published on port '${mapped:-unknown}', not ${PROXY_TARGET_PORT}."
        info "This install's docker-compose.yml may not use \$DOCKER_AUTH_EXTERNAL_PORT."
        info "Map it manually in docker-compose.override.yml instead:"
        echo
        echo "  services:"
        echo "    ac-authserver:"
        echo "      ports:"
        echo "        - \"${PROXY_TARGET_PORT}:3724\""
        echo

        return 1

    fi

    success "ac-authserver confirmed on 127.0.0.1:${PROXY_TARGET_PORT}"

    return 0
}

is_running() {
    compose ps --status running --services 2>/dev/null | grep -qx "$1"
}

is_paused() {
    compose ps --status paused --services 2>/dev/null | grep -qx "$1"
}

# ============================================================
# Config persistence
# ============================================================

sleep_save_config() {

    cat > "$SLEEP_CONFIG_FILE" << EOF
IDLE_TIMEOUT=$IDLE_TIMEOUT
CHECK_INTERVAL=$CHECK_INTERVAL
MAX_SLEEP_HOURS=$MAX_SLEEP_HOURS
LOGIN_WAIT=$LOGIN_WAIT
PROXY_LISTEN_PORT=$PROXY_LISTEN_PORT
PROXY_TARGET_PORT=$PROXY_TARGET_PORT
EOF
}

# ============================================================
# Systemd unit
# ============================================================

write_systemd_unit() {

    local user
    user="$(whoami)"

    sudo tee "$SLEEP_SERVICE_FILE" > /dev/null << EOF
[Unit]
Description=AzerothCore AutoSleep Monitor
After=docker.service
Requires=docker.service

[Service]
Type=simple
ExecStart=$SCRIPT_DIR/azerothcore-manager.sh sleep monitor
Restart=always
RestartSec=5
User=$user

[Install]
WantedBy=multi-user.target
EOF
}

write_proxy_systemd_unit() {

    local user
    user="$(whoami)"

    sudo tee "$PROXY_SERVICE_FILE" > /dev/null << EOF
[Unit]
Description=AzerothCore AutoSleep Instant-Wake Proxy
After=docker.service
Requires=docker.service

[Service]
Type=simple
ExecStart=$SCRIPT_DIR/azerothcore-manager.sh sleep proxy
Restart=always
RestartSec=5
User=$user

[Install]
WantedBy=multi-user.target
EOF
}

service_status() {
    systemctl is-active --quiet "$SLEEP_SERVICE_NAME" 2>/dev/null
}

service_enabled() {
    systemctl is-enabled --quiet "$SLEEP_SERVICE_NAME" 2>/dev/null
}

proxy_service_status() {
    systemctl is-active --quiet "$PROXY_SERVICE_NAME" 2>/dev/null
}


# ============================================================
# Monitor loop (run by systemd, or manually for debugging)
# ============================================================

sleep_log_message() {
    logger -t ac-sleep "$1" 2>/dev/null || true
    echo "$(date '+%Y-%m-%d %H:%M:%S'): $1"
}

has_connections() {

    # A player counts as "connected" during either phase:
    #   1. Login / char-select  → established connection on PROXY_LISTEN_PORT (3724)
    #   2. In-world              → at least one character flagged online in the DB
    # We must watch BOTH so we don't count idle time while a player
    # is still on the login screen or selecting a character.

    # Auth / login port (our own proxy process, host-side -- no
    # Docker networking ambiguity at all here, always reliable).
    local count_auth
    count_auth="$(ss -Htn state established "sport = :${PROXY_LISTEN_PORT}" 2>/dev/null | wc -l)"
    [[ "${count_auth:-0}" -gt 0 ]] && return 0

    # In-world: ask the database directly instead of trying to
    # infer it from TCP connection state. This sidesteps every
    # Docker networking quirk (userland-proxy vs iptables-only,
    # IPv4/IPv6 dual-stack, container tooling availability) by
    # using the same "online" flag AzerothCore itself maintains.
    local online
    players_online
    online="$PLAYERS_ONLINE_COUNT"

    if [[ "$online" == "-1" ]]; then
        # Couldn't read the DB password or the query failed --
        # fail safe: assume there might be activity rather than
        # risk pausing mid-session on a false negative.
        sleep_log_message "Warning: could not query online player count this cycle, assuming activity."
        return 0
    fi

    [[ "$online" -gt 0 ]]
}

has_proxy_connection_attempt() {
    # Any connection touching our own proxy listen port -- this
    # fires the instant a client's TCP handshake reaches us, well
    # before the WoW auth handshake itself even starts.
    local count
    count="$(ss -Htn state established "sport = :${PROXY_LISTEN_PORT}" 2>/dev/null | wc -l)"
    [[ "$count" -gt 0 ]]
}

freeze_servers() {

    if is_paused "ac-worldserver"; then
        return
    fi

    if ! is_running "ac-worldserver"; then
        sleep_log_message "ac-worldserver is not running, nothing to freeze."
        return
    fi

    sleep_log_message "No activity for ${IDLE_TIMEOUT}s. Pausing ac-worldserver and ac-authserver..."

    if compose pause ac-worldserver ac-authserver 2>/dev/null; then
        date +%s > "$SLEEP_SINCE_FILE"
        sleep_pause_extras
        sleep_log_message "Server is now sleeping."
    else
        sleep_log_message "Failed to pause containers."
    fi
}

sleep_pause_extras() {

    # Optional companion containers that only make sense while the
    # worldserver is awake. Best effort.
    #   - mod-llm-chatter's bridge: paused, or it would keep polling the
    #     database (and could keep calling the LLM).
    #   - ac-ollama: stopped, not paused -- a paused container keeps its
    #     memory, and a loaded model is several GB. The marker file
    #     says it was the monitor that stopped it, so waking up starts
    #     it again (and nothing else does).

    if is_running "ac-llm-chatter-bridge"; then
        if compose pause ac-llm-chatter-bridge >/dev/null 2>&1; then
            sleep_log_message "ac-llm-chatter-bridge paused too."
        fi
    fi

    if is_running "$OLLAMA_CONTAINER"; then
        if compose stop "$OLLAMA_CONTAINER" >/dev/null 2>&1; then
            touch "$SLEEP_OLLAMA_STOPPED_FILE"
            sleep_log_message "$OLLAMA_CONTAINER stopped too (frees its memory)."
        fi
    fi
}

sleep_thaw_extras() {

    if is_paused "ac-llm-chatter-bridge"; then
        if compose unpause ac-llm-chatter-bridge >/dev/null 2>&1; then
            sleep_log_message "ac-llm-chatter-bridge resumed."
        fi
    fi

    if [[ -f "$SLEEP_OLLAMA_STOPPED_FILE" ]]; then
        rm -f "$SLEEP_OLLAMA_STOPPED_FILE"
        if compose start "$OLLAMA_CONTAINER" >/dev/null 2>&1; then
            sleep_log_message "$OLLAMA_CONTAINER started again."
        else
            sleep_log_message "Failed to start $OLLAMA_CONTAINER again."
        fi
    fi
}

thaw_servers() {

    # $1 = reason, $2 = "login" when a player is waiting to log in:
    # then ac-worldserver wakes LOGIN_WAIT seconds before
    # ac-authserver (see LOGIN_WAIT).
    local reason="${1:-Player connecting}" mode="${2:-}" wait="$LOGIN_WAIT"

    [[ "$wait" =~ ^[0-9]{1,3}$ ]] && wait=$((10#$wait)) || wait=0
    [[ "$wait" -gt "$LOGIN_WAIT_MAX" ]] && wait="$LOGIN_WAIT_MAX"

    sleep_log_message "${reason} - thawing server..."

    if [[ "$mode" == "login" && "$wait" -gt 0 ]]; then

        compose unpause ac-worldserver 2>/dev/null ||
            sleep_log_message "Failed to unpause ac-worldserver."
        sleep_thaw_extras

        sleep_log_message "Login waits ${wait}s so ac-worldserver is ready first..."
        sleep "$wait"

        if compose unpause ac-authserver 2>/dev/null; then
            sleep_log_message "Server thawed."
        else
            sleep_log_message "Failed to unpause ac-authserver."
        fi

    elif compose unpause ac-worldserver ac-authserver 2>/dev/null; then
        sleep_thaw_extras
        sleep_log_message "Server thawed."
    else
        sleep_log_message "Failed to thaw server."
    fi

    rm -f "$SLEEP_SINCE_FILE"
    date +%s > "$STATE_FILE"
}

MONITOR_WS_ID=""
MONITOR_WS_STATE=""

monitor_read_worldserver_state() {

    # ac-worldserver's state (running / paused / exited / missing) with
    # one light "docker inspect" on its cached container id, instead of
    # "docker compose ps", which reads the compose files every time.
    # The id is looked up again (with compose) only when the cached one
    # no longer answers, e.g. after the container was recreated.
    # Sets MONITOR_WS_STATE (not printed: a $(...) subshell would lose
    # the cached id).

    local state=""

    if [[ -n "$MONITOR_WS_ID" ]]; then
        state="$(docker inspect -f '{{.State.Status}}' "$MONITOR_WS_ID" 2>/dev/null)"
    fi

    if [[ -z "$state" ]]; then
        MONITOR_WS_ID="$(compose ps -a -q ac-worldserver 2>/dev/null | head -n1)"
        [[ -n "$MONITOR_WS_ID" ]] &&
            state="$(docker inspect -f '{{.State.Status}}' "$MONITOR_WS_ID" 2>/dev/null)"
    fi

    MONITOR_WS_STATE="${state:-missing}"
}

cmd_monitor() {

    mkdir -p "$(dirname "$STATE_FILE")"
    [[ -f "$STATE_FILE" ]] || date +%s > "$STATE_FILE"

    sleep_log_message "Sleep monitor starting (idle timeout ${IDLE_TIMEOUT}s, checking every ${CHECK_INTERVAL}s, detecting players via DB + proxy port ${PROXY_LISTEN_PORT}). Max sleep before a scheduled wake: ${MAX_SLEEP_HOURS}h."

    local max_sleep_seconds state="" last_state_check=0 now
    local sleep_since sleep_elapsed last_activity idle

    max_sleep_seconds=$(awk -v h="$MAX_SLEEP_HOURS" 'BEGIN { printf "%d", h * 3600 }')

    while true; do

        printf -v now '%(%s)T' -1

        # While asleep the loop turns every 3s, but the container state
        # is only re-read every CHECK_INTERVAL (to notice a manual wake
        # or stop). Awake, it's read on every (CHECK_INTERVAL) turn.
        if [[ "$state" != "paused" ]] || (( now - last_state_check >= CHECK_INTERVAL )); then
            monitor_read_worldserver_state
            state="$MONITOR_WS_STATE"
            last_state_check="$now"
        fi

        if [[ "$state" == "paused" ]]; then

            # Sleeping. Poll quickly (every 3s, not the full
            # CHECK_INTERVAL) for a player hitting the proxy port,
            # so wake-up feels instant instead of laggy. ss is cheap.
            if has_proxy_connection_attempt; then

                # The cached state may be up to CHECK_INTERVAL old (a
                # manual wake in between): confirm before thawing.
                monitor_read_worldserver_state
                state="$MONITOR_WS_STATE"
                last_state_check="$now"

                if [[ "$state" == "paused" ]]; then
                    thaw_servers "Player connecting" login
                    state=""
                fi

            else

                # Also force a wake if we've been asleep too long,
                # so ac-worldserver/ac-authserver's DB connections
                # never sit idle long enough to hit MySQL's default
                # wait_timeout (8h). If nobody actually connects,
                # the normal idle timeout below just puts it back
                # to sleep after IDLE_TIMEOUT.
                sleep_since="$now"
                [[ -f "$SLEEP_SINCE_FILE" ]] && read -r sleep_since < "$SLEEP_SINCE_FILE"
                [[ "$sleep_since" =~ ^[0-9]+$ ]] || sleep_since="$now"
                sleep_elapsed=$(( now - sleep_since ))

                if [[ "$sleep_elapsed" -ge "$max_sleep_seconds" ]]; then
                    thaw_servers "Scheduled wake (asleep ${MAX_SLEEP_HOURS}h)"
                    state=""
                fi

            fi

            sleep 3
            continue

        fi

        # Stopped (or starting up): nothing to pause, and no point
        # querying a database that may be down. Keep the idle timer
        # fresh so a later start isn't paused straight away.
        if [[ "$state" != "running" ]]; then
            echo "$now" > "$STATE_FILE"
            sleep "$CHECK_INTERVAL"
            continue
        fi

        # Awake but ac-ollama still stopped by a sleep (e.g. the machine
        # rebooted while the server slept): start it again.
        if [[ -f "$SLEEP_OLLAMA_STOPPED_FILE" ]]; then
            sleep_thaw_extras
        fi

        if has_connections; then

            echo "$now" > "$STATE_FILE"

        else

            last_activity="$now"
            [[ -f "$STATE_FILE" ]] && read -r last_activity < "$STATE_FILE"
            [[ "$last_activity" =~ ^[0-9]+$ ]] || last_activity="$now"
            idle=$((now - last_activity))

            if [[ "$idle" -ge "$IDLE_TIMEOUT" ]]; then
                freeze_servers
                state=""     # read it again next turn
            fi

        fi

        sleep "$CHECK_INTERVAL"

    done
}

# ============================================================
# Instant-wake proxy
#
# Listens on PROXY_LISTEN_PORT (the port players actually connect
# to) and does a plain, transparent TCP forward to the real
# ac-authserver on 127.0.0.1:PROXY_TARGET_PORT -- nothing else.
# It never touches pause/unpause itself, so the WoW protocol data
# path is a single, well-tested socat one-liner with no extra
# hops that could interfere with it.
#
# Waking up is handled separately by the monitor (see above),
# which polls quickly for a connection attempt on this port while
# the server is sleeping and unpauses within ~1-2s of it seeing one.
# ============================================================

cmd_thaw() {
    thaw_servers "Manual wake"
}

cmd_proxy() {

    check_proxy_dependencies || exit 1

    sleep_log_message "Instant-wake proxy starting: 0.0.0.0:${PROXY_LISTEN_PORT} -> 127.0.0.1:${PROXY_TARGET_PORT}"

    exec socat \
        TCP4-LISTEN:"${PROXY_LISTEN_PORT}",fork,reuseaddr \
        TCP4:127.0.0.1:"${PROXY_TARGET_PORT}"
}

# ============================================================
# Commands
# ============================================================

sleep_cmd_enable() {

    header "AzerothCore AutoSleep"

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_dependencies || { pause; return 1; }
    ensure_proxy_dependencies || { pause; return 1; }
    sleep_check_docker_boot_enabled
    echo

    echo "Enable Sleep Mode"
    echo "────────────────────────────────────────"
    echo

    check_services || {
        confirm "Continue enabling anyway?" || { pause; return 1; }
        echo
    }

    info "Idle timeout       : ${IDLE_TIMEOUT}s"
    info "Check every        : ${CHECK_INTERVAL}s"
    info "Max sleep duration : ${MAX_SLEEP_HOURS}h (scheduled wake even with no players)"
    info "Login wait         : ${LOGIN_WAIT}s (world server wakes first)"
    info "Player detection   : DB query (acore_characters.characters.online) + proxy port"
    info "Player connects to : ${PROXY_LISTEN_PORT} (proxy, instant wake)"
    echo

    ensure_sudo_cached "Enabling AutoSleep (installing its systemd services)" || { pause; return 1; }

    ensure_auth_port_moved || {
        error "Could not move ac-authserver's port. Aborting."
        pause
        return 1
    }

    # The proxy runs on the host, so the host firewall applies to it.
    open_host_port "$PROXY_LISTEN_PORT"

    echo

    sleep_save_config
    success "Configuration written: $SLEEP_CONFIG_FILE"

    info "Installing systemd services..."
    echo

    if ! write_systemd_unit || ! write_proxy_systemd_unit; then
        error "Failed to write systemd unit(s)."
        pause
        return 1
    fi

    sudo systemctl daemon-reload

    local ok=1

    if ! sudo systemctl enable --now "$SLEEP_SERVICE_NAME"; then
        error "Failed to start the sleep monitor service."
        ok=0
    fi

    if ! sudo systemctl enable --now "$PROXY_SERVICE_NAME"; then
        error "Failed to start the instant-wake proxy service."
        ok=0
    fi

    if [[ "$ok" -eq 1 ]]; then
        echo
        success "Sleep mode enabled and running."
        info "ac-worldserver/ac-authserver will pause after ${IDLE_TIMEOUT}s idle."
        info "Players still connect on port ${PROXY_LISTEN_PORT}; the proxy wakes"
        info "the server automatically on their first connection attempt."
    fi

    pause
}

sleep_cmd_disable() {

    header "AzerothCore AutoSleep"

    echo "Disable Sleep Mode"
    echo "────────────────────────────────────────"
    echo

    if [[ ! -f "$SLEEP_SERVICE_FILE" ]] && [[ ! -f "$PROXY_SERVICE_FILE" ]]; then
        warning "Sleep mode is not installed."
        pause
        return
    fi

    if ! confirm "Stop and remove the sleep monitor and instant-wake proxy?"; then
        return
    fi

    ensure_sudo_cached "Disabling AutoSleep (removing its systemd services)" || { pause; return; }

    sudo systemctl disable --now "$SLEEP_SERVICE_NAME" 2>/dev/null || true
    sudo systemctl disable --now "$PROXY_SERVICE_NAME" 2>/dev/null || true
    sudo rm -f "$SLEEP_SERVICE_FILE" "$PROXY_SERVICE_FILE"
    sudo systemctl daemon-reload

    success "Sleep mode disabled."

    if check_core >/dev/null 2>&1 && check_docker >/dev/null 2>&1; then

        if is_paused "ac-worldserver"; then
            # Nothing would ever wake it now that the monitor is gone.
            echo
            info "The server was sleeping -- waking it up..."
            if compose unpause ac-worldserver ac-authserver >/dev/null 2>&1; then
                sleep_thaw_extras
                rm -f "$SLEEP_SINCE_FILE"
                success "Server awake."
            else
                error "Could not wake it. Run: docker compose unpause ac-worldserver ac-authserver"
            fi
        fi

        local current
        current="$(detect_auth_port_from_env)"

        if [[ "$current" == "$PROXY_TARGET_PORT" ]]; then

            echo
            warning "ac-authserver is still published on internal port ${PROXY_TARGET_PORT},"
            warning "and nothing is listening on ${PROXY_LISTEN_PORT} anymore -- players won't"
            warning "be able to connect until this is reverted."
            echo

            if confirm "Move ac-authserver back to port ${PROXY_LISTEN_PORT} now?"; then

                sed -i "s|^DOCKER_AUTH_EXTERNAL_PORT=.*\$|DOCKER_AUTH_EXTERNAL_PORT=${PROXY_LISTEN_PORT}|" "$CORE_DIR/.env"

                if compose up -d ac-authserver >/dev/null 2>&1; then
                    success "ac-authserver back on port ${PROXY_LISTEN_PORT}."
                else
                    error "Failed to recreate ac-authserver. Run manually: docker compose up -d ac-authserver"
                fi

            fi

        fi

    fi

    pause
}

cmd_wake() {

    header "AzerothCore AutoSleep"

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }

    echo "Wake Server"
    echo "────────────────────────────────────────"
    echo

    if ! is_paused "ac-worldserver"; then
        info "The server is not sleeping."
        pause
        return
    fi

    info "Waking up ac-worldserver and ac-authserver..."

    if compose unpause ac-worldserver ac-authserver; then
        sleep_thaw_extras
        rm -f "$SLEEP_SINCE_FILE"
        date +%s > "$STATE_FILE"
        success "Server woken up."
    else
        error "Failed to wake the server."
    fi

    pause
}

sleep_cmd_status() {

    header "AzerothCore AutoSleep"

    echo "Sleep Mode Status"
    echo "────────────────────────────────────────"
    echo

    sleep_check_docker_boot_enabled && info "docker.service enabled at boot: yes"
    echo
    if [[ -f "$SLEEP_SERVICE_FILE" ]]; then

        if service_status; then
            echo -e "Monitor      ${GREEN}● RUNNING${RESET}"
        else
            echo -e "Monitor      ${RED}● STOPPED${RESET}"
        fi

        if service_enabled; then
            info "Enabled at boot: yes"
        else
            info "Enabled at boot: no"
        fi

    else
        echo -e "Monitor      ${DIM}○ NOT INSTALLED${RESET}"
    fi

    if [[ -f "$PROXY_SERVICE_FILE" ]]; then

        if proxy_service_status; then
            echo -e "Proxy        ${GREEN}● RUNNING${RESET} (players connect on ${PROXY_LISTEN_PORT})"
        else
            echo -e "Proxy        ${RED}● STOPPED${RESET}"
        fi

    else
        echo -e "Proxy        ${DIM}○ NOT INSTALLED${RESET}"
    fi

    echo

    if check_core >/dev/null 2>&1 && check_docker >/dev/null 2>&1; then

        if is_paused "ac-worldserver"; then

            echo -e "Server       ${YELLOW}● SLEEPING${RESET}"

            if [[ -f "$SLEEP_SINCE_FILE" ]]; then

                local sleep_since sleep_elapsed max_sleep_seconds remaining
                sleep_since="$(cat "$SLEEP_SINCE_FILE" 2>/dev/null)"

                if [[ "$sleep_since" =~ ^[0-9]+$ ]]; then

                    sleep_elapsed=$(( $(date +%s) - sleep_since ))
                    max_sleep_seconds=$(awk -v h="$MAX_SLEEP_HOURS" 'BEGIN { printf "%d", h * 3600 }')
                    remaining=$(( max_sleep_seconds - sleep_elapsed ))

                    info "Asleep for $((sleep_elapsed / 60))min, scheduled wake in $((remaining > 0 ? remaining / 60 : 0))min"

                fi

            fi

        else

            echo -e "Server       ${DIM}○ awake (or offline)${RESET}"

            if is_running "ac-worldserver"; then

                if has_connections; then
                    echo -e "Detected     ${GREEN}● player activity right now${RESET}"
                else
                    echo -e "Detected     ${DIM}○ no player activity right now${RESET}"
                fi

            fi

        fi

    fi

    echo
    info "Idle timeout       : ${IDLE_TIMEOUT}s"
    info "Check every        : ${CHECK_INTERVAL}s"
    info "Max sleep duration : ${MAX_SLEEP_HOURS}h"
    info "Login wait         : ${LOGIN_WAIT}s (world server wakes first)"
    info "Player detection   : DB query + proxy port"
    info "Players connect on : ${PROXY_LISTEN_PORT}"
    info "ac-authserver on   : ${PROXY_TARGET_PORT} (internal)"

    local env_auth_port
    env_auth_port="$(detect_auth_port_from_env)"

    if [[ -f "$PROXY_SERVICE_FILE" ]] && [[ "$env_auth_port" != "$PROXY_TARGET_PORT" ]]; then
        echo
        warning "The install's .env has DOCKER_AUTH_EXTERNAL_PORT=${env_auth_port:-3724},"
        warning "but the proxy expects ac-authserver on ${PROXY_TARGET_PORT}. Re-run 'Enable' to fix."
    fi

    if [[ -f "$STATE_FILE" ]]; then

        local last_activity
        last_activity="$(cat "$STATE_FILE" 2>/dev/null || echo "")"

        if [[ -n "$last_activity" ]]; then
            info "Last activity: $(date -d "@$last_activity" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$last_activity")"
        fi

    fi

    pause
}

sleep_cmd_configure() {

    header "AzerothCore AutoSleep"

    echo "Configure Sleep Mode"
    echo "────────────────────────────────────────"
    echo

    info "Current idle timeout       : ${IDLE_TIMEOUT}s"
    info "Current check every        : ${CHECK_INTERVAL}s"
    info "Current max sleep duration : ${MAX_SLEEP_HOURS}h (forces a wake even with no players)"
    info "Current login wait         : ${LOGIN_WAIT}s (world server wakes first)"
    info "Current player-facing port : ${PROXY_LISTEN_PORT}"
    info "Current ac-authserver port : ${PROXY_TARGET_PORT} (internal)"
    echo

    local new_timeout new_interval new_max_sleep new_login_wait new_listen new_target

    read -r -p "New idle timeout in seconds [$IDLE_TIMEOUT]: " new_timeout
    read -r -p "New check interval in seconds [$CHECK_INTERVAL]: " new_interval
    read -r -p "New max sleep duration in hours [$MAX_SLEEP_HOURS]: " new_max_sleep
    read -r -p "New login wait in seconds (0-$LOGIN_WAIT_MAX) [$LOGIN_WAIT]: " new_login_wait
    read -r -p "New player-facing (proxy) port [$PROXY_LISTEN_PORT]: " new_listen
    read -r -p "New internal ac-authserver port [$PROXY_TARGET_PORT]: " new_target

    [[ -n "$new_timeout" ]] && IDLE_TIMEOUT="$new_timeout"
    [[ -n "$new_interval" ]] && CHECK_INTERVAL="$new_interval"
    [[ -n "$new_max_sleep" ]] && MAX_SLEEP_HOURS="$new_max_sleep"
    if [[ -n "$new_login_wait" ]]; then
        if [[ "$new_login_wait" =~ ^[0-9]{1,3}$ ]] && (( 10#$new_login_wait <= LOGIN_WAIT_MAX )); then
            LOGIN_WAIT="$((10#$new_login_wait))"
        else
            warning "Login wait must be 0-$LOGIN_WAIT_MAX seconds: kept at ${LOGIN_WAIT}s."
        fi
    fi
    [[ -n "$new_listen" ]] && PROXY_LISTEN_PORT="$new_listen"
    [[ -n "$new_target" ]] && PROXY_TARGET_PORT="$new_target"

    if [[ -f "$SLEEP_SERVICE_FILE" ]] || [[ -f "$PROXY_SERVICE_FILE" ]]; then
        ensure_sudo_cached "Applying the new AutoSleep settings (restarting its services)" || { pause; return 1; }
    fi

    sleep_save_config

    if [[ -f "$PROXY_SERVICE_FILE" ]]; then
        echo
        ensure_auth_port_moved
    fi

    if [[ -f "$SLEEP_SERVICE_FILE" ]]; then
        echo
        info "Restarting monitor service with the new settings..."
        sudo systemctl restart "$SLEEP_SERVICE_NAME"
    fi

    if [[ -f "$PROXY_SERVICE_FILE" ]]; then
        info "Restarting proxy service with the new settings..."
        sudo systemctl restart "$PROXY_SERVICE_NAME"
    fi

    success "Sleep mode reconfigured."

    pause
}

# ============================================================
# Interactive menu
# ============================================================

sleep_menu() {

    while true; do

        header "AzerothCore AutoSleep"

        if check_core >/dev/null 2>&1 && check_docker >/dev/null 2>&1; then

            if is_paused "ac-worldserver"; then
                echo -e "Server       ${YELLOW}● SLEEPING${RESET}"
            else
                echo -e "Server       ${DIM}○ awake (or offline)${RESET}"
            fi

        fi

        if [[ -f "$SLEEP_SERVICE_FILE" ]] && service_status; then
            echo -e "Monitor      ${GREEN}● RUNNING${RESET}"
        elif [[ -f "$SLEEP_SERVICE_FILE" ]]; then
            echo -e "Monitor      ${RED}● STOPPED${RESET}"
        else
            echo -e "Monitor      ${DIM}○ NOT INSTALLED${RESET}"
        fi

        if [[ -f "$PROXY_SERVICE_FILE" ]] && proxy_service_status; then
            echo -e "Proxy        ${GREEN}● RUNNING${RESET}"
        elif [[ -f "$PROXY_SERVICE_FILE" ]]; then
            echo -e "Proxy        ${RED}● STOPPED${RESET}"
        else
            echo -e "Proxy        ${DIM}○ NOT INSTALLED${RESET}"
        fi

        echo
        echo "  1  Enable (idle-pause monitor + instant-wake proxy)"
        echo "  2  Disable (stop + remove both)"
        echo
        echo "  3  Status"
        echo "  4  Wake now"
        echo
        echo "  5  Configure (timeouts / ports)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) sleep_cmd_enable ;;
            2) sleep_cmd_disable ;;
            3) sleep_cmd_status ;;
            4) cmd_wake ;;
            5) sleep_cmd_configure ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

sleep_usage() {
    echo "Usage: $(basename "$0") sleep [enable|disable|status|wake|configure|monitor|proxy|thaw]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  enable         set up + start the idle-pause monitor and the instant-wake proxy"
    echo "  disable        stop + remove both"
    echo "  status         show monitor/proxy/server status"
    echo "  wake           unpause ac-worldserver/ac-authserver now"
    echo "  configure      change idle timeout / check interval / ports"
    echo "  monitor        run the idle-watch loop in the foreground (used by systemd)"
    echo "  proxy          run the instant-wake proxy in the foreground (used by systemd)"
    echo "  thaw           unpause quietly (manual/debug use; the proxy no longer calls this itself)"
}

# ============================================================
# Entry point
# ============================================================

sleep_dispatch() {

    case "${1:-menu}" in
        enable)    sleep_cmd_enable ;;
        disable)   sleep_cmd_disable ;;
        status)    sleep_cmd_status ;;
        wake)      cmd_wake ;;
        configure) sleep_cmd_configure ;;
        monitor)   cmd_monitor ;;
        proxy)     cmd_proxy ;;
        thaw)      cmd_thaw ;;
        menu)      sleep_menu ;;
        -h|--help) sleep_usage ;;
        *)
            error "Unknown command: $1"
            echo
            sleep_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: backup
# ============================================================

# ============================================================
# Backup section
#
# Installs and manages automatic, periodic database backups
# (e.g. every 2 hours) using a systemd timer, independent of the
# manual backups in the Server section.
#
# Backups land in the same folder the Server section already uses
# ($SCRIPT_DIR/backups) and use the same filename pattern
# (azerothcore-players-<timestamp>.sql), so anything created here also
# shows up in the Server section's own "Restore" menu.
#
# Usage:
#   ./azerothcore-manager.sh backup                interactive menu
#   ./azerothcore-manager.sh backup enable         install + start the timer
#   ./azerothcore-manager.sh backup disable        stop + remove the timer
#   ./azerothcore-manager.sh backup status         show timer/last-backup status
#   ./azerothcore-manager.sh backup run            take a backup right now
#   ./azerothcore-manager.sh backup list           list existing backups
#   ./azerothcore-manager.sh backup prune          delete backups beyond the retention count
#   ./azerothcore-manager.sh backup configure      change interval / retention
# ============================================================


BACKUP_CONFIG_FILE="$SCRIPT_DIR/.ac-backup.conf"
LOG_FILE="$SCRIPT_DIR/.ac-backup.log"

BACKUP_SERVICE_NAME="ac-manager-backup.service"
TIMER_NAME="ac-manager-backup.timer"
BACKUP_SERVICE_FILE="/etc/systemd/system/$BACKUP_SERVICE_NAME"
TIMER_FILE="/etc/systemd/system/$TIMER_NAME"

# Defaults, overridden by $BACKUP_CONFIG_FILE if it exists.
INTERVAL_HOURS=4      # how often to back up
KEEP_LAST=30          # how many backups to keep locally (oldest get pruned)

RCLONE_ENABLED=0      # 1 = also upload each backup to a remote via rclone
RCLONE_REMOTE=""      # e.g. "gdrive:AzerothCore-Backups"
RCLONE_KEEP_LAST=10   # how many backups to keep on the remote

[[ -f "$BACKUP_CONFIG_FILE" ]] && source "$BACKUP_CONFIG_FILE"















# ============================================================
# Docker helpers
# ============================================================





backup_check_docker_boot_enabled() {

    if ! command -v systemctl >/dev/null 2>&1; then
        return 0
    fi

    if systemctl is-enabled --quiet docker 2>/dev/null; then
        return 0
    fi

    warning "docker.service is not enabled to start on boot."
    warning "Scheduled backups will silently stop happening after a reboot."
    info "Fix it with: sudo systemctl enable docker"

    return 1
}





# ============================================================
# Config persistence
# ============================================================

backup_save_config() {

    cat > "$BACKUP_CONFIG_FILE" << EOF
INTERVAL_HOURS=$INTERVAL_HOURS
KEEP_LAST=$KEEP_LAST
RCLONE_ENABLED=$RCLONE_ENABLED
RCLONE_REMOTE="$RCLONE_REMOTE"
RCLONE_KEEP_LAST=$RCLONE_KEEP_LAST
EOF
}

# ============================================================
# Systemd service + timer
# ============================================================

write_systemd_units() {

    local user
    user="$(whoami)"

    sudo tee "$BACKUP_SERVICE_FILE" > /dev/null << EOF
[Unit]
Description=AzerothCore AutoBackup
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=$SCRIPT_DIR/azerothcore-manager.sh backup run --quiet
User=$user
EOF

    sudo tee "$TIMER_FILE" > /dev/null << EOF
[Unit]
Description=AzerothCore AutoBackup every ${INTERVAL_HOURS}h

[Timer]
OnActiveSec=1min
OnUnitActiveSec=${INTERVAL_HOURS}h
Persistent=true
Unit=$BACKUP_SERVICE_NAME

[Install]
WantedBy=timers.target
EOF
}

timer_status() {
    systemctl is-active --quiet "$TIMER_NAME" 2>/dev/null
}

timer_enabled() {
    systemctl is-enabled --quiet "$TIMER_NAME" 2>/dev/null
}

# ============================================================
# Backup / prune (shared by "run" command and systemd)
# ============================================================

backup_log_message() {
    logger -t ac-backup "$1" 2>/dev/null || true
    echo "$(date '+%Y-%m-%d %H:%M:%S'): $1" >> "$LOG_FILE"
}

do_backup() {

    local quiet="$1"

    if ! compose ps --status running --services 2>/dev/null | grep -qx "ac-database"; then
        backup_log_message "Skipped: ac-database is not running."
        [[ "$quiet" == "1" ]] || error "Database container is not running."
        return 1
    fi

    local password
    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        backup_log_message "Skipped: could not read MYSQL_ROOT_PASSWORD."
        [[ "$quiet" == "1" ]] || error "Could not read database password."
        return 1
    fi

    mkdir -p "$BACKUP_DIR"

    local timestamp backup_file
    timestamp="$(date +%F_%H-%M-%S)"
    backup_file="$BACKUP_DIR/azerothcore-players-$timestamp.sql"

    [[ "$quiet" == "1" ]] || { info "Creating database backup..."; echo; }

    compose exec -T \
        ac-database \
        mysqldump \
        --databases acore_auth acore_characters acore_playerbots \
        --single-transaction \
        --routines \
        --triggers \
        -uroot \
        -p"$password" \
        > "$backup_file" 2>/dev/null

    if [[ $? -eq 0 ]] && [[ -s "$backup_file" ]]; then

        chmod 600 "$backup_file" 2>/dev/null
        backup_log_message "Backup created: $(basename "$backup_file") ($(du -h "$backup_file" | cut -f1))"
        [[ "$quiet" == "1" ]] || { success "Backup completed."; echo; echo "  $backup_file"; }

    else

        rm -f "$backup_file"
        backup_log_message "Backup FAILED."
        [[ "$quiet" == "1" ]] || error "Backup failed."
        return 1

    fi

    local config_file=""
    if create_config_backup "$timestamp" 1; then
        config_file="$BACKUP_DIR/azerothcore-config-$timestamp.tar.gz"
    fi

    do_prune "$quiet"
    do_prune_config

    if [[ "$RCLONE_ENABLED" == "1" ]] && [[ -n "$RCLONE_REMOTE" ]]; then
        do_remote_upload "$backup_file" "$quiet"
        [[ -n "$config_file" ]] && do_remote_upload "$config_file" "$quiet"
    fi

    return 0
}

do_prune() {

    local quiet="$1"

    [[ -d "$BACKUP_DIR" ]] || return 0

    mapfile -t backups < <(
        find "$BACKUP_DIR" \
            -maxdepth 1 \
            -type f \
            -name 'azerothcore-*.sql' \
            -printf '%f\n' |
        sort -r
    )

    local total=${#backups[@]}

    if [[ "$total" -le "$KEEP_LAST" ]]; then
        return 0
    fi

    local to_delete=("${backups[@]:$KEEP_LAST}")

    for f in "${to_delete[@]}"; do
        rm -f "$BACKUP_DIR/$f"
        backup_log_message "Pruned old backup: $f"
    done

    [[ "$quiet" == "1" ]] || info "Pruned ${#to_delete[@]} old backup(s), keeping the newest $KEEP_LAST."

    return 0
}

do_prune_config() {

    # Same retention as the database backups, for the config archives.

    [[ -d "$BACKUP_DIR" ]] || return 0

    local -a cfgs
    mapfile -t cfgs < <(
        find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-config-*.tar.gz' \
            -printf '%f\n' | sort -r
    )

    [[ ${#cfgs[@]} -le "$KEEP_LAST" ]] && return 0

    local f
    for f in "${cfgs[@]:$KEEP_LAST}"; do
        rm -f "$BACKUP_DIR/$f"
        backup_log_message "Pruned old config backup: $f"
    done

    return 0
}

# ============================================================
# Remote backup (rclone)
#
# Optional: after each local backup, also copy it to a remote
# configured in rclone (Google Drive, S3, Dropbox, an SSH/SFTP
# server, etc.), with its own retention limit so the remote
# doesn't fill up either. rclone's own setup wizard (`rclone
# config`) handles the actual provider/OAuth details -- this
# script only wires the result into the backup flow.
# ============================================================

check_rclone() {

    if ! command -v rclone >/dev/null 2>&1; then
        error "rclone is not installed."
        info "Install it from this menu (Remote backup > Install rclone)."
        return 1
    fi

    return 0
}

install_rclone() {

    header "AzerothCore AutoBackup"
    echo "Install rclone"
    echo "────────────────────────────────────────"
    echo

    if command -v rclone >/dev/null 2>&1; then
        success "rclone is already installed ($(rclone_run version 2>/dev/null | head -n1))."
        pause
        return 0
    fi

    info "Installing via rclone's official install script (recommended by"
    info "rclone itself -- distro repos are often several versions behind)."
    warning "This downloads and runs a script as root (curl | sudo bash) --"
    warning "standard practice for rclone, but worth knowing before you continue."
    echo

    if confirm "Continue with the official install script?"; then

        if ensure_sudo_cached "Installing rclone (its install script runs as root)" &&
           curl -fsSL https://rclone.org/install.sh | sudo bash; then

            success "rclone installed."

        else

            error "Official install script failed."

            if [[ "$(distro_family)" != "unknown" ]] &&
               confirm "Try the distribution's package instead ($(pkg_hint rclone))?"; then

                if pkg_install rclone; then
                    success "rclone installed from the distribution's packages."
                else
                    error "That failed too."
                fi

            fi

        fi

    fi

    pause
}

configure_remote() {

    header "AzerothCore AutoBackup"
    echo "Configure rclone Remote"
    echo "────────────────────────────────────────"
    echo

    check_rclone || { pause; return 1; }

    info "Launching rclone's own setup wizard (add/edit/remove remotes,"
    info "including any provider login). Exit it normally when done."
    echo
    pause

    rclone_run config

    local remotes
    remotes="$(rclone_run listremotes 2>/dev/null)"

    if [[ -z "$remotes" ]]; then
        warning "No remotes configured yet."
        pause
        return 0
    fi

    echo
    info "Configured remotes:"
    echo "$remotes" | sed 's/^/    /'
    echo

    if confirm "Set which remote + folder backups should upload to now?"; then
        set_remote_target
    else
        pause
    fi
}

set_remote_target() {

    if [[ -z "$(rclone_run listremotes 2>/dev/null)" ]]; then
        error "No rclone remotes configured yet -- run 'Configure remote' first."
        pause
        return 1
    fi

    rclone_pick_remote || { pause; return 1; }

    RCLONE_REMOTE="$RCLONE_PICKED"
    RCLONE_ENABLED=1

    backup_save_config

    success "Remote backups will go to: $RCLONE_REMOTE"

    pause
}

do_remote_upload() {

    local backup_file="$1" quiet="$2"

    if ! command -v rclone >/dev/null 2>&1; then
        backup_log_message "Remote upload skipped: rclone not installed."
        return 1
    fi

    if ! rclone_remote_exists "$RCLONE_REMOTE"; then
        local where="AutoBackup > Remote backup > Set remote + folder for backups" why
        if [[ "$RCLONE_REMOTE" != *:* ]]; then
            why="'${RCLONE_REMOTE}' is not in remote:folder form"
        else
            why="the rclone remote '${RCLONE_REMOTE%%:*}' doesn't exist (see: rclone listremotes)"
        fi
        backup_log_message "Remote upload skipped: $why. Change it in $where."
        if [[ "$quiet" != "1" ]]; then
            error "Remote upload skipped: $why."
            info "Change it in $where."
        fi
        return 1
    fi

    [[ "$quiet" == "1" ]] || { info "Uploading to $RCLONE_REMOTE..."; echo; }

    local errfile reason
    errfile="$(mktemp)"

    if rclone_run copy "$backup_file" "$RCLONE_REMOTE" >/dev/null 2>"$errfile"; then

        rm -f "$errfile"
        backup_log_message "Uploaded to remote: $(basename "$backup_file")"
        [[ "$quiet" == "1" ]] || success "Uploaded to $RCLONE_REMOTE."

        do_remote_prune "$quiet"

    else

        reason="$(rclone_error_text < "$errfile")"
        rm -f "$errfile"

        backup_log_message "Remote upload FAILED for $(basename "$backup_file"): ${reason//$'\n'/ | }"
        if [[ "$quiet" != "1" ]]; then
            error "Remote upload failed. rclone says:"
            sed 's/^/    /' <<< "$reason"
        fi
        return 1

    fi

    return 0
}

do_remote_prune() {

    local quiet="$1"

    local listing pattern
    listing="$(rclone_run lsf "$RCLONE_REMOTE" --files-only 2>/dev/null)" || return 0

    for pattern in '^azerothcore-(players-|accounts-)?[0-9].*\.sql$' '^azerothcore-config-.*\.tar\.gz$'; do

        mapfile -t remote_files < <(grep -E "$pattern" <<< "$listing" | sort -r)

        local total=${#remote_files[@]}

        [[ "$total" -le "$RCLONE_KEEP_LAST" ]] && continue

        local to_delete=("${remote_files[@]:$RCLONE_KEEP_LAST}")

        for f in "${to_delete[@]}"; do
            rclone_run deletefile "${RCLONE_REMOTE}/${f}" >/dev/null 2>&1
            backup_log_message "Pruned old remote backup: $f"
        done

        [[ "$quiet" == "1" ]] || info "Pruned ${#to_delete[@]} old remote backup(s), keeping the newest $RCLONE_KEEP_LAST."

    done

    return 0
}

cmd_remote_toggle() {

    header "AzerothCore AutoBackup"
    echo "Remote Backup (rclone)"
    echo "────────────────────────────────────────"
    echo

    if [[ -z "$RCLONE_REMOTE" ]]; then
        warning "No remote configured yet -- set one first."
        pause
        return 1
    fi

    if [[ "$RCLONE_ENABLED" == "1" ]]; then
        RCLONE_ENABLED=0
        backup_save_config
        success "Remote uploads disabled. Local backups are unaffected."
    else
        RCLONE_ENABLED=1
        backup_save_config
        success "Remote uploads enabled -> $RCLONE_REMOTE"
    fi

    pause
}

cmd_remote_retention() {

    header "AzerothCore AutoBackup"
    echo "Remote Retention"
    echo "────────────────────────────────────────"
    echo

    info "Current: keep last $RCLONE_KEEP_LAST backup(s) on the remote."
    echo

    local new_keep
    read -r -p "New remote retention count [$RCLONE_KEEP_LAST]: " new_keep

    if [[ -n "$new_keep" ]]; then

        if ! [[ "$new_keep" =~ ^[0-9]+$ ]]; then
            error "Must be a plain number."
            pause
            return 1
        fi

        RCLONE_KEEP_LAST="$new_keep"
        backup_save_config
        success "Remote retention set to $RCLONE_KEEP_LAST."

    fi

    pause
}

remote_menu() {

    while true; do

        header "AzerothCore AutoBackup"
        echo "Remote Backup (rclone)"
        echo "────────────────────────────────────────"
        echo

        if command -v rclone >/dev/null 2>&1; then
            success "rclone installed"
        else
            warning "rclone not installed"
        fi

        if [[ -n "$RCLONE_REMOTE" ]]; then
            info "Target     : $RCLONE_REMOTE"
            if [[ "$RCLONE_ENABLED" == "1" ]]; then
                echo -e "Uploads    ${GREEN}● ENABLED${RESET}"
            else
                echo -e "Uploads    ${DIM}○ disabled${RESET}"
            fi
            info "Retention  : last $RCLONE_KEEP_LAST on remote"
        else
            info "Target     : not set"
        fi

        echo
        echo "  1  Install rclone"
        echo "  2  Configure remote (rclone config)"
        echo
        echo "  3  Set remote + folder for backups"
        echo "  4  Enable / Disable remote uploads"
        echo
        echo "  5  Remote retention (max copies)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) install_rclone ;;
            2) configure_remote ;;
            3) set_remote_target ;;
            4) cmd_remote_toggle ;;
            5) cmd_remote_retention ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

# ============================================================
# Commands
# ============================================================

cmd_run() {

    local quiet=0
    [[ "$1" == "--quiet" ]] && quiet=1

    if [[ "$quiet" -eq 0 ]]; then
        header "AzerothCore AutoBackup"
        check_core || { pause; return 1; }
        check_docker || { pause; return 1; }
        echo "Run Backup Now"
        echo "────────────────────────────────────────"
        echo
    fi

    do_backup "$quiet"
    local result=$?

    [[ "$quiet" -eq 1 ]] || pause

    return $result
}

backup_cmd_enable() {

    header "AzerothCore AutoBackup"

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    backup_check_docker_boot_enabled
    echo

    echo "Enable Automatic Backups"
    echo "────────────────────────────────────────"
    echo

    info "Interval : every ${INTERVAL_HOURS}h"
    info "Keep     : last ${KEEP_LAST} backups"
    info "Folder   : $BACKUP_DIR"
    echo

    ensure_sudo_cached "Enabling AutoBackup (installing its systemd timer)" || { pause; return 1; }

    backup_save_config
    success "Configuration written: $BACKUP_CONFIG_FILE"

    info "Installing systemd service + timer..."
    echo

    if ! write_systemd_units; then
        error "Failed to write systemd units."
        pause
        return 1
    fi

    sudo systemctl daemon-reload

    if sudo systemctl enable --now "$TIMER_NAME"; then
        echo
        success "Automatic backups enabled."
        info "First backup runs ~1 min from now, then every ${INTERVAL_HOURS}h."
        info "If the server is off when a backup is due, it runs as soon as it's back up."
    else
        error "Failed to start the backup timer."
    fi

    pause
}

backup_cmd_disable() {

    header "AzerothCore AutoBackup"

    echo "Disable Automatic Backups"
    echo "────────────────────────────────────────"
    echo

    if [[ ! -f "$TIMER_FILE" ]]; then
        warning "Automatic backups are not installed."
        pause
        return
    fi

    if ! confirm "Stop and remove the backup timer? (existing backup files are kept)"; then
        return
    fi

    ensure_sudo_cached "Disabling AutoBackup (removing its systemd timer)" || { pause; return; }

    sudo systemctl disable --now "$TIMER_NAME" 2>/dev/null || true
    sudo systemctl stop "$BACKUP_SERVICE_NAME" 2>/dev/null || true
    sudo rm -f "$BACKUP_SERVICE_FILE" "$TIMER_FILE"
    sudo systemctl daemon-reload

    success "Automatic backups disabled. Existing backups were not deleted."

    pause
}

backup_cmd_status() {

    header "AzerothCore AutoBackup"

    echo "Automatic Backups Status"
    echo "────────────────────────────────────────"
    echo

    backup_check_docker_boot_enabled && info "docker.service enabled at boot: yes"
    echo

    if [[ -f "$TIMER_FILE" ]]; then

        if timer_status; then
            echo -e "Timer        ${GREEN}● ACTIVE${RESET}"
        else
            echo -e "Timer        ${RED}● INACTIVE${RESET}"
        fi

        if timer_enabled; then
            info "Enabled at boot: yes"
        else
            info "Enabled at boot: no"
        fi

        if command -v systemctl >/dev/null 2>&1; then

            local next
            next="$(systemctl list-timers "$TIMER_NAME" --no-legend 2>/dev/null | awk '{print $1, $2, $3}')"
            [[ -n "$next" ]] && info "Next run: $next"

        fi

    else
        echo -e "Timer        ${DIM}○ NOT INSTALLED${RESET}"
    fi

    echo
    info "Interval : every ${INTERVAL_HOURS}h"
    info "Keep     : last ${KEEP_LAST} backups"
    info "Folder   : $BACKUP_DIR"
    echo

    if [[ -d "$BACKUP_DIR" ]]; then

        local count last
        count="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-*.sql' | wc -l)"
        last="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-*.sql' -printf '%f\n' 2>/dev/null | sort -r | head -n1)"

        info "Backups on disk: $count"
        [[ -n "$last" ]] && info "Most recent: $last"
        info "Config archives: $(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-config-*.tar.gz' | wc -l)"

    else
        info "Backups on disk: 0 (folder doesn't exist yet)"
    fi

    echo

    if [[ "$RCLONE_ENABLED" == "1" ]] && [[ -n "$RCLONE_REMOTE" ]]; then
        echo -e "Remote       ${GREEN}● ENABLED${RESET} -> $RCLONE_REMOTE (keep last $RCLONE_KEEP_LAST)"
    elif [[ -n "$RCLONE_REMOTE" ]]; then
        echo -e "Remote       ${DIM}○ configured but disabled${RESET} ($RCLONE_REMOTE)"
    else
        echo -e "Remote       ${DIM}○ not configured${RESET}"
    fi

    if [[ -f "$LOG_FILE" ]]; then
        echo
        info "Last log lines:"
        tail -n 5 "$LOG_FILE" | sed 's/^/    /'
    fi

    if [[ -f "$BACKUP_SERVICE_FILE" ]] && command -v journalctl >/dev/null 2>&1; then
        echo
        info "Last systemd log lines for the backup service:"
        journalctl -u "$BACKUP_SERVICE_NAME" -n 5 --no-pager 2>/dev/null | sed 's/^/    /'
    fi

    pause
}

backup_cmd_list() {

    header "AzerothCore AutoBackup"

    echo "Existing Backups"
    echo "────────────────────────────────────────"
    echo

    if [[ ! -d "$BACKUP_DIR" ]]; then
        warning "No backup directory found."
        pause
        return
    fi

    mapfile -t backups < <(
        find "$BACKUP_DIR" \
            -maxdepth 1 \
            -type f \
            -name 'azerothcore-*.sql' \
            -printf '%f\t%s\n' |
        sort -r
    )

    if [[ ${#backups[@]} -eq 0 ]]; then
        warning "No backups found."
        pause
        return
    fi

    for entry in "${backups[@]}"; do

        local name size
        name="${entry%%$'\t'*}"
        size="${entry##*$'\t'}"

        printf "  %-32s %8s\n" "$name" "$(numfmt --to=iec "$size" 2>/dev/null || echo "${size}B")"

    done

    echo
    info "Total: ${#backups[@]} backup(s) in $BACKUP_DIR"

    local cfg_count
    cfg_count="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'azerothcore-config-*.tar.gz' | wc -l)"
    [[ "$cfg_count" -gt 0 ]] && info "Plus $cfg_count configuration archive(s) (azerothcore-config-*.tar.gz)."

    pause
}

cmd_prune() {

    header "AzerothCore AutoBackup"

    echo "Prune Old Backups"
    echo "────────────────────────────────────────"
    echo

    info "Keeping the newest $KEEP_LAST backup(s), deleting the rest."
    echo

    if ! confirm "Continue?"; then
        return
    fi

    do_prune 0
    do_prune_config

    pause
}

backup_cmd_configure() {

    header "AzerothCore AutoBackup"

    echo "Configure Automatic Backups"
    echo "────────────────────────────────────────"
    echo

    info "Current interval : every ${INTERVAL_HOURS}h"
    info "Current retention: last ${KEEP_LAST} backups"
    echo

    local new_interval new_keep

    read -r -p "New interval in hours [$INTERVAL_HOURS]: " new_interval
    read -r -p "New retention (how many backups to keep) [$KEEP_LAST]: " new_keep

    [[ -n "$new_interval" ]] && INTERVAL_HOURS="$new_interval"
    [[ -n "$new_keep" ]] && KEEP_LAST="$new_keep"

    if [[ -f "$TIMER_FILE" ]]; then
        ensure_sudo_cached "Applying the new AutoBackup settings (updating its systemd timer)" || { pause; return 1; }
    fi

    backup_save_config

    if [[ -f "$TIMER_FILE" ]]; then

        echo
        info "Rewriting timer with the new interval and restarting it..."

        if ! write_systemd_units; then
            error "Failed to write systemd units."
            pause
            return 1
        fi

        sudo systemctl daemon-reload
        sudo systemctl restart "$TIMER_NAME"
        success "Automatic backups reconfigured."

    else
        success "Configuration updated (timer not installed yet)."
    fi

    pause
}

# ============================================================
# Interactive menu
# ============================================================

backup_menu() {

    while true; do

        header "AzerothCore AutoBackup"

        if [[ -f "$TIMER_FILE" ]] && timer_status; then
            echo -e "Timer        ${GREEN}● ACTIVE${RESET}  (every ${INTERVAL_HOURS}h, keeping last ${KEEP_LAST})"
        elif [[ -f "$TIMER_FILE" ]]; then
            echo -e "Timer        ${RED}● INACTIVE${RESET}"
        else
            echo -e "Timer        ${DIM}○ NOT INSTALLED${RESET}"
        fi

        echo
        echo "  1  Enable (install + start automatic backups)"
        echo "  2  Disable (stop + remove the timer)"
        echo
        echo "  3  Status"
        echo "  4  Run backup now"
        echo
        echo "  5  List backups"
        echo "  6  Prune old backups"
        echo
        echo "  7  Configure (interval / retention)"
        echo
        echo "  8  Remote backup (rclone)"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) backup_cmd_enable ;;
            2) backup_cmd_disable ;;
            3) backup_cmd_status ;;
            4) cmd_run ;;
            5) backup_cmd_list ;;
            6) cmd_prune ;;
            7) backup_cmd_configure ;;
            8) remote_menu ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

backup_usage() {
    echo "Usage: $(basename "$0") backup [enable|disable|status|run|list|prune|configure|remote]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  enable         install + start the systemd timer"
    echo "  disable        stop + remove the timer (keeps existing backups)"
    echo "  status         show timer status, backup count, recent log"
    echo "  run            take a backup right now (database + configuration archive; --quiet for scripted/cron use)"
    echo "  list           list existing backups with sizes"
    echo "  prune          delete backups beyond the retention count"
    echo "  configure      change interval (hours) / retention (count)"
    echo "  remote         configure/manage remote backup via rclone"
}

# ============================================================
# Entry point
# ============================================================

backup_dispatch() {

    case "${1:-menu}" in
        enable)    backup_cmd_enable ;;
        disable)   backup_cmd_disable ;;
        status)    backup_cmd_status ;;
        run)       cmd_run "$2" ;;
        list)      backup_cmd_list ;;
        prune)     cmd_prune ;;
        configure) backup_cmd_configure ;;
        remote)    remote_menu ;;
        menu)      backup_menu ;;
        -h|--help) backup_usage ;;
        *)
            error "Unknown command: $1"
            echo
            backup_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: account
# ============================================================

# ============================================================
# Account section
#
# Manages AzerothCore
# accounts: create, list, inspect, delete, change password, and
# set GM security level.
#
# Account creation and password changes are done with direct SQL
# using a real SRP6 verifier -- this is the same technique every
# AzerothCore web account panel uses, and is fully safe (it's how
# the "account" table is designed to be written to). GM level is
# also plain SQL against account_access, which AzerothCore's own
# documentation itself recommends direct SQL for reaching level 4
# (SEC_CONSOLE), since the console command caps at level 3.
#
# Deletion is deliberately conservative: an account with any
# characters on it is refused, rather than silently leaving
# orphaned characters, mail, guild memberships, etc. behind.
# Delete the characters first (in-game, or via the worldserver
# console), then the account.
#
# Usage:
#   ./azerothcore-manager.sh account                      interactive menu
#   ./azerothcore-manager.sh account create <user> [pass] create an account
#   ./azerothcore-manager.sh account list                 list accounts (bots hidden)
#   ./azerothcore-manager.sh account search <text>        find accounts by part of the name
#   ./azerothcore-manager.sh account info <user>          show one account's details
#   ./azerothcore-manager.sh account rename <user> <new>  change the username (asks the password again)
#   ./azerothcore-manager.sh account setgm <user> <lvl>   set GM level (0-4, all realms)
#   ./azerothcore-manager.sh account setpass <user> [pw]  change an account's password
#   ./azerothcore-manager.sh account delete <user>        delete an account (blocked if it has characters)
# ============================================================
















# ============================================================
# Core / Docker / DB helpers
# ============================================================













# CACHED_DB_PASSWORD (declared with AutoSleep's player check) keeps
# the root password across calls within the same run -- it doesn't
# change while ac-database keeps running.

db_password() {
    # Fills CACHED_DB_PASSWORD if needed. Called directly, not in
    # $(...), so the password is kept for the next query.
    if [[ -z "$CACHED_DB_PASSWORD" ]]; then
        CACHED_DB_PASSWORD="$(get_db_password)"
    fi
    [[ -n "$CACHED_DB_PASSWORD" ]]
}

account_db_query() {
    # $1 = SQL. Prints tab-separated result rows, no headers.
    local password
    db_password || return 1
    password="$CACHED_DB_PASSWORD"

    compose exec -T ac-database \
        mysql -uroot -p"$password" -Nse "$1" \
        2>/dev/null
}

db_table() {
    # $1 = SQL. Prints a pretty ASCII table (with headers).
    local password
    db_password || return 1
    password="$CACHED_DB_PASSWORD"

    compose exec -T ac-database \
        mysql -uroot -p"$password" -t -e "$1" \
        2>/dev/null
}

db_exec() {
    # $1 = SQL. Runs it, discarding output. Returns mysql's exit code.
    local password
    db_password || return 1
    password="$CACHED_DB_PASSWORD"

    compose exec -T ac-database \
        mysql -uroot -p"$password" -e "$1" \
        >/dev/null 2>&1
}

# ============================================================
# SRP6 (AzerothCore's account password verifier)
# ============================================================



read_password() {

    # $1 = prompt. Prints the entered password (asked twice, must match).

    local p1 p2

    while true; do

        # Input closed (Ctrl+D): give up instead of asking forever.
        read -r -s -p "$1: " p1 || { echo >&2; return 1; }
        echo >&2
        read -r -s -p "Confirm password: " p2 || { echo >&2; return 1; }
        echo >&2

        if [[ -z "$p1" ]]; then
            error "Password can't be empty." >&2
            continue
        fi

        if [[ "$p1" != "$p2" ]]; then
            error "Passwords don't match, try again." >&2
            continue
        fi

        if [[ ${#p1} -gt 16 ]]; then
            error "The WoW client only accepts passwords up to 16 characters." >&2
            continue
        fi

        echo "$p1"
        return 0

    done
}

# ============================================================
# Account lookups
# ============================================================

account_id() {
    # $1 = username (case-insensitive). Prints the id, or nothing.
    account_db_query "SELECT id FROM acore_auth.account WHERE UPPER(username) = UPPER('$(sql_clean "$1")');"
}

account_gmlevel() {
    # $1 = account id. Prints the all-realms (RealmID=-1) gmlevel, or 0.
    local level
    level="$(account_db_query "SELECT gmlevel FROM acore_auth.account_access WHERE id = ${1} AND RealmID = -1;")"
    echo "${level:-0}"
}

character_count() {
    # $1 = account id.
    account_db_query "SELECT COUNT(*) FROM acore_characters.characters WHERE account = ${1};"
}

account_online() {
    # $1 = account id. Prints 1 when it's logged in, otherwise 0.
    local online
    online="$(account_db_query "SELECT online FROM acore_auth.account WHERE id = ${1};")"
    [[ "${online:-0}" == "0" ]] && echo 0 || echo 1
}

account_name() {
    # $1 = account id. Prints the username, or nothing.
    account_db_query "SELECT username FROM acore_auth.account WHERE id = ${1};"
}

# ============================================================
# Commands
# ============================================================

cmd_create() {

    header "AzerothCore Account"
    echo "Create Account"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_python || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local username="$1" password="$2"

    if [[ -z "$username" ]]; then
        read -r -p "Username: " username
    fi

    if [[ -z "$username" ]]; then
        error "No username entered."
        pause
        return 1
    fi

    if ! [[ "$username" =~ ^[A-Za-z0-9]{1,17}$ ]]; then
        error "Use 1-17 letters or digits for the account name."
        pause
        return 1
    fi

    if [[ -n "$(account_id "$username")" ]]; then
        error "An account named '$username' already exists."
        pause
        return 1
    fi

    if [[ -z "$password" ]]; then
        password="$(read_password "Password for $username")" ||
            { error "No password entered."; pause; return 1; }
    fi

    local srp salt_hex verifier_hex
    srp="$(generate_srp6 "$username" "$password")"
    salt_hex="${srp%% *}"
    verifier_hex="${srp##* }"

    if [[ -z "$salt_hex" ]] || [[ -z "$verifier_hex" ]] || [[ "$salt_hex" == "$verifier_hex" ]]; then
        error "Failed to generate account credentials."
        pause
        return 1
    fi

    if ! db_exec "INSERT INTO acore_auth.account (username, salt, verifier, reg_mail, email, joindate)
         VALUES ('${username^^}', UNHEX('${salt_hex}'), UNHEX('${verifier_hex}'), '', '', NOW());"; then
        error "Failed to create account."
        pause
        return 1
    fi

    local new_id
    new_id="$(account_id "$username")"

    if [[ -z "$new_id" ]]; then
        error "Account creation didn't take -- check the database manually."
        pause
        return 1
    fi

    success "Account '${username^^}' created (id $new_id)."

    echo
    if confirm "Set a GM level for this account now?"; then
        _do_setgm "$new_id" "${username^^}"
    fi

    pause
}

_do_setgm() {

    # $1 = account id, $2 = username (for messages)

    local account="$1" name="$2" level

    echo
    echo "  0  SEC_PLAYER"
    echo "  1  SEC_MODERATOR"
    echo "  2  SEC_GAMEMASTER"
    echo "  3  SEC_ADMINISTRATOR"
    echo "  4  SEC_CONSOLE (full access -- only for accounts you trust completely)"
    echo

    read -r -p "GM level [0-4]: " level

    if ! [[ "$level" =~ ^[0-4]$ ]]; then
        error "Level must be a number from 0 to 4."
        return 1
    fi

    if db_exec "INSERT INTO acore_auth.account_access (id, gmlevel, RealmID)
         VALUES (${account}, ${level}, -1)
         ON DUPLICATE KEY UPDATE gmlevel = ${level};"; then

        success "$name is now GM level $level (all realms)."
        info "If $name is currently logged in, they need to relog for it to apply."

    else
        error "Failed to set GM level."
        return 1
    fi
}

cmd_setgm() {

    header "AzerothCore Account"
    echo "Set GM Level"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local username="$1"

    if [[ -z "$username" ]]; then
        read -r -p "Username: " username
    fi

    local account
    account="$(account_id "$username")"

    if [[ -z "$account" ]]; then
        error "No account named '$username'."
        pause
        return 1
    fi

    local current
    current="$(account_gmlevel "$account")"
    info "Current GM level for ${username^^}: $current"

    if [[ -n "$2" ]]; then

        if ! [[ "$2" =~ ^[0-4]$ ]]; then
            error "Level must be a number from 0 to 4."
            pause
            return 1
        fi

        if db_exec "INSERT INTO acore_auth.account_access (id, gmlevel, RealmID)
             VALUES (${account}, ${2}, -1)
             ON DUPLICATE KEY UPDATE gmlevel = ${2};"; then
            success "${username^^} is now GM level $2 (all realms)."
        else
            error "Failed to set GM level."
        fi

    else

        _do_setgm "$account" "${username^^}"

    fi

    pause
}

cmd_setpass() {

    header "AzerothCore Account"
    echo "Change Password"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_python || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local username="$1" password="$2"

    if [[ -z "$username" ]]; then
        read -r -p "Username: " username
    fi

    local account
    account="$(account_id "$username")"

    if [[ -z "$account" ]]; then
        error "No account named '$username'."
        pause
        return 1
    fi

    if [[ "$(account_online "$account")" == "1" ]]; then
        error "${username^^} is online -- log it out first, then change the password."
        pause
        return 1
    fi

    if [[ -z "$password" ]]; then
        password="$(read_password "New password for ${username^^}")" ||
            { error "No password entered."; pause; return 1; }
    fi

    local srp salt_hex verifier_hex
    srp="$(generate_srp6 "$username" "$password")"
    salt_hex="${srp%% *}"
    verifier_hex="${srp##* }"

    if db_exec "UPDATE acore_auth.account
         SET salt = UNHEX('${salt_hex}'), verifier = UNHEX('${verifier_hex}')
         WHERE id = ${account};"; then

        success "Password updated for ${username^^}."

    else
        error "Failed to update password."
    fi

    pause
}

cmd_rename() {

    # $1 = current username, $2 = new username, $3 = password.
    # AzerothCore's password verifier is built from the username, so
    # the old password stops working once the name changes: the
    # password is asked again (the same one or a new one).

    header "AzerothCore Account"
    echo "Change Username"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_python || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local username="$1" newname="$2" password="$3"

    if [[ -z "$username" ]]; then
        read -r -p "Current username: " username
    fi

    local account
    account="$(account_id "$username")"

    if [[ -z "$account" ]]; then
        error "No account named '$username'."
        pause
        return 1
    fi

    username="$(account_name "$account")"

    if [[ "$(account_online "$account")" == "1" ]]; then
        error "$username is online -- log it out first, then change the username."
        pause
        return 1
    fi

    if [[ -z "$newname" ]]; then
        read -r -p "New username for $username: " newname
    fi

    if ! [[ "$newname" =~ ^[A-Za-z0-9]{1,17}$ ]]; then
        error "Use 1-17 letters or digits for the account name."
        pause
        return 1
    fi

    if [[ "${newname^^}" == "${username^^}" ]]; then
        info "That's already its username."
        pause
        return 0
    fi

    if [[ -n "$(account_id "$newname")" ]]; then
        error "An account named '${newname^^}' already exists."
        pause
        return 1
    fi

    if [[ "${username^^}" == "${AHBOT_ACCOUNT_NAME^^}" ]]; then
        warning "This is the Auction House bot account: its setup in Modules looks"
        warning "for an account named '$AHBOT_ACCOUNT_NAME'."
        confirm "Change it anyway?" || { pause; return 0; }
    fi

    echo
    info "The password must be set again with the new username"
    info "(type the same one to keep it)."

    if [[ -z "$password" ]]; then
        password="$(read_password "Password for ${newname^^}")" ||
            { error "No password entered -- nothing changed."; pause; return 1; }
    fi

    local srp salt_hex verifier_hex
    srp="$(generate_srp6 "$newname" "$password")"
    salt_hex="${srp%% *}"
    verifier_hex="${srp##* }"

    if [[ -z "$salt_hex" ]] || [[ -z "$verifier_hex" ]] || [[ "$salt_hex" == "$verifier_hex" ]]; then
        error "Failed to generate account credentials."
        pause
        return 1
    fi

    if db_exec "UPDATE acore_auth.account
         SET username = '${newname^^}', salt = UNHEX('${salt_hex}'), verifier = UNHEX('${verifier_hex}')
         WHERE id = ${account};"; then
        success "$username is now ${newname^^}. Its characters stay with it."
    else
        error "Failed to change the username."
    fi

    pause
}

account_search_rows() {

    # $1 = text (letters/digits). Prints id, username, gmlevel,
    # characters, last login, online -- tab separated. Playerbots'
    # RNDBOT accounts are left out unless the text asks for them.

    local text="${1^^}" bots=""

    [[ ${#text} -ge 3 && ( "RNDBOT" == "$text"* || "$text" == RNDBOT* ) ]] || bots="AND a.username NOT LIKE 'RNDBOT%'"

    account_db_query "
        SELECT a.id, a.username, COALESCE(aa.gmlevel, 0),
               (SELECT COUNT(*) FROM acore_characters.characters c WHERE c.account = a.id),
               COALESCE(DATE_FORMAT(a.last_login, '%Y-%m-%d'), '-'),
               a.online
        FROM acore_auth.account a
        LEFT JOIN acore_auth.account_access aa ON aa.id = a.id AND aa.RealmID = -1
        WHERE a.username LIKE '%${text}%' ${bots}
        ORDER BY a.username
        LIMIT 50;"
}

account_search_print() {

    # stdin = rows from account_search_rows. Numbered list from $1
    # (default 1).

    local n="${1:-1}" id name gm chars last online plural mark

    while IFS=$'\t' read -r id name gm chars last online; do
        [[ -z "$id" ]] && continue
        [[ "$chars" == "1" ]] && plural="char " || plural="chars"
        mark=""
        [[ "$online" != "0" ]] && mark="  ${GREEN}● online${RESET}"
        [[ "$last" == "0000-00-00" || "$last" == "-" || -z "$last" ]] && last="never"
        printf "  %-2s %-17s GM %s  %3s %s   last login %-10s" "$n" "$name" "$gm" "$chars" "$plural" "$last"
        echo -e "$mark"
        n=$((n + 1))
    done
}

cmd_search() {

    # $1 = text. From the command line it only lists the matches; in
    # the menu a match is picked and opened.

    local text="$1" interactive=0
    [[ -z "$text" ]] && interactive=1

    header "AzerothCore Account"
    echo "Search Account"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_database_running || { pause; return 1; }

    if [[ -z "$text" ]]; then
        read -r -p "Search (part of the username): " text
    fi

    if ! [[ "$text" =~ ^[A-Za-z0-9]{1,17}$ ]]; then
        error "Type 1-17 letters or digits."
        pause
        return 1
    fi

    local rows id
    local -a ids=()
    rows="$(account_search_rows "$text")"

    while IFS=$'\t' read -r id _; do
        [[ -n "$id" ]] && ids+=("$id")
    done <<< "$rows"

    if [[ ${#ids[@]} -eq 0 ]]; then
        warning "No account matches '$text'."
        pause
        return 1
    fi

    if [[ "$interactive" -eq 0 ]]; then
        account_search_print <<< "$rows"
        [[ ${#ids[@]} -eq 50 ]] && info "Showing the first 50 -- type more of the name to narrow it."
        return 0
    fi

    if [[ ${#ids[@]} -eq 1 ]]; then
        account_detail_menu "${ids[0]}"
        return
    fi

    account_search_print <<< "$rows"
    [[ ${#ids[@]} -eq 50 ]] && { echo; info "Showing the first 50 -- type more of the name to narrow it."; }
    echo
    echo "  0  Back"
    echo

    local choice
    read -r -p "Select: " choice || return 0

    [[ "$choice" == "0" || -z "$choice" ]] && return 0

    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#ids[@]} )); then
        account_detail_menu "${ids[$((choice - 1))]}"
    else
        error "Invalid selection."
        sleep 1
    fi
}

gm_level_name() {
    case "$1" in
        0) echo "Player" ;;
        1) echo "Moderator" ;;
        2) echo "Game Master" ;;
        3) echo "Administrator" ;;
        4) echo "Console" ;;
        *) echo "?" ;;
    esac
}

account_detail_menu() {

    # $1 = account id. The account's card: details and every change.

    local account="$1" choice name gm row chars last ip online

    while true; do

        name="$(account_name "$account")"
        [[ -z "$name" ]] && return 0    # deleted

        gm="$(account_gmlevel "$account")"
        row="$(account_db_query "SELECT COALESCE(DATE_FORMAT(last_login, '%Y-%m-%d %H:%i'), '-'),
                                        COALESCE(NULLIF(last_ip, ''), '-'), online
                                 FROM acore_auth.account WHERE id = ${account};")"
        IFS=$'\t' read -r last ip online <<< "$row"
        chars="$(account_db_query "SELECT GROUP_CONCAT(CONCAT(name, ' (', level, ')')
                                          ORDER BY level DESC SEPARATOR ', ')
                                   FROM acore_characters.characters WHERE account = ${account};")"
        [[ -z "$chars" || "$chars" == "NULL" ]] && chars="none"

        header "AzerothCore Account"
        echo "$name (id $account)"
        echo "────────────────────────────────────────"
        echo "GM level     $gm ($(gm_level_name "$gm"))"
        echo "Characters   $chars"
        if [[ -z "$last" || "$last" == "-" || "$last" == 0000-00-00* ]]; then
            echo "Last login   never"
        else
            echo "Last login   $last ($ip)"
        fi
        if [[ "${online:-0}" != "0" ]]; then
            echo -e "Online       ${GREEN}● yes${RESET}"
        else
            echo "Online       no"
        fi
        echo
        echo "  1  Change username"
        echo "  2  Change password"
        echo "  3  Set GM level"
        echo
        echo "  4  Delete account"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || return 0

        case "$choice" in
            1) cmd_rename "$name" ;;
            2) cmd_setpass "$name" ;;
            3) cmd_setgm "$name" ;;
            4) cmd_delete "$name" ;;
            0) return 0 ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

account_list_rows() {

    # Every account except Playerbots' RNDBOT ones, in the same
    # columns as account_search_rows.

    account_db_query "
        SELECT a.id, a.username, COALESCE(aa.gmlevel, 0),
               (SELECT COUNT(*) FROM acore_characters.characters c WHERE c.account = a.id),
               COALESCE(DATE_FORMAT(a.last_login, '%Y-%m-%d'), '-'),
               a.online
        FROM acore_auth.account a
        LEFT JOIN acore_auth.account_access aa ON aa.id = a.id AND aa.RealmID = -1
        WHERE a.username NOT LIKE 'RNDBOT%'
        ORDER BY a.username;"
}

ACCOUNT_LIST_PAGE=20

cmd_list() {

    # $1 = "cli": print the whole list once. Otherwise pages of
    # $ACCOUNT_LIST_PAGE, and a number opens that account's card.

    local mode="${1:-menu}" rows bots page=0 pages total choice first id
    local -a lines=() ids=()

    while true; do

        header "AzerothCore Account"
        echo "Accounts"
        echo "────────────────────────────────────────"
        echo

        check_core || { pause; return 1; }
        check_docker || { pause; return 1; }
        check_database_running || { pause; return 1; }

        # Re-read every time: the card may have changed or deleted one.
        rows="$(account_list_rows)"
        bots="$(account_db_query "SELECT COUNT(*) FROM acore_auth.account WHERE username LIKE 'RNDBOT%';")"
        lines=(); ids=()
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            lines+=("$line")
            ids+=("${line%%$'\t'*}")
        done <<< "$rows"
        total=${#lines[@]}

        if [[ "$mode" == "cli" ]]; then
            if (( total == 0 )); then
                info "No accounts yet."
            else
                printf '%s\n' "${lines[@]}" | account_search_print
            fi
            [[ "${bots:-0}" -gt 0 ]] && { echo; info "${bots} Playerbots RNDBOT accounts hidden -- 'account search rnd' lists them."; }
            return 0
        fi

        pages=$(( (total + ACCOUNT_LIST_PAGE - 1) / ACCOUNT_LIST_PAGE ))
        (( pages < 1 )) && pages=1
        (( page >= pages )) && page=$((pages - 1))
        first=$(( page * ACCOUNT_LIST_PAGE ))

        if (( total == 0 )); then
            info "No accounts yet."
        else
            printf '%s\n' "${lines[@]:$first:$ACCOUNT_LIST_PAGE}" | account_search_print $((first + 1))
        fi

        if [[ "${bots:-0}" -gt 0 ]]; then
            echo
            echo -e "  ${DIM}(${bots} Playerbots RNDBOT accounts hidden -- search \"rnd\" to see them)${RESET}"
        fi

        echo
        if (( pages > 1 )); then
            echo "  Page $((page + 1)) of $pages"
            (( page < pages - 1 )) && echo "  n  Next page"
            (( page > 0 ))         && echo "  p  Previous page"
            echo
        fi
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || return 0

        case "$choice" in
            0|"") return 0 ;;
            n|N) (( page < pages - 1 )) && page=$((page + 1)) ;;
            p|P) (( page > 0 )) && page=$((page - 1)) ;;
            *)
                if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= total )); then
                    id="${ids[$((choice - 1))]}"
                    account_detail_menu "$id"
                else
                    error "Invalid selection."
                    sleep 1
                fi
                ;;
        esac

    done
}

cmd_info() {

    header "AzerothCore Account"
    echo "Account Info"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local username="$1"

    if [[ -z "$username" ]]; then
        read -r -p "Username: " username
    fi

    local account
    account="$(account_id "$username")"

    if [[ -z "$account" ]]; then
        error "No account named '$username'."
        pause
        return 1
    fi

    db_table "SELECT id, username, email, online, locked, last_login, last_ip, expansion
              FROM acore_auth.account WHERE id = ${account};"

    echo
    info "GM access (per realm, -1 = all realms):"
    db_table "SELECT RealmID, gmlevel FROM acore_auth.account_access WHERE id = ${account};"

    echo
    local count
    count="$(character_count "$account")"
    info "Characters: ${count:-0}"

    if [[ "${count:-0}" -gt 0 ]]; then
        db_table "SELECT guid, name, race, class, level FROM acore_characters.characters WHERE account = ${account};"
    fi

    pause
}

cmd_delete() {

    header "AzerothCore Account"
    echo "Delete Account"
    echo "────────────────────────────────────────"
    echo

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local username="$1"

    if [[ -z "$username" ]]; then
        read -r -p "Username: " username
    fi

    local account
    account="$(account_id "$username")"

    if [[ -z "$account" ]]; then
        error "No account named '$username'."
        pause
        return 1
    fi

    local count
    count="$(character_count "$account")"

    if [[ "${count:-0}" -gt 0 ]]; then

        error "${username^^} still has ${count} character(s) -- refusing to delete."
        info "Deleting the account directly would orphan those characters"
        info "(mail, guild membership, etc. would be left behind too)."
        info "Delete the characters first (in-game, or via the worldserver"
        info "console: '.character erase <name>' or 'character erase <name>'"
        info "from the account management console commands), then retry."
        pause
        return 1

    fi

    echo
    warning "This will permanently delete account '${username^^}' (id $account)."
    echo

    if ! confirm "Continue?"; then
        return
    fi

    if db_exec "DELETE FROM acore_auth.account_access WHERE id = ${account};
                DELETE FROM acore_auth.account WHERE id = ${account};"; then

        success "Account '${username^^}' deleted."

    else
        error "Failed to delete account."
    fi

    pause
}

# ============================================================
# Interactive menu
# ============================================================

account_menu() {

    # Read the DB password once here: the queries run in $(...) and
    # couldn't keep it themselves.
    db_password || true

    while true; do

        header "AzerothCore Account"

        echo "  1  Create account"
        echo "  2  List accounts"
        echo
        echo "  3  Search account"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) cmd_create ;;
            2) cmd_list ;;
            3) cmd_search ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

account_usage() {
    echo "Usage: $(basename "$0") account [create|list|search|info|rename|setgm|setpass|delete] [args]"
    echo
    echo "  (no argument)          interactive menu"
    echo "  create <user> [pass]   create an account (prompts for password if omitted)"
    echo "  list                   list the accounts (Playerbots' RNDBOT ones hidden)"
    echo "  search <text>          list the accounts whose name contains <text>"
    echo "  info <user>            show one account's details + characters"
    echo "  rename <user> <new> [pass]"
    echo "                         change the username (the password is set again)"
    echo "  setgm <user> <0-4>     set GM level (all realms)"
    echo "  setpass <user> [pass]  change an account's password"
    echo "  delete <user>          delete an account (refused if it has characters)"
}

# ============================================================
# Entry point
# ============================================================

account_dispatch() {

    [[ "${1:-menu}" == "menu" ]] || db_password || true   # see account_menu

    case "${1:-menu}" in
        menu)     account_menu ;;
        create)   cmd_create "$2" "$3" ;;
        list)     cmd_list cli ;;
        search)   cmd_search "$2" ;;
        info)     cmd_info "$2" ;;
        rename)   cmd_rename "$2" "$3" "$4" ;;
        setgm)    cmd_setgm "$2" "$3" ;;
        setpass)  cmd_setpass "$2" "$3" ;;
        delete)   cmd_delete "$2" ;;
        -h|--help) account_usage ;;
        *)
            error "Unknown command: $1"
            echo
            account_usage
            exit 1
            ;;
    esac
}

# ============================================================
# SECTION: network
# ============================================================

# ============================================================
# Network section
#
# Views and changes the
# realmlist's public address and/or local address (the IPs
# players connect to and that the auth server hands out).
#
# Usage:
#   ./azerothcore-manager.sh network          interactive menu
#   ./azerothcore-manager.sh network show     show current realmlist entries
#   ./azerothcore-manager.sh network set      change address / localAddress
# ============================================================
















# ============================================================
# Core / Docker / DB helpers
# ============================================================











show_realmlist() {

    local password="$1"

    compose exec -T \
        ac-database \
        mysql \
        -uroot \
        -p"$password" \
        -t \
        -e "SELECT id, name, address, localAddress, port FROM acore_auth.realmlist;" \
        2>/dev/null
}

# ============================================================
# Address detection (for the realmlist pickers)
# ============================================================

network_tailscale_lines() {
    # Prints "ip|Tailscale (host)" when Tailscale is up.
    local ip="" host=""
    if command -v tailscale >/dev/null 2>&1; then
        ip="$(timeout 5 tailscale ip -4 2>/dev/null | head -n 1)"
        host="$(timeout 5 tailscale status 2>/dev/null | awk -v ip="$ip" '$1 == ip { print $2; exit }')"
    fi
    if [[ -z "$ip" ]]; then
        ip="$(ip -o -4 addr show dev tailscale0 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4; exit }')"
    fi
    [[ -n "$ip" ]] && echo "$ip|Tailscale${host:+ ($host)}"
}

network_lan_lines() {
    # Prints "ip|LAN (interface)" for each real network interface
    # (no Docker bridges, VPNs or loopback).
    command -v ip >/dev/null 2>&1 || return 0
    ip -o -4 addr show scope global 2>/dev/null | awk '
        $2 ~ /^(lo|docker[0-9]*|br-|veth|virbr|tailscale|tun|wg|cni|flannel|podman)/ { next }
        { sub(/\/.*/, "", $4); print $4 "|LAN (" $2 ")" }'
}

network_internet_line() {
    # Prints the router's public (Internet) IP, asked to api.ipify.org
    # only when chosen. Nothing if it can't be reached.
    local ip
    command -v curl >/dev/null 2>&1 || return 0
    ip="$(curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null)"
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && echo "$ip"
}

NETWORK_PICKED=""

network_pick_address() {

    # $1 = public / local, $2 = current value. Sets NETWORK_PICKED;
    # returns 1 to keep the current one.

    local kind="$1" current="$2" choice line ip label i
    local -a lines=()

    NETWORK_PICKED=""

    if [[ "$kind" == "public" ]]; then
        echo "Change the public address (players connecting from outside)"
        mapfile -t lines < <(network_tailscale_lines; network_lan_lines)
        lines+=("127.0.0.1|Localhost (default)")
    else
        echo "Change the local address (players on your LAN)"
        mapfile -t lines < <(network_lan_lines; network_tailscale_lines)
        lines+=("127.0.0.1|Localhost (default)")
    fi

    echo "  Current: ${current:-?}"
    echo

    i=1
    for line in "${lines[@]}"; do
        IFS="|" read -r ip label <<< "$line"
        printf "  %-2s %-17s %s\n" "$i" "$ip" "$label"
        i=$((i + 1))
    done
    [[ ${#lines[@]} -gt 0 ]] && echo
    local internet_opt=0
    if [[ "$kind" == "public" ]]; then
        internet_opt="$i"
        echo "  $i  Internet IP         (your router's public IP -- see the warning)"
        i=$((i + 1))
    fi
    echo "  $i  Type another address"
    echo
    echo "  0  Keep current"
    echo

    read -r -p "Select: " choice || return 1

    if [[ "$internet_opt" != "0" && "$choice" == "$internet_opt" ]]; then
        info "Asking api.ipify.org for your public IP..."
        ip="$(network_internet_line)"
        if [[ -z "$ip" ]]; then
            error "Could not get the public IP (no Internet or curl missing)."
            return 1
        fi
        echo
        warning "DANGER: the server would be reachable by anyone on the Internet."
        echo "  - You have to open ports 3724 and 8085 on your router."
        echo "  - Anyone can find it and try to log in: every account (above all"
        echo "    GM ones) needs a strong password."
        echo "  - Bugs in the server could be exploited from outside."
        echo "  - It won't work if your provider uses CG-NAT."
        echo "  - For a private server, Tailscale is safer and opens nothing."
        echo
        confirm "Use the Internet IP $ip anyway?" || return 1
        NETWORK_PICKED="$ip"
        return 0
    fi

    if [[ "$choice" == "0" || -z "$choice" ]]; then
        return 1
    fi

    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#lines[@]} )); then
        IFS="|" read -r ip _ <<< "${lines[$((choice - 1))]}"
        NETWORK_PICKED="$ip"
        return 0
    fi

    if [[ "$choice" != "$i" ]]; then
        error "Invalid selection. Keeping the current address."
        return 1
    fi

    read -r -p "New $kind address: " ip
    ip="$(sql_clean "$ip")"
    [[ -z "$ip" ]] && return 1

    if ! [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        warning "'$ip' doesn't look like a plain IPv4 address."
        confirm "Use it anyway?" || return 1
    fi

    NETWORK_PICKED="$ip"
    return 0
}

# ============================================================
# Commands
# ============================================================

cmd_show() {

    header "AzerothCore Network"

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local password
    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        error "Could not read the database password."
        pause
        return 1
    fi

    info "Current realmlist entries:"
    echo

    show_realmlist "$password"

    pause
}

cmd_set() {

    header "AzerothCore Network"

    check_core || { pause; return 1; }
    check_docker || { pause; return 1; }
    check_database_running || { pause; return 1; }

    local password
    password="$(get_db_password)"

    if [[ -z "$password" ]]; then
        error "Could not read the database password."
        pause
        return 1
    fi

    info "Current realmlist entries:"
    echo

    show_realmlist "$password"

    echo

    # --------------------------------------------------------
    # Ask about each field independently -- only change what's asked for.
    # --------------------------------------------------------

    local new_address="" new_local_address="" cur_address cur_local

    cur_address="$(compose exec -T ac-database mysql -uroot -p"$password" -N -B \
        -e "SELECT address FROM acore_auth.realmlist ORDER BY id LIMIT 1;" 2>/dev/null)"
    cur_local="$(compose exec -T ac-database mysql -uroot -p"$password" -N -B \
        -e "SELECT localAddress FROM acore_auth.realmlist ORDER BY id LIMIT 1;" 2>/dev/null)"

    # The AutoSleep proxy (socat) relays every player, so the
    # authserver sees the proxy, not the player, and can't tell LAN
    # players apart: they get the public address too.
    if systemctl is-enabled --quiet "$PROXY_SERVICE_NAME" 2>/dev/null; then
        warning "AutoSleep is on: its instant-wake proxy hides where players connect"
        warning "from, so every player is sent to the public address (the local one"
        warning "isn't used). Pick a public address all your players can reach."
        echo
    fi

    network_pick_address public "$cur_address" && new_address="$NETWORK_PICKED"

    echo

    network_pick_address local "$cur_local" && new_local_address="$NETWORK_PICKED"

    if [[ -z "$new_address" ]] && [[ -z "$new_local_address" ]]; then
        echo
        warning "Nothing to change."
        pause
        return
    fi

    # --------------------------------------------------------
    # Build and run the UPDATE with only the chosen fields.
    # --------------------------------------------------------

    local set_clause=""

    [[ -n "$new_address" ]] && set_clause="address='${new_address}'"

    if [[ -n "$new_local_address" ]]; then
        [[ -n "$set_clause" ]] && set_clause="${set_clause}, "
        set_clause="${set_clause}localAddress='${new_local_address}'"
    fi

    echo
    confirm "Apply: UPDATE realmlist SET $set_clause (for every realm)?" || {
        pause
        return
    }

    if compose exec -T \
        ac-database \
        mysql \
        -uroot \
        -p"$password" \
        -e "UPDATE acore_auth.realmlist SET $set_clause;" \
        2>/dev/null; then

        success "realmlist updated."
        info "authserver refreshes the realmlist from the database periodically --"
        info "no restart needed, it should take effect within moments."

        echo
        info "Update the client realmlist.wtf (WoW Client/Data/<locale>/realmlist.wtf):"
        echo

        local pub="${new_address:-$cur_address}" lan="${new_local_address:-$cur_local}"

        if [[ -n "$lan" && "$lan" != "$pub" ]]; then
            if [[ "$lan" == "127.0.0.1" ]]; then
                echo "    On this computer:  set realmlist $lan"
            else
                echo "    From your LAN:     set realmlist $lan"
            fi
            echo "    From outside:      set realmlist $pub"
        else
            echo "    set realmlist ${pub:-$lan}"
        fi

    else

        error "Failed to update realmlist."

    fi

    pause
}

# ============================================================
# Interactive menu
# ============================================================

network_menu() {

    while true; do

        header "AzerothCore Network"

        echo "  1  Show realmlist"
        echo
        echo "  2  Change address / localAddress"
        echo
        echo "  0  Back"
        echo

        read -r -p "Select: " choice || exit 0

        case "$choice" in
            1) cmd_show ;;
            2) cmd_set ;;
            0) return ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

network_usage() {
    echo "Usage: $(basename "$0") network [show|set]"
    echo
    echo "  (no argument)  interactive menu"
    echo "  show           show current realmlist entries"
    echo "  set            change address and/or localAddress"
}

# ============================================================
# Entry point
# ============================================================

network_dispatch() {

    case "${1:-menu}" in
        menu) network_menu ;;
        show) cmd_show ;;
        set)  cmd_set ;;
        -h|--help) network_usage ;;
        *)
            error "Unknown command: $1"
            echo
            network_usage
            exit 1
            ;;
    esac
}


# ============================================================
# Unified top-level menu and CLI entry point
# ============================================================

# ============================================================
# Script self-update
#
# The script updates itself from its GitHub repository (branch
# main), only when asked: first step of Setup > Update. Unattended
# runs (systemd services/timers, "backup
# run --quiet") never check or update.
#
# - If the script's folder is a git clone of the repository, it's
#   updated with git (fast-forward only; refused on local changes).
# - Otherwise the repository is kept in a small hidden cache
#   ($SELF_UPDATE_CACHE). The new version is written to a temp file
#   next to the script, checked (complete, bash -n), the old one is
#   kept as .bak, and the new one swapped in with a single mv -- a
#   running copy keeps reading the old file.
# - Then AutoSleep's services are restarted (they run the script)
#   and the script re-opens itself.
# - No connection to GitHub: it says so and carries on.
# ============================================================

SELF_UPDATE_REPO="https://github.com/miqcasrag/azerothcore-manager.git"
SELF_UPDATE_BRANCH="main"
SELF_UPDATE_FILE="azerothcore-manager.sh"      # its name in the repository
SELF_UPDATE_CACHE="$SCRIPT_DIR/.ac-update.git"
SELF_UPDATE_TIMEOUT=60
UPDATE_CHECK_TIMEOUT=180      # background check, per repository
UPDATE_FETCH_TIMEOUT=300      # Setup > Update, per repository

SELF_UPDATE_COMMITS=()
SELF_UPDATE_KNOWN=1

update_git() {
    # $1 = timeout in seconds, then git's arguments, for anything that
    # goes to GitHub (script, core, modules). Never prompts
    # (a missing/private repository fails instead of asking for a
    # password) and never waits longer than the timeout.
    local secs="$1"
    shift
    GIT_TERMINAL_PROMPT=0 timeout "$secs" git "$@" < /dev/null
}

self_update_is_clone() {
    # The script's own folder is a git clone of the repository.
    local dir url
    dir="$(dirname -- "$SCRIPT_PATH")"
    [[ -d "$dir/.git" ]] || return 1
    url="$(git -C "$dir" remote get-url origin 2>/dev/null)" || return 1
    [[ "$url" == *miqcasrag/azerothcore-manager* ]] || return 1
    git -C "$dir" ls-files --error-unmatch -- "$(basename -- "$SCRIPT_PATH")" > /dev/null 2>&1
}

self_update_gitdir() {
    # Prints the git option that points at the repository to read:
    # the script's own clone, or the hidden cache.
    if self_update_is_clone; then
        printf '%s\n' "--git-dir=$(dirname -- "$SCRIPT_PATH")/.git"
    else
        printf '%s\n' "--git-dir=$SELF_UPDATE_CACHE"
    fi
}

self_update_fetch() {
    # $1 = timeout in seconds. Brings the latest version from GitHub
    # into origin/main. Returns 1 when it can't be reached.
    local secs="$1" gitdir

    command -v git > /dev/null 2>&1 || return 1

    if ! self_update_is_clone && [[ ! -d "$SELF_UPDATE_CACHE" ]]; then
        git init --quiet --bare "$SELF_UPDATE_CACHE" > /dev/null 2>&1 || return 1
    fi

    gitdir="$(self_update_gitdir)"

    update_git "$secs" "$gitdir" fetch --quiet "$SELF_UPDATE_REPO" \
        "+refs/heads/$SELF_UPDATE_BRANCH:refs/remotes/origin/$SELF_UPDATE_BRANCH" || return 1

    # Run as root: keep the cache owned like the script, so a later
    # run as the normal user can still update it.
    if [[ "$EUID" -eq 0 ]] && [[ -d "$SELF_UPDATE_CACHE" ]]; then
        chown -R --reference="$SCRIPT_PATH" "$SELF_UPDATE_CACHE" 2> /dev/null || true
    fi

    return 0
}

self_update_status() {
    # Compares this copy with origin/main (no network). Fills
    # SELF_UPDATE_COMMITS with the new changes ("abc1234  2026-12-16
    # message") and SELF_UPDATE_KNOWN (0 = this copy doesn't match
    # any published version, e.g. edited by hand).
    # Returns 0 = update available, 1 = up to date, 2 = can't tell.
    local gitdir ref="origin/$SELF_UPDATE_BRANCH" local_blob remote_blob
    local line commit="" base=""

    SELF_UPDATE_COMMITS=()
    SELF_UPDATE_KNOWN=1

    command -v git > /dev/null 2>&1 || return 2

    gitdir="$(self_update_gitdir)"

    git "$gitdir" rev-parse --verify --quiet "$ref" > /dev/null 2>&1 || return 2

    if self_update_is_clone; then

        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log --format='%h  %ad  %s' --date=short "HEAD..$ref" 2>/dev/null | strip_control
        )

        [[ "${#SELF_UPDATE_COMMITS[@]}" -gt 0 ]] && return 0
        return 1
    fi

    remote_blob="$(git "$gitdir" rev-parse --verify --quiet "$ref:$SELF_UPDATE_FILE" 2>/dev/null)" || return 2
    local_blob="$(git hash-object --no-filters -- "$SCRIPT_PATH" 2>/dev/null)" || return 2

    [[ "$local_blob" == "$remote_blob" ]] && return 1

    # Which published version is this copy? Walk the file's history
    # (newest first) for the commit whose version matches it.
    while IFS= read -r line; do
        if [[ "$line" == C\ * ]]; then
            commit="${line#C }"
        elif [[ "$line" == :* ]]; then
            line="${line%%$'\t'*}"
            read -r _ _ _ line _ <<< "$line"
            if [[ "$line" == "$local_blob" ]]; then
                base="$commit"
                break
            fi
        fi
    done < <(git "$gitdir" log --format='C %H' --raw --no-abbrev "$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null)

    if [[ -n "$base" ]]; then
        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log --format='%h  %ad  %s' --date=short "$base..$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null | strip_control
        )
    else
        SELF_UPDATE_KNOWN=0
        mapfile -t SELF_UPDATE_COMMITS < <(
            git "$gitdir" log -n 5 --format='%h  %ad  %s' --date=short "$ref" -- "$SELF_UPDATE_FILE" 2>/dev/null | strip_control
        )
    fi

    return 0
}

self_update_check_file() {
    # $1 = downloaded script: not empty, starts with the shebang, ends
    # with the final "esac" (so it isn't cut short), no syntax errors.
    local f="$1"
    [[ -s "$f" ]] || return 1
    [[ "$(head -n 1 "$f")" == "#!/usr/bin/env bash" ]] || return 1
    [[ "$(grep -v '^[[:space:]]*$' "$f" | tail -n 1)" == "esac" ]] || return 1
    bash -n "$f" 2> /dev/null
}

self_update_apply() {
    # Puts origin/main in place. Returns 1 (nothing changed) on any
    # problem.
    local dir name gitdir tmp new
    dir="$(dirname -- "$SCRIPT_PATH")"
    name="$(basename -- "$SCRIPT_PATH")"
    gitdir="$(self_update_gitdir)"

    if self_update_is_clone; then

        # core.fileMode=false: "chmod +x" after cloning isn't a local
        # change; the executable bit is put back after the update.
        if [[ -n "$(git -C "$dir" -c core.fileMode=false status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
            warning "The script's folder has local changes:"
            echo
            git -C "$dir" -c core.fileMode=false status --short --untracked-files=no
            echo
            error "Script update cancelled to avoid overwriting them."
            return 1
        fi

        if [[ "$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null)" != "$SELF_UPDATE_BRANCH" ]]; then
            error "The script's folder isn't on the $SELF_UPDATE_BRANCH branch -- script update cancelled."
            return 1
        fi

        tmp="$(mktemp)" || return 1
        if ! git "$gitdir" show "origin/$SELF_UPDATE_BRANCH:$name" > "$tmp" 2>/dev/null ||
           ! self_update_check_file "$tmp"; then
            rm -f "$tmp"
            error "The new version didn't pass the checks -- script not changed."
            return 1
        fi
        rm -f "$tmp"

        local was_exec=0
        [[ -x "$SCRIPT_PATH" ]] && was_exec=1

        if ! git -C "$dir" -c core.fileMode=false merge --ff-only --quiet "origin/$SELF_UPDATE_BRANCH"; then
            error "git couldn't update the script (your copy has its own commits?) -- script not changed."
            return 1
        fi

        [[ "$was_exec" -eq 1 ]] && chmod +x "$SCRIPT_PATH" 2> /dev/null

        return 0
    fi

    new="$dir/.$name.new"

    if ! git "$gitdir" show "origin/$SELF_UPDATE_BRANCH:$SELF_UPDATE_FILE" > "$new" 2>/dev/null ||
       ! self_update_check_file "$new"; then
        rm -f "$new"
        error "The new version didn't pass the checks -- script not changed."
        return 1
    fi

    chmod --reference="$SCRIPT_PATH" "$new" 2> /dev/null || chmod 755 "$new"
    if [[ "$EUID" -eq 0 ]]; then
        chown --reference="$SCRIPT_PATH" "$new" 2> /dev/null || true
    fi

    if ! cp -p -- "$SCRIPT_PATH" "$SCRIPT_PATH.bak"; then
        rm -f "$new"
        error "Couldn't save the current version as $name.bak -- script not changed."
        return 1
    fi

    if ! mv -f -- "$new" "$SCRIPT_PATH"; then
        rm -f "$new"
        error "Couldn't replace the script -- script not changed."
        return 1
    fi

    info "Previous version kept as $name.bak"
    return 0
}

self_update_restart_services() {
    # AutoSleep's monitor and proxy run the script all the time:
    # restart them so they use the new version.
    local units=() unit

    for unit in "$SLEEP_SERVICE_NAME" "$PROXY_SERVICE_NAME"; do
        systemctl is-active --quiet "$unit" 2> /dev/null && units+=("$unit")
    done

    [[ "${#units[@]}" -eq 0 ]] && return 0

    echo
    if ensure_sudo_cached "Restarting AutoSleep so it uses the new script" &&
       sudo systemctl restart "${units[@]}"; then
        success "AutoSleep restarted."
    else
        warning "AutoSleep keeps using the old version until it restarts (or the computer reboots)."
    fi
}

self_update_list_all() {
    # "l" at the script's question: every new change.
    local line n="${#SELF_UPDATE_COMMITS[@]}"

    if [[ "$SELF_UPDATE_KNOWN" -eq 0 ]]; then
        echo -e "${BOLD}Script -- latest changes${RESET}"
    elif [[ "$n" -eq 1 ]]; then
        echo -e "${BOLD}Script -- 1 new change${RESET}"
    else
        echo -e "${BOLD}Script -- all $n new changes${RESET}"
    fi
    echo "────────────────────────────────────────"

    for line in "${SELF_UPDATE_COMMITS[@]}"; do
        echo "$line"
    done
    echo
}

self_update_run() {
    # Interactive, first step of update_core (Setup > Update, or the
    # CLI). Returns when there's nothing to do or it was skipped; on
    # success it re-opens the script, which carries on with the
    # update in the new version (see top_menu, setup_menu,
    # update_core).
    local i shown=15 rc=0

    # Only with someone at the keyboard to answer.
    [[ -t 0 ]] || return 1

    if ! command -v git > /dev/null 2>&1; then
        warning "git is not installed -- can't check for script updates."
        return 1
    fi

    info "Checking for script updates..."

    if ! self_update_fetch "$SELF_UPDATE_TIMEOUT" > /dev/null 2>&1; then
        warning "Couldn't check for script updates (no connection to GitHub)."
        return 1
    fi

    self_update_status || rc=$?

    case "$rc" in
        1)
            success "The script is up to date."
            return 0
            ;;
        2)
            warning "Couldn't read the script's latest version."
            return 1
            ;;
    esac

    echo
    info "A new version of the script is available:"
    echo
    for ((i = 0; i < ${#SELF_UPDATE_COMMITS[@]} && i < shown; i++)); do
        echo "    ${SELF_UPDATE_COMMITS[i]}"
    done
    if [[ "${#SELF_UPDATE_COMMITS[@]}" -gt "$shown" ]]; then
        echo "    ... and $(( ${#SELF_UPDATE_COMMITS[@]} - shown )) more"
    fi
    echo

    if [[ "$SELF_UPDATE_KNOWN" -eq 0 ]]; then
        warning "Your copy doesn't match any published version (edited by hand?) -- the latest changes are listed."
        info "It will be kept as $(basename -- "$SCRIPT_PATH").bak."
        echo
    fi

    if ! update_ask "the script now" self_update_list_all; then
        info "Script update skipped."
        return 1
    fi

    echo
    self_update_apply || return 1

    self_update_restart_services

    success "Script updated -- re-opening it..."
    sleep 2

    update_check_cleanup     # exec doesn't run the EXIT trap

    # Through bash, so it works even without the executable bit.
    exec env AC_SELF_UPDATED=1 "${BASH:-bash}" "$SCRIPT_PATH" "${SCRIPT_ARGS[@]}"
}

# ============================================================
# Update check (main and Setup menus) and shared update helpers
#
# Every time the main menu opens, a background job fetches what's
# new for the script, AzerothCore, mod-playerbots and each installed
# module (git fetch only), and ac-ollama's image on Docker Hub
# (digest only): nothing is installed, the server isn't woken up.
# The main and Setup menus show "Updates ● checking..." and redraw
# themselves once when it's done; without a connection the line
# just goes away. Setup > Update then lists the changes and asks
# one by one (AzerothCore and mod-playerbots together).
# ============================================================

UPDATE_CHECK_STATE=""     # "" (not started) / checking / done
UPDATE_CHECK_PID=""
UPDATE_CHECK_DIR=""
UPDATE_SUMMARY=""         # e.g. "script, AzerothCore, 2 modules"
UPDATE_OLLAMA_REMOTE=""   # latest ac-ollama digest seen on Docker Hub

# Automatic commits ("hash  date  subject", lower case): database
# imports and CI. Left out of the short lists, marked in the full one.
UPDATE_AUTO_RE='^[0-9a-f]+  [0-9-]+  (chore\(db\): import pending files|ci[:/( ]|chore\(ci|build\(ci)'

strip_control() {
    # Text from outside (commit messages, release notes) without
    # control characters, so it can't send escape codes to the
    # terminal. Keeps tabs and new lines.
    tr -d '\000-\010\013-\037\177'
}

in_list() {
    # $1 = value, then the list. True when the value is in it.
    local value="$1" item
    shift
    for item in "$@"; do
        [[ "$item" == "$value" ]] && return 0
    done
    return 1
}

join_by() {
    # $1 = separator, then the items.
    local sep="$1" out="" item
    shift
    for item in "$@"; do
        out+="${out:+$sep}$item"
    done
    printf '%s\n' "$out"
}

update_label() {
    [[ "$1" == "core" ]] && echo "AzerothCore" || echo "$1"
}

update_repos() {
    # What can be updated, one per line: name|directory|upstream ref.
    local module name

    [[ -d "$CORE_DIR/.git" ]] || return 0

    echo "core|$CORE_DIR|origin/$CORE_BRANCH"

    [[ -d "$CORE_DIR/modules/mod-playerbots/.git" ]] &&
        echo "mod-playerbots|$CORE_DIR/modules/mod-playerbots|@{u}"

    for module in "${MODULES[@]}"; do
        IFS="|" read -r name _ _ <<< "$module"
        [[ -d "$CORE_DIR/modules/$name/.git" ]] &&
            echo "$name|$CORE_DIR/modules/$name|@{u}"
    done

    return 0
}

update_fetch_repos() {
    # $1 = timeout in seconds. Fetches every repository of
    # update_repos at once (fetch only: the code isn't touched) and
    # prints the names that couldn't be fetched.
    local secs="$1" name dir ref i pids=() names=()

    while IFS="|" read -r name dir ref; do
        if [[ "$name" == "core" ]]; then
            update_git "$secs" -C "$dir" fetch --quiet origin "$CORE_BRANCH" > /dev/null 2>&1 &
        else
            update_git "$secs" -C "$dir" fetch --quiet > /dev/null 2>&1 &
        fi
        pids+=("$!")
        names+=("$name")
    done < <(update_repos)

    for i in "${!pids[@]}"; do
        wait "${pids[i]}" || printf '%s\n' "${names[i]}"
    done
}

update_show_changes() {
    # $1 = title, $2 = repository, $3 = upstream ref. Lists the new
    # commits (newest first, up to 10), leaving out merges and the
    # automatic ones (database imports, CI).
    local title="$1" dir="$2" ref="$3" lines=() i max=10 n

    mapfile -t lines < <(
        git -C "$dir" log --no-merges --format='%h  %ad  %s' --date=short "HEAD..$ref" 2>/dev/null |
            strip_control |
            grep -viE "$UPDATE_AUTO_RE" |
            sed 's/ (#[0-9]*)$//'
    )

    n="${#lines[@]}"

    if [[ "$n" -eq 0 ]]; then
        echo "$title -- maintenance changes only (database imports, CI)"
        return 0
    fi

    if [[ "$n" -eq 1 ]]; then
        echo "$title -- 1 new change:"
    else
        echo "$title -- $n new changes:"
    fi

    for ((i = 0; i < n && i < max; i++)); do
        echo "    ${lines[i]}"
    done

    [[ "$n" -gt "$max" ]] && echo "    ... and $((n - max)) more"

    return 0
}

update_pager() {
    # Shows stdin with less (q goes back), or just prints it.
    if [[ -t 1 ]] && command -v less > /dev/null 2>&1; then
        { cat; echo "(q to go back)"; } | less -R
    else
        cat
    fi
}

update_list_all() {
    # $1 = title, $2 = repository, $3 = upstream ref. Every new commit
    # (no merges), the automatic ones marked.
    local title="$1" dir="$2" ref="$3" line lines=() n

    mapfile -t lines < <(
        git -C "$dir" log --no-merges --format='%h  %ad  %s' --date=short "HEAD..$ref" 2>/dev/null |
            strip_control |
            sed 's/ (#[0-9]*)$//'
    )
    n="${#lines[@]}"

    if [[ "$n" -eq 1 ]]; then
        echo -e "${BOLD}$title -- 1 new change${RESET}"
    else
        echo -e "${BOLD}$title -- all $n new changes${RESET}"
    fi
    echo "────────────────────────────────────────"

    for line in "${lines[@]}"; do
        if [[ "${line,,}" =~ $UPDATE_AUTO_RE ]]; then
            echo -e "$line  ${DIM}(automatic)${RESET}"
        else
            echo "$line"
        fi
    done
    echo
}

update_list_core_pb() {
    # $1 = new core commits, $2 = new mod-playerbots commits.
    [[ "$1" -gt 0 ]] &&
        update_list_all "AzerothCore ($CORE_BRANCH branch)" "$CORE_DIR" "origin/$CORE_BRANCH"
    [[ "$2" -gt 0 ]] &&
        update_list_all "mod-playerbots" "$CORE_DIR/modules/mod-playerbots" "@{u}"
    return 0
}

update_ask() {
    # $1 = what ("Update $1?"), then optionally a command that prints
    # every change: then "l" shows them (and asks again).
    # Returns 0 = yes (Enter too), 1 = no, 2 = no answer (input ended).
    local what="$1" answer prompt
    shift

    if [[ "$#" -gt 0 ]]; then
        prompt="Update $what? [Y/n, l = list all changes] "
    else
        prompt="Update $what? [Y/n] "
    fi

    while true; do
        read -r -p "$prompt" answer || return 2
        if [[ "$#" -gt 0 && "$answer" =~ ^[Ll]$ ]]; then
            local list
            if list="$("$@")"; then
                printf '%s\n' "$list" | update_pager
            else
                printf '%s\n' "$list"     # e.g. "Couldn't get ..."
            fi
            continue
        fi
        [[ -z "$answer" || "$answer" =~ ^[Yy] ]] && return 0
        return 1
    done
}

update_check_collect() {
    # $1 = fetch (go to GitHub first) or local (what's already
    # fetched). Prints name|new commits, "?" when unknown, for the
    # script and update_repos.
    local mode="$1" failed=() name dir ref n rc=0 spid=""

    if [[ "$mode" == "fetch" ]]; then
        self_update_fetch "$SELF_UPDATE_TIMEOUT" > /dev/null 2>&1 &
        spid="$!"
        mapfile -t failed < <(update_fetch_repos "$UPDATE_CHECK_TIMEOUT")
        wait "$spid" || failed+=("script")
    fi

    if in_list "script" "${failed[@]}"; then
        echo "script|?"
    else
        self_update_status > /dev/null 2>&1 || rc=$?
        case "$rc" in
            0) echo "script|${#SELF_UPDATE_COMMITS[@]}" ;;
            1) echo "script|0" ;;
            *) echo "script|?" ;;
        esac
    fi

    while IFS="|" read -r name dir ref; do
        if in_list "$name" "${failed[@]}"; then
            echo "$name|?"
            continue
        fi
        n="$(git -C "$dir" rev-list --count "HEAD..$ref" 2>/dev/null)"
        echo "$name|${n:-?}"
    done < <(update_repos)

    # ac-ollama: name|0 or 1|latest digest on Docker Hub (kept, so
    # "local" can tell without the network).
    if ollama_container_configured; then
        local remote locals
        if [[ "$mode" == "fetch" ]]; then
            remote="$(ollama_remote_digest)"
        else
            remote="$UPDATE_OLLAMA_REMOTE"
        fi
        locals="$(ollama_local_digests)"
        if [[ -z "$remote" || -z "$locals" ]]; then
            echo "$OLLAMA_CONTAINER|?"
        elif grep -qxF "$remote" <<< "$locals"; then
            echo "$OLLAMA_CONTAINER|0|$remote"
        else
            echo "$OLLAMA_CONTAINER|1|$remote"
        fi
    fi
}

update_summary() {
    # $1 = update_check_collect's lines -> "script, AzerothCore,
    # mod-playerbots, 2 modules" (only what has news), or nothing.
    local name n parts=() modules=0 ollama=0

    while IFS="|" read -r name n _; do
        [[ "$n" =~ ^[0-9]+$ ]] && [[ "$n" -gt 0 ]] || continue
        case "$name" in
            script)              parts+=("script") ;;
            core)                parts+=("AzerothCore") ;;
            mod-playerbots)      parts+=("mod-playerbots") ;;
            "$OLLAMA_CONTAINER") ollama=1 ;;
            *)                   modules=$((modules + 1)) ;;
        esac
    done <<< "$1"

    if [[ "$modules" -eq 1 ]]; then
        parts+=("1 module")
    elif [[ "$modules" -gt 1 ]]; then
        parts+=("$modules modules")
    fi

    [[ "$ollama" -eq 1 ]] && parts+=("$OLLAMA_CONTAINER")

    [[ "${#parts[@]}" -gt 0 ]] && join_by ", " "${parts[@]}"
    return 0
}

update_check_start() {
    # Main menu, interactive only: start the background check.
    [[ -t 0 && -t 1 ]] || return 0
    command -v git > /dev/null 2>&1 || return 0

    # Run with sudo on a normal user's install: don't check, git would
    # leave root-owned files in their folders.
    if [[ "$EUID" -eq 0 ]] && [[ "$(stat -c %u "$SCRIPT_PATH" 2>/dev/null)" != "0" ]]; then
        return 0
    fi

    UPDATE_CHECK_DIR="$(mktemp -d 2> /dev/null)" || return 0
    trap 'update_check_cleanup' EXIT

    (
        update_check_collect fetch > "$UPDATE_CHECK_DIR/result.tmp" 2> /dev/null
        mv -f "$UPDATE_CHECK_DIR/result.tmp" "$UPDATE_CHECK_DIR/result" 2> /dev/null
    ) < /dev/null > /dev/null 2>&1 &

    UPDATE_CHECK_PID="$!"
    UPDATE_CHECK_STATE="checking"
}

update_check_cleanup() {
    # Leaving (or re-opening the script): drop the check's temp folder.
    [[ -n "$UPDATE_CHECK_DIR" ]] && rm -rf "$UPDATE_CHECK_DIR"
    UPDATE_CHECK_DIR=""
}

update_check_poll() {
    # True (once) when the background check has just finished: its
    # result is now in UPDATE_SUMMARY.
    [[ "$UPDATE_CHECK_STATE" == "checking" ]] || return 1

    if [[ -f "$UPDATE_CHECK_DIR/result" ]]; then
        UPDATE_SUMMARY="$(update_summary "$(cat "$UPDATE_CHECK_DIR/result" 2> /dev/null)")"
        UPDATE_OLLAMA_REMOTE="$(sed -n "s/^$OLLAMA_CONTAINER|[0-9]*|//p" "$UPDATE_CHECK_DIR/result" 2> /dev/null)"
    elif kill -0 "$UPDATE_CHECK_PID" 2> /dev/null; then
        return 1
    else
        UPDATE_SUMMARY=""      # ended without a result
    fi

    update_check_cleanup
    UPDATE_CHECK_STATE="done"
    return 0
}

update_check_wait() {
    # Before anything that uses git on the same repositories (update,
    # module install/remove, uninstall): let the background check end.
    [[ "$UPDATE_CHECK_STATE" == "checking" ]] || return 0
    kill -0 "$UPDATE_CHECK_PID" 2> /dev/null || return 0

    info "Waiting for the update check to finish..."
    while kill -0 "$UPDATE_CHECK_PID" 2> /dev/null; do
        sleep 0.2
    done
}

menu_read() {
    # Reads the menu choice into MENU_CHOICE. While the update check
    # runs, waits in 1-second steps and returns 2 when it has just
    # finished (redraw; anything typed is kept). 1 = input ended.
    local rc

    MENU_CHOICE=""

    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        printf 'Select: '
        while true; do
            read -r -t 1 MENU_CHOICE
            rc=$?
            [[ "$rc" -eq 0 ]] && return 0
            [[ "$rc" -gt 128 ]] || return 1
            update_check_poll && return 2
        done
    fi

    read -r -p "Select: " MENU_CHOICE || return 1
}

update_status_line() {
    # The "Updates" line of the main and Setup menus. $1 = label
    # padded to the menu's width, $2 = 1 to say "all up to date".
    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        echo -e "$1${DIM}● checking...${RESET}"
    elif [[ -n "$UPDATE_SUMMARY" ]]; then
        echo -e "$1${YELLOW}● $UPDATE_SUMMARY${RESET}"
    elif [[ "${2:-0}" -eq 1 ]]; then
        echo -e "$1${GREEN}● all up to date${RESET}"
    fi
    return 0
}

update_check_refresh() {
    # Back in the main menu after something that may have updated:
    # work the line out again from what's already fetched (no
    # network). A check still running brings its own result.
    command -v git > /dev/null 2>&1 || return 0

    if [[ "$UPDATE_CHECK_STATE" == "checking" ]]; then
        kill -0 "$UPDATE_CHECK_PID" 2> /dev/null && return 0
        update_check_cleanup
    fi

    UPDATE_CHECK_STATE="done"
    UPDATE_SUMMARY="$(update_summary "$(update_check_collect local)")"
}

top_menu() {

    local choice rc

    # Re-opened after the script updated itself during Setup > Update:
    # carry on there. Otherwise start the background update check.
    if [[ -n "${AC_SELF_UPDATED:-}" ]]; then
        setup_menu
        update_check_refresh
    else
        update_check_start
    fi

    while true; do

        update_check_poll

        header "AzerothCore Manager"

        print_server_status

        update_status_line "Updates     "

        echo
        echo "  1  Server"
        echo "  2  Modules"
        echo
        echo "  3  AutoSleep"
        echo "  4  AutoBackup"
        echo
        echo "  5  Account"
        echo "  6  Network"
        echo
        echo "  7  Setup"
        echo
        echo "  0  Exit"
        echo

        menu_read
        rc=$?
        [[ "$rc" -eq 1 ]] && exit 0
        [[ "$rc" -eq 2 ]] && continue
        choice="$MENU_CHOICE"

        case "$choice" in
            1) main_menu ;;
            2)
                modules_menu
                update_check_refresh
                ;;
            3) sleep_menu ;;
            4) backup_menu ;;
            5) account_menu ;;
            6) network_menu ;;
            7)
                setup_menu
                update_check_refresh
                ;;
            0)
                clear_screen
                exit 0
                ;;
            *)
                error "Invalid selection."
                sleep 1
                ;;
        esac

    done
}

top_usage() {
    echo "Usage: $(basename "$0") [server|modules|sleep|backup|account|network|setup] [args...]"
    echo
    echo "  (no argument)  interactive top-level menu (pick a section)"
    echo
    echo "  server  [args...]   start/stop/restart/status/logs, backup/restore, configure"
    echo "  modules [args...]   optional module management + Playerbots/AH Bot config"
    echo "  sleep   [args...]   idle-pause monitor + instant-wake proxy"
    echo "  backup  [args...]   scheduled automatic backups + rclone remote copy"
    echo "  account [args...]   account creation, GM levels"
    echo "  network [args...]   realmlist address configuration"
    echo "  setup   [args...]   install/update/rebuild/uninstall AzerothCore"
    echo
    echo "Each section takes its own subcommands -- e.g.:"
    echo "  $(basename "$0") sleep enable"
    echo "  $(basename "$0") backup run --quiet"
    echo "  $(basename "$0") account create Someone"
    echo "  $(basename "$0") network show"
    echo
    echo "Run '$(basename "$0") <section> --help' for that section's own commands."
}

case "${1:-}" in

    server)
        shift
        manager_dispatch "$@"
        ;;

    modules)
        shift
        modules_dispatch "$@"
        ;;

    sleep)
        shift
        sleep_dispatch "$@"
        ;;

    backup)
        shift
        backup_dispatch "$@"
        ;;

    account)
        shift
        account_dispatch "$@"
        ;;

    network)
        shift
        network_dispatch "$@"
        ;;

    setup)
        shift
        setup_dispatch "$@"
        ;;

    -h|--help)
        top_usage
        ;;

    "")
        top_menu
        ;;

    *)
        error "Unknown section: $1"
        echo
        top_usage
        exit 1
        ;;

esac
