#!/usr/bin/env bash
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
exec python3 -I "$root/tests/fm-secret-run-test.py" "$@"
