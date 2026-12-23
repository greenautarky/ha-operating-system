#!/bin/sh
BASE=/mnt/data/supervisor/share
F="$BASE/list.txt"
while read -r l; do echo "$l"; done < "$F"
