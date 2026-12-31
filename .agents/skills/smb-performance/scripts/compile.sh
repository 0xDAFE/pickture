#!/bin/bash
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$PWD
cd "$1/Pickture/Pickture"
compiler=(swiftc)
if [[ "$2" == mini ]]; then
    compiler=(xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target arm64-apple-ios17.0-simulator)
fi
"${compiler[@]}" -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature NonisolatedNonsendingByDefault -O -whole-module-optimization -module-cache-path "$out/modules" \
    {BlockingIOExecutor,CameraJPEG,CacheMemorySupport,DecodedImageCache,DomainModels,ExifHeaderExtractor,ImageDecoderActor,MediaCache,MediaDiscovery,MediaPipeline,MetalDownsampler,PreviewLoader,RAWPreviewExtractor,SQLiteMediaCacheIndex,SidecarCodec,StorageVolumeProfile}.swift \
    "$here/Bench.swift" -o "$out/bench"
