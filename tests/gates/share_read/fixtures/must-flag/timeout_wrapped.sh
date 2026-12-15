#!/bin/sh
S=/mnt/data/supervisor/share/z.json
b=$(timeout 2 sed -n 's/a/b/p' "$S" 2>/dev/null | head -1)
