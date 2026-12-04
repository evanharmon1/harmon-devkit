#!/usr/bin/env bash
# Compatibility entry point for consumers that have not updated their callers.
set -euo pipefail
script_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
exec "$script_dir/clear-stage-integration.sh" "$@"
