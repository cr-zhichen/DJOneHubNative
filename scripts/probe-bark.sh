#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/djonehub-bark-probe.XXXXXX")
trap 'rm -rf "$probe_dir"' EXIT
swiftc -swift-version 5 app/Sources/Models.swift app/Sources/BarkPush.swift \
  app/Tests/BarkProbe/Probe.swift -o "$probe_dir/probe"
"$probe_dir/probe"
