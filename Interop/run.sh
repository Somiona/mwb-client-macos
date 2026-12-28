#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
core="$POWERTOYS_ROOT/src/modules/MouseWithoutBorders/App/Core"
if [[ ! -f "$core/AuthenticatedStream.cs" ]]; then
    echo "Fetching PowerToys v0.103.3551 for the interop test"
    git -c advice.detachedHead=false clone --quiet --depth 1 --filter=blob:none --sparse --branch v0.103.3551 https://github.com/microsoft/PowerToys.git "$work/PowerToys"
    git -C "$work/PowerToys" sparse-checkout set src/modules/MouseWithoutBorders/App/Core
    core="$work/PowerToys/src/modules/MouseWithoutBorders/App/Core"
fi
cp "$core"/{AuthenticatedStream,Encryption,Package,PackageMonitor,DATA,ID,KEYBDDATA,MOUSEDATA,PackageType,ClipboardPostAction}.cs "$work/"
cp Interop/Peer.{cs,csproj} "$work/"
swiftc -module-cache-path "$PWD/build/InteropModules" -swift-version 6 -parse-as-library -o "$work/mac" Interop/MacPeer.swift \
    MWBClient/{Crypto,Protocol,State,Network}/*.swift MWBClient/Input/KeyCodeMapper.swift \
    MWBClient/Clipboard/{ClipboardCodec,ClipboardTransfer}.swift
cd "$work"
dotnet run --project Peer.csproj -- "$work/mac"
