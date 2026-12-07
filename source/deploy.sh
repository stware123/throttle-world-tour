#!/bin/bash
# build, copy to the GitHub Pages repo, bump version.json and the offline cache name, push; and push the source too
set -e
cd /root/game && node build.mjs
V=$(cat VERSION); D=$(date +'%-d %b %Y')
cp dist/index.html /root/site/index.html
echo "{\"version\":\"$V\",\"date\":\"$D\"}" > /root/site/version.json
sed -i "s/const CACHE = 'throttle-v[0-9.]*';/const CACHE = 'throttle-v$V';/" /root/site/sw.js
mkdir -p /root/site/source && cp game.js shell_top.html shell_bottom.html build.mjs deploy.sh VERSION package.json /root/site/source/
cd /root/site && git add -A && git commit -qm "$1 (v$V)

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
Claude-Session: https://claude.ai/code/session_01QJ3w8ThAFfywCNeAhyE2PB" && git push -q origin main && git push -q origin main:gh-pages -f 2>/dev/null || git push -q origin main:gh-pages
git rev-parse HEAD
