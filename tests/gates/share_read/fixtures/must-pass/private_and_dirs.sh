#!/bin/sh
SHARE=/mnt/data/supervisor/share/ga-x.json
LOCK_DIR="$(dirname "$SHARE")"
( flock -x 9 ) 9<"$LOCK_DIR"
PRIV=/mnt/data/supervisor/apps/data/99f1cad4_ga_manager/ga-fleet-loki.yaml
sed -n 's/^host: *//p' "$PRIV" | head -1
cat /etc/machine-id
