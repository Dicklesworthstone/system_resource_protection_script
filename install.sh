#!/usr/bin/env bash
set -euo pipefail

# ============================================================
#  System Resource Protection Script (SRPS)
#  - Ananicy-cpp + curated rules
#  - Sysctl kernel tweaks
#  - WSL2 / systemd limits (when applicable)
#  - Monitoring + helper utilities
#  - Install / uninstall friendly
# ============================================================

# --------------- Colors & Formatting -------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m'
BOLD='\033[1m'

TOTAL_STEPS=5

# Config defaults (can be overridden by srps.conf or env)
ENABLE_ANANICY=${ENABLE_ANANICY:-1}
ENABLE_SYSCTL=${ENABLE_SYSCTL:-1}
ENABLE_WSL_LIMITS=${ENABLE_WSL_LIMITS:-1}
ENABLE_TOOLS=${ENABLE_TOOLS:-1}
ENABLE_SHELL_ALIASES=${ENABLE_SHELL_ALIASES:-1}
ENABLE_SAMPLER=${ENABLE_SAMPLER:-1}
ENABLE_HTML_REPORT=${ENABLE_HTML_REPORT:-1}
ENABLE_RULE_PULL=${ENABLE_RULE_PULL:-1}
ENABLE_DIAGNOSTICS=${ENABLE_DIAGNOSTICS:-1}
# DRY_RUN honours an inherited value (README documents `DRY_RUN=1` as a
# plan-only entry point equivalent to --plan). Normalise the common truthy
# spellings to 1 so `DRY_RUN=true` can never fall through to a real install;
# `--plan` / `--install` flags still override this during parse_args.
case "${DRY_RUN:-0}" in
    1|true|TRUE|True|yes|YES|Yes|on|ON|On) DRY_RUN=1 ;;
    *) DRY_RUN=0 ;;
esac
CONFIG_FILE="${SRPS_CONFIG_FILE:-./srps.conf}"

HAS_SYSTEMD=0
# ananicy-cpp's automatic-restart count ("NRestarts=N") as of the last stable
# observation, and as of startup verification (see srps_start_ananicy_service).
SRPS_SERVICE_NRESTARTS=""
SRPS_STARTUP_NRESTARTS=""
# Interprocess lock file created by ananicy-cpp (overridable for sandbox tests).
SRPS_ANANICY_MUTEX="${SRPS_ANANICY_MUTEX:-/dev/shm/AnanicyCppMutex}"
IS_WSL=0
HAS_APT=0
APT_UPDATED=0
SHELL_RC=""
ACTION="install"
FORCE="no"
ON_BATTERY=-1
INSTALL_STARTED_EPOCH="${INSTALL_STARTED_EPOCH:-$(date +%s)}"

# --------------- Logging Helpers -----------------------------
print_step() {
    echo -e "\n${BLUE}${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo -e "➤ $1"
    echo -e "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}

print_success() {
    echo -e "${GREEN}✓${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}⚠${NC} $1"
}

print_error() {
    echo -e "${RED}✗${NC} $1"
}

print_info() {
    echo -e "${CYAN}ℹ${NC} $1"
}

die() {
    print_error "$1"
    exit 1
}

usage() {
    cat <<'EOF'
System Resource Protection Script (SRPS)

Usage:
  bash install.sh [ACTION] [OPTIONS]

Actions (mutually exclusive; default is --install):
  --install        Perform installation (default)
  --plan           Dry-run only: show what would change, make no modifications
  --uninstall      Revert SRPS configuration and restore backups where possible

Options:
  -y, --yes        Non-interactive uninstall (assume "yes")
  -c, --config PATH
                   Override path to srps.conf
  -h, --help       Show this help and exit

You can also use ENABLE_* and SRPS_* environment variables to tweak behaviour.
EOF
}

print_banner() {
    local mode="$1"
    local label

    case "$mode" in
        install)
            if [ "${DRY_RUN:-0}" -eq 1 ]; then
                label="PLAN"
            else
                label="INSTALL"
            fi
            ;;
        uninstall)
            label="UNINSTALL"
            ;;
        *)
            label="$mode"
            ;;
    esac

    if [ -t 1 ]; then
        clear
    fi

    echo -e "${MAGENTA}${BOLD}"
    echo "╔════════════════════════════════════════════════════════════╗"
    echo "║   SYSTEM RESOURCE PROTECTION SCRIPT (SRPS)                 ║"
    printf "║   %-56s ║\n" "Mode: $label"
    echo "╚════════════════════════════════════════════════════════════╝"
    echo -e "${NC}"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --plan)
                ACTION="plan"
                DRY_RUN=1
                ;;
            --install)
                ACTION="install"
                DRY_RUN=0
                ;;
            --uninstall|--remove)
                ACTION="uninstall"
                ;;
            -y|--yes)
                FORCE="yes"
                ;;
            -c|--config)
                if [ "$#" -lt 2 ]; then
                    die "--config requires a path argument"
                fi
                shift
                CONFIG_FILE="$1"
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1 (see --help)"
                ;;
        esac
        shift
    done
}

# --------------- System Detection ----------------------------
detect_system() {
    if [ "$EUID" -eq 0 ]; then
        die "Don't run this script as root. Run as a regular user with sudo."
    fi

    if ! command -v sudo >/dev/null 2>&1; then
        die "sudo is required. Please install/configure sudo for your user."
    fi

    print_info "Validating sudo credentials..."
    if sudo -n true 2>/dev/null; then
        print_info "sudo: passwordless access confirmed"
    else
        print_info "sudo: password required, validating credentials..."
        if ! sudo -v; then
            die "Failed to validate sudo privileges."
        fi
    fi

    if command -v apt-get >/dev/null 2>&1; then
        HAS_APT=1
    else
        die "This script currently supports only apt-based systems (Debian/Ubuntu/WSL)."
    fi

    if pidof systemd >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        HAS_SYSTEMD=1
    fi

    if grep -qi microsoft /proc/version 2>/dev/null; then
        IS_WSL=1
    fi
}

detect_power_profile() {
    if command -v on_ac_power >/dev/null 2>&1; then
        if on_ac_power; then
            ON_BATTERY=0
        else
            ON_BATTERY=1
        fi
    elif command -v upower >/dev/null 2>&1; then
        local battery
        battery=$(upower -e 2>/dev/null | grep BAT | head -n1 || true)
        if [ -n "$battery" ]; then
            if upower -i "$battery" 2>/dev/null | grep -qi "state:.*discharging"; then
                ON_BATTERY=1
            else
                ON_BATTERY=0
            fi
        fi
    fi
}

load_config() {
    local file="$CONFIG_FILE"
    if [ -f "$file" ]; then
        print_info "Loading configuration from $file"
        # shellcheck disable=SC1090
        . "$file"
    elif [ -f /etc/system-resource-protection.conf ]; then
        file=/etc/system-resource-protection.conf
        print_info "Loading configuration from $file"
        # shellcheck disable=SC1090
        . "$file"
    fi
}

maybe_dry_run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        print_info "[plan mode] $1"
        return 0
    fi
    return 1
}

retry_cmd() {
    local attempts=${2:-3}
    local delay=2
    local i
    for i in $(seq 1 "$attempts"); do
        : "$i"
        if eval "$1"; then
            return 0
        fi
        sleep "$delay"
        delay=$((delay * 2))
    done
    return 1
}

git_clone_retry() {
    local url="$1" dest="$2"
    retry_cmd "git clone -q --depth 1 $url $dest" 3
}

apt_install() {
    if [ "$HAS_APT" -ne 1 ]; then
        die "apt is not available but was expected."
    fi

    if [ "$APT_UPDATED" -eq 0 ]; then
        if maybe_dry_run "Would run: sudo apt-get update"; then
            :
        else
            print_info "Updating package index (apt-get update)..."
            sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
        fi
        APT_UPDATED=1
    fi

    print_info "Installing packages: $*"
    if maybe_dry_run "Would install: $*"; then
        return
    fi
    local quoted_pkgs
    quoted_pkgs=$(printf " %q" "$@")
    retry_cmd "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq${quoted_pkgs} >/dev/null" 3 || die "apt-get install failed for: $*"
}

# --------------- Step 1: Install Ananicy-cpp -----------------
# Print the path of an installed ananicy-cpp binary, or fail if none exists.
#
# `command -v` alone is not enough: CMake's default prefix puts the binary in
# /usr/local/bin, and supervised or sanitized callers (ACFS runs verified
# installers with PATH=/usr/sbin:/usr/bin:/sbin:/bin) do not have that on
# PATH. Under such a caller the "already installed" short-circuit never fires,
# every run rebuilds from source, and the post-install check then reports a
# failed install even though `sudo make install` succeeded. Probe the
# well-known install prefixes explicitly after PATH so both checks see the
# binary regardless of the caller's PATH.
ananicy_cpp_bin() {
    local candidate
    if candidate="$(command -v ananicy-cpp 2>/dev/null)" && [ -n "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    for candidate in /usr/local/bin/ananicy-cpp /usr/local/sbin/ananicy-cpp \
                     /usr/bin/ananicy-cpp /usr/sbin/ananicy-cpp; do
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

ananicy_cpp_installed() {
    local bin output
    bin="$(ananicy_cpp_bin)" || return 1
    # --version never starts the daemon; bound the probe if the binary is broken.
    if ! output="$(timeout -k 2 10 "$bin" --version 2>&1)"; then
        print_warning "ananicy-cpp cannot load/run ($bin): $output" >&2
        return 1
    fi
}

# Require the same running process throughout a bounded observation window.
# A Type=simple start can succeed before the dynamic loader fails.
srps_service_stable() {
    local snapshot previous="" i
    for ((i=0; i<6; i++)); do
        snapshot="$(systemctl show ananicy-cpp --property=ActiveState,SubState,NRestarts,ExecMainStartTimestampMonotonic,ExecMainStatus 2>/dev/null)" || return 1
        if ! grep -qx 'ActiveState=active' <<< "$snapshot" ||
           ! grep -qx 'SubState=running' <<< "$snapshot" ||
           ! grep -qx 'ExecMainStatus=0' <<< "$snapshot" ||
           ! grep -qE '^NRestarts=[0-9]+$' <<< "$snapshot" ||
           ! grep -qE '^ExecMainStartTimestampMonotonic=[1-9][0-9]*$' <<< "$snapshot"; then
            print_warning "ananicy-cpp startup failed: $snapshot" >&2
            return 1
        fi
        if [ -n "$previous" ] && [ "$previous" != "$snapshot" ]; then
            print_warning "ananicy-cpp restarted during startup verification: $snapshot" >&2
            return 1
        fi
        previous="$snapshot"
        [ "$i" -eq 5 ] || sleep 2
    done
    SRPS_SERVICE_NRESTARTS="$(grep -E '^NRestarts=' <<< "$previous")"
}

# Return 0 if an ananicy-cpp process is running, 1 if confirmed not running,
# and 2 if process lookup is unavailable or errors (fail safe; never guess).
srps_ananicy_process_running() {
    local rc=0
    if command -v pgrep >/dev/null 2>&1; then
        sudo pgrep -x ananicy-cpp >/dev/null 2>&1 || rc=$?
    elif command -v pidof >/dev/null 2>&1; then
        sudo pidof ananicy-cpp >/dev/null 2>&1 || rc=$?
    else
        return 2
    fi
    if [ "$rc" -eq 0 ]; then
        return 0
    elif [ "$rc" -eq 1 ]; then
        return 1
    fi
    return 2
}

# Remove an orphaned ananicy-cpp interprocess mutex when no ananicy-cpp process
# exists. Refuse symlinks/non-regular paths in /dev/shm and fail safe when
# process presence cannot be confirmed.
srps_clear_stale_ananicy_mutex() {
    local mutex="${SRPS_ANANICY_MUTEX:-/dev/shm/AnanicyCppMutex}"
    if sudo test -L "$mutex" 2>/dev/null; then
        print_warning "Refusing to remove non-regular ananicy-cpp mutex path: $mutex" >&2
        return 0
    fi
    if ! sudo test -e "$mutex" 2>/dev/null; then
        return 0
    fi
    if ! sudo test -f "$mutex" 2>/dev/null; then
        print_warning "Refusing to remove non-regular ananicy-cpp mutex path: $mutex" >&2
        return 0
    fi
    local proc_rc=0
    srps_ananicy_process_running || proc_rc=$?
    if [ "$proc_rc" -eq 0 ]; then
        return 0
    elif [ "$proc_rc" -ne 1 ]; then
        print_warning "Cannot verify whether ananicy-cpp is running; leaving $mutex in place" >&2
        return 0
    fi
    print_info "Removing stale ananicy-cpp mutex ($mutex); no ananicy-cpp process is running."
    sudo rm -f -- "$mutex" >/dev/null 2>&1 || true
}

# Stop any running instance, clear failure/start-limit state and any orphaned
# mutex left by a killed instance, enable the unit without starting a throwaway
# process, then start once and require it to stay up; exits on failure.
#
# Why not `enable --now` followed immediately by `restart`: a SIGTERM landing
# while the first instance is still starting can leave /dev/shm/AnanicyCppMutex
# behind, causing every subsequent start to exit 1 with
# "Ananicy Cpp is already running!" (#11). One stop + one start still reloads
# updated rules and a rebuilt binary. The restart count observed here lets the
# final summary catch a crash-restart that happens after this window.
srps_start_ananicy_service() {
    sudo systemctl stop ananicy-cpp >/dev/null 2>&1 || true
    sudo systemctl reset-failed ananicy-cpp >/dev/null 2>&1 || true
    srps_clear_stale_ananicy_mutex
    if ! sudo systemctl enable ananicy-cpp >/dev/null 2>&1; then
        die "Failed to enable ananicy-cpp; check with: sudo systemctl status ananicy-cpp"
    fi
    if ! sudo systemctl start ananicy-cpp >/dev/null 2>&1 || ! srps_service_stable; then
        die "ananicy-cpp did not remain running; inspect sudo systemctl status ananicy-cpp and sudo journalctl -u ananicy-cpp"
    fi
    SRPS_STARTUP_NRESTARTS="$SRPS_SERVICE_NRESTARTS"
}

install_ananicy_cpp() {
    print_step "[1/${TOTAL_STEPS}] Installing Ananicy-cpp (process auto-nicer)"

    if [ "$ENABLE_ANANICY" -ne 1 ]; then
        print_warning "Ananicy-cpp installation skipped by configuration."
        return
    fi

    if ! command -v git >/dev/null 2>&1; then
        apt_install git
    fi

    # Ensure ionice (util-linux) is available for IO priority controls
    if ! command -v ionice >/dev/null 2>&1; then
        apt_install util-linux
    fi

    if ananicy_cpp_installed; then
        print_success "ananicy-cpp already installed ($(ananicy_cpp_bin))"
        return
    fi

    apt_install cmake build-essential libsystemd-dev libfmt-dev libspdlog-dev nlohmann-json3-dev pkg-config

    print_info "Building ananicy-cpp from source (GitLab)..."
    if maybe_dry_run "Would clone, build, and install ananicy-cpp from source"; then
        return
    fi
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' EXIT RETURN
    (
        cd "$tmpdir"
        git_clone_retry https://gitlab.com/ananicy-cpp/ananicy-cpp.git ananicy-cpp
        cd ananicy-cpp
        mkdir -p build
        cd build
        cmake .. -DCMAKE_BUILD_TYPE=Release -DENABLE_SYSTEMD=ON -DUSE_EXTERNAL_JSON=ON \
            -DUSE_EXTERNAL_SPDLOG=ON -DUSE_EXTERNAL_FMTLIB=ON >/dev/null
        make -j"$(nproc)" >/dev/null
        sudo make install >/dev/null
    )
    rm -rf "$tmpdir"

    # Forget any negative PATH lookup cached before the build, then probe the
    # install prefixes directly so a caller whose PATH lacks /usr/local/bin
    # still sees the binary `sudo make install` just placed there.
    hash -r 2>/dev/null || true
    if ananicy_cpp_installed; then
        print_success "ananicy-cpp installed successfully ($(ananicy_cpp_bin))"
    else
        die "ananicy-cpp installation appears to have failed (binary missing or unable to load/run after rebuild)."
    fi
}

# --------------- Step 2: Configure Ananicy Rules -------------
# Where the SRPS rule set lives. It is a top-level directory of its own (not
# inside the community tree under 00-default) so that community refreshes never
# touch it. The pre-#3 location is kept only so it can be migrated away.
SRPS_ANANICY_DIR="/etc/ananicy.d/zz-srps"
SRPS_ANANICY_RULES="${SRPS_ANANICY_DIR}/system-resource-protection.rules"
SRPS_ANANICY_RULES_LEGACY="/etc/ananicy.d/00-default/99-system-resource-protection.rules"
SRPS_ANANICY_PRUNE_MARK="# [srps-override] "

# srps_prune_conflicting_rules WINNER TARGET_ROOT [PROTECTED_DIR]
#
# Comment out (never delete) every rule line under TARGET_ROOT that defines a
# process "name" also defined by a *.rules file under WINNER, so WINNER holds
# the only live definition. Files under WINNER and PROTECTED_DIR are left alone.
#
# Why: ananicy-cpp walks /etc/ananicy.d with std::filesystem::
# recursive_directory_iterator (raw readdir order — NOT sorted) and resolves
# duplicate names with insert_or_assign (last loaded wins). File placement
# therefore cannot guarantee precedence: on ext4 one box loads
# `Networking/ssh.rules` before our override and `bun.rules` after it, so sshd
# is protected while bun silently stays BG_CPUIO (#1, #3). Removing the
# competing definitions is the only deterministic fix.
#
# Idempotent: lines that are already comments are skipped, and the marker
# prefix lets the uninstaller restore the community lines verbatim.
srps_prune_conflicting_rules() {
    local winner="$1" target_root="$2" protected="${3:-}"
    local names sed_script name esc

    if ! sudo test -e "$winner" 2>/dev/null; then
        return 0
    fi
    # Collect the names WINNER defines (rule lines only; comments ignored).
    names="$(sudo find "$winner" -type f -name '*.rules' -exec cat {} + 2>/dev/null \
        | sed -n '/^[[:space:]]*#/d; s/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
        | sort -u)"
    if [ -z "$names" ]; then
        return 0
    fi

    sed_script="$(mktemp)"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        # Escape BRE metacharacters so names like "java.exe" match literally.
        esc="$(printf '%s' "$name" | sed 's/[]\/$*.^[]/\\&/g')"
        printf '/^[[:space:]]*#/!{/"name"[[:space:]]*:[[:space:]]*"%s"/s/^/%s/;}\n' \
            "$esc" "$SRPS_ANANICY_PRUNE_MARK" >> "$sed_script"
    done <<< "$names"

    local -a find_args=("$target_root" -type f -name '*.rules' -not -path "$winner" -not -path "$winner/*")
    if [ -n "$protected" ]; then
        find_args+=(-not -path "$protected" -not -path "$protected/*")
    fi
    sudo find "${find_args[@]}" -exec sed -i -f "$sed_script" {} + 2>/dev/null || true
    rm -f "$sed_script"
}

# Ask the running ananicy-cpp for the rule it will actually apply to NAME and
# print its nice value (empty if the daemon cannot be queried). This is the
# only trustworthy check: it reflects load order, not file placement.
srps_effective_nice() {
    local name="$1" bin=""
    bin="$(ananicy_cpp_bin 2>/dev/null)" || return 0
    # awk consumes the whole dump (no early exit) so ananicy-cpp never sees
    # SIGPIPE, which `set -o pipefail` would otherwise turn into a failure.
    { sudo "$bin" dump rules 2>/dev/null || true; } \
        | awk -v key="\"${name}\":" '$1 == key {f=1} f && !done && $1 == "\"nice\":" {sub(",", "", $2); print $2; done=1}'
}

configure_ananicy_rules() {
    print_step "[2/${TOTAL_STEPS}] Configuring Ananicy rules (browsers, compilers, IDEs, etc.)"

    if [ "$ENABLE_ANANICY" -ne 1 ]; then
        print_warning "Ananicy rule configuration skipped by configuration."
        return
    fi

    if [ "$HAS_SYSTEMD" -ne 1 ]; then
        print_warning "Systemd not detected; ananicy-cpp service management may not work automatically."
    fi

    local backup_dir=""
    if maybe_dry_run "Would replace /etc/ananicy.d with backup and new rules"; then
        return
    fi

    # Download community rules FIRST to a temp dir to ensure we have them before wiping
    local tmp_rules_dir
    tmp_rules_dir=$(mktemp -d)
    # Trap to clean up tmp dir on return/exit, but we might mv it, so we handle cleanup manually
    
    print_info "Fetching community Ananicy rules (CachyOS)..."
    local fetch_success=0
    if retry_cmd "git clone -q --depth 1 https://github.com/CachyOS/ananicy-rules.git $tmp_rules_dir" 3; then
        fetch_success=1
    else
        print_warning "Failed to clone community rules. Proceeding with SRPS custom rules only."
        rm -rf "$tmp_rules_dir"
    fi

    # Now we touch the system config
    if [ -d /etc/ananicy.d ]; then
        if sudo test -f /etc/ananicy.d/.srps_backup 2>/dev/null; then
            backup_dir="$(sudo cat /etc/ananicy.d/.srps_backup 2>/dev/null | head -n1 || echo "")"
            print_info "Existing SRPS-managed Ananicy rules detected; using prior backup reference: ${backup_dir:-<none>}"
        else
            backup_dir="/etc/ananicy.d.backup-$(date +%Y%m%d-%H%M%S)"
            print_info "Backing up current /etc/ananicy.d to $backup_dir"
            sudo cp -a /etc/ananicy.d "$backup_dir"
        fi
        
        if [ "$fetch_success" -eq 1 ]; then
            # Replace everything except 10-local/: it holds the user's own
            # rules, which outrank SRPS (see the prune below), SRPS never
            # writes there, and the backup above is taken only on the first
            # install, so deleting it here would lose the user's rules (#12).
            sudo find /etc/ananicy.d -mindepth 1 -maxdepth 1 ! -name 10-local -exec rm -rf {} +
        else
            print_warning "Download failed; preserving existing /etc/ananicy.d and just updating SRPS rules."
        fi
    fi

    sudo mkdir -p /etc/ananicy.d
    
    if [ "$fetch_success" -eq 1 ]; then
        # Move fetched rules into place (using /. to include hidden files)
        sudo cp -a "$tmp_rules_dir"/. /etc/ananicy.d/ 2>/dev/null || true
        # Drop any embedded VCS metadata that confuses ananicy parser
        sudo rm -rf /etc/ananicy.d/.git /etc/ananicy.d/.github /etc/ananicy.d/.gitignore
        # Ensure strict root ownership (cp -a from user tmp might preserve user owner)
        sudo chown -R root:root /etc/ananicy.d
        # Keep upstream default loglevel, but we will filter noisy cgroup warnings in srps-doctor
        rm -rf "$tmp_rules_dir"
    else
        # Ensure minimal structure if fetch failed
        sudo mkdir -p /etc/ananicy.d/{00-cgroups,00-types,00-default}
        # Migrate away from the pre-#3 location: the tree was preserved, so the
        # old copy of our own file would otherwise linger as a duplicate.
        if sudo test -f "$SRPS_ANANICY_RULES_LEGACY" 2>/dev/null; then
            print_info "Removing legacy SRPS rules file ${SRPS_ANANICY_RULES_LEGACY} (moved to ${SRPS_ANANICY_RULES})"
            sudo rm -f "$SRPS_ANANICY_RULES_LEGACY"
        fi
    fi

    print_info "Installing SRPS custom rules for heavyweight processes..."
    sudo mkdir -p "$SRPS_ANANICY_DIR"
    sudo tee "$SRPS_ANANICY_RULES" >/dev/null << 'EOF'
# ============================================================
#  system_resource_protection_script custom rules
#  Focus: compilers, browsers, IDEs, language servers, VMs, etc.
# ============================================================

# --- Rust / Cargo / C++ toolchain: push to background ----------
# The compilers carry the background classes, not cargo itself: a child
# inherits its parent's scheduling class, nice value and I/O class, so an idle
# cargo would also starve every test binary `cargo test`/`cargo nextest run`
# starts, build scripts, and `cargo run` programs (#13).
{"name": "cargo","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "rustc","nice": 19,"sched": "idle","ioclass": "idle"}
{"name": "clippy-driver","nice": 19,"sched": "idle","ioclass": "idle"}
{"name": "rust-analyzer","nice": 15,"sched": "batch","ioclass": "best-effort"}
{"name": "cc1plus","nice": 15,"sched": "batch","ioclass": "idle"}
{"name": "cc1","nice": 15,"sched": "batch","ioclass": "idle"}
{"name": "ld","nice": 15,"sched": "batch","ioclass": "idle"}
{"name": "lld","nice": 15,"sched": "batch","ioclass": "idle"}
{"name": "mold","nice": 15,"sched": "batch","ioclass": "idle"}
{"name": "as","nice": 15,"sched": "batch","ioclass": "idle"}

# --- GNU / LLVM compilers, build tools ------------------------
{"name": "gcc","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "g++","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "clang","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "clang++","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "make","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "ninja","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "cmake","nice": 10,"sched": "batch","ioclass": "idle"}

# --- Node.js and bundlers -------------------------------------
{"name": "node","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "node.exe","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "npm","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "yarn","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "pnpm","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "webpack","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "rollup","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "vite","nice": 10,"sched": "batch","ioclass": "best-effort"}

# --- Browsers (prevent them from dominating CPU/RAM) ----------
{"name": "chrome","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "chromium","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "chrome.exe","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "brave","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "brave-browser","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "firefox","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "firefox-esr","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "msedge","nice": 5,"sched": "batch","ioclass": "best-effort"}

# --- Electron apps --------------------------------------------
{"name": "slack","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "discord","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "teams","nice": 10,"sched": "batch","ioclass": "best-effort"}
{"name": "zoom","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "code","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "vscode","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "electron","nice": 5,"sched": "batch","ioclass": "best-effort"}

# --- Cursor IDE (balanced, but not allowed to eat machine) ----
{"name": "cursor","nice": 2,"sched": "other","ioclass": "best-effort"}
{"name": "Cursor","nice": 2,"sched": "other","ioclass": "best-effort"}
{"name": "cursor.exe","nice": 2,"sched": "other","ioclass": "best-effort"}

# --- Language servers & tooling -------------------------------
{"name": "tsserver","nice": 8,"sched": "batch","ioclass": "best-effort"}
{"name": "typescript-language-server","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "eslint","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "prettier","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "pyright-langserver","nice": 10,"sched": "batch","ioclass": "idle"}

# --- Python / data science ------------------------------------
{"name": "python","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "python3","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "ipython","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "jupyter-notebook","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "jupyter-lab","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "pip","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "pip3","nice": 10,"sched": "batch","ioclass": "idle"}

# --- Java / JVM-heavy builds ---------------------------------
{"name": "java","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "java.exe","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "gradle","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "mvn","nice": 10,"sched": "batch","ioclass": "idle"}
{"name": "sbt","nice": 10,"sched": "batch","ioclass": "idle"}

# --- Containers & virtualization ------------------------------
{"name": "dockerd","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "containerd","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "podman","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "virt-qemu","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "qemu-system-x86_64","nice": 5,"sched": "batch","ioclass": "best-effort"}
{"name": "virsh","nice": 5,"sched": "batch","ioclass": "best-effort"}

# --- Misc system-friendly tweaks ------------------------------
{"name": "rg","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "ag","nice": 5,"sched": "other","ioclass": "best-effort"}
{"name": "ripgrep","nice": 5,"sched": "other","ioclass": "best-effort"}

# --- Interactive remote-dev transport & agent CLIs: NEVER deprioritize ---
# Bundled CachyOS rules (00-default) classify sshd, sshd-session, ssh-agent and
# bun as BG_CPUIO (nice 16, SCHED_IDLE). On a headless box that starves remote
# Codex/agent sessions whose process tree is sshd-session -> sh -> bun -> codex,
# manifesting as multi-second input freezes.
# NOTE: ananicy-cpp loads rule files in raw readdir order (not sorted) and the
# last definition of a name wins, so this file cannot win by placement. The
# installer instead comments out every community definition of the names
# listed here ("# [srps-override]" prefix), making these the only live ones.
# (Note: `node` above is intentionally batched at nice 5; `bun` is the agent
# launcher and must stay interactive, so it is pinned here, not batched.)
{"name": "sshd","nice": 0,"sched": "other","ioclass": "best-effort"}
{"name": "sshd-session","nice": 0,"sched": "other","ioclass": "best-effort"}
{"name": "ssh-agent","nice": 0,"sched": "other","ioclass": "best-effort"}
{"name": "mosh-server","nice": 0,"sched": "other","ioclass": "best-effort"}
{"name": "bun","nice": 0,"sched": "other","ioclass": "best-effort"}
{"name": "codex","nice": 0,"sched": "other","ioclass": "best-effort"}

# --- Terminal multiplexer servers: hold ALL agent sessions ----
# The mux keystroke path must win the CPU race against agent swarms, or every
# session lags while load/PSI look healthy. These entries must survive rule
# regeneration: this file is the only thing promoting the mux after a reinstall.
{"name": "frankenterm-mux-server","nice": -10}
{"name": "frankenterm-gui","nice": -5}
{"name": "wezterm-mux-server","nice": -10}
EOF

    printf '%s\n' "${backup_dir}" | sudo tee /etc/ananicy.d/.srps_backup >/dev/null

    # Precedence is decided by removing competitors, not by file placement:
    # 10-local (user) > zz-srps (SRPS) > community rules.
    print_info "Retiring community definitions of the process names SRPS overrides..."
    srps_prune_conflicting_rules "$SRPS_ANANICY_DIR" /etc/ananicy.d /etc/ananicy.d/10-local
    srps_prune_conflicting_rules /etc/ananicy.d/10-local /etc/ananicy.d

    if [ "$HAS_SYSTEMD" -eq 1 ]; then
        print_info "Enabling and starting ananicy-cpp service..."
        if maybe_dry_run "Would systemctl daemon-reload, enable, and start ananicy-cpp"; then
            :
        else
            sudo systemctl daemon-reload
            srps_start_ananicy_service
            local rule_count="?"
            if command -v journalctl >/dev/null 2>&1; then
                rule_count="$(sudo journalctl -u ananicy-cpp -n 50 --no-pager 2>/dev/null | grep -oP 'Worker initialized with \K[0-9]+' | tail -1 || echo '?')"
            fi
            print_success "ananicy-cpp is active (rules loaded: ${rule_count})"

            # Regression check for #1/#3: ask the daemon what it will really
            # apply to sshd. A restart is needed because enable --now is a
            # no-op for an already-running service with stale rules.
            local sshd_nice
            sshd_nice="$(srps_effective_nice sshd)"
            if [ -z "$sshd_nice" ]; then
                print_info "Could not query effective rules (ananicy-cpp dump unavailable); skipping sshd check."
            elif [ "$sshd_nice" = "0" ]; then
                print_success "Effective sshd rule: nice ${sshd_nice} (SRPS override is live)"
            else
                print_warning "Effective sshd rule is nice ${sshd_nice}, expected 0 — a competing rule still wins. Inspect: sudo ananicy-cpp dump rules"
            fi

            if systemctl is-active --quiet gamemoded.service 2>/dev/null; then
                print_warning "gamemoded.service is active. GameMode and ananicy-cpp both renice processes and can conflict; if you see odd scheduling behaviour, consider disabling one of them."
            fi
        fi
    else
        print_warning "Skipping ananicy-cpp service enable (no systemd detected)."
    fi
}

# --------------- Step 3: Sysctl Tweaks -----------------------
configure_sysctl() {
    print_step "[3/${TOTAL_STEPS}] Applying kernel (sysctl) responsiveness tweaks"

    if [ "$ENABLE_SYSCTL" -ne 1 ]; then
        print_warning "Sysctl tweaks skipped by configuration."
        return
    fi

    local sysctl_file="/etc/sysctl.d/99-system-resource-protection.conf"

    if sudo test -f "$sysctl_file" 2>/dev/null && ! sudo grep -q "system_resource_protection_script" "$sysctl_file" 2>/dev/null; then
        if maybe_dry_run "Would back up $sysctl_file to ${sysctl_file}.srps-backup"; then
            :
        else
            print_info "Backing up existing $sysctl_file to ${sysctl_file}.srps-backup"
            sudo cp "$sysctl_file" "${sysctl_file}.srps-backup"
        fi
    fi

    if maybe_dry_run "Would write $sysctl_file"; then
        :
    else
        sudo tee "$sysctl_file" >/dev/null << 'EOF'
# Generated by system_resource_protection_script
# Better desktop / dev-box responsiveness under high load

# Memory / writeback behavior
vm.swappiness = 10
vm.vfs_cache_pressure = 200
vm.dirty_background_ratio = 5
vm.dirty_ratio = 10

# Inotify limits (for IDEs / file watchers)
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024

# Network defaults (ok to be no-op if unavailable)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Allow many memory mappings (large codebases, containers, etc.)
vm.max_map_count = 2147483642
EOF
    fi

    # Big-RAM boxes: percentage dirty limits allow tens of GB of dirty pages
    # (10% of 499G = 50G) -> multi-second stalls on btrfs commit. Append
    # absolute caps AFTER the ratios: sysctl -p applies in file order and each
    # write zeroes its ratio counterpart, so the byte caps end up in effect.
    local mem_total_kb
    mem_total_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if [ "${mem_total_kb:-0}" -ge 67108864 ]; then
        if maybe_dry_run "Would append big-RAM vm.dirty_bytes caps to $sysctl_file"; then
            :
        else
            sudo tee -a "$sysctl_file" >/dev/null << 'EOF'

# Big-RAM (>=64GiB) absolute dirty caps (these override the ratios above)
vm.dirty_bytes = 4294967296
vm.dirty_background_bytes = 1073741824
EOF
        fi
    fi

    if maybe_dry_run "Would apply sysctl -p $sysctl_file"; then
        :
    else
        if sudo sysctl -p "$sysctl_file" >/dev/null 2>&1; then
            print_success "Sysctl parameters applied"
        else
            print_warning "sysctl -p returned an error; some tunables may be unsupported by your kernel."
        fi
    fi
}

# --------------- Step 4: WSL2 / systemd Limits ---------------
configure_wsl_limits() {
    print_step "[4/${TOTAL_STEPS}] Configuring WSL2/systemd default limits (if applicable)"

    if [ "$ENABLE_WSL_LIMITS" -ne 1 ]; then
        print_warning "WSL/systemd limits skipped by configuration."
        return
    fi

    if [ "$HAS_SYSTEMD" -ne 1 ]; then
        print_warning "No systemd detected; skipping system.conf.d limits."
        return
    fi

    if [ "$IS_WSL" -ne 1 ]; then
        print_info "Not running under WSL; applying generic systemd manager limits instead."
    else
        print_info "WSL environment detected; applying systemd manager limits tuned for dev workloads."
    fi

    local conf_dir="/etc/systemd/system.conf.d"
    local conf_file="${conf_dir}/10-system-resource-protection.conf"

    if maybe_dry_run "Would ensure $conf_dir"; then
        :
    else
        sudo mkdir -p "$conf_dir"
    fi

    if sudo test -f "$conf_file" 2>/dev/null && ! sudo grep -q "system_resource_protection_script" "$conf_file" 2>/dev/null; then
        if maybe_dry_run "Would back up $conf_file to ${conf_file}.srps-backup"; then
            :
        else
            print_info "Backing up existing $conf_file to ${conf_file}.srps-backup"
            sudo cp "$conf_file" "${conf_file}.srps-backup"
        fi
    fi

    if maybe_dry_run "Would write $conf_file"; then
        :
    else
        sudo tee "$conf_file" >/dev/null << 'EOF'
# Generated by system_resource_protection_script
[Manager]
DefaultCPUAccounting=yes
DefaultMemoryAccounting=yes
DefaultTasksAccounting=yes
DefaultLimitNOFILE=1048576
DefaultLimitNPROC=32768
EOF
    fi

    if maybe_dry_run "Would systemctl daemon-reload"; then
        :
    else
        sudo systemctl daemon-reload
        print_success "Systemd manager limits configured (effective after next boot of PID 1)"
    fi
}

# --------------- Step 5: Monitoring & Utilities --------------
create_monitoring_and_tools() {
    print_step "[5/${TOTAL_STEPS}] Creating monitoring tools and helpers"

    if [ "$ENABLE_TOOLS" -ne 1 ]; then
        print_warning "Monitoring tools skipped by configuration."
        return
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
print_info "[plan mode] Would install sysmoni, check-throttled, cursor-guard, kill-cursor, srps-doctor, srps-reload-rules, srps-pull-rules, srps-report"
        return
    fi

    install_bash_sysmoni(){
        local sysmon_path="$1"
        print_info "Installing legacy bash sysmoni..."
        sudo tee "$sysmon_path" >/dev/null <<'EOF'
#!/usr/bin/env bash
# Generated by system_resource_protection_script
# Colorful, low-dependency TUI with live + historical hogs, per-core bars,
# disk/net throughput, optional focus highlighting, and JSON snapshot/stream.

set -euo pipefail

if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
sysmoni - live system monitor
Env flags:
  SRPS_SYSMONI_INTERVAL      Base refresh interval (default 1s)
  SRPS_SYSMONI_PERCORE       1=show per-core bars (default 1)
  SRPS_SYSMONI_FOCUS         Regex to pre-filter top list (optional)
  SRPS_SYSMONI_JSON          1=one-shot JSON snapshot, then exit
  SRPS_SYSMONI_JSON_STREAM   1=NDJSON stream each interval
  SRPS_SYSMONI_JSON_FILE     Path to write JSON (overwrites; streams append)
  SRPS_SYSMONI_ADAPTIVE      1=double interval when not on a TTY
  SRPS_SYSMONI_GPU           0 to skip GPU queries (default 1)
  SRPS_SYSMONI_BATT          0 to skip battery query (default 1)
Flags:
  --json                     Shortcut for SRPS_SYSMONI_JSON=1 one-shot snapshot
USAGE
  exit 0
fi

if [ "${1:-}" = "--json" ]; then
  SRPS_SYSMONI_JSON=1
  shift || true
fi

interval=${SRPS_SYSMONI_INTERVAL:-1}
rows=$(tput lines 2>/dev/null || echo 24)
cols=$(tput cols 2>/dev/null || echo 80)
bar_width=$((cols/3)); [ "$bar_width" -lt 12 ] && bar_width=12
percore=${SRPS_SYSMONI_PERCORE:-1}
focus_re="${SRPS_SYSMONI_FOCUS:-}"
json_mode=${SRPS_SYSMONI_JSON:-0}
json_stream=${SRPS_SYSMONI_JSON_STREAM:-0}
adaptive=${SRPS_SYSMONI_ADAPTIVE:-0}
json_file=${SRPS_SYSMONI_JSON_FILE:-}
enable_gpu=${SRPS_SYSMONI_GPU:-1}
enable_batt=${SRPS_SYSMONI_BATT:-1}

if [ "$json_stream" = "1" ] && [ "$json_mode" = "0" ]; then json_mode=1; fi
[ -n "$json_file" ] && json_mode=1

# State
declare -A cpu_accu max_mem max_cpu prev_core_total prev_core_idle prev_dev_r prev_dev_w
prev_net_rx=""; prev_net_tx=""; prev_disk_r=""; prev_disk_w=""; dev_metrics_json="[]"
last_cpu_pct=0; mem_pct_last=0; start_ts=$(date +%s)
peak_rd_mb=0; peak_wr_mb=0; peak_rx_mbps=0; peak_tx_mbps=0
gpu_json="[]"; gpu_txt=""
batt_json="null"; batt_txt=""

# Colors
if command -v tput >/dev/null 2>&1; then
  c(){ tput setaf "$1"; }; b(){ tput bold; }; r(){ tput sgr0; }
else
  c(){ printf '[0;3%sm' "$1"; }; b(){ printf '[1m'; }; r(){ printf '[0m'; }
fi

bar(){
  local pct=${1:-0} width=${2:-20} filled
  filled=$(( pct * width / 100 ))
  printf '['
  if [ "$filled" -gt 0 ]; then printf '%0.s#' $(seq 1 "$filled"); fi
  if [ $((width-filled)) -gt 0 ]; then printf '%0.s-' $(seq 1 $((width-filled))); fi
  printf '] %3s%%' "$pct"
}

collect_battery(){
  [ "$enable_batt" -eq 1 ] || { batt_json="null"; batt_txt=""; return; }
  batt_json="null"; batt_txt=""
  local pct state batt_dev batt_path
  if command -v upower >/dev/null 2>&1; then
    batt_dev=$(upower -e 2>/dev/null | grep -m1 BAT || true)
    if [ -n "$batt_dev" ]; then
      pct=$(upower -i "$batt_dev" 2>/dev/null | awk '/percentage/ {gsub("%",""); print $2; exit}')
      state=$(upower -i "$batt_dev" 2>/dev/null | awk '/state/ {print $2; exit}')
    fi
  fi
  if [ -z "${pct:-}" ] && ls /sys/class/power_supply/BAT* >/dev/null 2>&1; then
    batt_path=$(ls /sys/class/power_supply/BAT* | head -1)
    pct=$(cat "$batt_path/capacity" 2>/dev/null || true)
    state=$(cat "$batt_path/status" 2>/dev/null || true)
  fi
  if [ -n "${pct:-}" ]; then
    batt_txt=$(printf "Battery: %s%% (%s)" "$pct" "${state:-unknown}")
    batt_json=$(printf '{"percent":%s,"state":"%s"}' "$pct" "${state:-unknown}")
  fi
}

collect_gpu(){
  [ "$enable_gpu" -eq 1 ] || { gpu_json="[]"; gpu_txt=""; return; }
  gpu_json="[]"; gpu_txt=""
  local tcmd=""
  if command -v timeout >/dev/null 2>&1; then tcmd="timeout 2"; fi
  if command -v nvidia-smi >/dev/null 2>&1; then
    set +o pipefail
    mapfile -t GPUS < <(${tcmd:-} nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -n 2)
    set -o pipefail
    local first=1 gtxt="" line idx name util mused mtotal temp mpct
    for line in "${GPUS[@]}"; do
      IFS=',' read -r idx name util mused mtotal temp <<<"$line"
      util=${util//[[:space:]]/}; mused=${mused//[[:space:]]/}; mtotal=${mtotal//[[:space:]]/}; temp=${temp//[[:space:]]/}
      mpct=$(awk -v u="$mused" -v t="$mtotal" 'BEGIN{if(t==0)print 0; else printf "%.0f", (u/t)*100}')
      [ $first -eq 1 ] || gpu_json+=","
      first=0
      gpu_json+=$(printf '{"gpu":"%s","util":%s,"mem_used":%s,"mem_total":%s,"mem_pct":%s,"temp_c":%s}' "$name" "$util" "$mused" "$mtotal" "$mpct" "${temp:-0}")
      gtxt+=$(printf "GPU%s %s%% mem:%s/%sMiB (%s%%) %sC  " "$idx" "$util" "$mused" "$mtotal" "$mpct" "${temp:-0}")
    done
    gpu_json="[$gpu_json]"; gpu_txt=$gtxt; return
  fi

  if command -v rocm-smi >/dev/null 2>&1; then
    set +o pipefail
    mapfile -t GPUS < <(${tcmd:-} rocm-smi --showuse --showtemp 2>/dev/null | grep -E 'GPU\[[0-9]+\]' | head -n 2)
    set -o pipefail
    local first=1 gtxt="" line idx util temp
    for line in "${GPUS[@]}"; do
      idx=$(echo "$line" | grep -oE 'GPU\[[0-9]+\]' | tr -dc '0-9')
      util=$(echo "$line" | grep -oE 'GPU use: *[0-9]+' | awk '{print $3}')
      temp=$(echo "$line" | grep -oE 'temp: *[0-9]+' | awk '{print $2}')
      [ -z "$util" ] && util=0
      [ -z "$temp" ] && temp=0
      [ $first -eq 1 ] || gpu_json+=","
      first=0
      gpu_json+=$(printf '{"gpu":"AMD-%s","util":%s,"temp_c":%s}' "$idx" "$util" "$temp")
      gtxt+=$(printf "GPU%s %s%% %sC  " "$idx" "$util" "$temp")
    done
    gpu_json="[$gpu_json]"; gpu_txt=$gtxt
  fi
}

read_cpu_counters(){ read -r _ u n s i io irq si st _ < /proc/stat; echo $((i+io)) $((u+n+s+irq+si+st)); }

adapt_interval_if_needed(){ if [ "$adaptive" -eq 1 ] && { [ ! -t 1 ] || [ -z "${PS1:-}" ]; }; then interval=$(awk -v i="$interval" 'BEGIN{printf "%.2f", i*2}'); fi; }

cpu_line(){
  read t i <<<"$(read_cpu_counters)"
  if [ -z "${prev_total:-}" ]; then
    pct=0
  else
    dt=$((t-prev_total)); di=$((i-prev_idle))
    pct=$(awk -v dt="$dt" -v di="$di" 'BEGIN{if(dt<=0)print 0; else printf "%.0f", (1-di/dt)*100}')
  fi
  prev_total=$t; prev_idle=$i; last_cpu_pct=$pct
  [ "$json_mode" = "1" ] && return
  printf "%sCPU%s   " "$(c 4)" "$(r)"; bar "$pct" "$bar_width"; printf "  load %s\n" "$(awk '{printf "%s %s %s", $1, $2, $3}' /proc/loadavg)"
}

mem_line(){
  read -r total avail <<<"$(awk '/MemTotal/ {t=$2} /MemAvailable/ {a=$2} END{print t,a}' /proc/meminfo)"
  used=$((total-avail)); pct=$(awk -v u="$used" -v t="$total" 'BEGIN{if(t==0)print 0; else printf "%.0f", (u/t)*100}')
  mem_pct_last=$pct
  read -r st sf <<<"$(awk '/SwapTotal/{t=$2} /SwapFree/{f=$2} END{print t,f}' /proc/meminfo)"; su=$((st-sf))
  spct=$(awk -v u="$su" -v t="$st" 'BEGIN{if(t==0)print 0; else printf "%.0f", (u/t)*100}')
  [ "$json_mode" = "1" ] && return
  printf "%sMEM%s  " "$(c 3)" "$(r)"; bar "$pct" "$bar_width"; printf "  %5.1f/%5.1f GiB | Swap %3s%%\n" "$(awk -v v="$used" 'BEGIN{printf "%.1f", v/1048576}')" "$(awk -v v="$total" 'BEGIN{printf "%.1f", v/1048576}')" "$spct"
}

collect_cgroups(){
  cgroup_txt=""
  cgroup_json="["
  cf=1
  set +o pipefail
  while read -r cpu name; do
    cgroup_txt+=$(printf "%-20s CPU:%5.1f%%\n" "$name" "$cpu")
    [ $cf -eq 1 ] || cgroup_json+=","; cf=0
    cgroup_json+=$(printf '{"cgroup":"%s","cpu":%.1f}' "$name" "$cpu")
  done < <(
    ps -eo cgroup,%cpu --sort=-%cpu --no-headers \
      | head -n 50 \
      | awk '{cg=$1; gsub(/^.+:/,"",cg); if(cg=="-") cg="unknown"; n=split(cg,a,"/"); name=a[n]; if(name=="") name="/"; cpu=$2; sum[name]+=cpu} END{for(n in sum) print sum[n],n}' \
      | sort -nr | head -n 5
  )
  set -o pipefail
  cgroup_json+="]"
}

print_cgroups(){ if [ "$percore" -eq 1 ] && [ -n "$cgroup_txt" ]; then printf "%sTop cgroups (CPU)%s\n%s\n" "$(c 5)" "$(r)" "$cgroup_txt"; fi; }

print_top_cpu(){ printf "%sTop CPU (live)%s  comm pid ni cpu mem\n" "$(c 1)" "$(r)"; printf "%-18s %-6s %-5s %-7s %-7s\n" "------------------" "------" "-----" "-------" "-------"; while IFS='|' read -r pid ni cpu mem comm; do [ -z "$comm" ] && continue; printf "%-18s %-6s NI:%3s CPU:%5s%% MEM:%5s%%\n" "$comm" "$pid" "$ni" "$cpu" "$mem"; done <<< "${view:-$snapshot}"; printf "\n"; }

print_throttled(){
  printf "%sThrottled (nice>0, live)%s\n" "$(c 2)" "$(r)"
  ps -eo pid,ni,%cpu,%mem,comm --sort=-ni --no-headers \
    | awk '$2>0 {comm=$5; for(i=6;i<=NF;i++) comm=comm" "$i; printf "%-18s %-6s NI:%3s CPU:%5s%% MEM:%5s%%\n", comm, $1, $2, $3, $4; if(++c==8) exit}'
}

print_historical(){ printf "\n%sHistorical hogs (since start)%s\n" "$(c 5)" "$(r)"; if [ ${#cpu_accu[@]} -eq 0 ]; then echo "(no samples yet)"; return; fi; for k in "${!cpu_accu[@]}"; do printf "%s %s\n" "${cpu_accu[$k]}" "$k"; done | sort -nr | head -n 6 | while read -r score name; do cpu_int=$(awk -v s="$score" 'BEGIN{printf "%.1f", s/10}'); printf "%-18s CPU∫:%6.1f  maxCPU:%5s%%  maxMEM:%5s%%\n" "$name" "$cpu_int" "${max_cpu[$name]:-0}" "${max_mem[$name]:-0}"; done; }

print_per_core(){ [ "$percore" -eq 1 ] || return; printf "\n%sPer-core CPU%s\n" "$(c 4)" "$(r)"; while read -r label user nice system idle iowait irq softirq steal _; do case "$label" in cpu) continue ;; cpu*) ;; *) continue;; esac; core=${label#cpu}; total=$((user+nice+system+idle+iowait+irq+softirq+steal)); idle_all=$((idle+iowait)); prev_t=${prev_core_total[$core]:-0}; prev_i=${prev_core_idle[$core]:-0}; if [ "$prev_t" -eq 0 ]; then pct=0; else dt=$((total-prev_t)); di=$((idle_all-prev_i)); pct=$(awk -v dt="$dt" -v di="$di" 'BEGIN{if(dt<=0){print 0}else{printf "%.0f", (1-di/dt)*100}}'); fi; prev_core_total[$core]=$total; prev_core_idle[$core]=$idle_all; printf "cpu%-3s " "$core"; bar "$pct" 20; printf "\n"; done < /proc/stat; }

delta_counter(){ local prev="$1" cur="$2"; if [ -z "$prev" ]; then _delta=0; else _delta=$((cur-prev)); fi; }

disk_net_lines(){
  local read_sectors=0 write_sectors=0 dev
  local dev_json="["; local dev_first=1
  if [ -r /proc/diskstats ]; then
    while read -r _ _ dev rIO rmerge rsect _ wIO wmerge wsect _ _ _ _; do
      case "$dev" in sd*|nvme*n*|vd*)
        read_sectors=$((read_sectors + rsect)); write_sectors=$((write_sectors + wsect))
        delta_counter "${prev_dev_r[$dev]:-}" "$rsect"; rd_d=$_delta; prev_dev_r[$dev]=$rsect
        delta_counter "${prev_dev_w[$dev]:-}" "$wsect"; wr_d=$_delta; prev_dev_w[$dev]=$wsect
        dev_r_mb=$(awk -v s="$rd_d" -v iv="$interval" 'BEGIN {printf "%.2f", s*512/1048576/iv}')
        dev_w_mb=$(awk -v s="$wr_d" -v iv="$interval" 'BEGIN {printf "%.2f", s*512/1048576/iv}')
        if [ "$json_mode" = "1" ] || [ "$json_stream" = "1" ]; then
          [ $dev_first -eq 1 ] || dev_json+=","; dev_first=0
          dev_json+=$(printf '{"dev":"%s","read_mb_s":%s,"write_mb_s":%s}' "$dev" "$dev_r_mb" "$dev_w_mb")
        fi
      ;; esac
    done < /proc/diskstats
  fi
  dev_json+="]"; dev_metrics_json=$dev_json

  delta_counter "$prev_disk_r" "$read_sectors"; rd=$_delta; prev_disk_r=$read_sectors
  delta_counter "$prev_disk_w" "$write_sectors"; wr=$_delta; prev_disk_w=$write_sectors
  rd_mb=$(awk -v s="$rd" -v iv="$interval" 'BEGIN {printf "%.1f", s*512/1048576/iv}')
  wr_mb=$(awk -v s="$wr" -v iv="$interval" 'BEGIN {printf "%.1f", s*512/1048576/iv}')

  local rx_bytes=0 tx_bytes=0
  if [ -r /proc/net/dev ]; then
    while read -r iface rest; do
      rx=$(echo "$rest" | awk '{print $1}'); tx=$(echo "$rest" | awk '{print $9}')
      rx_bytes=$((rx_bytes + rx)); tx_bytes=$((tx_bytes + tx))
    done < <(sed -n '3,$p' /proc/net/dev | tr -s ' ')
  fi

  delta_counter "$prev_net_rx" "$rx_bytes"; rx_d=$_delta; prev_net_rx=$rx_bytes
  delta_counter "$prev_net_tx" "$tx_bytes"; tx_d=$_delta; prev_net_tx=$tx_bytes
  rx_mbps=$(awk -v b="$rx_d" -v iv="$interval" 'BEGIN {printf "%.1f", (b*8/1e6)/iv}')
  tx_mbps=$(awk -v b="$tx_d" -v iv="$interval" 'BEGIN {printf "%.1f", (b*8/1e6)/iv}')

  last_rd_mb=$rd_mb; last_wr_mb=$wr_mb; last_rx_mbps=$rx_mbps; last_tx_mbps=$tx_mbps
  peak_rd_mb=$(awk -v cur="$rd_mb" -v prev="$peak_rd_mb" 'BEGIN{if(cur>prev)print cur; else print prev}')
  peak_wr_mb=$(awk -v cur="$wr_mb" -v prev="$peak_wr_mb" 'BEGIN{if(cur>prev)print cur; else print prev}')
  peak_rx_mbps=$(awk -v cur="$rx_mbps" -v prev="$peak_rx_mbps" 'BEGIN{if(cur>prev)print cur; else print prev}')
  peak_tx_mbps=$(awk -v cur="$tx_mbps" -v prev="$peak_tx_mbps" 'BEGIN{if(cur>prev)print cur; else print prev}')
}

print_io_net(){
  printf "%sIO%s   R:%5.1fMB/s W:%5.1fMB/s (peak %5.1f/%5.1f)   %sNET%s RX:%5.1fMb/s TX:%5.1fMb/s (peak %5.1f/%5.1f)\n"     "$(c 6)" "$(r)" "$last_rd_mb" "$last_wr_mb" "$peak_rd_mb" "$peak_wr_mb" "$(c 6)" "$(r)" "$last_rx_mbps" "$last_tx_mbps" "$peak_rx_mbps" "$peak_tx_mbps"
}

print_footer(){ runtime=$(( $(date +%s) - start_ts )); printf "\n%sTip:%s SRPS_SYSMONI_INTERVAL=2 to slow refresh; SRPS_SYSMONI_FOCUS='node' to focus; Ctrl+C to exit.  Uptime: %ss\n" "$(c 6)" "$(r)" "$runtime"; }

prev_total=""; prev_idle=""; json_warmup=0; adapt_interval_if_needed

while true; do
snapshot=$(ps -eo pid,ni,pcpu,pmem,comm --sort=-pcpu --no-headers \
  | awk 'NR<=8 {comm=$5; for(i=6;i<=NF;i++) comm=comm" "$i; printf "%s|%s|%s|%s|%s\n",$1,$2,$3,$4,comm}')
  view="$snapshot"

  while IFS='|' read -r pid ni cpu mem comm; do
    [ -z "$comm" ] && continue
    cpu10=$(awk -v c="$cpu" 'BEGIN {printf "%d", c*10}')
    inc=$(awk -v c10="$cpu10" -v iv="$interval" 'BEGIN {printf "%d", c10*iv}')
    cpu_accu["$comm"]=$(( ${cpu_accu[$comm]:-0} + inc ))
    cur_cpu_int=$(awk -v c="$cpu" 'BEGIN {printf "%.1f", c}')
    cur_mem_int=$(awk -v m="$mem" 'BEGIN {printf "%.1f", m}')
    awk -v cur="$cur_cpu_int" -v max="${max_cpu[$comm]:-0}" 'BEGIN {exit !(cur>max)}' && max_cpu[$comm]=$cur_cpu_int
    awk -v cur="$cur_mem_int" -v max="${max_mem[$comm]:-0}" 'BEGIN {exit !(cur>max)}' && max_mem[$comm]=$cur_mem_int
  done <<< "$snapshot"

  if [ "$json_mode" != "1" ]; then
    clear 2>/dev/null || true
    printf "%s%sSYSTEM RESOURCE MONITOR%s
" "$(b)" "$(c 6)" "$(r)"
    printf "%s%(%a %b %d %H:%M:%S %Z %Y)T%s
" "$(b)" -1 "$(r)"
    collect_battery; [ -n "$batt_txt" ] && printf "%s
" "$batt_txt"
    disk_net_lines; print_io_net
    collect_gpu; [ -n "$gpu_txt" ] && printf "%s

" "$gpu_txt"
    cpu_line; mem_line; collect_cgroups; printf "
"

    if [ -n "$focus_re" ]; then
      focus_view=$(echo "$snapshot" | grep -E "$focus_re" || true)
      printf "%sFocus (re: %s)%s
" "$(c 6)" "$focus_re" "$(r)"
      if [ -n "$focus_view" ]; then
        while IFS='|' read -r pid ni cpu mem comm; do
          [ -z "$comm" ] && continue
          printf "%-18s %-6s NI:%3s CPU:%5s%% MEM:%5s%%
" "$comm" "$pid" "$ni" "$cpu" "$mem"
        done <<< "$focus_view"
        printf "
"; view="$focus_view"
      else
        echo "(no matches)
"
      fi
    fi

    print_top_cpu; print_throttled; print_historical; print_per_core; print_cgroups; print_footer
  else
    disk_net_lines; cpu_line; mem_line; collect_cgroups; collect_gpu; collect_battery
  fi

  if [ "$json_mode" = "1" ]; then
    if [ $json_warmup -eq 0 ]; then json_warmup=1; sleep "$interval"; continue; fi
    esc(){ printf '%s' "$1" | sed 's/\\/\\\\/g; s/\"/\\\"/g'; }
  top_json="["; tf=1
  while IFS='|' read -r pid ni cpu mem comm; do
    [ -n "$comm" ] || continue
    clean_ni="$ni"
    if ! [[ "$clean_ni" =~ ^-?[0-9]+$ ]]; then clean_ni=0; fi
    [ $tf -eq 1 ] || top_json+=","; tf=0
    top_json+=$(printf '{"cmd":"%s","pid":%s,"nice":%s,"cpu":%s,"mem":%s}' "$(esc "$comm")" "$pid" "$clean_ni" "$cpu" "$mem")
  done <<< "$view"
  top_json+="]"

    hist_json="["; hf=1
    for k in "${!cpu_accu[@]}"; do
      [ $hf -eq 1 ] || hist_json+=","; hf=0
      cpu_int=$(awk -v s="${cpu_accu[$k]}" 'BEGIN {printf "%.1f", s/10}')
      hist_json+=$(printf '{"cmd":"%s","cpu_integral":%s,"max_cpu":%s,"max_mem":%s}' "$(esc "$k")" "$cpu_int" "${max_cpu[$k]:-0}" "${max_mem[$k]:-0}")
    done; hist_json+="]"

    percore_json="[]"
    if [ "$percore" -eq 1 ]; then
      pc_tmp=""
      while read -r label user nice system idle iowait irq softirq steal _; do
        case "$label" in cpu) continue ;; cpu*) ;; *) continue;; esac
        core=${label#cpu}
        total=$((user+nice+system+idle+iowait+irq+softirq+steal)); idle_all=$((idle+iowait))
        prev_t=${prev_core_total[$core]:-0}; prev_i=${prev_core_idle[$core]:-0}
        if [ "$prev_t" -eq 0 ]; then pct=0; else dt=$((total - prev_t)); di=$((idle_all - prev_i)); pct=$(awk -v dt="$dt" -v di="$di" 'BEGIN { if (dt<=0){print 0}else{printf "%.0f", (1-di/dt)*100}}'); fi
        prev_core_total[$core]=$total; prev_core_idle[$core]=$idle_all
        pc_tmp+=$(printf '{"core":"%s","cpu":%s},' "$core" "$pct")
      done < /proc/stat
      percore_json="[${pc_tmp%,}]"
    fi

    io_json=$(printf '{"disk_read_mb_s":%.1f,"disk_write_mb_s":%.1f,"net_rx_mbps":%.1f,"net_tx_mbps":%.1f,"per_device":%s}'       "$rd_mb" "$wr_mb" "$rx_mbps" "$tx_mbps" "$dev_metrics_json")

    temps_json="["; tfz=1
    for tfpath in /sys/class/thermal/thermal_zone*/temp; do
      [ -f "$tfpath" ] || continue
      t_raw=$(cat "$tfpath" 2>/dev/null || true); [ -z "$t_raw" ] && continue
      t_c=$(awk -v t="$t_raw" 'BEGIN {printf "%.1f", t/1000}')
      zone=$(basename "$(dirname "$tfpath")")
      [ $tfz -eq 1 ] || temps_json+=","; tfz=0
      temps_json+=$(printf '{"zone":"%s","temp_c":%s}' "$zone" "$t_c")
    done; temps_json+="]"

    max_w=$(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null || echo 0)
    max_i=$(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null || echo 0)
    nr_w=$(cat /proc/sys/fs/inotify/nr_watches 2>/dev/null || echo 0)
    inotify_json=$(printf '{"max_user_watches":%s,"max_user_instances":%s,"nr_watches":%s}' "$max_w" "$max_i" "$nr_w")

    json_blob=$(printf '{"timestamp":%s,"cpu":%s,"mem":%s,"top":%s,"historical":%s,"per_core":%s,"io":%s,"temps":%s,"inotify":%s,"cgroups":%s,"gpu":%s,"battery":%s}\n'       "$(date +%s)" "$last_cpu_pct" "$mem_pct_last" "$top_json" "$hist_json" "$percore_json" "$io_json" "$temps_json" "$inotify_json" "$cgroup_json" "$gpu_json" "$batt_json")
    if [ -n "$json_file" ]; then
      if [ "$json_stream" = "1" ]; then printf "%s" "$json_blob" >>"$json_file"; else printf "%s" "$json_blob" >"$json_file"; fi
    else
      printf "%s" "$json_blob"
    fi
    [ "$json_stream" = "1" ] || exit 0
  fi

  sleep_time="$interval"
  if [ "$json_stream" != "1" ]; then
    jitter=$(awk 'BEGIN {srand(); printf "%.2f", rand()*0.15}'); sleep_time=$(awk -v b="$interval" -v j="$jitter" 'BEGIN {printf "%.2f", b+j}')
  fi
  sleep "$sleep_time"
done
EOF
        sudo chmod +x "$sysmon_path"
        print_success "Legacy bash sysmoni installed"
    }

# --- sysmoni -----------------------------------------------
    local sysmon="/usr/local/bin/sysmoni"
    local sysmon_go="/usr/local/bin/sysmoni-go"
    local ref="${SRPS_SYSMONI_REF:-main}"

    install_sysmon_go(){
        local build_ref="$1"
        local goarch
        case "$(uname -m)" in
            x86_64|amd64) goarch="amd64" ;;
            aarch64|arm64) goarch="arm64" ;;
            *) goarch="$(uname -m)" ;;
        esac

        # 0) Try local source (dev mode)
        if [ -f "go.mod" ] && [ -d "cmd/sysmoni" ]; then
             print_info "Detected local source; building sysmoni-go from current directory..."
             local tmpbin
             tmpbin=$(mktemp)
             if out=$(CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" go build -o "$tmpbin" ./cmd/sysmoni 2>&1); then
                 sudo install -m 0755 "$tmpbin" "$sysmon_go"
                 rm -f "$tmpbin"
                 print_success "Built sysmoni-go from local source"
                 return 0
             else
                 rm -f "$tmpbin"
                 print_warning "Local build failed: $out"
             fi
        fi

        # 0.5) If ref is 'main', try to resolve 'latest' release tag for binary download
        if [ "$build_ref" = "main" ] && command -v curl >/dev/null 2>&1; then
            local latest_url
            latest_url=$(curl -Ls -o /dev/null -w '%{url_effective}' "https://github.com/Dicklesworthstone/system_resource_protection_script/releases/latest")
            if [[ "$latest_url" =~ /releases/tag/(.*)$ ]]; then
                local resolved_tag="${BASH_REMATCH[1]}"
                print_info "Resolved 'main' to latest release: $resolved_tag"
                build_ref="$resolved_tag"
            fi
        fi

        # 1) Try prebuilt release asset
        local bin_url="https://github.com/Dicklesworthstone/system_resource_protection_script/releases/download/${build_ref}/sysmoni-linux-${goarch}"
        local tmpbin
        tmpbin=$(mktemp)
        if curl -fsSL "$bin_url" -o "$tmpbin"; then
            sudo install -m 0755 "$tmpbin" "$sysmon_go"
            rm -f "$tmpbin"
            return 0
        fi
        print_info "sysmoni-go binary not found at ${bin_url}; will try to build from source"
        rm -f "$tmpbin"

        # 2) Build from source tarball (needs Go)
        if ! command -v go >/dev/null 2>&1; then
            if command -v apt-get >/dev/null 2>&1; then
                print_info "Installing Go toolchain (apt) to build sysmoni-go..."
                if ! sudo apt-get update -qq || ! sudo apt-get install -y -qq golang-go; then
                    print_warning "Failed to install Go toolchain; cannot build sysmoni-go"
                    return 1
                fi
            else
                print_warning "Go toolchain missing and apt-get unavailable; cannot build sysmoni-go"
                return 1
            fi
        fi
        local tmpdir srcdir tar_url
        tmpdir=$(mktemp -d)
        if [ "$build_ref" = "main" ] || [ "$build_ref" = "HEAD" ]; then
            tar_url="https://github.com/Dicklesworthstone/system_resource_protection_script/archive/refs/heads/${build_ref}.tar.gz"
        else
            tar_url="https://github.com/Dicklesworthstone/system_resource_protection_script/archive/refs/tags/${build_ref}.tar.gz"
        fi
        if ! curl -fsSL "$tar_url" | tar xz -C "$tmpdir"; then
            rm -rf "$tmpdir"; return 1
        fi
        srcdir=$(find "$tmpdir" -maxdepth 1 -type d -name "system_resource_protection_script-*" | head -1)
        if [ -z "$srcdir" ]; then rm -rf "$tmpdir"; return 1; fi
        if out=$(CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" go build -C "$srcdir" -o "$tmpdir/sysmoni-go" ./cmd/sysmoni 2>&1); then
            sudo install -m 0755 "$tmpdir/sysmoni-go" "$sysmon_go"
            rm -rf "$tmpdir"
            return 0
        fi
        print_warning "Go build of sysmoni-go failed: $out"
        rm -rf "$tmpdir"
        return 1
    }

    if [ "$DRY_RUN" -eq 1 ]; then
        print_info "[plan mode] Would install sysmoni-go binary (or build from source) to $sysmon_go and link $sysmon; no bash fallback in plan"
    else
        if install_sysmon_go "$ref"; then
            sudo ln -sf "$sysmon_go" "$sysmon"
            print_success "sysmoni-go installed and linked to $sysmon"
        else
            print_warning "sysmoni-go download/build failed; falling back to legacy bash sysmoni."
            install_bash_sysmoni "$sysmon"
        fi
    fi

    # Optional legacy fallback only when explicitly allowed (preserved for backward compat logic if needed, though caught above)
    if [ ! -x "$sysmon" ] && [ "${ALLOW_BASH_SYSMONI:-0}" = "1" ]; then
        install_bash_sysmoni "$sysmon"
    fi

# --- check-throttled --------------------------------------
    local check_throttled="/usr/local/bin/check-throttled"
    if sudo test -f "$check_throttled" 2>/dev/null && ! sudo grep -q "system_resource_protection_script" "$check_throttled" 2>/dev/null; then
        print_info "Backing up existing $check_throttled to ${check_throttled}.srps-backup"
        sudo cp "$check_throttled" "${check_throttled}.srps-backup"
    fi

    print_info "Installing check-throttled..."
    sudo tee "$check_throttled" >/dev/null << 'EOF'
#!/usr/bin/env bash
# Generated by system_resource_protection_script
set -euo pipefail

if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
check-throttled - list processes with nice > 0
Env:
  SRPS_JSON=1   Output JSON and exit
USAGE
  exit 0
fi

if command -v tput >/dev/null 2>&1; then
  c(){ tput setaf "$1"; }; b(){ tput bold; }; r(){ tput sgr0; }
else
  c(){ printf '\033[0;3%sm' "$1"; }; b(){ printf '\033[1m'; }; r(){ printf '\033[0m'; }
fi

if [ "${SRPS_JSON:-0}" = "1" ]; then
  esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
  printf '{"throttled":['
  first=1
  while read -r pid ni cpu mem cmd; do
    [[ "$ni" =~ ^-?[0-9]+$ ]] || continue
    [ "${ni:-0}" -gt 0 ] || continue
    [ "$first" -eq 1 ] || printf ','
    first=0
    io=$(ionice -p "$pid" 2>/dev/null | grep -oE 'idle|best-effort|rt|prio [0-9]+' | head -1 || true)
    printf '{"pid":%s,"cmd":"%s","nice":%s,"cpu":%.1f,"mem":%.1f,"io":"%s"}' \
      "$pid" "$(esc "$cmd")" "$ni" "$cpu" "$mem" "$(esc "${io:-}")"
  done < <(ps -eo pid,ni,%cpu,%mem,comm --sort=-%cpu --no-headers)
  printf ']}'
  exit 0
fi

printf "%s%sCurrently Throttled (nice>0)%s\n" "$(b)" "$(c 6)" "$(r)"
printf "%-22s %-6s %-6s %-8s %-8s %-10s\n" "PROCESS" "PID" "NI" "CPU%" "MEM%" "IO"
printf "%-22s %-6s %-6s %-8s %-8s %-10s\n" "----------------------" "------" "------" "------" "------" "----------"

found=0; count=0
while read -r pid ni cpu mem cmd; do
  [[ "$ni" =~ ^-?[0-9]+$ ]] || continue
  [ "${ni:-0}" -gt 0 ] || continue
  found=1
  io=$(ionice -p "$pid" 2>/dev/null | grep -oE 'idle|best-effort|rt|prio [0-9]+' | head -1 || true)
  printf "%-22s %-6s %-6s %-8.1f %-8.1f %-10s\n" "$cmd" "$pid" "$ni" "$cpu" "$mem" "${io:-?}"
  count=$((count+1)); [ $count -lt 8 ] || break
done < <(ps -eo pid,ni,%cpu,%mem,comm --sort=-%cpu --no-headers)
[ "$found" -eq 0 ] && printf "%s(no throttled processes)%s\n" "$(c 3)" "$(r)"
EOF
    sudo chmod +x "$check_throttled"

    # --- cursor-guard -----------------------------------------
    local cursor_guard="/usr/local/bin/cursor-guard"
    if sudo test -f "$cursor_guard" 2>/dev/null && ! sudo grep -q "system_resource_protection_script" "$cursor_guard" 2>/dev/null; then
        print_info "Backing up existing $cursor_guard to ${cursor_guard}.srps-backup"
        sudo cp "$cursor_guard" "${cursor_guard}.srps-backup"
    fi

    print_info "Installing cursor-guard (Node/Cursor process guard)..."
    sudo tee "$cursor_guard" >/dev/null << 'EOF'
#!/usr/bin/env bash
# Generated by system_resource_protection_script
MAX_NODE=${MAX_NODE:-25}
MAX_CPU=${MAX_CPU:-85}

node_count=$(pgrep -c -f "node(\.exe)?([[:space:]]|$)" 2>/dev/null || true)
[ -z "$node_count" ] && node_count=0

cpu_usage=$(awk -F'[, ]+' '/Cpu\(s\)/ {print 100-$8; exit}' < <(LC_ALL=C top -bn1) 2>/dev/null || true)
[ -z "$cpu_usage" ] && cpu_usage=0

if command -v tput >/dev/null 2>&1; then
  c(){ tput setaf "$1"; }; b(){ tput bold; }; r(){ tput sgr0; }
else
  c(){ printf '\033[0;3%sm' "$1"; }; b(){ printf '\033[1m'; }; r(){ printf '\033[0m'; }
fi

logit() {
  if command -v logger >/dev/null 2>&1; then
    logger -t srps-cursor-guard "$*"
  else
    echo "$*" >&2
  fi
}

if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
cursor-guard - constrain runaway node/cursor processes
Env:
  MAX_NODE       Max node procs before trimming (default 25)
  MAX_CPU        CPU% threshold to renice top hogs (default 85)
  SRPS_JSON=1    Emit JSON summary instead of text
USAGE
  exit 0
fi

if [ "${SRPS_JSON:-0}" = "1" ]; then
  trimmed=0
  if [ "$node_count" -gt "$MAX_NODE" ] 2>/dev/null; then
    pids=$(ps -eo pid,etimes,comm | grep -E "node(\.exe)?$" | sort -rn -k2 | awk '{print $1}')
    keep=$MAX_NODE
    # Use filter to avoid echoing empty line
    if [ -n "$pids" ]; then
        kill_list=$(echo "$pids" | head -n -"${keep}" 2>/dev/null || true)
        if [ -n "$kill_list" ]; then
            # Kill logic
            echo "$kill_list" | xargs -r kill -TERM 2>/dev/null
            sleep 1
            echo "$kill_list" | xargs -r kill -KILL 2>/dev/null
            trimmed=$(echo "$kill_list" | wc -l | tr -d '[:space:]')
        fi
    fi
  fi
  reniced=0
  if [ "$cpu_usage" -gt "$MAX_CPU" ] 2>/dev/null; then
    # Renice logic
    renice_list=$(ps -eo pid,%cpu,ni,comm --sort=-%cpu | head -n 10 | awk '{print $1}')
    if [ -n "$renice_list" ]; then
        echo "$renice_list" | xargs -r renice 19 -p 2>/dev/null
        reniced=$(echo "$renice_list" | wc -l | tr -d '[:space:]')
    fi
  fi
  printf '{"node_count":%s,"max_node":%s,"trimmed":%s,"cpu_usage":%s,"max_cpu":%s,"reniced":%s}' \
    "$node_count" "$MAX_NODE" "$trimmed" "$cpu_usage" "$MAX_CPU" "$reniced"
  exit 0
fi

printf "%s%sCursor/Node guard%s (MAX_NODE=%s MAX_CPU=%s)\n" "$(b)" "$(c 6)" "$(r)" "$MAX_NODE" "$MAX_CPU"

if [ "$node_count" -gt "$MAX_NODE" ] 2>/dev/null; then
    echo "$(c 1)[$(date)] Node swarm detected: $node_count (limit $MAX_NODE). Trimming oldest...$(r)"
    pids=$(ps -eo pid,etimes,comm | grep -E "node(\.exe)?$" | sort -rn -k2 | awk '{print $1}')
    keep=$MAX_NODE
    kill_list=$(echo "$pids" | head -n -"${keep}" 2>/dev/null || true)
    if [ -n "$kill_list" ]; then
        echo "$kill_list" | xargs -r kill -TERM 2>/dev/null
        sleep 1
        echo "$kill_list" | xargs -r kill -KILL 2>/dev/null
        trimmed=$(printf "%s\n" "$kill_list" | wc -l)
        logit "trimmed=$trimmed node_count=$node_count limit=$MAX_NODE"
    fi
else
    echo "$(c 2)Node count OK ($node_count/$MAX_NODE)$(r)"
fi

if [ "$cpu_usage" -gt "$MAX_CPU" ] 2>/dev/null; then
    echo "$(c 1)[$(date)] High CPU $cpu_usage%% → renice top hogs to 19$(r)"
    renice_list=$(ps -eo pid,%cpu,ni,comm --sort=-%cpu | head -n 10 | awk '{print $1}')
    printf "%s\n" "$renice_list" | xargs -r renice 19 -p 2>/dev/null
    reniced=$(printf "%s\n" "$renice_list" | wc -l)
    logit "reniced=$reniced cpu_usage=$cpu_usage threshold=$MAX_CPU"
else
    echo "$(c 2)CPU usage OK ($cpu_usage%% <= $MAX_CPU%%)$(r)"
fi
EOF
    sudo chmod +x "$cursor_guard"

    # --- kill-cursor ------------------------------------------
    local kill_cursor="/usr/local/bin/kill-cursor"
    if sudo test -f "$kill_cursor" 2>/dev/null && ! sudo grep -q "system_resource_protection_script" "$kill_cursor" 2>/dev/null; then
        print_info "Backing up existing $kill_cursor to ${kill_cursor}.srps-backup"
        sudo cp "$kill_cursor" "${kill_cursor}.srps-backup"
    fi

    print_info "Installing kill-cursor (emergency kill)..."
    sudo tee "$kill_cursor" >/dev/null << 'EOF'
#!/usr/bin/env bash
# Generated by system_resource_protection_script
if command -v tput >/dev/null 2>&1; then
  c(){ tput setaf "$1"; }; b(){ tput bold; }; r(){ tput sgr0; }
else
  c(){ printf '\033[0;3%sm' "$1"; }; b(){ printf '\033[1m'; }; r(){ printf '\033[0m'; }
fi

if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
kill-cursor - force kill cursor/node/electron processes
USAGE
  exit 0
fi

logit() {
  if command -v logger >/dev/null 2>&1; then logger -t srps-kill-cursor "$*"; else echo "$*" >&2; fi
}

echo "$(b)$(c 1)Killing Cursor / related node/electron processes...$(r)"
targets=("cursor" "node.*cursor" "electron.*cursor")
for sig in TERM KILL; do
  for t in "${targets[@]}"; do
    pkill -$sig -f "$t" 2>/dev/null || true
  done
  [ "$sig" = "TERM" ] && sleep 1
done
logit "signal_sequence=TERM,KILL targets=${targets[*]}"
echo "$(c 2)Done. If anything remains, try rerunning with root privileges.$(r)"
EOF
    sudo chmod +x "$kill_cursor"

    # --- srps-doctor -----------------------------------------
    local srps_doctor="/usr/local/bin/srps-doctor"
    sudo tee "$srps_doctor" >/dev/null << 'EOF'
#!/usr/bin/env bash
set -euo pipefail

color() { printf "\033[%sm%s\033[0m" "$1" "$2"; }
section() { echo -e "\n$(color "1;34" "==>") $*"; }

# root_file_state PATH -> present | absent | unknown. On some hosts /etc/ananicy.d is
# root-only (mode 700), so a plain [ -f ] run as a normal user reported existing SRPS
# rules as missing. Fall back to passwordless sudo; say "unknown" rather than guess.
root_file_state() {
  if [ -f "$1" ]; then echo present
  elif ls "$(dirname "$1")" >/dev/null 2>&1; then echo absent
  elif sudo -n test -f "$1" 2>/dev/null; then echo present
  elif sudo -n true 2>/dev/null; then echo absent
  else echo unknown; fi
}

if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
srps-doctor - quick diagnostics
Env:
  SRPS_JSON=1  Output JSON summary
USAGE
  exit 0
fi

# Capture status and stderr before filtering: journalctl may exit zero while
# warning that the caller cannot see system messages. Empty output is ambiguous.
journal_status=unknown
journal_text=""
# journal_attempt CMD... -> 0 with journal_text set when CMD read the journal.
# journalctl reports access problems on stderr, so only stderr is checked for
# them: a log line such as "Operation not permitted" is evidence to report,
# not a sign that the journal was unreadable.
journal_attempt() {
  local err_file output
  err_file="$(mktemp)" || return 1
  if output="$("$@" 2>"$err_file")" &&
     ! grep -qiE 'permission|not seeing messages|not permitted|access denied|no journal files' "$err_file"; then
    rm -f "$err_file"
    journal_text="$output"
    return 0
  fi
  rm -f "$err_file"
  return 1
}
read_journal() {
  if journal_attempt env LC_ALL=C journalctl "$@" --no-pager &&
     [ -n "$journal_text" ] && ! grep -q '^-- No entries --$' <<< "$journal_text"; then
    journal_status=readable
    return
  fi
  if journal_attempt sudo -n env LC_ALL=C journalctl "$@" --no-pager; then
    journal_status=readable
  else
    journal_text=""
    journal_status=unknown
  fi
}
read_journal -u ananicy-cpp -n 80
errs="$(printf '%s\n' "$journal_text" | awk 'tolower($0) ~ /error|failed|fatal|invalid|mismatch/ && tolower($0) !~ /cgroup .* already exists/ {if (++n <= 5) print}')"

if [ "${SRPS_JSON:-0}" = "1" ]; then
  j_active(){ systemctl is-active --quiet "$1" 2>/dev/null && echo true || echo false; }
  j_file(){ [ -f "$1" ] && echo true || echo false; }
  an_errs="null"
  if [ "$journal_status" = readable ]; then
    an_errs="["
    first=1
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      # JSON requires escaping backslashes, quotes and control characters.
      esc=${line//\\/\\\\}
      esc=${esc//\"/\\\"}
      esc=${esc//$'\t'/\\t}
      esc=${esc//$'\r'/\\r}
      [ "$first" -eq 1 ] || an_errs+=","
      an_errs+="\"$esc\""
      first=0
    done <<< "$errs"
    an_errs+="]"
  fi
  cat <<JSON
{
  "sudo_cached": $( { sudo -n true 2>/dev/null && echo true; } || echo false ),
  "services": {
    "systemd_oomd": $(j_active systemd-oomd.service),
    "gamemoded": $(j_active gamemoded.service),
    "ananicy_cpp": $(j_active ananicy-cpp)
  },
  "ananicy_errors": $an_errs,
  "ananicy_journal_status": "$journal_status",
  "user_systemd": $( { systemctl --user show-environment >/dev/null 2>&1 && echo true; } || echo false ),
  "configs": {
    "ananicy_rules": $(case "$(root_file_state /etc/ananicy.d/zz-srps/system-resource-protection.rules)" in present) echo true;; absent) echo false;; *) echo null;; esac),
    "sysctl": $(j_file /etc/sysctl.d/99-system-resource-protection.conf)
  },
  "etc_world_writable": $( { stat -c "%a" /etc 2>/dev/null | grep -qE '^[0-7]6[0-7]'; } && echo true || echo false ),
  "in_docker_group": $( { id -nG "${USER:-$(id -un)}" | grep -qw docker; } && echo true || echo false )
}
JSON
  exit 0
fi

section "sudo freshness"
if sudo -n true 2>/dev/null; then
  echo "sudo: ok (cached or passwordless)"
else
  echo "sudo: needs password (run sudo -v)"
fi

section "conflicts & services"
status_line() {
  local svc="$1" label="$2" warn="$3"
  if systemctl is-active --quiet "$svc" 2>/dev/null; then
    echo "$(color 32 "✔") $label: active"
  else
    prefix=$( [ -n "$warn" ] && echo "$(color 33 "⚠")" || echo "$(color 31 "✘")" )
    echo "$prefix $label: inactive"
  fi
}

status_line systemd-oomd.service "systemd-oomd" warn
status_line gamemoded.service "gamemoded" warn
status_line ananicy-cpp "ananicy-cpp" warn

section "systemd user session"
if systemctl --user show-environment >/dev/null 2>&1; then
  echo "systemd --user: available"
else
  echo "⚠ systemd --user not reachable (limited* aliases may fail)"
fi

section "config files"
case "$(root_file_state /etc/ananicy.d/zz-srps/system-resource-protection.rules)" in
  present) echo "SRPS ananicy rules present" ;;
  absent) echo "⚠ SRPS ananicy rules missing" ;;
  *) echo "? SRPS ananicy rules: /etc/ananicy.d is not readable as $(id -un); run: sudo srps-doctor" ;;
esac
if [ "$(root_file_state /etc/ananicy.d/00-default/99-system-resource-protection.rules)" = present ]; then echo "⚠ legacy SRPS rules file still present in 00-default (re-run the installer to migrate)"; fi
if [ -f /etc/sysctl.d/99-system-resource-protection.conf ]; then echo "sysctl config present"; else echo "sysctl config missing"; fi

section "ananicy recent errors (last 50 lines)"
if [ "$journal_status" != readable ]; then
  echo "unknown: journal not readable or no accessible evidence as $(id -un); run: sudo srps-doctor"
elif [ -z "$errs" ]; then
  echo "none seen"
else
  printf '%s\n' "$errs"
fi

section "permissions & groups"
if stat -c "%a" /etc 2>/dev/null | grep -qE '^[0-7]6[0-7]'; then
  echo "⚠ /etc has group/world write bits; tighten permissions"
else
  echo "/etc perms: ok"
fi
if id -nG "${USER:-$(id -un)}" | grep -qw docker; then
  echo "⚠ user in docker group (container cgroups can behave differently)"
else
  echo "docker group: not a member"
fi

section "recent errors"
journal_status=unknown
read_journal -p err -b -n 20
if [ "$journal_status" = readable ]; then
  printf '%s\n' "$journal_text"
else
  echo "unknown: system journal evidence unavailable; run: sudo srps-doctor"
fi

section "recommendations"
echo "- Disable gamemoded if scheduling conflicts appear"
echo "- Ensure systemd user session is running for limited* aliases"
EOF
    sudo chmod +x "$srps_doctor"

    # --- srps-reload-rules -----------------------------------
    local srps_reload="/usr/local/bin/srps-reload-rules"
    sudo tee "$srps_reload" >/dev/null << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
srps-reload-rules - restart ananicy-cpp and report rule count
Env:
  SRPS_JSON=1  Emit JSON summary
USAGE
  exit 0
fi
# ananicy-cpp installs to /usr/local/bin (CMake default); accept it there even
# when the caller's PATH omits /usr/local/bin.
have_ananicy() {
  command -v ananicy-cpp >/dev/null 2>&1 || [ -x /usr/local/bin/ananicy-cpp ] || [ -x /usr/bin/ananicy-cpp ]
}
reload_ananicy_service() {
  local mutex="${SRPS_ANANICY_MUTEX:-/dev/shm/AnanicyCppMutex}" proc_rc=0
  sudo systemctl daemon-reload
  sudo systemctl stop ananicy-cpp >/dev/null 2>&1 || true
  sudo systemctl reset-failed ananicy-cpp >/dev/null 2>&1 || true
  if ! sudo test -L "$mutex" 2>/dev/null && sudo test -f "$mutex" 2>/dev/null; then
    if command -v pgrep >/dev/null 2>&1; then
      sudo pgrep -x ananicy-cpp >/dev/null 2>&1 || proc_rc=$?
    elif command -v pidof >/dev/null 2>&1; then
      sudo pidof ananicy-cpp >/dev/null 2>&1 || proc_rc=$?
    else
      proc_rc=2
    fi
    if [ "$proc_rc" -eq 1 ]; then
      sudo rm -f -- "$mutex" >/dev/null 2>&1 || true
    fi
  fi
  sudo systemctl start ananicy-cpp
}
if [ "${SRPS_JSON:-0}" = "1" ]; then
  if have_ananicy && command -v systemctl >/dev/null 2>&1; then
    ok=$(reload_ananicy_service >/dev/null 2>&1 && echo true || echo false)
    sleep 2
    count=$(sudo journalctl -u ananicy-cpp -n 20 --no-pager 2>/dev/null | grep -oP 'Worker initialized with \K[0-9]+' | head -1 || echo '?')
    printf '{"restarted":%s,"rules":"%s"}\n' "$ok" "$count"
  else
    printf '{"restarted":false,"error":"ananicy/systemctl missing"}\n'
    exit 1
  fi
  exit 0
fi

echo "Reloading ananicy-cpp rules..."
if [ ! -d /etc/ananicy.d ]; then
  echo "No /etc/ananicy.d found" >&2
  exit 1
fi

if have_ananicy && command -v systemctl >/dev/null 2>&1; then
  reload_ananicy_service
  sleep 2
  count=$(sudo journalctl -u ananicy-cpp -n 20 --no-pager 2>/dev/null | grep -oP 'Worker initialized with \K[0-9]+' | head -1 || echo '?')
  echo "$(tput bold 2>/dev/null || true)ananicy-cpp restarted$(tput sgr0 2>/dev/null || true); rules loaded: ${count}"
else
  echo "ananicy-cpp/systemctl not available" >&2
  exit 1
fi
EOF
    sudo chmod +x "$srps_reload"

    # --- srps-pull-rules -------------------------------------
    if [ "$ENABLE_RULE_PULL" -eq 1 ]; then
        local srps_pull="/usr/local/bin/srps-pull-rules"
        sudo tee "$srps_pull" >/dev/null << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
if command -v tput >/dev/null 2>&1; then
  c(){ tput setaf "$1"; }; b(){ tput bold; }; r(){ tput sgr0; }
else
  c(){ printf '\033[0;3%sm' "$1"; }; b(){ printf '\033[1m'; }; r(){ printf '\033[0m'; }
fi

if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
srps-pull-rules - refresh ananicy community rules with backup
USAGE
  exit 0
fi

echo "$(b)$(c 6)Fetching latest CachyOS ananicy rules...$(r)"
git clone -q --depth 1 https://github.com/CachyOS/ananicy-rules.git "$tmpdir/ananicy-rules"
backup="/etc/ananicy.d.backup-$(date +%Y%m%d-%H%M%S)-pull"
echo "$(c 3)Backup -> $backup$(r)"
sudo cp -a /etc/ananicy.d "$backup" || true
sudo rm -rf /etc/ananicy.d
sudo mkdir -p /etc/ananicy.d
sudo cp -a "$tmpdir/ananicy-rules"/* /etc/ananicy.d/
if [ -d "$backup/10-local" ]; then
  sudo cp -a "$backup/10-local" /etc/ananicy.d/ || true
fi
# Re-emit the SRPS override too — a bare CachyOS refresh re-classifies sshd /
# bun / agent CLIs as BG_CPUIO and would re-freeze remote sessions otherwise.
# The legacy 00-default/99-... location is migrated to zz-srps/ on the way.
srps_rules="/etc/ananicy.d/zz-srps/system-resource-protection.rules"
if [ -f "$backup/zz-srps/system-resource-protection.rules" ]; then
  sudo mkdir -p /etc/ananicy.d/zz-srps
  sudo cp -a "$backup/zz-srps/system-resource-protection.rules" "$srps_rules" || true
elif [ -f "$backup/00-default/99-system-resource-protection.rules" ]; then
  sudo mkdir -p /etc/ananicy.d/zz-srps
  sudo cp "$backup/00-default/99-system-resource-protection.rules" "$srps_rules" || true
fi

# ananicy-cpp loads rule files in readdir order (unsorted) and the last
# definition of a name wins, so placement cannot make an override stick. Comment
# out every community definition of a name owned by zz-srps (and, above that,
# by 10-local) so the override is the only live one. Mirrors the installer.
prune() {
  local winner="$1" root="$2" protected="${3:-}" names script name esc
  sudo test -e "$winner" 2>/dev/null || return 0
  names="$(sudo find "$winner" -type f -name '*.rules' -exec cat {} + 2>/dev/null \
    | sed -n '/^[[:space:]]*#/d; s/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | sort -u)"
  [ -n "$names" ] || return 0
  script="$tmpdir/prune-$$.sed"
  : > "$script"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    esc="$(printf '%s' "$name" | sed 's/[]\/$*.^[]/\\&/g')"
    printf '/^[[:space:]]*#/!{/"name"[[:space:]]*:[[:space:]]*"%s"/s/^/# [srps-override] /;}\n' "$esc" >> "$script"
  done <<< "$names"
  local -a args=("$root" -type f -name '*.rules' -not -path "$winner" -not -path "$winner/*")
  [ -n "$protected" ] && args+=(-not -path "$protected" -not -path "$protected/*")
  sudo find "${args[@]}" -exec sed -i -f "$script" {} + 2>/dev/null || true
}
prune /etc/ananicy.d/zz-srps /etc/ananicy.d /etc/ananicy.d/10-local
prune /etc/ananicy.d/10-local /etc/ananicy.d
echo "$(c 2)Rules refreshed$(r) | backup: $backup"
echo "Run 'srps-reload-rules' (or restart ananicy-cpp) to load them."
EOF
        sudo chmod +x "$srps_pull"
    fi

        # --- srps-report (HTML snapshot) -------------------------
    if [ "$ENABLE_HTML_REPORT" -eq 1 ]; then
        local srps_report="/usr/local/bin/srps-report"
        sudo tee "$srps_report" >/dev/null << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
out="/tmp/srps-report.html"
load=$(uptime)
mem=$(free -h)
topcpu=$(ps aux --sort=-%cpu | head -5)
topmem=$(ps aux --sort=-%mem | head -5)
status=$(systemctl is-active ananicy-cpp 2>/dev/null || true)

if [ "${1:-}" = "--help" ]; then
  cat <<'USAGE'
srps-report - write HTML snapshot to /tmp/srps-report.html
USAGE
  exit 0
fi

cat > "$out" <<HTML
<html><head><meta charset="utf-8"><title>SRPS Snapshot</title></head><body>
<h1 style="font-family: sans-serif; color:#4c6ef5;">SRPS Snapshot</h1>
<h2>System</h2><pre>$load</pre>
<h2>Memory</h2><pre>$mem</pre>
<h2>Services</h2><pre>ananicy-cpp: $status</pre>
<h2>Top CPU</h2><pre>$topcpu</pre>
<h2>Top MEM</h2><pre>$topmem</pre>
</body></html>
HTML
echo "Wrote $out"
EOF
        sudo chmod +x "$srps_report"
    fi

    # --- bash completion --------------------------------------
    local completion_file="/etc/bash_completion.d/srps"
    sudo tee "$completion_file" >/dev/null << 'EOF'
_srps_install_complete() {
  local cur
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=( $(compgen -W "--install --uninstall --plan -y --yes" -- "$cur") )
}
complete -F _srps_install_complete install.sh
complete -W "srps-doctor srps-reload-rules srps-pull-rules srps-report sysmoni check-throttled cursor-guard kill-cursor" srps-doctor srps-reload-rules srps-pull-rules srps-report sysmoni check-throttled cursor-guard kill-cursor
EOF

    print_info "Bash completions installed at $completion_file"

    print_success "Monitoring and helper tools installed (sysmoni, check-throttled, cursor-guard, kill-cursor, srps-doctor, srps-reload-rules${ENABLE_RULE_PULL:+, srps-pull-rules}${ENABLE_HTML_REPORT:+, srps-report})"
}
# --------------- Shell Aliases / Environment -----------------
detect_shell_rc() {
    # 1. Trust ZDOTDIR if set (explicit zsh setup)
    if [ -n "${ZDOTDIR:-}" ] && [ -f "${ZDOTDIR}/.zshrc" ]; then
        SHELL_RC="${ZDOTDIR}/.zshrc"
        return
    fi

    # 2. Check current user shell
    local shell_name
    if [ -n "${SUDO_USER:-}" ] && command -v getent >/dev/null 2>&1; then
        local sudo_shell
        sudo_shell=$(getent passwd "$SUDO_USER" | cut -d: -f7)
        if [ -n "$sudo_shell" ]; then
            shell_name=$(basename "$sudo_shell")
        else
            shell_name=$(basename "${SHELL:-bash}")
        fi
    else
        shell_name=$(basename "${SHELL:-bash}")
    fi

    if [ "$shell_name" = "zsh" ] && [ -f "$HOME/.zshrc" ]; then
        SHELL_RC="$HOME/.zshrc"
        return
    elif [ "$shell_name" = "bash" ] && [ -f "$HOME/.bashrc" ]; then
        SHELL_RC="$HOME/.bashrc"
        return
    fi

    # 3. Fallback heuristics
    if [ -f "$HOME/.zshrc" ]; then
        SHELL_RC="$HOME/.zshrc"
    elif [ -f "$HOME/.bashrc" ]; then
        SHELL_RC="$HOME/.bashrc"
    else
        SHELL_RC="$HOME/.bashrc"
    fi
}

# Marker lines of the SRPS block in a user's shell rc.
SRPS_RC_START='# >>> system_resource_protection_script >>>'
SRPS_RC_END='# <<< system_resource_protection_script <<<'

# srps_rc_block_lines RC
# Prints "START_LINE END_LINE" for a well-formed SRPS block: exactly one start-marker
# line and exactly one end-marker line, start before end.
# Returns 1 when RC has neither marker line, and 2 when the markers are damaged (one
# missing, duplicated, or out of order). Callers must leave a damaged file untouched:
# deleting "from the start marker to the end marker" with the end marker missing
# would delete the rest of the file.
srps_rc_block_lines() {
    local rc="$1" starts ends
    starts="$(grep -n -x -F -- "$SRPS_RC_START" "$rc" 2>/dev/null | cut -d: -f1 || true)"
    ends="$(grep -n -x -F -- "$SRPS_RC_END" "$rc" 2>/dev/null | cut -d: -f1 || true)"
    if [ -z "$starts" ] && [ -z "$ends" ]; then
        return 1
    fi
    case "$starts" in '' | *[!0-9]*) return 2 ;; esac
    case "$ends" in '' | *[!0-9]*) return 2 ;; esac
    if [ "$starts" -ge "$ends" ]; then
        return 2
    fi
    printf '%s %s\n' "$starts" "$ends"
}

# srps_rc_rewrite_block RC START_LINE END_LINE [NEW_BLOCK]
# Replaces lines START_LINE..END_LINE of RC with NEW_BLOCK, in place, or removes
# them when NEW_BLOCK is omitted. Lines outside the block keep their order and
# position. RC is first copied to RC.srps-bak (retaining any different previous
# backup), and the result is written through RC, so a symlinked rc stays a symlink.
srps_rc_rewrite_block() {
    local rc="$1" start="$2" end="$3" new_block="${4:-}" tmp older_backup
    tmp="$(mktemp)"
    {
        if [ "$start" -gt 1 ]; then
            sed -n "1,$((start - 1))p" "$rc"
        fi
        if [ -n "$new_block" ]; then
            printf '%s\n' "$new_block"
        fi
        sed -n "$((end + 1)),\$p" "$rc"
    } > "$tmp"
    # An earlier SRPS update may already have overwritten an operator's custom
    # block. Its backup can be the only remaining copy: never discard that copy
    # just because this installer is now correcting the generated policy.
    if { [ -e "$rc.srps-bak" ] || [ -L "$rc.srps-bak" ]; } && ! cmp -s "$rc" "$rc.srps-bak"; then
        older_backup="$(mktemp "$rc.srps-bak.XXXXXX")"
        cp -p "$rc.srps-bak" "$older_backup"
        print_info "Retained older shell configuration backup as $older_backup"
    fi
    cp -p "$rc" "$rc.srps-bak"
    cat "$tmp" > "$rc"
    rm -f "$tmp"
}

# Recover operator edits to the legacy storage footer without evaluating them.
# Only the three storage policies actually shipped by SRPS are disposable. A
# customized footer moves outside the managed markers, where later refreshes
# (and uninstall) leave it alone. Also accept old abbreviated blocks containing
# storage assignments only; never guess where an arbitrary shell fragment ends.
srps_rc_legacy_storage() {
    local block="$1" footer normalized guarded_defaults
    if grep -q -x -F '# Rust / Cargo env' <<< "$block"; then
        footer="$(awk -v end="$SRPS_RC_END" '
            $0 == end { exit }
            in_storage { print }
            $0 == "# Rust / Cargo env" { in_storage = 1 }
        ' <<< "$block")"
    elif grep -q -x -F '# Build storage defaults are independent of the aliases above. This user-owned' <<< "$block"; then
        # Current managed code: operator settings live in storage.sh or outside
        # these markers. Do not fossilize a previous version of our own defaults.
        return 0
    else
        footer="$(printf '%s\n' "$block" | sed '1d; $d')"
        if ! printf '%s\n' "$footer" | awk '
            /^[[:space:]]*(#|$)/ { next }
            /^[[:space:]]*(export[[:space:]]+)?(TMPDIR|CARGO_TARGET_DIR)=/ { seen = 1; next }
            /^[[:space:]]*unset[[:space:]]+(TMPDIR|CARGO_TARGET_DIR)([[:space:]]+(TMPDIR|CARGO_TARGET_DIR))?[[:space:]]*$/ { seen = 1; next }
            { other = 1 }
            END { exit (!seen || other) }
        '; then
            # A nonstandard block may contain compound storage logic. Retain it
            # intact rather than silently discard an operator's configuration.
            if sed '/^[[:space:]]*#/d' <<< "$footer" | grep -E '(^|[^[:alnum:]_])(TMPDIR|CARGO_TARGET_DIR)([^[:alnum:]_]|$)' >/dev/null; then
                return 2
            fi
            return 0
        fi
    fi
    normalized="$(printf '%s\n' "$footer" | sed '/^[[:space:]]*#/d; /^[[:space:]]*$/d; s/^[[:space:]]*//; s/[[:space:]]*$//')"
    case "$normalized" in
        ''|'export TMPDIR=/tmp
export CARGO_TARGET_DIR=/tmp/cargo-target'|'export TMPDIR=/data/tmp
export CARGO_TARGET_DIR=/data/tmp/cargo-target') return 0 ;;
    esac
    guarded_defaults="$(cat <<'EOF'
if [ -d /data/tmp ] && [ -w /data/tmp ]; then
export TMPDIR=/data/tmp
export CARGO_TARGET_DIR=/data/tmp/cargo-target
else
export TMPDIR="${TMPDIR:-/tmp}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-/tmp/cargo-target}"
fi
EOF
    )"
    [ "$normalized" != "$guarded_defaults" ] || return 0
    printf '%s\n' "$footer"
}

# The block SRPS keeps in the user's shell rc, between its two marker lines.
# configure_shell_aliases appends it, and replaces an older block that differs.
srps_shell_block() {
    cat << 'EOF'
# >>> system_resource_protection_script >>>
# Resource-limited command runners using systemd user scopes (if available)
if command -v systemd-run >/dev/null 2>&1; then
  alias limited="systemd-run --user --scope -p CPUQuota=50% --"
  alias limited-mem="systemd-run --user --scope -p MemoryMax=8G --"
  alias cargo-limited="systemd-run --user --scope -p CPUQuota=75% -p MemoryMax=50G cargo"
  alias make-limited="systemd-run --user --scope -p CPUQuota=75% make -j$(nproc)"
  alias node-limited="systemd-run --user --scope -p CPUQuota=75% -p MemoryMax=8G node"
fi

# Monitoring helpers (only if helpers are available)
if command -v sysmoni >/dev/null 2>&1; then
  alias sys='sysmoni'
fi
if command -v check-throttled >/dev/null 2>&1; then
  alias throttled='check-throttled'
fi

# Build storage defaults are independent of the aliases above. This user-owned
# configuration is read at shell startup and is never rewritten by SRPS.
# Set SRPS_STORAGE_POLICY=preserve to disable all SRPS storage defaults.
_srps_storage_setup() {
  local srps_config srps_candidate srps_root_device srps_device
  local srps_root_mount srps_mount srps_fstype srps_extra srps_mount_info
  srps_config="${SRPS_STORAGE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/srps/storage.sh}"
  if [ -e "$srps_config" ] || [ -L "$srps_config" ] || [ -n "${SRPS_STORAGE_CONFIG:-}" ]; then
    if [ ! -f "$srps_config" ] || [ ! -r "$srps_config" ]; then
      printf 'SRPS: storage configuration is unavailable; leaving build storage unchanged: %s\n' "$srps_config" >&2
      return 0
    fi
    if ! . "$srps_config"; then
      printf 'SRPS: could not load storage configuration: %s\n' "$srps_config" >&2
      return 0
    fi
  fi
  case "${SRPS_STORAGE_POLICY:-auto}" in
    preserve) return 0 ;;
    auto) ;;
    *) printf 'SRPS: unknown SRPS_STORAGE_POLICY; leaving build storage unchanged\n' >&2; return 0 ;;
  esac

  # A global target bypasses Cargo project configuration and target symlinks.
  # Only an intentional override may create one. Even explicit empty values
  # of either standard variable belong to the operator and must be preserved.
  if [ "${CARGO_TARGET_DIR+x}" != x ] && [ -n "${SRPS_CARGO_TARGET_DIR:-}" ]; then
    export CARGO_TARGET_DIR="$SRPS_CARGO_TARGET_DIR"
  fi
  [ "${TMPDIR+x}" != x ] || return 0
  if [ "${SRPS_TMPDIR+x}" = x ]; then
    if [ -n "$SRPS_TMPDIR" ]; then
      if [ -d "$SRPS_TMPDIR" ] && [ -w "$SRPS_TMPDIR" ] && [ -x "$SRPS_TMPDIR" ]; then
        export TMPDIR="$SRPS_TMPDIR"
      else
        printf 'SRPS: configured temporary directory is unavailable; leaving TMPDIR unset: %s\n' "$SRPS_TMPDIR" >&2
      fi
    fi
    return 0
  fi

  # A name such as /data/tmp says nothing about its backing storage. Require
  # both filesystem/device probes to establish a persistent filesystem distinct
  # from /. Bind mounts, tmpfs, missing tools and ambiguous evidence do not qualify.
  # This establishes filesystem separation, not free space or quota headroom.
  command -v stat >/dev/null 2>&1 && command -v findmnt >/dev/null 2>&1 || return 0
  srps_root_device="$(stat -L -c '%d' -- / 2>/dev/null)" || return 0
  srps_root_mount="$(findmnt --noheadings --raw --output MAJ:MIN --target / 2>/dev/null)" || return 0
  case "$srps_root_device" in ''|*[!0-9]*) return 0 ;; esac
  case "$srps_root_mount" in
    ''|*[!0-9:]*|:*|*:|*:*:*) return 0 ;;
    *:*) ;;
    *) return 0 ;;
  esac
  for srps_candidate in /data/build/tmp/shell /data/tmp; do
    [ -d "$srps_candidate" ] && [ -w "$srps_candidate" ] && [ -x "$srps_candidate" ] || continue
    srps_device="$(stat -L -c '%d' -- "$srps_candidate" 2>/dev/null)" || continue
    case "$srps_device" in ''|*[!0-9]*) continue ;; esac
    [ "$srps_device" != "$srps_root_device" ] || continue
    srps_mount_info="$(findmnt --noheadings --raw --output FSTYPE,MAJ:MIN --target "$srps_candidate" 2>/dev/null)" || continue
    # Raw findmnt output is a single space-separated record, with no padding.
    # Reject extra fields/records instead of treating incomplete evidence as safe.
    case "$srps_mount_info" in *'
'*) continue ;; esac
    IFS=' ' read -r srps_fstype srps_mount srps_extra <<SRPS_MOUNT
$srps_mount_info
SRPS_MOUNT
    [ -z "$srps_extra" ] || continue
    case "$srps_fstype" in ext2|ext3|ext4|xfs|btrfs|zfs) ;; *) continue ;; esac
    case "$srps_mount" in
      ''|*[!0-9:]*|:*|*:|*:*:*) continue ;;
      *:*) ;;
      *) continue ;;
    esac
    [ "$srps_mount" != "$srps_root_mount" ] || continue
    export TMPDIR="$srps_candidate"
    break
  done
  # With no trustworthy candidate, leave TMPDIR unset for the host/tool default.
  return 0
  }
_srps_storage_setup
unset -f _srps_storage_setup
# <<< system_resource_protection_script <<<
EOF
}

configure_shell_aliases() {
    if [ "$ENABLE_SHELL_ALIASES" -ne 1 ]; then
        print_warning "Shell alias configuration skipped by configuration."
        return
    fi

    detect_shell_rc
    print_info "Using shell rc file: $SHELL_RC"

    # Create the rc file only when it is missing, and never in plan mode. An
    # unconditional touch changed the file's mtime on every run, DRY_RUN included.
    if [ ! -e "$SHELL_RC" ] && [ "$DRY_RUN" -ne 1 ]; then
        mkdir -p "$(dirname "$SHELL_RC")"
        touch "$SHELL_RC"
    fi

    # Render the current block once, so an existing block can be compared with it.
    # A block from an older installer used to be left alone forever ("already
    # present"), so later fixes to the block never reached existing installs.
    local srps_block block_lines block_rc=0
    srps_block="$(srps_shell_block)"
    block_lines="$(srps_rc_block_lines "$SHELL_RC")" || block_rc=$?
    if [ "$block_rc" -eq 2 ]; then
        print_warning "$SHELL_RC has a damaged SRPS block: expected exactly one '$SRPS_RC_START' line followed by exactly one '$SRPS_RC_END' line. Leaving the file untouched; repair or remove those marker lines by hand, then re-run."
        return
    fi
    if [ "$block_rc" -eq 0 ]; then
        local block_start="${block_lines% *}" block_end="${block_lines#* }" existing_block
        existing_block="$(sed -n "${block_start},${block_end}p" "$SHELL_RC")"
        if [ "$existing_block" = "$srps_block" ]; then
            print_success "Shell aliases already present in $SHELL_RC"
            return
        fi
        local preserved_storage migration_rc=0
        preserved_storage="$(srps_rc_legacy_storage "$existing_block")" || migration_rc=$?
        if [ "$migration_rc" -ne 0 ]; then
            print_warning "$SHELL_RC has unrecognized custom storage logic in its SRPS block. Leaving it untouched to preserve operator settings; move that logic outside the markers or into your SRPS storage.sh before refreshing."
            return
        fi
        if [ "$DRY_RUN" -eq 1 ]; then
            print_info "[plan mode] Would update the SRPS block in $SHELL_RC"
            if [ -n "$preserved_storage" ]; then
                print_info "[plan mode] Would preserve custom build-storage settings outside the managed block."
            fi
            return
        fi
        if [ -n "$preserved_storage" ]; then
            print_info "Preserving custom build-storage settings outside the managed block in $SHELL_RC"
            srps_block="$(printf '%s\n%s\n%s\n\n%s' \
                '# SRPS preserved operator build storage (not managed; edit here or use storage.sh).' \
                "$preserved_storage" \
                '# End preserved operator build storage.' \
                "$srps_block")"
        fi
        print_info "Updating the SRPS block in $SHELL_RC in place (it differs from this installer's block; previous file kept as $SHELL_RC.srps-bak)"
        srps_rc_rewrite_block "$SHELL_RC" "$block_start" "$block_end" "$srps_block"
        print_success "SRPS block updated in $SHELL_RC"
        return
    fi

    if command -v systemd-run >/dev/null 2>&1; then
        if command -v systemctl >/dev/null 2>&1 && ! systemctl --user show-environment >/dev/null 2>&1; then
            print_warning "systemd-run is available but the user systemd instance looks inactive; 'limited*' aliases may show bus errors until a user systemd session is running (e.g., login via a systemd-managed session or enable lingering)."
        fi
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        print_info "[plan mode] Would append SRPS aliases to $SHELL_RC"
        return
    fi

    print_info "Adding resource-limited helpers and aliases to $SHELL_RC"
    printf '\n%s\n' "$srps_block" >> "$SHELL_RC"

    print_success "Shell aliases added to $SHELL_RC"
}

# --------------- Final Summary (Install) ---------------------
show_final_summary_install() {
    if [ "$DRY_RUN" -eq 1 ]; then
        print_info "PLAN COMPLETE (service health not verified)"
        return
    fi
    if [ "$ENABLE_ANANICY" -eq 1 ]; then
        ananicy_cpp_installed || { print_warning "SETUP FAILED: ananicy-cpp cannot load/run"; return 1; }
        if [ "$HAS_SYSTEMD" -eq 1 ]; then
            if ! srps_service_stable; then
                print_warning "SETUP FAILED: required ananicy-cpp service is unhealthy"
                return 1
            fi
            # A crash after startup verification, followed by a stable
            # automatic restart, passes the window above but raises NRestarts.
            if [ -n "${SRPS_STARTUP_NRESTARTS:-}" ] &&
               [ "${SRPS_SERVICE_NRESTARTS:-}" != "$SRPS_STARTUP_NRESTARTS" ]; then
                print_warning "SETUP FAILED: ananicy-cpp restarted after startup verification (${SRPS_STARTUP_NRESTARTS} -> ${SRPS_SERVICE_NRESTARTS:-unknown}); inspect sudo journalctl -u ananicy-cpp"
                return 1
            fi
        fi
    fi
    echo -e "\n${CYAN}${BOLD}Service status summary:${NC}"

    if [ "$HAS_SYSTEMD" -eq 1 ]; then
        local ananicy_status
        if systemctl is-active --quiet ananicy-cpp; then
            ananicy_status="${GREEN}active${NC}"
        else
            ananicy_status="${RED}inactive${NC}"
        fi

        echo -e "  ananicy-cpp:   $ananicy_status"
    else
        echo -e "  ${YELLOW}Systemd not detected; service status unknown.${NC}"
    fi

    echo -e "\n${GREEN}${BOLD}╔════════════════════════════════════════════════════════════╗"
    echo -e   "║                  ✅ SETUP COMPLETE ✅                      ║"
    echo -e   "╚════════════════════════════════════════════════════════════╝${NC}"

    echo -e "\n${YELLOW}${BOLD}New commands:${NC}"
    echo -e "  ${CYAN}sysmoni${NC}         - Live system resource monitor"
    echo -e "  ${CYAN}check-throttled${NC} - Show currently throttled processes"
    echo -e "  ${CYAN}cursor-guard${NC}    - Guard against runaway Node/Cursor"
    echo -e "  ${CYAN}kill-cursor${NC}     - Hard-kill Cursor/Node/Electron"
    echo -e "  ${CYAN}limited <cmd>${NC}   - Run any command with 50% CPU cap"
    echo -e "  ${CYAN}limited-mem <cmd>${NC}- Run any command with 8G mem cap"
    echo -e "  ${CYAN}cargo-limited${NC}   - Run cargo with CPU/RAM limits"
    echo -e "  ${CYAN}make-limited${NC}    - Run make with CPU limits"
    echo -e "  ${CYAN}node-limited${NC}    - Run node with CPU/RAM limits"

    echo -e "\n${YELLOW}${BOLD}Protection is biased towards:${NC}"
    echo -e "  • Compilers / build systems (Rust, C/C++, Java, Node)"
    echo -e "  • Browsers and Electron apps (Chrome, Firefox, Slack, Discord, etc.)"
    echo -e "  • Cursor, VS Code, and heavy IDE tooling"
    echo -e "  • Containers / virtualization (Docker, QEMU, etc.)"

    echo -e "\n${MAGENTA}${BOLD}Final step:${NC}"
    echo -e "  Run ${CYAN}source \"$SHELL_RC\"${NC} or open a new shell to use the new aliases.\n"
}

sample_service_logs() {
    if [ "$DRY_RUN" -eq 1 ]; then
        return
    fi
    if [ "$HAS_SYSTEMD" -eq 1 ]; then
        local recent_errors
        local -a journal_args=(-u ananicy-cpp -n 80 --no-pager)
        if [[ "${INSTALL_STARTED_EPOCH:-}" =~ ^[0-9]+$ ]]; then
            journal_args+=(--since "@$INSTALL_STARTED_EPOCH")
        fi
        recent_errors="$(
            sudo journalctl "${journal_args[@]}" 2>/dev/null \
                | grep -i -E 'error|failed|fatal|invalid|mismatch' \
                | grep -vi 'cgroup .* already exists' \
                | tail -10 \
                || true
        )"
        if [ -n "$recent_errors" ]; then
            print_info "Recent ananicy-cpp error log tail:"
            printf '%s\n' "$recent_errors"
        fi
    fi
}

# --------------- Uninstall Logic -----------------------------
uninstall_shell_snippets() {
    local block_lines block_rc
    for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
        [ -f "$rc" ] || continue
        block_rc=0
        block_lines="$(srps_rc_block_lines "$rc")" || block_rc=$?
        if [ "$block_rc" -eq 2 ]; then
            print_warning "$rc has a damaged SRPS block: expected exactly one '$SRPS_RC_START' line followed by exactly one '$SRPS_RC_END' line. Leaving the file untouched; remove the SRPS lines by hand."
            continue
        fi
        if [ "$block_rc" -eq 0 ]; then
            print_info "Removing SRPS shell block from $rc (previous file kept as $rc.srps-bak)"
            srps_rc_rewrite_block "$rc" "${block_lines% *}" "${block_lines#* }"
            print_success "Removed SRPS shell aliases from $rc"
        fi
    done
}

uninstall_monitoring_tools() {
    print_step "[1/4] Removing monitoring and helper utilities"

    for bin in /usr/local/bin/sysmoni /usr/local/bin/check-throttled /usr/local/bin/cursor-guard /usr/local/bin/kill-cursor /usr/local/bin/srps-doctor /usr/local/bin/srps-reload-rules /usr/local/bin/srps-pull-rules /usr/local/bin/srps-report; do
        if sudo test -f "$bin" 2>/dev/null; then
            if sudo grep -q "system_resource_protection_script" "$bin" 2>/dev/null; then
                print_info "Removing $bin"
                sudo rm -f "$bin"
                print_success "Removed $bin"
            else
                print_warning "$bin exists but does not look SRPS-managed; leaving in place."
            fi
        fi
        if sudo test -f "${bin}.srps-backup" 2>/dev/null; then
            print_info "Restoring backup ${bin}.srps-backup"
            sudo mv "${bin}.srps-backup" "$bin"
            sudo chmod +x "$bin" || true
            print_success "Restored ${bin} from backup"
        fi
    done

    if sudo test -f /etc/bash_completion.d/srps 2>/dev/null; then
        print_info "Removing bash completion file /etc/bash_completion.d/srps"
        sudo rm -f /etc/bash_completion.d/srps
    fi

}

# Remove the SRPS rule file (current and legacy locations) and restore the
# community lines the installer commented out (see srps_prune_conflicting_rules).
remove_srps_ananicy_rules() {
    sudo rm -f "$SRPS_ANANICY_RULES" "$SRPS_ANANICY_RULES_LEGACY" || true
    sudo rmdir "$SRPS_ANANICY_DIR" 2>/dev/null || true
    sudo find /etc/ananicy.d -type f -name '*.rules' \
        -exec sed -i 's/^# \[srps-override\] //' {} + 2>/dev/null || true
}

uninstall_ananicy_config() {
    print_step "[2/4] Reverting Ananicy configuration (where possible)"

    if [ ! -d /etc/ananicy.d ]; then
        print_info "/etc/ananicy.d does not exist; nothing to revert."
        return
    fi

    local backup_file="/etc/ananicy.d/.srps_backup"
    if sudo test -f "$backup_file" 2>/dev/null; then
        local backup_dir
        backup_dir="$(sudo cat "$backup_file" 2>/dev/null | head -n1 || echo "")"
        if [ -n "$backup_dir" ] && sudo test -d "$backup_dir" 2>/dev/null; then
            print_info "Restoring Ananicy rules from $backup_dir"
            # 10-local/ holds the user's rules, not SRPS's: carry the live copy
            # into the restored tree instead of deleting it with the rest (#12).
            local live_local=""
            if sudo test -d /etc/ananicy.d/10-local 2>/dev/null; then
                live_local="${backup_dir}.live-10-local"
                sudo mv /etc/ananicy.d/10-local "$live_local"
            fi
            sudo rm -rf /etc/ananicy.d
            sudo mv "$backup_dir" /etc/ananicy.d
            if [ -n "$live_local" ]; then
                if sudo test -e /etc/ananicy.d/10-local 2>/dev/null; then
                    if sudo diff -rq /etc/ananicy.d/10-local "$live_local" >/dev/null 2>&1; then
                        sudo rm -rf /etc/ananicy.d/10-local
                    else
                        # The pre-install copy differs: keep it, outside the
                        # rules tree so ananicy-cpp does not load it twice.
                        sudo mv /etc/ananicy.d/10-local "${backup_dir}.pre-install-10-local"
                        print_warning "Kept the pre-install 10-local rules at ${backup_dir}.pre-install-10-local"
                    fi
                fi
                sudo mv "$live_local" /etc/ananicy.d/10-local
                print_info "Kept your /etc/ananicy.d/10-local rules"
            fi
            print_success "Restored /etc/ananicy.d from backup"
        else
            print_warning "Recorded Ananicy backup directory is invalid; removing SRPS rules only."
            remove_srps_ananicy_rules
        fi
        sudo rm -f "$backup_file"
    else
        print_info "No SRPS backup file found; removing SRPS rules file if present."
        remove_srps_ananicy_rules
    fi

    if [ "$HAS_SYSTEMD" -eq 1 ] && systemctl is-active --quiet ananicy-cpp; then
        print_info "Reloading Ananicy service after config changes..."
        sudo systemctl restart ananicy-cpp || print_warning "Failed to restart ananicy-cpp; check status manually."
    fi
}

uninstall_sysctl_config() {
    print_step "[3/4] Reverting sysctl configuration"

    local sysctl_file="/etc/sysctl.d/99-system-resource-protection.conf"
    if sudo test -f "${sysctl_file}.srps-backup" 2>/dev/null; then
        print_info "Restoring $sysctl_file from backup"
        sudo mv "${sysctl_file}.srps-backup" "$sysctl_file"
        print_success "Restored sysctl config from backup"
    elif sudo test -f "$sysctl_file" 2>/dev/null; then
        print_info "Removing SRPS sysctl file $sysctl_file"
        sudo rm -f "$sysctl_file"
        print_success "Removed SRPS sysctl configuration"
    else
        print_info "No SRPS-managed sysctl config detected."
    fi

    if command -v sysctl >/dev/null 2>&1; then
        print_info "Reloading kernel sysctl configuration..."
        sudo sysctl --system >/dev/null 2>&1 || print_warning "sysctl --system reported errors; review sysctl configuration if needed."
    fi
}

uninstall_systemd_limits() {
    print_step "[4/4] Reverting systemd manager limits"

    if [ "$HAS_SYSTEMD" -ne 1 ]; then
        print_info "No systemd detected; nothing to revert."
        return
    fi

    local conf_file="/etc/systemd/system.conf.d/10-system-resource-protection.conf"

    if sudo test -f "${conf_file}.srps-backup" 2>/dev/null; then
        print_info "Restoring $conf_file from backup"
        sudo mv "${conf_file}.srps-backup" "$conf_file"
        print_success "Restored systemd manager config from backup"
        sudo systemctl daemon-reload
    elif sudo test -f "$conf_file" 2>/dev/null && sudo grep -q "system_resource_protection_script" "$conf_file" 2>/dev/null; then
        print_info "Removing SRPS systemd manager config $conf_file"
        sudo rm -f "$conf_file"
        sudo systemctl daemon-reload
        print_success "Removed SRPS systemd manager config"
    else
        print_info "No SRPS-managed systemd manager config detected."
    fi
}

show_final_summary_uninstall() {
    echo -e "\n${GREEN}${BOLD}╔════════════════════════════════════════════════════════════╗"
    echo -e   "║               ✅ UNINSTALL COMPLETE ✅                     ║"
    echo -e   "╚════════════════════════════════════════════════════════════╝${NC}"

    echo -e "\n${YELLOW}${BOLD}Notes:${NC}"
    echo -e "  • Packages (ananicy-cpp) were NOT removed; only config and helpers."
    echo -e "  • Restart your shell to ensure aliases/functions are gone.\n"
}

# --------------- Main Flows ----------------------------------
main_install() {
    print_banner "install"
    load_config
    detect_system
    detect_power_profile

    local power_str="unknown"
    if [ "${ON_BATTERY:-0}" -eq 1 ]; then
        power_str="battery"
    elif [ "${ON_BATTERY:-0}" -eq 0 ]; then
        power_str="ac"
    fi

    print_info "Environment:"
    local systemd_str="no" wsl_str="no"
    if [ "$HAS_SYSTEMD" -eq 1 ]; then
        systemd_str="yes"
    fi
    if [ "$IS_WSL" -eq 1 ]; then
        wsl_str="yes"
    fi

    echo -e "  Systemd:  $systemd_str"
    echo -e "  WSL:      $wsl_str"
    echo -e "  Power:    $power_str"
    echo -e "  Package:  apt-get\n"

    install_ananicy_cpp
    configure_ananicy_rules
    configure_sysctl
    configure_wsl_limits
    create_monitoring_and_tools
    configure_shell_aliases
    sample_service_logs
    show_final_summary_install
}

main_uninstall() {
    print_banner "uninstall"
    load_config
    detect_system

    if [ "$FORCE" != "yes" ] && [ -t 0 ]; then
        echo -ne "${YELLOW}This will remove SRPS configuration, helpers, and restore backups where possible.${NC}\n"
        read -rp "$(echo -e "${YELLOW}Proceed? [y/N]: ${NC}")" reply
        case "$reply" in
            y|Y|yes|YES) ;;
            *) print_warning "Uninstall aborted by user."; exit 0 ;;
        esac
    fi

    uninstall_monitoring_tools
    uninstall_ananicy_config
    uninstall_sysctl_config
    uninstall_systemd_limits
    uninstall_shell_snippets
    show_final_summary_uninstall
}

# --------------- Entry Point ---------------------------------
parse_args "$@"

if [ "$ACTION" = "install" ] || [ "$ACTION" = "plan" ]; then
    main_install
else
    main_uninstall
fi
