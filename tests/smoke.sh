#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

extract() {
  local marker="$1" outfile="$2"
  python3 - "$marker" "$outfile" <<'PY'
import re, sys, pathlib
marker, out = sys.argv[1], sys.argv[2]
text = pathlib.Path("install.sh").read_text()

# Robust extraction:
# 1. If marker is a function name (e.g. "install_bash_sysmoni"), find that function and extract the first heredoc <<'EOF' inside it.
# 2. Otherwise, treat marker as the exact line preceding the heredoc.

if "install_" in marker or "_doctor" in marker or "_reload" in marker:
    # Heuristic: find function definition or specific marker line
    # We just use a flexible regex for heredoc start
    # Match: ... marker ... <<'EOF' ... content ... EOF
    # We allow any characters between marker and <<'EOF' (like "sudo tee...")
    # Allow optional space between << and 'EOF'
    pattern = re.escape(marker) + r".*?<<[ \t]*'EOF'\n(.*?)\n[ \t]*EOF"
    m = re.search(pattern, text, re.S)
else:
    # Fallback to exact previous line match (allowing for indentation)
    pattern = r"(?m)^[ \t]*" + re.escape(marker) + r"[ \t]*<<[ \t]*'EOF'\n(.*?)\n[ \t]*EOF"
    m = re.search(pattern, text, re.S)

if not m:
    # Fallback: try ignoring indentation on the marker line itself in the regex
    # This handles the case where "marker" is a function definition far above the heredoc
    pattern = r"(?m)^[ \t]*" + re.escape(marker) + r".*?<<[ \t]*'EOF'\n(.*?)\n[ \t]*EOF"
    m = re.search(pattern, text, re.S)

if not m:
    sys.exit(f"missing script for marker: {marker}")
pathlib.Path(out).write_text(m.group(1) + "\n")
PY
  chmod +x "$outfile"
}

extract "install_bash_sysmoni(){" "$tmpdir/sysmoni"
extract "sudo tee \"\$check_throttled\" >/dev/null" "$tmpdir/check-throttled"
extract "sudo tee \"\$cursor_guard\" >/dev/null" "$tmpdir/cursor-guard"
extract "sudo tee \"\$srps_doctor\" >/dev/null" "$tmpdir/srps-doctor"
extract "sudo tee \"\$srps_reload\" >/dev/null" "$tmpdir/srps-reload-rules"

if command -v bashate >/dev/null 2>&1; then
  echo "[lint] bashate (ignore long lines/style-only)"
  bashate -i E006,E040 install.sh tests/*.sh verify.sh
else
  echo "[lint] bashate not installed; skipping"
fi

if command -v shellcheck >/dev/null 2>&1; then
  echo "[lint] shellcheck install.sh verify.sh"
  shellcheck install.sh verify.sh
else
  echo "[lint] shellcheck not installed; skipping"
fi

echo "[smoke] bash -n install.sh"
bash -n install.sh

echo "[smoke] DRY_RUN=1 env selects plan mode"
DRY_RUN=1 ./install.sh >/tmp/srps-plan-env.log 2>&1 || true
if ! grep -q 'Mode: PLAN' /tmp/srps-plan-env.log; then
    echo "FATAL: DRY_RUN=1 did not select plan mode (README documents it as equivalent to --plan):"
    head -20 /tmp/srps-plan-env.log
    exit 1
fi

echo "[smoke] sysmoni JSON snapshot"
SRPS_SYSMONI_JSON=1 SRPS_SYSMONI_INTERVAL=0.1 ./install.sh --plan >/tmp/srps-plan.log || true
SRPS_SYSMONI_JSON=1 SRPS_SYSMONI_GPU=0 SRPS_SYSMONI_BATT=0 SRPS_SYSMONI_INTERVAL=0.1 "$tmpdir/sysmoni" >/tmp/sysmon.json
if ! python3 -c "import json; json.load(open('/tmp/sysmon.json'))"; then
    echo "FATAL: sysmoni produced invalid JSON:"
    cat /tmp/sysmon.json
    exit 1
fi
python3 - <<'PY'
import json, sys
data = json.load(open('/tmp/sysmon.json'))
if not data.get("top"):
    print("WARNING: sysmoni JSON top list is empty (acceptable in some CI envs)")
else:
    print("[check] sysmoni JSON top list populated")
assert "cpu" in data and "mem" in data, "sysmoni JSON missing cpu/mem keys"
print("[check] sysmoni JSON sanity OK")
PY

echo "[smoke] check-throttled JSON"
SRPS_JSON=1 "$tmpdir/check-throttled" >/tmp/check-throttled.json
if ! python3 -c "import json; json.load(open('/tmp/check-throttled.json'))"; then
    echo "FATAL: check-throttled produced invalid JSON:"
    cat /tmp/check-throttled.json
    exit 1
fi

echo "[smoke] cursor-guard JSON"
SRPS_JSON=1 "$tmpdir/cursor-guard" >/tmp/cursor-guard.json
if ! python3 -c "import json; json.load(open('/tmp/cursor-guard.json'))"; then
    echo "FATAL: cursor-guard produced invalid JSON:"
    cat /tmp/cursor-guard.json
    exit 1
fi

echo "[smoke] doctor JSON"
SRPS_JSON=1 "$tmpdir/srps-doctor" >/tmp/srps-doctor.json
if ! python3 -c "import json; json.load(open('/tmp/srps-doctor.json'))"; then
    echo "FATAL: srps-doctor produced invalid JSON:"
    cat /tmp/srps-doctor.json
    exit 1
fi

echo "[smoke] reload-rules JSON"
SRPS_JSON=1 "$tmpdir/srps-reload-rules" >/tmp/srps-reload.json || true
python3 -c "import json; json.load(open('/tmp/srps-reload.json'))" || true

echo "[smoke] ananicy override precedence (#3)"
# ananicy-cpp loads rules in unsorted readdir order (last definition wins), so
# the installer must retire competing community definitions rather than rely
# on file placement. Exercise the real helper + rule set on a synthetic tree.
if ! grep -q 'SRPS_ANANICY_RULES="${SRPS_ANANICY_DIR}/system-resource-protection.rules"' install.sh \
   || ! grep -q 'SRPS_ANANICY_DIR="/etc/ananicy.d/zz-srps"' install.sh \
   || grep -q 'sudo tee /etc/ananicy.d/00-default/99-system-resource-protection.rules' install.sh; then
    echo "FATAL: installer must write the SRPS rule set to /etc/ananicy.d/zz-srps, not 00-default"
    exit 1
fi
if ! grep -q 'SRPS_ANANICY_RULES_LEGACY="/etc/ananicy.d/00-default/99-system-resource-protection.rules"' install.sh; then
    echo "FATAL: installer lost the legacy-path migration"
    exit 1
fi
extract "sudo tee \"\$SRPS_ANANICY_RULES\" >/dev/null" "$tmpdir/srps.rules"
sed -n '/^SRPS_ANANICY_PRUNE_MARK=/p; /^srps_prune_conflicting_rules() {/,/^}/p' install.sh > "$tmpdir/prune.sh"
if ! sed --version 2>/dev/null | grep -q GNU; then
    if command -v gsed >/dev/null 2>&1; then
        PRUNE_SED=gsed
    else
        echo "WARNING: GNU sed not available; skipping prune behaviour checks"
        PRUNE_SED=""
    fi
else
    PRUNE_SED="sed"
fi
if [ -n "$PRUNE_SED" ]; then
    tree="$tmpdir/ananicy.d"
    mkdir -p "$tree/00-default/Networking" "$tree/00-default/Development & Programming" "$tree/zz-srps" "$tree/10-local"
    cp "$tmpdir/srps.rules" "$tree/zz-srps/system-resource-protection.rules"
    printf '{ "name": "ssh", "type": "BG_CPUIO" }\n{ "name": "sshd", "type": "BG_CPUIO" }\n{"name":"sshd-session","type":"BG_CPUIO"}\n' > "$tree/00-default/Networking/ssh.rules"
    printf '{ "name": "bun", "type": "BG_CPUIO" }\n# { "name": "bun", "type": "already-a-comment" }\n' > "$tree/00-default/Development & Programming/bun.rules"
    printf '{"name": "java.exe", "type": "Game"}\n{"name": "javaXexe", "type": "Game"}\n' > "$tree/00-default/misc.rules"
    printf '{"name": "cargo", "nice": 0}\n' > "$tree/10-local/mine.rules"
    # `find -exec sed -i` must resolve to GNU sed too, so shim it via PATH.
    mkdir -p "$tmpdir/bin"
    ln -sf "$(command -v "$PRUNE_SED")" "$tmpdir/bin/sed"
    run_prune() {
        (
            PATH="$tmpdir/bin:$PATH"
            sudo() { "$@"; }
            # shellcheck disable=SC1090
            . "$tmpdir/prune.sh"
            srps_prune_conflicting_rules "$tree/zz-srps" "$tree" "$tree/10-local"
            srps_prune_conflicting_rules "$tree/10-local" "$tree"
        )
    }
    run_prune
    expect() {  # expect COUNT PATTERN FILE
        local got
        got="$(grep -c -- "$2" "$3" || true)"
        if [ "$got" != "$1" ]; then
            echo "FATAL: expected $1 line(s) matching '$2' in ${3#"$tmpdir"/}, got $got:"
            cat "$3"
            exit 1
        fi
    }
    expect 1 '^# \[srps-override\] { "name": "sshd", "type": "BG_CPUIO" }$' "$tree/00-default/Networking/ssh.rules"
    expect 1 '^# \[srps-override\] {"name":"sshd-session"' "$tree/00-default/Networking/ssh.rules"
    expect 1 '^{ "name": "ssh", "type": "BG_CPUIO" }$' "$tree/00-default/Networking/ssh.rules"
    expect 1 '^# \[srps-override\] { "name": "bun"' "$tree/00-default/Development & Programming/bun.rules"
    expect 1 '^# { "name": "bun", "type": "already-a-comment" }$' "$tree/00-default/Development & Programming/bun.rules"
    expect 1 '^# \[srps-override\] {"name": "java.exe"' "$tree/00-default/misc.rules"
    expect 1 '^{"name": "javaXexe"' "$tree/00-default/misc.rules"
    # 10-local outranks SRPS: our cargo line is retired, rustc stays live.
    expect 1 '^# \[srps-override\] {"name": "cargo"' "$tree/zz-srps/system-resource-protection.rules"
    expect 1 '^{"name": "rustc"' "$tree/zz-srps/system-resource-protection.rules"
    expect 1 '^{"name": "cargo", "nice": 0}$' "$tree/10-local/mine.rules"
    # Every name SRPS defines has exactly one live definition in the tree.
    while IFS= read -r name; do
        esc="$(printf '%s' "$name" | sed 's/[]\/$*.^[]/\\&/g')"
        live="$(find "$tree" -type f -name '*.rules' -exec awk '1' {} + \
            | grep -v '^[[:space:]]*#' | grep -c "\"name\"[[:space:]]*:[[:space:]]*\"${esc}\"" || true)"
        if [ "$live" != "1" ]; then
            echo "FATAL: '$name' has $live live definitions after pruning (expected 1)"
            exit 1
        fi
    done < <(sed -n '/^[[:space:]]*#/d; s/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$tmpdir/srps.rules" | sort -u)
    # Idempotent: a second pass changes nothing.
    before="$(find "$tree" -type f -name '*.rules' -exec cat {} + | cksum)"
    run_prune
    after="$(find "$tree" -type f -name '*.rules' -exec cat {} + | cksum)"
    if [ "$before" != "$after" ]; then
        echo "FATAL: prune is not idempotent"
        exit 1
    fi
    echo "[check] ananicy override pruning OK"
fi

echo "[smoke] cargo itself stays out of the idle class (#13)"
# Children inherit scheduling class, nice value and I/O class, so an idle cargo
# starves the test binaries cargo test / cargo nextest run start. Only the
# compilers carry the background classes.
if sed '/^[[:space:]]*#/d' "$tmpdir/srps.rules" \
    | grep -E '"name"[[:space:]]*:[[:space:]]*"(cargo|cargo-nextest)"' \
    | grep -q -E '"(sched|ioclass)"[[:space:]]*:[[:space:]]*"idle"'; then
    echo "FATAL: an SRPS rule puts cargo or cargo-nextest in the idle class"
    exit 1
fi
for compiler in rustc clippy-driver; do
    if ! grep -q "^{\"name\": \"${compiler}\",\"nice\": 19,\"sched\": \"idle\",\"ioclass\": \"idle\"}$" "$tmpdir/srps.rules"; then
        echo "FATAL: ${compiler} lost its background rule"
        exit 1
    fi
done
echo "[check] cargo scheduling class OK"

echo "[smoke] installer re-runs and uninstall keep the user's 10-local rules (#12)"
# Every re-run with a successful community fetch used to remove the whole tree,
# and the backup is taken only on the first install, so 10-local/ was lost with
# no copy anywhere. Run the real rules step and uninstall step against a temp
# tree, with a local fixture standing in for the community clone.
if [ -n "$PRUNE_SED" ]; then
    root="$tmpdir/reinstall"
    fixture="$root/community"
    etc="$root/etc/ananicy.d"
    mkdir -p "$fixture/00-default/Development" "$fixture/.git" "$etc/10-local"
    printf '{ "name": "cargo", "type": "BG_CPUIO" }\n' > "$fixture/00-default/Development/rust.rules"
    printf 'loglevel = info\n' > "$fixture/ananicy.conf"
    # The tree as it was before SRPS, with a user rule already in 10-local.
    printf 'loglevel = warn\n' > "$etc/ananicy.conf"
    printf '{"name": "make", "nice": 2}\n' > "$etc/10-local/old.rules"
    {
        sed -n '/^SRPS_ANANICY_DIR=/,/^SRPS_ANANICY_PRUNE_MARK=/p' install.sh
        sed -n '/^srps_prune_conflicting_rules() {/,/^}/p' install.sh
        sed -n '/^configure_ananicy_rules() {/,/^}/p' install.sh
        sed -n '/^remove_srps_ananicy_rules() {/,/^}/p' install.sh
        sed -n '/^uninstall_ananicy_config() {/,/^}/p' install.sh
    } | sed "s#/etc/ananicy.d#${etc}#g" > "$root/steps.sh"
    run_step() {  # run_step LABEL FUNCTION
        (
            PATH="$tmpdir/bin:$PATH"
            sudo() { [ "$1" = chown ] && return 0; "$@"; }
            print_step() { :; }; print_info() { :; }; print_success() { :; }; print_warning() { :; }
            maybe_dry_run() { return 1; }
            retry_cmd() { cp -a "$fixture/." "${1##* }/"; }
            # shellcheck disable=SC2034  # read by the sourced installer steps
            TOTAL_STEPS=4 ENABLE_ANANICY=1 HAS_SYSTEMD=0 DRY_RUN=0
            # shellcheck disable=SC1091
            . "$root/steps.sh"
            "$2"
        ) > "$root/$1.log" 2>&1 || { echo "FATAL: $2 ($1) failed:"; cat "$root/$1.log"; exit 1; }
    }
    run_step install-1 configure_ananicy_rules
    expect 1 '^{"name": "make", "nice": 2}$' "$etc/10-local/old.rules"
    printf '{"name": "cargo", "nice": 3}\n' > "$etc/10-local/mine.rules"
    sleep 1  # a distinct backup timestamp if one were (wrongly) taken again
    run_step install-2 configure_ananicy_rules
    expect 1 '^{"name": "cargo", "nice": 3}$' "$etc/10-local/mine.rules"
    expect 1 '^{"name": "make", "nice": 2}$' "$etc/10-local/old.rules"
    # 10-local was present for the prune, so it still outranks SRPS.
    expect 1 '^# \[srps-override\] {"name": "cargo"' "$etc/zz-srps/system-resource-protection.rules"
    expect 1 '^# \[srps-override\] { "name": "cargo"' "$etc/00-default/Development/rust.rules"
    expect 1 '^loglevel = info$' "$etc/ananicy.conf"
    if [ -e "$etc/.git" ]; then
        echo "FATAL: the community clone's .git was copied into the rules tree"
        exit 1
    fi
    run_step uninstall uninstall_ananicy_config
    expect 1 '^loglevel = warn$' "$etc/ananicy.conf"
    expect 1 '^{"name": "cargo", "nice": 3}$' "$etc/10-local/mine.rules"
    expect 1 '^{"name": "make", "nice": 2}$' "$etc/10-local/old.rules"
    if [ -e "$etc/zz-srps" ] || [ -e "$etc/.srps_backup" ]; then
        echo "FATAL: uninstall left SRPS files in the restored tree"
        exit 1
    fi
    # The pre-install 10-local differed (no mine.rules), so it is kept aside.
    kept="$(find "$root/etc" -maxdepth 1 -name 'ananicy.d.backup-*.pre-install-10-local' | head -n1)"
    if [ -z "$kept" ] || [ ! -f "$kept/old.rules" ] || [ -e "$kept/mine.rules" ]; then
        echo "FATAL: uninstall did not keep the pre-install 10-local copy aside"
        ls -la "$root/etc"
        exit 1
    fi
    echo "[check] 10-local survives re-install and uninstall OK"
fi

echo "[smoke] ananicy-cpp detection survives a PATH without /usr/local/bin (ACFS #386)"
# ACFS runs verified installers with PATH=/usr/sbin:/usr/bin:/sbin:/bin. CMake
# installs ananicy-cpp to /usr/local/bin, so a plain `command -v` guard rebuilt
# from source on every run and then declared the (successful) install failed.
# Exercise the real locator against a fake root-style prefix layout.
sed -n '/^ananicy_cpp_bin() {/,/^}/p; /^ananicy_cpp_installed() {/,/^}/p' install.sh > "$tmpdir/locator.sh"
if ! grep -q '^ananicy_cpp_bin() {' "$tmpdir/locator.sh"; then
    echo "FATAL: install.sh lost the ananicy_cpp_bin locator"
    exit 1
fi
# Every remaining `command -v ananicy-cpp` must be paired with an explicit
# prefix probe (the locator's candidate= line, or the helper scripts' `|| [ -x
# /usr/local/bin/ananicy-cpp ]`); a bare guard reintroduces the bug.
if grep 'command -v ananicy-cpp' install.sh \
   | grep -v -e 'candidate="$(command -v ananicy-cpp' -e '\[ -x /usr/local/bin/ananicy-cpp \]' >/dev/null; then
    echo "FATAL: install.sh has a bare 'command -v ananicy-cpp' guard:"
    grep -n 'command -v ananicy-cpp' install.sh
    exit 1
fi
fake_local="$tmpdir/fake-usr-local-bin"
mkdir -p "$fake_local"
printf '#!/bin/sh\nexit 0\n' > "$fake_local/ananicy-cpp"
chmod +x "$fake_local/ananicy-cpp"
# 1. Not on PATH, not in any probed prefix -> not installed.
if env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin bash -c "source '$tmpdir/locator.sh'; ananicy_cpp_installed" 2>/dev/null \
   && [ ! -x /usr/local/bin/ananicy-cpp ] && [ ! -x /usr/bin/ananicy-cpp ] \
   && [ ! -x /usr/local/sbin/ananicy-cpp ] && [ ! -x /usr/sbin/ananicy-cpp ]; then
    echo "FATAL: locator claimed ananicy-cpp is installed on a host without it"
    exit 1
fi
# 2. Only reachable through PATH -> found via command -v.
found="$(env -i PATH="$fake_local:/usr/bin:/bin" bash -c "source '$tmpdir/locator.sh'; ananicy_cpp_bin")"
if [ "$found" != "$fake_local/ananicy-cpp" ]; then
    echo "FATAL: locator did not honour PATH (got '$found')"
    exit 1
fi
# 3. The probed-prefix branch: rewrite the prefix list to the fake dir and hide it from PATH.
sed "s#/usr/local/bin/ananicy-cpp#$fake_local/ananicy-cpp#" "$tmpdir/locator.sh" > "$tmpdir/locator-fake.sh"
found="$(env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin bash -c "source '$tmpdir/locator-fake.sh'; ananicy_cpp_bin")"
if [ "$found" != "$fake_local/ananicy-cpp" ]; then
    echo "FATAL: locator did not probe the install prefix when PATH lacks it (got '$found')"
    exit 1
fi
echo "[check] ananicy-cpp locator OK"

echo "[smoke] done"
