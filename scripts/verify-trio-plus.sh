#!/bin/bash
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
cd "$(dirname "$0")/.."
python3 -IB TrioPlusCGM/scripts/check_host_boundaries.py
python3 -IB TrioPlusCGM/scripts/check_provenance.py
./TrioPlusCGM/scripts/fetch-gs1native.sh --verify
