#!/bin/sh
# RelayDrop e2e + 安全用例一键入口（等同 python3 tests/e2e/run_e2e.py）。
set -eu
cd "$(dirname "$0")/../.."
exec python3 tests/e2e/run_e2e.py "$@"
