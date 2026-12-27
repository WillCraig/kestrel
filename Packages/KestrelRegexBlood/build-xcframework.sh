#!/bin/sh
set -eu
exec "$(cd "$(dirname "$0")/../.." && pwd)/scripts/build-kestrel-engine-blood.sh" "$@"
