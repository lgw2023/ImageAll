#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build/demo
build_demo() {
    local name="$1" destination="$2" id="$3"
    local log=".build/demo/$name.log"
    local extra=(-skipPackageUpdates)
    local signing=NO
    if [[ "$destination" == "generic/platform=iOS" && "${SIGN_DEVICE:-0}" == 1 ]]; then
        signing=YES
    fi
    if [[ "$name" == ImageAll && -d .build/demo/SourcePackages ]]; then
        extra=(-clonedSourcePackagesDirPath "$PWD/.build/demo/SourcePackages" -skipPackageUpdates)
    fi
    if ! xcodebuild "${extra[@]}" -project "$name.xcodeproj" -scheme "$name" -configuration Debug \
        -destination "$destination" -derivedDataPath "$PWD/.build/demo/$name" \
        SYMROOT="$PWD/.build/demo/$name/Native/Products" OBJROOT="$PWD/.build/demo/$name/Native/Intermediates.noindex" \
        ONLY_ACTIVE_ARCH=YES ARCHS=arm64 -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED="$signing" \
        PRODUCT_BUNDLE_IDENTIFIER="$id" SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG IMAGEALL_DEMO" \
        build >"$log" 2>&1; then
        grep -E 'error:|failed' "$log" | tail -25 || tail "$log"
        exit 1
    fi
    tail -3 "$log"
}
case "${1:-both}" in
    both|mac)
        xcrun swiftc -swift-version 6 ImageAll/Application/Story/OpenMontageConfiguration.swift \
            ImageAll/Application/SemanticSearch.swift scripts/demo/interpret.swift -o .build/demo/interpret
        build_demo ImageAll 'platform=macOS,arch=arm64' com.gwlee.ImageAll.Journey ;;
esac
case "${1:-both}" in
    device) build_demo ImageAllMobile 'generic/platform=iOS' com.gwlee.ImageAllMobile.Journey ;;
    both|phone) build_demo ImageAllMobile 'generic/platform=iOS Simulator' com.gwlee.ImageAllMobile.Journey ;;
esac
