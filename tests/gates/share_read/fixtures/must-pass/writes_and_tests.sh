#!/bin/sh
# cat of /mnt/data/supervisor/share/x in a comment is not a read
OUT=/mnt/data/supervisor/share/status.json
[ -d "$(dirname "$OUT")" ] || exit 0
printf '{}' | /usr/libexec/ga-share-publish "$OUT" 0644
cat > "$OUT" << 'X'
{}
X
[ -f "$OUT" ] && rm -f "$OUT"
mv -f -T "$OUT" /mnt/data/.stage
ln "$OUT" /mnt/data/.snap
