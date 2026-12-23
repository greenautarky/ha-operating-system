#!/bin/sh
STORE=/mnt/data/supervisor/homeassistant/.storage/x
SHARE_READ="${GA_SHARE_READ:-/usr/libexec/ga-share-read}"
V=$("$SHARE_READ" "$STORE" | sed -n 's/a/b/p' | head -1)
UUID=$("$SHARE_READ" /mnt/data/supervisor/share/u.json | grep -oE '[0-9a-f]{8}')
