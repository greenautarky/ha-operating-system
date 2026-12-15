#!/bin/sh
SHARE_FILE=/mnt/data/supervisor/share/x.json
U=$(grep -oE '[0-9a-f]{8}' \
     "$SHARE_FILE" | head -1)
