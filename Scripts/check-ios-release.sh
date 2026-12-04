#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if ! command -v xcodebuild >/dev/null || ! command -v xcrun >/dev/null; then
    printf '%s\n' 'Run this check on a Mac with Xcode and the iOS Simulator SDK.' >&2
    exit 1
fi
sdk_version=$(xcrun --sdk iphonesimulator --show-sdk-version)
sdk_major=${sdk_version%%.*}
if [[ ! "$sdk_major" =~ ^[0-9]+$ ]] || (( sdk_major < 26 )); then
    printf 'iOS SDK 26 or later is required; found %s.\n' "$sdk_version" >&2
    exit 1
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/pocketcodex-release.XXXXXX")
trap 'rm -rf "$work"' EXIT

swiftc -parse-as-library -o "$work/pocket-history-check" \
    PocketCodex/PocketCodex/Models.swift PocketCodex/PocketCodex/LocalCache.swift \
    PocketCodex/PocketCodex/PocketStore.swift Tests/HistoryPagingChecks.swift
"$work/pocket-history-check"
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests -p test_mac_bridge.py -v

xcodebuild -project PocketCodex/PocketCodex.xcodeproj -scheme PocketCodex \
    -configuration Release -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$work/DerivedData" -disableAutomaticPackageResolution \
    CODE_SIGNING_ALLOWED=NO build

app="$work/DerivedData/Build/Products/Release-iphonesimulator/PocketCodex.app"
for resource in PrivacyInfo.xcprivacy PrivacyPolicy.txt pocket_codex_bridge.py Assets.car; do
    if [[ ! -s "$app/$resource" ]]; then
        printf 'Missing or empty app resource: %s\n' "$resource" >&2
        exit 1
    fi
done
plutil -lint "$app/Info.plist" "$app/PrivacyInfo.xcprivacy"
printf '%s\n' 'Unsigned simulator Release build and resource checks passed. No archive was uploaded.'
