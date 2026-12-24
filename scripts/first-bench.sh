#!/bin/zsh
# Run the first link bench against SidecarProbe (app must be open on the phone).
set -e
cd "$(dirname "$0")/../host/linkbench"
swift build -c release >/dev/null
mkdir -p ../../bench/rows
.build/release/linkbench --mb 256 --pings 200 \
  --json "../../bench/rows/link-$(date +%Y%m%d-%H%M).json"
echo "row written to bench/rows/ — commit it"
