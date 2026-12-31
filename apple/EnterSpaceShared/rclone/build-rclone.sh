#!/bin/sh
set -x
GOPATH="${GOPATH:-"$HOME/go"}"
GOBINPATH="$GOPATH/bin"
export GOPRIVATE="github.com/blaineam/rclone"
# Use the official proxy (serves cached zips for deleted/private repos),
# with direct VCS as a fallback. Caller (ci_post_clone.sh) may override.
export GOPROXY="${GOPROXY:-https://proxy.golang.org,direct}"
export GONOSUMDB="${GONOSUMDB:-*}"
case ":$PATH:" in
  *:GOBINPATH:*);;
  *) export PATH="$PATH:$GOBINPATH" ;;
esac

# Minimum Go toolchain. rclone v1.76.1 is built with go1.27.5, whose
# standard library carries the CVE-2026-111943 fixes the release notes cite
# (v1.75.2 needed go1.27.2 before it). Xcode Cloud's Homebrew Go can lag (it
# had go1.27.1 on 2026-10-10), so when the installed Go is older, have the go
# command fetch and use this toolchain instead (GOTOOLCHAIN, via GOPROXY).
# Changing this line also changes the xcframework cache key in ci_post_clone.sh.
MIN_GO="go1.27.5"
CUR_GO=$(go env GOVERSION 2>/dev/null)
if [ -n "$CUR_GO" ] && [ "$(printf '%s\n%s\n' "$MIN_GO" "$CUR_GO" | sort -V | head -1)" != "$MIN_GO" ]; then
    echo "Go $CUR_GO is older than $MIN_GO — using GOTOOLCHAIN=$MIN_GO"
    # Fetch the toolchain once WITH checksum-database verification (the
    # GONOSUMDB=* above would otherwise skip it); later go commands use the
    # verified copy from the module cache.
    GONOSUMDB= GONOSUMCHECK= GOTOOLCHAIN="$MIN_GO" go version || { echo "❌ could not fetch $MIN_GO"; exit 1; }
    export GOTOOLCHAIN="$MIN_GO"
fi
echo "Go toolchain for this build: $(go env GOVERSION)"

sim_arch="arm64"
case $(uname -m) in
    x86_64) sim_arch="amd64" ;;
esac

# Get version from git tag for logging
RCLONE_VERSION=""
if git describe --tags --exact-match HEAD 2>/dev/null; then
    RCLONE_VERSION=$(git describe --tags --exact-match HEAD 2>/dev/null)
elif git describe --tags 2>/dev/null; then
    RCLONE_VERSION=$(git describe --tags --abbrev=0 2>/dev/null)
elif [ -f "VERSION" ]; then
    RCLONE_VERSION=$(cat VERSION)
fi

echo "Building rclone version: $RCLONE_VERSION"
echo "Note: VersionSuffix is set to empty in fs/versionsuffix.go (no -DEV suffix)"

if [ -d "$GOPATH" ]; then
    if [ ! -f "$GOBINPATH/gomobile" ] ; then
        go install golang.org/x/mobile/cmd/gomobile@latest
        gomobile init
    fi

    # Output directory - same location as this build script
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

    # Resolve the rclone-fork directory from the go.mod replace directive
    RCLONE_FORK_DIR="$(cd "$SCRIPT_DIR/../../../rclone-fork" 2>/dev/null && pwd)"
    if [ -z "$RCLONE_FORK_DIR" ] || [ ! -d "$RCLONE_FORK_DIR/librclone/gomobile" ]; then
        echo "❌ Could not find rclone-fork directory at $SCRIPT_DIR/../../../rclone-fork"
        echo "   The go.mod replace directive expects it at: ../../../rclone-fork"
        exit 1
    fi
    echo "Using rclone-fork at: $RCLONE_FORK_DIR"

    # Build patched gomobile with tvOS support if needed.
    # Upstream gomobile doesn't support tvOS targets, so we patch it locally.
    # Also rebuild if the binary exists but can't run (e.g. wrong CPU arch in CI).
    PATCHED_GOMOBILE="$SCRIPT_DIR/gomobile-tvos"
    if [ ! -f "$PATCHED_GOMOBILE" ] || ! "$PATCHED_GOMOBILE" version >/dev/null 2>&1; then
        echo "Building patched gomobile with tvOS support..."
        GOMOBILE_SRC=$(mktemp -d)

        # Install standard gomobile so its source lands in the module cache,
        # then find the cached directory by listing - avoids go.mod version
        # mismatches when @latest resolves to a different version than what's
        # pinned in this directory's go.mod.
        go install golang.org/x/mobile/cmd/gomobile@latest
        gomobile init
        GOMOBILE_MOD_DIR=$(ls -d "$(go env GOMODCACHE)/golang.org/x/mobile@"* 2>/dev/null | sort -V | tail -1)

        if [ -z "$GOMOBILE_MOD_DIR" ] || [ ! -d "$GOMOBILE_MOD_DIR" ]; then
            echo "❌ Could not find golang.org/x/mobile in module cache after install"
            rm -rf "$GOMOBILE_SRC"
            exit 1
        fi
        echo "Using gomobile source from: $GOMOBILE_MOD_DIR"

        cp -R "$GOMOBILE_MOD_DIR" "$GOMOBILE_SRC/mobile"
        chmod -R u+w "$GOMOBILE_SRC/mobile"

        # Patch env.go and bind_iosapp.go to add tvOS/tvossimulator support.
        # Pass $GOMOBILE_SRC as argv[1] via `python3 - "$GOMOBILE_SRC"`.
        python3 - "$GOMOBILE_SRC" << 'PYEOF'
import sys

# Patch env.go
with open(sys.argv[1] + '/mobile/cmd/gomobile/env.go', 'r') as f:
    content = f.read()

content = content.replace(
    'var applePlatforms = []string{"ios", "iossimulator", "macos", "maccatalyst"}',
    'var applePlatforms = []string{"ios", "iossimulator", "macos", "maccatalyst", "tvos", "tvossimulator"}'
)
content = content.replace(
    '\tcase "android":\n\t\treturn []string{"arm", "arm64", "386", "amd64"}',
    '\tcase "tvos":\n\t\treturn []string{"arm64"}\n\tcase "tvossimulator":\n\t\treturn []string{"arm64", "amd64"}\n\tcase "android":\n\t\treturn []string{"arm", "arm64", "386", "amd64"}'
)
content = content.replace(
    '\tcase "ios", "iossimulator":\n\t\treturn "ios"\n\tcase "macos", "maccatalyst":',
    '\tcase "ios", "iossimulator":\n\t\treturn "ios"\n\tcase "tvos", "tvossimulator":\n\t\treturn "ios"\n\tcase "macos", "maccatalyst":'
)
content = content.replace(
    '\tcase "ios", "iossimulator":\n\t\treturn []string{"ios"}\n\tcase "macos":',
    '\tcase "ios", "iossimulator":\n\t\treturn []string{"ios"}\n\tcase "tvos", "tvossimulator":\n\t\treturn []string{"ios"}\n\tcase "macos":'
)
old_macos = '\t\t\tcase "macos":\n\t\t\t\tgoos = "darwin"\n\t\t\t\tsdk = "macosx"'
new_tvos = (
    '\t\t\tcase "tvos":\n'
    '\t\t\t\tgoos = "ios"\n'
    '\t\t\t\tsdk = "appletvos"\n'
    '\t\t\t\tclang, cflags, err = envClang(sdk)\n'
    '\t\t\t\tcflags += " -mappletvos-version-min=" + buildIOSVersion\n'
    '\t\t\tcase "tvossimulator":\n'
    '\t\t\t\tgoos = "ios"\n'
    '\t\t\t\tsdk = "appletvsimulator"\n'
    '\t\t\t\tclang, cflags, err = envClang(sdk)\n'
    '\t\t\t\tcflags += " -mappletvsimulator-version-min=" + buildIOSVersion\n'
)
content = content.replace(old_macos, new_tvos + old_macos)

with open(sys.argv[1] + '/mobile/cmd/gomobile/env.go', 'w') as f:
    f.write(content)

# Patch bind_iosapp.go
with open(sys.argv[1] + '/mobile/cmd/gomobile/bind_iosapp.go', 'r') as f:
    content = f.read()

old = '\tcase "ios", "iossimulator":\n\t\treturn &frameworkLayout{\n\t\t\theaderPath:    "Headers",\n\t\t\tbinaryPath:    ".",\n\t\t\tmodulePath:    "Modules",\n\t\t\tinfoPlistPath: ".",\n\t\t}, nil\n\t}'
new = '\tcase "ios", "iossimulator":\n\t\treturn &frameworkLayout{\n\t\t\theaderPath:    "Headers",\n\t\t\tbinaryPath:    ".",\n\t\t\tmodulePath:    "Modules",\n\t\t\tinfoPlistPath: ".",\n\t\t}, nil\n\tcase "tvos", "tvossimulator":\n\t\treturn &frameworkLayout{\n\t\t\theaderPath:    "Headers",\n\t\t\tbinaryPath:    ".",\n\t\t\tmodulePath:    "Modules",\n\t\t\tinfoPlistPath: ".",\n\t\t}, nil\n\t}'
content = content.replace(old, new)

with open(sys.argv[1] + '/mobile/cmd/gomobile/bind_iosapp.go', 'w') as f:
    f.write(content)

print("Patches applied successfully")
PYEOF

        cd "$GOMOBILE_SRC/mobile/cmd/gomobile" && go build -o "$PATCHED_GOMOBILE" .
        PATCH_RESULT=$?
        rm -rf "$GOMOBILE_SRC"
        cd "$RCLONE_FORK_DIR"

        if [ $PATCH_RESULT -ne 0 ]; then
            echo "❌ Failed to build patched gomobile with tvOS support"
            exit 1
        fi
        echo "✅ Patched gomobile built successfully"
    fi

    # Change to rclone-fork directory for gomobile bind
    cd "$RCLONE_FORK_DIR"

    # Copy custom functions to gomobile directory for FULL build (with package rclone)
    # Note: Use rclone.go (not rclone_slim.go) which has real RC server implementations
    # Note: Don't copy cpu_ios_stub_slim.go - the original cpu_ios_stub.go already has the function
    echo "Copying custom functions to gomobile directory for FULL build..."
    # rclone.go already has package rclone, just need to strip the build tag
    grep -v '//go:build' "$SCRIPT_DIR/rclone.go" | grep -v '// +build' > ./librclone/gomobile/rclone_direct.go
    grep -v '//go:build' "$SCRIPT_DIR/preview.go" | grep -v '// +build' > ./librclone/gomobile/preview_direct.go

    echo "Building FULL rclone.xcframework (with RC server + direct functions + tvOS)..."
    # Mac Catalyst is not used (SUPPORTS_MACCATALYST = NO) — omit maccatalyst targets.
    # macOS includes both arm64 and amd64 since macOS 26 still supports Intel Macs.
    # Keepalive: print a dot every 60s to prevent Xcode Cloud "no activity" timeout
    while true; do sleep 60; echo "… still building full xcframework …"; done &
    KEEPALIVE_PID=$!
    "$PATCHED_GOMOBILE" bind -target=ios/arm64,iossimulator/arm64,macos/arm64,macos/amd64,tvos/arm64,tvossimulator/arm64 -iosversion=18.0 -trimpath -o "$SCRIPT_DIR/rclone.xcframework" ./librclone/gomobile
    FULL_BUILD_RESULT=$?
    kill $KEEPALIVE_PID 2>/dev/null; wait $KEEPALIVE_PID 2>/dev/null

    # Clean up copied files from gomobile directory
    rm -f ./librclone/gomobile/rclone_direct.go ./librclone/gomobile/preview_direct.go

    if [ $FULL_BUILD_RESULT -ne 0 ]; then
        echo "❌ Full build failed!"
        exit 1
    fi

    # ── Convert static xcframework → dynamic xcframework ──────────────
    # gomobile produces static .a archives inside each .framework slice.
    # When multiple targets (app + extensions) link a static lib, each
    # gets its own copy in the final binary — tripling app size.
    # Converting to a dynamic framework means a single shared copy at
    # runtime, embedded once in the app's Frameworks/ directory.
    echo "Converting static xcframework to dynamic framework..."
    XCFW="$SCRIPT_DIR/rclone.xcframework"

    convert_slice() {
        local SLICE_DIR="$1"    # e.g. ios-arm64
        local SDK="$2"          # e.g. iphoneos
        local MIN_FLAG="$3"     # e.g. -miphoneos-version-min=18.0
        local ARCHS="$4"        # e.g. "arm64" or "arm64 x86_64"
        local EXTRA_FW="$5"     # e.g. "-framework UIKit" or "-framework AppKit"
        local PLATFORM="$6"     # e.g. "iPhoneOS" or "MacOSX"
        local MIN_VER="$7"      # e.g. "18.0" or "26.0"
        local FW_DIR

        # Check versioned (macOS) layout FIRST — the top-level
        # Rclone.framework/Rclone is a symlink to Versions/Current/Rclone,
        # so -f matches it too. We must convert the REAL binary in Versions/A/,
        # not the symlink, because NSBundle resolves Versions/A/ as the bundle.
        if [ -f "$XCFW/$SLICE_DIR/Rclone.framework/Versions/A/Rclone" ]; then
            FW_DIR="$XCFW/$SLICE_DIR/Rclone.framework"
            STATIC_LIB="$FW_DIR/Versions/A/Rclone"
        elif [ -f "$XCFW/$SLICE_DIR/Rclone.framework/Rclone" ]; then
            FW_DIR="$XCFW/$SLICE_DIR/Rclone.framework"
            STATIC_LIB="$FW_DIR/Rclone"
        else
            echo "  ⚠️  Skipping $SLICE_DIR — no static lib found"
            return 1
        fi

        echo "  Converting $SLICE_DIR ($ARCHS)..."

        # Build arch flags
        ARCH_FLAGS=""
        for arch in $ARCHS; do
            ARCH_FLAGS="$ARCH_FLAGS -arch $arch"
        done

        # Get SDK path
        SDK_PATH=$(xcrun --sdk "$SDK" --show-sdk-path)

        # For macOS versioned layout, remove the top-level symlink before
        # converting so it doesn't interfere (we'll recreate it after).
        local IS_VERSIONED=0
        if [ -L "$FW_DIR/Rclone" ] && echo "$STATIC_LIB" | grep -q "Versions/A/"; then
            IS_VERSIONED=1
            rm -f "$FW_DIR/Rclone"
        fi

        # Move static lib aside
        mv "$STATIC_LIB" "${STATIC_LIB}.a"

        # Link static → dynamic
        xcrun clang -dynamiclib \
            $ARCH_FLAGS \
            -isysroot "$SDK_PATH" \
            $MIN_FLAG \
            -install_name @rpath/Rclone.framework/Rclone \
            -Wl,-all_load "${STATIC_LIB}.a" \
            -framework Foundation $EXTRA_FW \
            -lresolv \
            -o "$STATIC_LIB"

        local RESULT=$?
        rm -f "${STATIC_LIB}.a"

        if [ $RESULT -ne 0 ]; then
            echo "  ❌ Failed to convert $SLICE_DIR"
            return 1
        fi

        # Restore the top-level symlink for versioned frameworks
        if [ "$IS_VERSIONED" -eq 1 ]; then
            ln -sf Versions/Current/Rclone "$FW_DIR/Rclone"
        fi

        # Verify the conversion produced a dynamic library
        if ! file "$STATIC_LIB" | grep -q "dynamically linked"; then
            echo "  ❌ $SLICE_DIR conversion produced non-dynamic binary:"
            file "$STATIC_LIB"
            return 1
        fi

        # Fix framework Info.plist for App Store distribution.
        # gomobile generates invalid plists (bad identifier, wrong min OS).
        local PLIST
        if [ -f "$FW_DIR/Info.plist" ]; then
            PLIST="$FW_DIR/Info.plist"
        elif [ -f "$FW_DIR/Versions/A/Resources/Info.plist" ]; then
            PLIST="$FW_DIR/Versions/A/Resources/Info.plist"
        fi
        if [ -n "$PLIST" ]; then
            /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.rclone.Rclone" "$PLIST"
            /usr/libexec/PlistBuddy -c "Add :CFBundleInfoDictionaryVersion string 6.0" "$PLIST" 2>/dev/null || \
                /usr/libexec/PlistBuddy -c "Set :CFBundleInfoDictionaryVersion 6.0" "$PLIST"
            /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" "$PLIST" 2>/dev/null
            /usr/libexec/PlistBuddy -c "Delete :CFBundleSupportedPlatforms" "$PLIST" 2>/dev/null
            /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" "$PLIST"
            /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string $PLATFORM" "$PLIST"
            if [ "$PLATFORM" = "MacOSX" ]; then
                # macOS uses LSMinimumSystemVersion, not MinimumOSVersion
                /usr/libexec/PlistBuddy -c "Delete :MinimumOSVersion" "$PLIST" 2>/dev/null
                /usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string $MIN_VER" "$PLIST" 2>/dev/null || \
                    /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $MIN_VER" "$PLIST"
            else
                /usr/libexec/PlistBuddy -c "Set :MinimumOSVersion $MIN_VER" "$PLIST"
            fi
        fi

        echo "  ✅ $SLICE_DIR converted ($(du -sh "$STATIC_LIB" | cut -f1))"

        # Extract DWARF into a .dSYM bundle beside the framework slice, then
        # strip DWARF from the binary so the shipped framework stays small.
        # Xcode Organizer (and xcodebuild export) require a dSYM with matching
        # UUIDs for every framework in the archive — without this, distribution
        # fails with "The archive did not include a dSYM for Rclone.framework".
        local DSYM_OUT="$XCFW/$SLICE_DIR/Rclone.framework.dSYM"
        echo "  Generating dSYM for $SLICE_DIR…"
        if dsymutil "$STATIC_LIB" -o "$DSYM_OUT" 2>&1; then
            strip -S "$STATIC_LIB"
            echo "  ✅ dSYM → $DSYM_OUT"
        else
            echo "  ⚠️  dsymutil had no symbols for $SLICE_DIR — binary built without DWARF?"
        fi
    }

    # iOS slices — UIKit available
    convert_slice "ios-arm64"           "iphoneos"         "-miphoneos-version-min=18.0"              "arm64"        "-framework UIKit"  "iPhoneOS"          "18.0" || exit 1
    convert_slice "ios-arm64-simulator" "iphonesimulator"  "-mios-simulator-version-min=18.0"         "arm64"        "-framework UIKit"  "iPhoneSimulator"   "18.0" || exit 1

    # macOS slices — no UIKit on macOS, use AppKit. Go only needs Foundation symbols.
    convert_slice "macos-arm64_x86_64"  "macosx"           "-mmacosx-version-min=26.0"                "arm64 x86_64" "-framework AppKit" "MacOSX"            "26.0" || exit 1

    # tvOS slices — UIKit available
    convert_slice "tvos-arm64"           "appletvos"        "-mappletvos-version-min=18.0"            "arm64"        "-framework UIKit"  "AppleTVOS"         "18.0" || exit 1
    convert_slice "tvos-arm64-simulator" "appletvsimulator"  "-mappletvsimulator-version-min=18.0"    "arm64"        "-framework UIKit"  "AppleTVSimulator"  "18.0" || exit 1

    echo "Dynamic framework conversion complete!"

    # ── Stamp DebugSymbolsPath into xcframework Info.plist ──────────────
    # Xcode only pulls xcframework-adjacent dSYMs into the archive when each
    # AvailableLibraries entry declares a DebugSymbolsPath key.  gomobile does
    # not write this key, so we add it after generating the dSYMs above.
    XCFW_PLIST="$XCFW/Info.plist"
    NUM_LIBS=$(/usr/libexec/PlistBuddy -c "Print :AvailableLibraries" "$XCFW_PLIST" \
        | grep -c "Dict {" || true)
    echo "Stamping DebugSymbolsPath in $XCFW_PLIST ($NUM_LIBS entries)…"
    IDX=0
    while [ "$IDX" -lt "$NUM_LIBS" ]; do
        /usr/libexec/PlistBuddy \
            -c "Add :AvailableLibraries:$IDX:DebugSymbolsPath string Rclone.framework.dSYM" \
            "$XCFW_PLIST" 2>/dev/null \
        || /usr/libexec/PlistBuddy \
            -c "Set :AvailableLibraries:$IDX:DebugSymbolsPath Rclone.framework.dSYM" \
            "$XCFW_PLIST"
        IDX=$((IDX + 1))
    done
    echo "✅ DebugSymbolsPath stamped on all $NUM_LIBS library entries"

    # ── Strip extended attributes ──────────────────────────────────────
    # gomobile / Go's build cache writes com.apple.FinderInfo and
    # com.apple.fileprovider.fpfs#P xattrs onto the framework dirs. When
    # Xcode copies the framework into the .app bundle those xattrs ride
    # along, then the final CodeSign step fails with
    #   "resource fork, Finder information, or similar detritus not allowed"
    #
    # NOTE: `xattr -c` does NOT remove FinderInfo / fpfs#P from
    # directories — only explicit `xattr -d <name>` works. Strip both
    # known offenders by name.
    echo "Stripping extended attributes from xcframework..."
    for xcfw in "$SCRIPT_DIR/rclone.xcframework" "$SCRIPT_DIR/rcloneslim.xcframework"; do
        [ -d "$xcfw" ] || continue
        find "$xcfw" \
            -exec xattr -d com.apple.FinderInfo {} \; \
            -exec xattr -d 'com.apple.fileprovider.fpfs#P' {} \; \
            2>/dev/null || true
    done
    echo "✅ Extended attributes stripped"

    echo "Build complete!"
    echo "  - rclone.xcframework: Full version (dynamic, main app, FPE, and tvOS)"
else
    echo "Could not find go path. Make sure go is installed and you are NOT running as root."
fi
