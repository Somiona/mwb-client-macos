#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

swiftc -module-cache-path "$PWD/build/InteropModules" -swift-version 6 -parse-as-library -o "$work/mac" Interop/MacPeer.swift \
    MWBClient/{Crypto,Protocol,State,Network}/*.swift MWBClient/Input/KeyCodeMapper.swift \
    MWBClient/Clipboard/{ClipboardCodec,ClipboardTransfer}.swift

run_peer() {
    local tag=$1 adapter=$2 root=$3
    local dest="$work/$tag" source=src/modules/MouseWithoutBorders/App/Core
    if [[ ! -f "$root/$source/Encryption.cs" || ( "$adapter" == Modern && ! -f "$root/$source/AuthenticatedStream.cs" ) ]]; then
        root="$work/PowerToys-$tag"
        git -c advice.detachedHead=false clone --quiet --depth 1 --filter=blob:none --sparse --branch "$tag" \
            https://github.com/microsoft/PowerToys.git "$root"
        git -C "$root" sparse-checkout set "$source"
    fi

    echo "Testing PowerToys $tag ($adapter)"
    mkdir "$dest"
    cp "$root/$source"/{Encryption,Package,PackageMonitor,DATA,ID,KEYBDDATA,MOUSEDATA,PackageType,ClipboardPostAction}.cs "$dest/"
    if [[ "$adapter" == Modern ]]; then cp "$root/$source/AuthenticatedStream.cs" "$dest/"; fi
    cp Interop/Peer.{cs,csproj} "Interop/$adapter.cs" "$dest/"
    (cd "$dest" && dotnet run --project Peer.csproj -- "$work/mac")
}

run_peer v0.103.3551 Modern "${POWERTOYS_ROOT:-reference/PowerToys}"
run_peer v0.102.3290 Legacy "${POWERTOYS_102_ROOT:-}"
run_peer v0.101.2362.0 Legacy "${POWERTOYS_101_ROOT:-}"
