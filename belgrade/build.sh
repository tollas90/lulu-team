#!/usr/bin/env bash
# Builds the pages for going live: a copy of web/ with the JavaScript and CSS minified by esbuild
# (same file names, so index.html and the offline cache list stay as they are). Output: dist/
set -euo pipefail
cd "$(dirname "$0")"
rm -rf dist && cp -r web dist
npx -y esbuild@0.24 web/app.js web/door.js web/i18n.js web/config.js --minify --format=esm --target=es2022 \
  --outdir=dist --allow-overwrite --log-level=error
npx -y esbuild@0.24 web/style.css --minify --outfile=dist/style.css --allow-overwrite --log-level=error
for f in dist/*.js; do node --input-type=module --check < "$f"; done
du -ch web/app.js web/door.js web/i18n.js web/style.css | tail -1 | sed 's/^/before: /'
du -ch dist/app.js dist/door.js dist/i18n.js dist/style.css | tail -1 | sed 's/^/after:  /'
