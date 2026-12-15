#!/bin/sh
# Xcode Cloud post-xcodebuild diagnostic script.
# Runs after xcodebuild archive, before export. Dumps information about the
# archive so we can debug export failures (exit code 70).

set -x

echo "=== ci_post_xcodebuild: Archive Diagnostics ==="

# Find the archive
ARCHIVE=$(find /Volumes/workspace/tmp -name "*.xcarchive" -maxdepth 1 2>/dev/null | head -1)

if [ -z "$ARCHIVE" ]; then
    echo "⚠️  No .xcarchive found in /Volumes/workspace/tmp"
    ls -la /Volumes/workspace/tmp/ 2>/dev/null
    exit 0
fi

echo "Archive: $ARCHIVE"

# Show app bundle contents
APP_DIR="$ARCHIVE/Products/Applications"
if [ -d "$APP_DIR" ]; then
    echo "--- App bundle contents ---"
    find "$APP_DIR" -maxdepth 5 -type f -name "Info.plist" -o -type f -name "*.dylib" -o -type l | head -40

    # Check embedded frameworks
    for APP in "$APP_DIR"/*.app; do
        echo "--- Framework structure in $(basename "$APP") ---"
        FW_DIR="$APP/Contents/Frameworks"
        if [ -d "$FW_DIR" ]; then
            ls -laR "$FW_DIR" 2>/dev/null | head -60
        else
            echo "No Contents/Frameworks/ directory"
        fi

        # Check Rclone.framework specifically
        RCLONE_FW="$FW_DIR/Rclone.framework"
        if [ -d "$RCLONE_FW" ]; then
            echo "--- Rclone.framework Info.plist ---"
            if [ -f "$RCLONE_FW/Versions/A/Resources/Info.plist" ]; then
                cat "$RCLONE_FW/Versions/A/Resources/Info.plist"
            elif [ -f "$RCLONE_FW/Info.plist" ]; then
                cat "$RCLONE_FW/Info.plist"
            fi

            echo "--- Rclone.framework binary ---"
            RCLONE_BIN="$RCLONE_FW/Versions/A/Rclone"
            if [ ! -f "$RCLONE_BIN" ]; then
                RCLONE_BIN="$RCLONE_FW/Rclone"
            fi
            if [ -f "$RCLONE_BIN" ]; then
                file "$RCLONE_BIN"
                otool -l "$RCLONE_BIN" | grep -A2 LC_ID_DYLIB
                otool -l "$RCLONE_BIN" | grep -A2 LC_RPATH | head -20
            else
                echo "⚠️  No Rclone binary found!"
            fi

            echo "--- Rclone.framework codesign ---"
            codesign -dvvv "$RCLONE_FW" 2>&1 || echo "codesign failed"
            codesign --verify --deep --strict "$RCLONE_FW" 2>&1 || echo "codesign verify failed"
        fi

        # Check extensions
        for PLUGIN_DIR in "$APP/Contents/PlugIns" "$APP/PlugIns"; do
            if [ -d "$PLUGIN_DIR" ]; then
                echo "--- Extensions in $(basename "$APP") ---"
                ls -la "$PLUGIN_DIR"
                for EXT in "$PLUGIN_DIR"/*.appex; do
                    echo "Extension: $(basename "$EXT")"
                    # Check if extension embeds frameworks (it shouldn't)
                    if [ -d "$EXT/Contents/Frameworks" ]; then
                        echo "⚠️  Extension has embedded Frameworks:"
                        ls -la "$EXT/Contents/Frameworks/"
                    fi
                done
            fi
        done

        # Try a manual export to get detailed error
        echo "--- Attempting manual validation ---"
        codesign --verify --deep --strict "$APP" 2>&1 || echo "App codesign verify failed"
    done
fi

# Check if distribution logs already exist
echo "--- Distribution logs ---"
find /Volumes/workspace/tmp -name "*.xcdistributionlogs" -maxdepth 2 2>/dev/null
for LOGDIR in /Volumes/workspace/tmp/*-export-archive-logs; do
    if [ -d "$LOGDIR" ]; then
        echo "Log dir: $LOGDIR"
        find "$LOGDIR" -type f | while read f; do
            echo "=== $f ==="
            cat "$f" 2>/dev/null | head -100
        done
    fi
done

echo "=== ci_post_xcodebuild: Done ==="
