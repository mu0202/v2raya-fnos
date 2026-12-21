#!/bin/bash
# ---------------------------------------------------------------------------
# tests/run-all.sh — run the whole acceptance suite in dependency order and
#                    print one consolidated result.
#
# Order matters:
#   1. lint.sh          static checks on the source tree (no build needed)
#   2. build.sh         produce dist/v2raya_<version>_x86.fpk
#   3. fpk-structure.sh assertions on the produced .fpk
#   4. smoke.sh         simulated install: start / probe / status / stop
#   5. gateway-sim.sh   prefix-preserving gateway reproduction
#   6. reinstall-keepdata.sh  reinstall over uninstall-kept data (dangling symlink)
#   7. core-start.sh    the proxy core really starts and binds inbound ports
#
# Usage:
#   bash tests/run-all.sh                       run everything for host platform
#   bash tests/run-all.sh --platform arm        lint + build arm + structure check
#   bash tests/run-all.sh --platform all        run everything for x86 + arm
#   bash tests/run-all.sh --no-build            skip build.sh (verify existing .fpk)
#
# Exit: 0 all passed, 1 any failure, 77 something is BLOCKED.
#
# Note on exit code 77: it means a prerequisite artefact (cmd/, manifest,
# wizard/, an .fpk) does not exist yet — it is explicitly NOT a pass.
# ---------------------------------------------------------------------------

set -uo pipefail

# shellcheck source=tests/lib-test.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-test.sh"

cd "$ROOT_DIR" || { echo "cannot cd to $ROOT_DIR"; exit 1; }

case "$(uname -m)" in
    x86_64|amd64)  HOST_PLATFORM="x86" ;;
    aarch64|arm64) HOST_PLATFORM="arm" ;;
    *)             HOST_PLATFORM="x86" ;;
esac

DO_BUILD=1
TARGET_PLATFORM="$HOST_PLATFORM"
while [ $# -gt 0 ]; do
    case "$1" in
        --no-build)     DO_BUILD=0 ;;
        --platform)     shift; TARGET_PLATFORM="${1:-}" ;;
        --platform=*)   TARGET_PLATFORM="${1#*=}" ;;
        -h|--help)
            sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) echo "unknown argument: $1"; exit 1 ;;
    esac
    shift
done

case "$(printf '%s' "$TARGET_PLATFORM" | tr '[:upper:]' '[:lower:]')" in
    x86|x86_64|amd64|x64) TARGET_PLATFORM="x86"; PLATFORMS=(x86) ;;
    arm|arm64|aarch64)    TARGET_PLATFORM="arm"; PLATFORMS=(arm) ;;
    all)                  TARGET_PLATFORM="all"; PLATFORMS=(x86 arm) ;;
    *) echo "unsupported platform: $TARGET_PLATFORM (expected x86, arm, or all)"; exit 1 ;;
esac

echo "=============================================================="
echo " v2raya-fnos full acceptance suite"
echo " project : $ROOT_DIR"
echo " user    : $(id -un) (uid $(id -u))"
echo " time    : $(date -Is)"
echo "=============================================================="

STAGE_NAMES=()
STAGE_RCS=()
STAGE_SECS=()

run_stage() {
    local name="$1" script="$2"
    shift 2
    printf '\n'
    echo "##############################################################"
    echo "# STAGE: $name"
    echo "##############################################################"
    local t0 t1 rc
    t0=$(date +%s)
    bash "$script" "$@"
    rc=$?
    t1=$(date +%s)
    STAGE_NAMES+=("$name")
    STAGE_RCS+=("$rc")
    STAGE_SECS+=("$((t1 - t0))")
    case "$rc" in
        0)  echo ">>> STAGE $name: PASS (${STAGE_SECS[-1]}s)" ;;
        77) echo ">>> STAGE $name: BLOCKED (${STAGE_SECS[-1]}s)" ;;
        *)  echo ">>> STAGE $name: FAIL (rc=$rc, ${STAGE_SECS[-1]}s)" ;;
    esac
    return 0
}

# 1. lint
run_stage "lint" "$TESTS_DIR/lint.sh"

# 2 & 3. build + fpk structure per target platform
for plat in "${PLATFORMS[@]}"; do
    if [ "$DO_BUILD" -eq 1 ]; then
        run_stage "build:$plat" "$ROOT_DIR/build.sh" --platform "$plat"
    else
        echo ""
        echo ">>> skipping build stage for $plat (--no-build)"
        STAGE_NAMES+=("build:$plat (skipped)")
        STAGE_RCS+=("0")
        STAGE_SECS+=("0")
    fi

    plat_fpk="$(ls -1t "$ROOT_DIR"/dist/v2raya_*_"${plat}".fpk 2>/dev/null | head -1)"
    if [ -n "$plat_fpk" ]; then
        run_stage "fpk:$plat" "$TESTS_DIR/fpk-structure.sh" "$plat_fpk"
    else
        run_stage "fpk:$plat" "$TESTS_DIR/fpk-structure.sh"
    fi
done

# 4-7. Runtime suites run only when the host platform is in scope
run_runtime=0
for plat in "${PLATFORMS[@]}"; do
    [ "$plat" = "$HOST_PLATFORM" ] && run_runtime=1
done

if [ "$run_runtime" -eq 1 ]; then
    # 4. smoke (the critical install simulation)
    run_stage "smoke" "$TESTS_DIR/smoke.sh"

    # 5. gateway simulation
    run_stage "gateway-sim" "$TESTS_DIR/gateway-sim.sh"

    # 6. reinstall over data kept from a previous uninstall (dangling assets symlink)
    host_fpk="$(ls -1t "$ROOT_DIR"/dist/v2raya_*_"${HOST_PLATFORM}".fpk 2>/dev/null | head -1)"
    if [ -n "$host_fpk" ]; then
        run_stage "reinstall-keepdata" "$TESTS_DIR/reinstall-keepdata.sh" "$host_fpk"
    else
        run_stage "reinstall-keepdata" "$TESTS_DIR/reinstall-keepdata.sh"
    fi

    # 7. the proxy core actually starts and binds inbounds (geosite categories +
    #    XRAY_LOCATION_ASSET propagation). Guards the "v2raya_core exited right
    #    after starting" failure that the HTTP-only suites could not see.
    run_stage "core-start" "$TESTS_DIR/core-start.sh"
else
    echo ""
    echo ">>> skipping runtime stages (smoke/gateway-sim/reinstall-keepdata/core-start): target platform '$TARGET_PLATFORM' != host '$HOST_PLATFORM'"
fi

# ---------------------------------------------------------------------------
# Consolidated result
# ---------------------------------------------------------------------------
echo ""
echo "=============================================================="
echo " SUITE SUMMARY"
echo "=============================================================="
printf '%-16s %-10s %s\n' "STAGE" "RESULT" "TIME"
overall=0
for i in "${!STAGE_NAMES[@]}"; do
    rc="${STAGE_RCS[$i]}"
    case "$rc" in
        0)  label="PASS" ;;
        77) label="BLOCKED"; [ "$overall" -eq 0 ] && overall=77 ;;
        *)  label="FAIL"; overall=1 ;;
    esac
    printf '%-16s %-10s %ss\n' "${STAGE_NAMES[$i]}" "$label" "${STAGE_SECS[$i]}"
done

# Show the produced artifacts in dist/.
echo "--------------------------------------------------------------"
found_artifacts=0
for plat in "${PLATFORMS[@]}"; do
    artifact="$(ls -1t "$ROOT_DIR"/dist/v2raya_*_"${plat}".fpk 2>/dev/null | head -1)"
    if [ -n "$artifact" ]; then
        found_artifacts=$((found_artifacts + 1))
        echo "artifact [$plat] : $artifact"
        echo "size     [$plat] : $(stat -c '%s' "$artifact") bytes"
        echo "sha256   [$plat] : $(sha256sum "$artifact" | cut -d' ' -f1)"
    fi
done
if [ "$found_artifacts" -eq 0 ]; then
    echo "artifact : none produced"
fi
echo "--------------------------------------------------------------"

case "$overall" in
    0)  echo "OVERALL: PASS" ;;
    77) echo "OVERALL: BLOCKED (some stages could not run — this is NOT a pass)" ;;
    *)  echo "OVERALL: FAIL" ;;
esac
echo "=============================================================="

exit "$overall"
