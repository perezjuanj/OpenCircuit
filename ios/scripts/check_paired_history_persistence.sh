#!/usr/bin/env bash
set -euo pipefail

ios=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

swift build --package-path "$ios/OpenCircuitKit" --scratch-path "$scratch/build" --target OpenCircuitKit
bin=$(swift build --package-path "$ios/OpenCircuitKit" --scratch-path "$scratch/build" --show-bin-path)
swiftc -I "$bin/Modules" "$bin"/OpenCircuitKit.build/*.swift.o \
    "$ios/OpenCircuit/Store/PairedHistoryStore.swift" "$ios/scripts/paired_history_persistence.swift" \
    -o "$scratch/paired-history"
"$scratch/paired-history" write "$scratch/archive"
"$scratch/paired-history" read "$scratch/archive"
