#!/bin/bash
set -euo pipefail

probe_source_dir="$(cd "$(dirname "$0")" && pwd -P)"
probe_build_dir="$(mktemp -d /private/tmp/ratesync-process-tap.XXXXXX)"
probe_binary="$probe_build_dir/ratesync-process-tap"

xcrun swiftc -swift-version 6 -O -target "$(uname -m)-apple-macos15.0" \
    -module-cache-path "$probe_build_dir/module-cache" \
    "$probe_source_dir/main.swift" "$probe_source_dir/ProbeRoute.swift" \
    "$probe_source_dir/ProbeSignal.swift" "$probe_source_dir/CoreAudioTap.swift" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$probe_source_dir/Info.plist" \
    -o "$probe_binary"
codesign --force --sign - --identifier com.biking.RateSync.ProcessTapProbe "$probe_binary"
printf '%s\n' "$probe_binary"
