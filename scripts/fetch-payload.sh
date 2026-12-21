#!/bin/bash
# Fetch the third-party payload that is .gitignore'd from this repository:
#   payload/<platform>/v2raya       - v2rayA web/control binary (upstream release)
#   payload/<platform>/v2raya_core  - v2rayA core (xray based)  (upstream release)
#   app/server/{v2raya,v2raya_core} - host-architecture copy for local tests
#   app/assets/geoip.dat            - IP rule database          (v2fly release)
#   app/assets/geosite.dat          - domain rule database      (Loyalsoldier release)
#   app/assets/LoyalsoldierSite.dat - same wire format as geosite.dat; v2rayA
#                                     reads it for GFWList mode via
#                                     `ext:LoyalsoldierSite.dat:gfw`
#   app/web/                        - patched v2rayA Web UI built from upstream
#                                     v${V2RAYA_VERSION} + patches/*.patch,
#                                     served via `v2raya --webdir`
#
# These are deliberately NOT committed: they are ~110+ MB of third-party
# artifacts that change with every upstream release.
#
# Usage:
#   bash scripts/fetch-payload.sh                       # fetch host platform (x86 or arm)
#   bash scripts/fetch-payload.sh --platform arm        # fetch ARM64 binaries + shared assets
#   bash scripts/fetch-payload.sh --platform x86        # fetch x86_64 binaries + shared assets
#   bash scripts/fetch-payload.sh --platform all        # fetch both x86_64 and ARM64
#   bash scripts/fetch-payload.sh --force               # re-download & rebuild everything
#
# Requires: curl, git, python3, node/npm, and network access to github.com.

set -euo pipefail

V2RAYA_VERSION="${V2RAYA_VERSION:-2.5.16}"
# Official release binaries for v2.5.16 were built at 40a3c139 (PR #2111), one
# commit before tag v2.5.16 (f2681e26, PR #2130 which added /api/nodeLatency).
# Pin the GUI source to the exact binary commit so frontend API routes match
# the bundled backend binary 1:1.
V2RAYA_GUI_COMMIT="${V2RAYA_GUI_COMMIT:-40a3c139ed146304ed8482054fdcdb9d1d271a9e}"

normalize_platform() {
    case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
        x86|x86_64|amd64|x64) echo "x86" ;;
        arm|arm64|aarch64)    echo "arm" ;;
        all)                  echo "all" ;;
        *)                    return 1 ;;
    esac
}

detect_host_platform() {
    case "$(uname -m)" in
        x86_64|amd64)  echo "x86" ;;
        aarch64|arm64) echo "arm" ;;
        *)             echo "x86" ;;
    esac
}

HOST_PLATFORM="$(detect_host_platform)"
RAW_PLATFORM="${PLATFORM:-${ARCH:-$HOST_PLATFORM}}"
FORCE=0

usage() {
    cat <<USAGE
Usage: bash scripts/fetch-payload.sh [--platform x86|arm|all] [--force]

Options:
  --platform <p>   Target fnOS platform: x86 (x86_64), arm (arm64), or all
                   (default: host architecture, currently ${HOST_PLATFORM})
  --force          Re-download binaries/assets and rebuild app/web
  -h, --help       Show this help
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --force)        FORCE=1 ;;
        --platform)     shift; RAW_PLATFORM="${1:-}" ;;
        --platform=*)   RAW_PLATFORM="${1#*=}" ;;
        --arch)         shift; RAW_PLATFORM="${1:-}" ;;
        --arch=*)       RAW_PLATFORM="${1#*=}" ;;
        -h|--help)      usage; exit 0 ;;
        *)              printf '  \033[31m[fail]\033[0m unknown argument: %s\n' "$1" >&2; exit 1 ;;
    esac
    shift
done

TARGET_PLATFORM="$(normalize_platform "$RAW_PLATFORM")" || {
    printf '  \033[31m[fail]\033[0m unsupported platform: %s (expected x86, arm, or all)\n' "$RAW_PLATFORM" >&2
    exit 1
}

if [ "$TARGET_PLATFORM" = "all" ]; then
    PLATFORMS=(x86 arm)
else
    PLATFORMS=("$TARGET_PLATFORM")
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVER="$ROOT/app/server"
ASSETS="$ROOT/app/assets"
WEB="$ROOT/app/web"
PATCH_DIR="$ROOT/patches"
PAYLOAD_ROOT="$ROOT/payload"
mkdir -p "$SERVER" "$ASSETS" "$PAYLOAD_ROOT"

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok()   { printf '  \033[32m[ ok ]\033[0m %s\n' "$*"; }
info() { printf '  \033[33m[ .. ]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

elf_platform() {
    python3 - "$1" <<'PY' 2>/dev/null || echo "unknown"
import struct, sys
with open(sys.argv[1], "rb") as fh:
    head = fh.read(20)
if len(head) < 20 or head[:4] != b"\x7fELF" or head[4] != 2 or head[5] != 1:
    print("unknown")
    sys.exit(0)
machine = struct.unpack("<H", head[18:20])[0]
print({62: "x86", 183: "arm"}.get(machine, f"elf-{machine}"))
PY
}

verify_sha256_url() {
    local sha_url="$1" file="$2" label="$3"
    local expected actual
    expected="$(curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 20 "$sha_url" 2>/dev/null | awk '{print tolower($1)}' | head -n 1 || true)"
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        info "skipping upstream sha256 check for $label (could not fetch valid digest)"
        return 0
    fi
    actual="$(sha256sum "$file" | awk '{print tolower($1)}')"
    if [ "$actual" != "$expected" ]; then
        rm -f "$file"
        die "$label sha256 mismatch: got $actual, expected $expected"
    fi
    ok "$label sha256 verified (${actual:0:12}...)"
}

fetch() {  # fetch <url> <dest> <min-bytes> <label> [expected-platform] [sha-url]
    local url="$1" dest="$2" min="$3" label="$4" expect_plat="${5:-}" sha_url="${6:-}"
    if [ "$FORCE" -eq 0 ] && [ -f "$dest" ] && [ "$(stat -c '%s' "$dest")" -ge "$min" ]; then
        if [ -z "$expect_plat" ] || [ "$(elf_platform "$dest")" = "$expect_plat" ]; then
            ok "$label already present ($(stat -c '%s' "$dest") bytes)"
            return 0
        fi
        info "$label has wrong ELF architecture ($(elf_platform "$dest") != $expect_plat), re-downloading"
        rm -f "$dest"
    fi

    say "downloading $label"
    local tmp="${dest}.part" attempt size
    # Two failure modes are common on this network:
    #   * "HTTP/2 stream was not closed cleanly" — connection dropped mid-body
    #   * transfer stalls and is eventually killed
    # curl's own --retry does not cover the first one, and -C - resumes the second
    # so a 30 MB file does not restart from zero after an interruption.
    for attempt in 1 2 3 4 5; do
        curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 30 \
             -C - -o "$tmp" "$url" >/dev/null 2>&1 || true
        # curl exits non-zero when -C - finds nothing left to fetch (already
        # complete), so judge by file size, not by exit status alone.
        size="$(stat -c '%s' "$tmp" 2>/dev/null || echo 0)"
        if [ "$size" -ge "$min" ]; then
            mv -f "$tmp" "$dest"
            ok "$label ($size bytes)"
            if [ -n "$sha_url" ]; then
                verify_sha256_url "$sha_url" "$dest" "$label"
            fi
            if [ -n "$expect_plat" ]; then
                local got_plat
                got_plat="$(elf_platform "$dest")"
                [ "$got_plat" = "$expect_plat" ] \
                    || { rm -f "$dest"; die "$label ELF arch is '$got_plat', expected '$expect_plat'"; }
                ok "$label ELF64 architecture verified ($got_plat)"
            fi
            return 0
        fi
        info "attempt $attempt: incomplete ($size/$min bytes), retrying in $((attempt * 3))s"
        sleep $((attempt * 3))
    done
    rm -f "$tmp"
    die "download failed after 5 attempts: $url"
}

fetch_platform_binaries() {
    local plat="$1" upstream_arch dest_dir
    case "$plat" in
        x86) upstream_arch="x64" ;;
        arm) upstream_arch="arm64" ;;
        *)   die "unsupported platform: $plat" ;;
    esac
    dest_dir="$PAYLOAD_ROOT/$plat"
    mkdir -p "$dest_dir"

    say "v2rayA $V2RAYA_VERSION for fnOS $plat (upstream linux_${upstream_arch})"

    # Reuse existing app/server/* binaries for the matching platform if payload/<plat> is empty.
    if [ "$FORCE" -eq 0 ]; then
        for b in v2raya v2raya_core; do
            if [ ! -f "$dest_dir/$b" ] && [ -f "$SERVER/$b" ] \
               && [ "$(stat -c '%s' "$SERVER/$b")" -ge 20000000 ] \
               && [ "$(elf_platform "$SERVER/$b")" = "$plat" ]; then
                cp -f "$SERVER/$b" "$dest_dir/$b"
                chmod 755 "$dest_dir/$b"
                ok "seeded payload/$plat/$b from existing app/server/$b"
            fi
        done
    fi

    local base="https://github.com/v2rayA/v2rayA/releases/download/v${V2RAYA_VERSION}"
    fetch "${base}/v2raya_linux_${upstream_arch}_${V2RAYA_VERSION}" \
          "$dest_dir/v2raya" 20000000 "payload/$plat/v2raya" "$plat" \
          "${base}/v2raya_linux_${upstream_arch}_${V2RAYA_VERSION}.sha256.txt"
    fetch "${base}/v2raya_core_linux_${upstream_arch}_${V2RAYA_VERSION}" \
          "$dest_dir/v2raya_core" 20000000 "payload/$plat/v2raya_core" "$plat" \
          "${base}/v2raya_core_linux_${upstream_arch}_${V2RAYA_VERSION}.sha256.txt"

    chmod 755 "$dest_dir/v2raya" "$dest_dir/v2raya_core"

    # Confirm the backend binary exposes pingLatency/httpLatency (matching pinned 40a3c139 GUI).
    if grep -aq 'pingLatency' "$dest_dir/v2raya" && grep -aq 'httpLatency' "$dest_dir/v2raya"; then
        ok "payload/$plat/v2raya exposes pingLatency/httpLatency API routes"
    else
        die "payload/$plat/v2raya does not expose pingLatency/httpLatency routes expected by pinned GUI ($V2RAYA_GUI_COMMIT)"
    fi

    # Keep app/server/ synced with the host platform so local runtime tests work out of the box.
    if [ "$plat" = "$HOST_PLATFORM" ]; then
        cp -f "$dest_dir/v2raya" "$SERVER/v2raya"
        cp -f "$dest_dir/v2raya_core" "$SERVER/v2raya_core"
        chmod 755 "$SERVER/v2raya" "$SERVER/v2raya_core"
        ok "synced payload/$plat/* -> app/server/ (host platform)"
    fi
}

for p in "${PLATFORMS[@]}"; do
    fetch_platform_binaries "$p"
done

# geoip/geosite: Loyalsoldier's build is the one v2rayA itself downloads, and it
# is the only variant that contains the `gfw` category the GFWList mode routes on.
# geoip.dat comes from v2fly/geoip (the canonical xray geoip release). It is a
# *different, larger* dataset than the geoip.dat inside Loyalsoldier's bundle;
# either works, but pin one source so builds stay reproducible.
fetch "https://github.com/v2fly/geoip/releases/latest/download/geoip.dat" \
      "$ASSETS/geoip.dat" 5000000 "assets/geoip.dat"
fetch "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" \
      "$ASSETS/geosite.dat" 5000000 "assets/geosite.dat"

# LoyalsoldierSite.dat must be byte-identical to geosite.dat: v2rayA parses it as
# a geosite database (`ext:LoyalsoldierSite.dat:<category>`). Shipping a
# differently encoded file here makes the core die with
# "failed to check code GFW from LoyalsoldierSite.dat / invalid body length".
if [ "$FORCE" -eq 1 ] || [ ! -f "$ASSETS/LoyalsoldierSite.dat" ] \
   || ! cmp -s "$ASSETS/geosite.dat" "$ASSETS/LoyalsoldierSite.dat"; then
    say "deriving assets/LoyalsoldierSite.dat from geosite.dat"
    cp -f "$ASSETS/geosite.dat" "$ASSETS/LoyalsoldierSite.dat"
    ok "assets/LoyalsoldierSite.dat (same geosite wire format)"
else
    ok "assets/LoyalsoldierSite.dat already matches geosite.dat"
fi

build_web_ui() {
    if [ "$FORCE" -eq 0 ] && [ -f "$WEB/index.html" ] \
       && grep -rq 'localStorage\.setItem("outboundName"' "$WEB/static"/index-*.js 2>/dev/null \
       && ! grep -rq 'url:"nodeLatency"' "$WEB/static"/index-*.js 2>/dev/null; then
        ok "app/web already present and patched"
        return 0
    fi

    local node_bin=""
    for cand in /var/apps/nodejs_v24/target/bin /var/apps/nodejs_v22/target/bin; do
        if [ -x "$cand/node" ] && [ -x "$cand/npm" ]; then
            node_bin="$cand"
            break
        fi
    done
    if [ -n "$node_bin" ]; then
        export PATH="$node_bin:$PATH"
    fi
    command -v node >/dev/null 2>&1 || die "node is required to build patched app/web"
    command -v npm  >/dev/null 2>&1 || die "npm is required to build patched app/web"
    command -v git  >/dev/null 2>&1 || die "git is required to clone v2rayA GUI sources"

    local work src
    work="$(mktemp -d "${TMPDIR:-/tmp}/v2raya-gui-build.XXXXXXXX")"
    src="$work/v2rayA"
    trap 'rm -rf "$work"' RETURN

    say "building patched v2rayA Web UI v${V2RAYA_VERSION} @ ${V2RAYA_GUI_COMMIT:0:8} (node $(node -v))"
    mkdir -p "$src"
    git -C "$src" init -q || die "git init failed"
    git -C "$src" remote add origin https://github.com/v2rayA/v2rayA.git || die "git remote add failed"
    git -C "$src" fetch -q --depth 1 origin "$V2RAYA_GUI_COMMIT" \
        || die "cannot fetch v2rayA commit ${V2RAYA_GUI_COMMIT}"
    git -C "$src" checkout -q FETCH_HEAD || die "cannot checkout ${V2RAYA_GUI_COMMIT}"

    if [ -d "$PATCH_DIR" ]; then
        local p
        for p in "$PATCH_DIR"/*.patch; do
            [ -f "$p" ] || continue
            info "applying $(basename "$p")"
            git -C "$src" apply --check "$p" || die "patch failed to apply cleanly: $p"
            git -C "$src" apply "$p" || die "patch apply failed: $p"
        done
    fi

    local npm_args=(--no-audit --no-fund --loglevel=error)
    [ -n "${NPM_REGISTRY:-}" ] && npm_args+=("--registry=${NPM_REGISTRY}")

    (
        cd "$src/gui" || exit 1
        npm install "${npm_args[@]}" || exit 1
        npm run typecheck || exit 1
        npm run test -- --testTimeout=20000 || exit 1
        npm run build || exit 1
    ) || die "v2rayA Web UI build failed"

    [ -f "$src/web/index.html" ] || die "GUI build produced no web/index.html"
    rm -rf "$WEB"
    mkdir -p "$WEB"
    cp -a "$src/web/." "$WEB/" || die "cannot copy built web UI into app/web"
    grep -rq 'localStorage\.setItem("outboundName"' "$WEB/static"/index-*.js 2>/dev/null \
        || die "patched outboundName persistence missing from built bundle"
    if grep -rq 'url:"nodeLatency"' "$WEB/static"/index-*.js 2>/dev/null; then
        die "built bundle calls /api/nodeLatency which is absent in official v2raya 2.5.16 binary"
    fi
    ok "app/web ($(du -sh "$WEB" | cut -f1))"
}

build_web_ui

say "verifying fetched binaries"
for p in "${PLATFORMS[@]}"; do
    if [ "$p" = "$HOST_PLATFORM" ]; then
        info "[$p] executing native binaries:"
        "$PAYLOAD_ROOT/$p/v2raya" --version 2>&1 | sed 's/^/    /'
        "$PAYLOAD_ROOT/$p/v2raya_core" version 2>&1 | sed 's/^/    /'
    else
        ok "[$p] cross-arch binaries verified (ELF64 $p, cannot execute natively on $HOST_PLATFORM)"
    fi
done

say "done — now run: bash build.sh --platform $TARGET_PLATFORM"
