#!/bin/sh
# Xcode Cloud post-clone script
# Runs after the repository is cloned, before xcodebuild.
#
# Purpose: Build (or restore from cache) the rclone xcframeworks required by
# EnterSpace, EnterSpaceFiles, EnterSpaceFilesUI, and EnterSpaceTV.
#
# Cache strategy: GitHub Releases, keyed by rclone-fork HEAD SHA +
# build-rclone.sh content hash. Set GITHUB_TOKEN (repo scope) as a secret
# environment variable in the Xcode Cloud workflow to enable caching.
# Without GITHUB_TOKEN the script falls back to building every time.

set -e
set -x

# Stop at once when this version is already on sale (shared guard, pinned). Goes on if it can't be fetched.
if guard=$(curl -fsSL --max-time 20 https://raw.githubusercontent.com/blaineam/ark/269cfb610acf7041a0ebe5f9124fed78f88bf99e/ci/xcc-version-guard.sh); then
  bash -c "$guard" xcc-version-guard "${CI_PRIMARY_REPOSITORY_PATH:-.}" || exit 1
fi

echo "=== ci_post_clone: Starting ==="

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
REPO_DIR="${CI_PRIMARY_REPOSITORY_PATH:-/Volumes/workspace/repository}"
# The repository root holds apple/, go/ and so on; go.mod expects the rclone fork
# next to apple/ (apple/EnterSpaceShared/rclone/../../../rclone-fork).
RCLONE_FORK_DIR="$REPO_DIR/rclone-fork"
BUILD_SCRIPT_DIR="$REPO_DIR/apple/EnterSpaceShared/rclone"
CACHE_REPO="blaineam/Enter-Space"

# ---------------------------------------------------------------------------
# 0. Unique, monotonically-increasing build number for every Xcode Cloud upload
# ---------------------------------------------------------------------------
# The committed CURRENT_PROJECT_VERSION is for local device builds; ASC rejects
# uploads whose CFBundleVersion isn't higher than the last one (max uploaded was
# 855). CI_BUILD_NUMBER is monotonic per workflow and already > 855, so stamp it
# across all targets here. agvtool rewrites CURRENT_PROJECT_VERSION for every
# target in project.pbxproj (verified all 22 entries update); plists are
# GENERATE_INFOPLIST_FILE so the build setting drives CFBundleVersion. Only the
# Xcode Cloud upload needs this — local builds keep the committed version.
if [ -n "$CI_BUILD_NUMBER" ]; then
  echo "==> Setting CFBundleVersion to CI_BUILD_NUMBER=$CI_BUILD_NUMBER"
  cd "${CI_PRIMARY_REPOSITORY_PATH:-$REPO_DIR}/apple"
  xcrun agvtool new-version -all "$CI_BUILD_NUMBER" || echo "⚠️ agvtool new-version failed (continuing)"
fi

# ---------------------------------------------------------------------------
# 0b. Files that are not in this repository (see each script for its variables).
# Without them the build succeeds with stand-ins: do not submit such a build.
# Tracing is off so no clone URL is ever logged.
# ---------------------------------------------------------------------------
"$REPO_DIR/apple/Scripts/sync-suite-registry.sh"
set +x
"$REPO_DIR/apple/Scripts/sync-paywall-art.sh"
set -x

# ---------------------------------------------------------------------------
# 1. Install Go
# ---------------------------------------------------------------------------
echo "--- Installing Go via Homebrew ---"
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1

if command -v go >/dev/null 2>&1; then
    echo "Go already available: $(go version)"
else
    brew install go
fi

if [ -f "/opt/homebrew/bin/go" ]; then
    GOBINARY="/opt/homebrew/bin"
else
    GOBINARY="/usr/local/bin"
fi

export GOPATH="$HOME/go"
mkdir -p "$GOPATH"
export PATH="$GOBINARY:$GOPATH/bin:$PATH"

# ---------------------------------------------------------------------------
# Go module proxy / VCS setup
# ---------------------------------------------------------------------------
# proxy.golang.org must be reachable for deleted repos like go-bip39.
# If DNS fails on this runner, inject the known Google IP into /etc/hosts.
for PROXY_HOST in proxy.golang.org sum.golang.org; do
    if ! host "$PROXY_HOST" >/dev/null 2>&1; then
        echo "⚠️  DNS lookup failed for $PROXY_HOST — injecting IP via /etc/hosts"
        sudo sh -c "echo '142.251.41.17 $PROXY_HOST' >> /etc/hosts" 2>/dev/null \
            && echo "✅ /etc/hosts entry added for $PROXY_HOST" \
            || echo "⚠️  sudo failed; $PROXY_HOST may remain unreachable"
    fi
done

export GOPROXY="https://proxy.golang.org,direct"
export GONOSUMDB="*"
export GOFLAGS=""

git config --global url."https://github.com/".insteadOf "http://github.com/"
git config --global url."https://github.com/".insteadOf "git://github.com/"

echo "Go version: $(go version)"

# ---------------------------------------------------------------------------
# 2. Clone the rclone fork (needed for cache key + build)
# ---------------------------------------------------------------------------
echo "--- Cloning rclone fork to $RCLONE_FORK_DIR ---"
if [ -d "$RCLONE_FORK_DIR/.git" ]; then
    echo "rclone-fork already present, skipping clone"
else
    git clone --depth=1 https://github.com/blaineam/rclone.git "$RCLONE_FORK_DIR"
fi

# ---------------------------------------------------------------------------
# 3. Compute cache key
# ---------------------------------------------------------------------------
RCLONE_SHA=$(git -C "$RCLONE_FORK_DIR" rev-parse HEAD)
# Hash the build script, rclone.go and preview.go (selective backend/serve imports
# affect the binary but live in the Enter Space repo, not rclone-fork).
BUILD_HASH=$(cat "$BUILD_SCRIPT_DIR/build-rclone.sh" "$BUILD_SCRIPT_DIR/rclone.go" "$BUILD_SCRIPT_DIR/preview.go" | shasum | awk '{print $1}' | cut -c1-8)
CACHE_KEY="${RCLONE_SHA}-${BUILD_HASH}"
# Tag must be a valid git ref. Full key is 49 chars (40-char SHA + hyphen + 8-char hash).
CACHE_TAG="xcfw-${CACHE_KEY}"

echo "Cache key: $CACHE_TAG (rclone@${RCLONE_SHA:0:8}, build+go@${BUILD_HASH})"

# ---------------------------------------------------------------------------
# Helper: download a single GitHub Release asset by its API URL
# ---------------------------------------------------------------------------
download_asset() {
    _DA_URL="$1"
    _DA_DEST="$2"
    echo "Downloading $(basename "$_DA_DEST") from GitHub Releases..."
    curl -fL \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Accept: application/octet-stream" \
        "$_DA_URL" \
        -o "$_DA_DEST"
    echo "Downloaded: $(du -sh "$_DA_DEST" | cut -f1)"
}

# ---------------------------------------------------------------------------
# Helper: upload a file as a GitHub Release asset.
# Returns 0 on success, 1 on failure (prints HTTP code + first 5 lines of
# response body so failures are always visible in the CI log).
# ---------------------------------------------------------------------------
upload_asset() {
    _UA_BASE="$1"
    _UA_FILE="$2"
    _UA_NAME="$3"
    _UA_TMP=$(mktemp)
    echo "Uploading $(du -sh "$_UA_FILE" | cut -f1) → $_UA_NAME"
    _UA_HTTP=$(curl -sS -X POST \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Content-Type: application/octet-stream" \
        "${_UA_BASE}?name=${_UA_NAME}" \
        --data-binary "@${_UA_FILE}" \
        --max-time 1800 \
        -w "%{http_code}" \
        -o "$_UA_TMP")
    echo "GitHub upload HTTP $_UA_HTTP"
    if [ "$_UA_HTTP" -lt 200 ] || [ "$_UA_HTTP" -ge 300 ]; then
        echo "Response body:" && head -5 "$_UA_TMP" || true
        rm -f "$_UA_TMP"
        return 1
    fi
    rm -f "$_UA_TMP"
}

# ---------------------------------------------------------------------------
# 4. Try to restore from cache
# ---------------------------------------------------------------------------
CACHE_HIT=0
# Create a secure temp directory for cache artifacts (avoids symlink attacks on /tmp)
_CACHE_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/rclone-cache.XXXXXX")
trap 'rm -rf "$_CACHE_TMPDIR"' EXIT
_XCFW_TAR="$_CACHE_TMPDIR/rclone.xcframework.tar.gz"

if [ -n "$GITHUB_TOKEN" ]; then
    echo "--- Checking xcframework cache ($CACHE_TAG) ---"
    RELEASE_JSON=$(curl -fsL \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/$CACHE_REPO/releases/tags/$CACHE_TAG" \
        2>/dev/null || echo "")

    if [ -n "$RELEASE_JSON" ]; then
        # Extract the API asset URL (api.github.com/repos/.../releases/assets/ID)
        # for each file. The "url" field precedes "name" in each asset block, so
        # awk tracks the last seen API URL and emits it when "name" matches.
        # We use the API URL + Accept: application/octet-stream (not browser_download_url
        # which requires a browser session and returns 404 for private repos with Bearer auth).
        FULL_URL=$(echo "$RELEASE_JSON" | awk '
            /\"url\": \"https:\/\/api\.github\.com\/repos\/[^\"]*\/releases\/assets\/[0-9]*\"/ {
                match($0, /https:\/\/api\.github\.com[^"]*/); url = substr($0, RSTART, RLENGTH)
            }
            /\"name\": \"rclone\.xcframework\.tar\.gz\"/ { print url; exit }
        ')

        echo "Full xcfw URL:  $FULL_URL"

        if [ -n "$FULL_URL" ]; then
            echo "✅ Cache hit — downloading xcframework"
            download_asset "$FULL_URL" "$_XCFW_TAR"
            tar -xzf "$_XCFW_TAR" -C "$BUILD_SCRIPT_DIR"
            rm -f "$_XCFW_TAR"

            CACHE_HIT=1
            echo "✅ xcframework restored from cache"
        else
            echo "Cache release exists but assets missing — will rebuild"
        fi
    else
        echo "No cache entry found — will build"
    fi
else
    echo "GITHUB_TOKEN not set — caching disabled, will build every time"
fi

# ---------------------------------------------------------------------------
# 5. Build if cache missed
# ---------------------------------------------------------------------------
if [ "$CACHE_HIT" -eq 0 ]; then
    echo "--- Running build-rclone.sh ---"
    cd "$BUILD_SCRIPT_DIR"
    GOPATH="$GOPATH" PATH="$PATH" /bin/sh build-rclone.sh

    # -------------------------------------------------------------------------
    # 6. Upload to cache for future builds
    # -------------------------------------------------------------------------
    if [ -n "$GITHUB_TOKEN" ]; then
        echo "--- Uploading xcframeworks to cache ($CACHE_TAG) ---"

        # Create the release; if the tag already exists (422) fall back to GET.
        echo "Creating GitHub Release $CACHE_TAG..."
        _CREATE_TMP=$(mktemp)
        _CREATE_HTTP=$(curl -sS -X POST \
            -H "Authorization: Bearer $GITHUB_TOKEN" \
            -H "Accept: application/vnd.github+json" \
            -H "Content-Type: application/json" \
            "https://api.github.com/repos/$CACHE_REPO/releases" \
            -d "$(printf '{"tag_name":"%s","name":"xcfw cache rclone@%s","body":"Automated xcframework cache rclone: %s build-script: %s","draft":false,"prerelease":true}' \
                "$(printf '%s' "$CACHE_TAG" | sed 's/["\]/\\&/g')" \
                "$(printf '%s' "${RCLONE_SHA:0:8}" | sed 's/["\]/\\&/g')" \
                "$(printf '%s' "${RCLONE_SHA:0:8}" | sed 's/["\]/\\&/g')" \
                "$(printf '%s' "$BUILD_HASH" | sed 's/["\]/\\&/g')")" \
            -w "%{http_code}" \
            -o "$_CREATE_TMP")
        echo "Release create HTTP $_CREATE_HTTP"

        if [ "$_CREATE_HTTP" -ge 200 ] && [ "$_CREATE_HTTP" -lt 300 ]; then
            RELEASE_RESP=$(cat "$_CREATE_TMP")
        else
            echo "Create failed (HTTP $_CREATE_HTTP); fetching existing release..."
            head -3 "$_CREATE_TMP" || true
            RELEASE_RESP=$(curl -sS \
                -H "Authorization: Bearer $GITHUB_TOKEN" \
                -H "Accept: application/vnd.github+json" \
                "https://api.github.com/repos/$CACHE_REPO/releases/tags/$CACHE_TAG" \
                || echo "")
        fi
        rm -f "$_CREATE_TMP"

        UPLOAD_BASE=$(echo "$RELEASE_RESP" | grep -o '"upload_url":[[:space:]]*"https://[^{]*' | grep -o 'https://[^"]*' | head -1)
        echo "Upload base URL: $UPLOAD_BASE"

        if [ -n "$UPLOAD_BASE" ]; then
            echo "Compressing and uploading rclone.xcframework..."
            tar -czf "$_XCFW_TAR" \
                -C "$BUILD_SCRIPT_DIR" rclone.xcframework
            upload_asset "$UPLOAD_BASE" \
                "$_XCFW_TAR" \
                rclone.xcframework.tar.gz && \
                echo "✅ rclone.xcframework uploaded" || \
                echo "⚠️  rclone.xcframework upload failed (non-fatal)"
            rm -f "$_XCFW_TAR"

            echo "✅ Cache populated (tag: $CACHE_TAG)"
        else
            echo "⚠️  Could not create/find GitHub release — cache upload skipped"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo "=== ci_post_clone: Done ==="
ls -lh "$BUILD_SCRIPT_DIR/rclone.xcframework" 2>/dev/null || echo "rclone.xcframework not found!"
