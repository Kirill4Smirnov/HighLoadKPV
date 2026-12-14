#!/usr/bin/env bash
# Run on a prepared Linux PoP node. The NVMe volume must already be mounted.
set -euo pipefail

data="${CDN_EDGE_DATA_DIR:-/srv/cdn-edge}"
if ! mountpoint -q "$data"; then
  printf 'Mount the NVMe volume at %s before running this script.\n' "$data" >&2
  exit 1
fi

install -d -o 10001 -g 10001 -m 0750 "$data/cache" "$data/spool"
