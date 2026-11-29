#!/bin/bash
# Fetch the third-party payload that is .gitignore'd from this repository:
#   app/server/v2raya          - v2rayA web/control binary   (upstream release)
#   app/server/v2raya_core     - v2rayA core (xray based)    (upstream release)
#   app/assets/geoip.dat       - IP rule database            (v2fly release)
#   app/assets/geosite.dat     - domain rule database        (Loyalsoldier release)
#   app/assets/LoyalsoldierSite.dat - same wire format as geosite.dat; v2rayA
#                                     reads it for GFWList mode via
#                                     `ext:LoyalsoldierSite.dat:gfw`
#   app/web/                        - patched v2rayA Web UI built from upstream
#                                     v${V2RAYA_VERSION} + patches/*.patch,
#                                     served via `v2raya --webdir`
#
# These are deliberately NOT committed: they are ~110 MB of third-party
# artifacts that change with every upstream release.
#
# Usage:  bash scripts/fetch-payload.sh            # fetch/build what is missing
#         bash scripts/fetch-payload.sh --force    # re-download & rebuild everything
#
# Requires: curl, git, node/npm, and network access to github.com.

set -euo pipefail

V2RAYA_VERSION="${V2RAYA_VERSION:-2.5.16}"
# Official release binary v2raya_linux_x64_2.5.16 (sha256 626a87...) was built
# at 40a3c139 (PR #2111), one commit before tag v2.5.16 (f2681e26, PR #2130
# which added /api/nodeLatency). Pin the GUI source to the exact binary commit
# so frontend API routes match the bundled backend binary 1:1.
V2RAYA_GUI_COMMIT="${V2RAYA_GUI_COMMIT:-40a3c139ed146304ed8482054fdcdb9d1d271a9e}"
ARCH="${ARCH:-amd64}"          # fnOS x86_64
FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVER="$ROOT/app/server"
ASSETS="$ROOT/app/assets"
WEB="$ROOT/app/web"
PATCH_DIR="$ROOT/patches"
mkdir -p "$SERVER" "$ASSETS"

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok()   { printf '  \033[32m[ ok ]\033[0m %s\n' "$*"; }
info() { printf '  \033[33m[ .. ]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

need=0
for f in "$SERVER/v2raya" "$SERVER/v2raya_core" \
         "$ASSETS/geoip.dat" "$ASSETS/geosite.dat" "$ASSETS/LoyalsoldierSite.dat" \
         "$WEB/index.html"; do
    [ "$FORCE" -eq 1 ] || [ ! -f "$f" ] && need=1
done
if [ "$need" -eq 0 ]; then
    say "payload already present; nothing to do (use --force to refresh)"
    exit 0
fi

fetch() {  # fetch <url> <dest> <min-bytes> <label>
    local url="$1" dest="$2" min="$3" label="$4"
    if [ "$FORCE" -eq 0 ] && [ -f "$dest" ] && [ "$(stat -c '%s' "$dest")" -ge "$min" ]; then
        ok "$label already present ($(stat -c '%s' "$dest") bytes)"
        return 0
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
             -C - -o "$tmp" "$url" >/dev/null 2>&1
        # curl exits non-zero when -C - finds nothing left to fetch (already
        # complete), so judge by file size, not by exit status alone.
        size="$(stat -c '%s' "$tmp" 2>/dev/null || echo 0)"
        if [ "$size" -ge "$min" ]; then
            mv -f "$tmp" "$dest"
            ok "$label ($size bytes)"
            return 0
        fi
        info "attempt $attempt: incomplete ($size/$min bytes), retrying in $((attempt * 3))s"
        sleep $((attempt * 3))
    done
    rm -f "$tmp"
    die "download failed after 5 attempts: $url"
}

say "v2rayA $V2RAYA_VERSION for $ARCH"

fetch "https://github.com/v2rayA/v2rayA/releases/download/v${V2RAYA_VERSION}/v2raya_linux_x64_${V2RAYA_VERSION}" \
      "$SERVER/v2raya" 20000000 "server/v2raya"
fetch "https://github.com/v2rayA/v2rayA/releases/download/v${V2RAYA_VERSION}/v2raya_core_linux_x64_${V2RAYA_VERSION}" \
      "$SERVER/v2raya_core" 20000000 "server/v2raya_core"

# geoip/geosite: Loyalsoldier's build is the one v2rayA itself downloads, and it
# is the only variant that contains the `gfw` category the GFWList mode routes on.
# geoip.dat comes from v2fly/geoip (the canonical xray geoip release). It is a
# *different, larger* dataset than the geoip.dat inside Loyalsoldier's bundle;
# either works, but pin one source so builds stay reproducible.
fetch "https://github.com/v2fly/geoip/releases/latest/download/geoip.dat" \
      "$ASSETS/geoip.dat" 5000000 "assets/geoip.dat"
fetch "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" \
      "$ASSETS/geosite.dat" 5000000 "assets/geosite.dat"

chmod 755 "$SERVER/v2raya" "$SERVER/v2raya_core"

# LoyalsoldierSite.dat must be byte-identical to geosite.dat: v2rayA parses it as
# a geosite database (`ext:LoyalsoldierSite.dat:<category>`). Shipping a
# differently encoded file here makes the core die with
# "failed to check code GFW from LoyalsoldierSite.dat / invalid body length".
say "deriving assets/LoyalsoldierSite.dat from geosite.dat"
cp -f "$ASSETS/geosite.dat" "$ASSETS/LoyalsoldierSite.dat"
ok "assets/LoyalsoldierSite.dat (same geosite wire format)"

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

say "verifying binaries run"
"$SERVER/v2raya" --version 2>&1 | sed 's/^/  /'
"$SERVER/v2raya_core" version 2>&1 | sed 's/^/  /'

say "done — now run: bash build.sh"
