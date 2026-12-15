#!/bin/sh
S=/mnt/data/supervisor/homeassistant/.storage/y
VALUE=$(sed -n 's/.*"a"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p' "$S" | tail -1)
