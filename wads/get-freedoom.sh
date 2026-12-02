#!/bin/sh
# Downloads Freedoom (free, legal DOOM-compatible game data) into this folder.
set -e
cd "$(dirname "$0")"
[ -f freedoom1.wad ] && { echo "freedoom1.wad already here"; exit 0; }
curl -fL -o freedoom.zip https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip
unzip -o -j freedoom.zip 'freedoom-0.13.0/freedoom1.wad' 'freedoom-0.13.0/freedoom2.wad' 'freedoom-0.13.0/COPYING.txt'
mv COPYING.txt FREEDOOM-COPYING.txt; rm -f freedoom.zip
echo "Done: freedoom1.wad and freedoom2.wad"
