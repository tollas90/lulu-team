#!/usr/bin/env bash
# Builds the pages for going live: a copy of web/ with the JavaScript and CSS minified by esbuild
# (same file names, so index.html and the offline cache list stay as they are). Output: dist/
set -euo pipefail
cd "$(dirname "$0")"
rm -rf dist && cp -r web dist
npx -y esbuild@0.24 web/app.js web/door.js web/i18n.js web/privacy.js web/config.js web/welcome.js --minify --format=esm --target=es2022 \
  --outdir=dist --allow-overwrite --log-level=error
npx -y esbuild@0.24 web/style.css --minify --outfile=dist/style.css --allow-overwrite --log-level=error
# Fresh board M: every file of one release carries the release number (?v=N from sw.js), so a phone never mixes a new
# app.js with an old i18n.js from its offline copy. The service worker matches these addresses exactly.
V=$(grep -o "team-shell-v[0-9]*" web/sw.js | head -1 | sed 's/team-shell-v//')
[ -n "$V" ] || { echo "no version in sw.js"; exit 1; }
perl -pi -e "s#([\"'])\./(i18n|privacy|config|app)\.js\1#\$1./\$2.js?v=$V\$1#g" dist/app.js dist/door.js dist/welcome.js
perl -pi -e "s#'/(door|i18n|privacy|config)\.js'#'/\$1.js?v=$V'#g; s#'/style\.css'#'/style.css?v=$V'#g" dist/sw.js
perl -pi -e "s#src=\"/door\.js\"#src=\"/door.js?v=$V\"#; s#href=\"/style\.css\"#href=\"/style.css?v=$V\"#" dist/index.html
perl -pi -e "s#src=\"/welcome\.js\"#src=\"/welcome.js?v=$V\"#" dist/welcome.html
grep -q "i18n.js?v=$V" dist/app.js && grep -q "privacy.js?v=$V" dist/app.js && grep -q "i18n.js?v=$V" dist/door.js && grep -q "app.js?v=$V" dist/door.js \
  && grep -q "door.js?v=$V" dist/index.html && grep -q "i18n.js?v=$V" dist/sw.js || { echo "version stamp failed"; exit 1; }
echo "stamped v$V"
for f in dist/*.js; do node --input-type=module --check < "$f"; done
du -ch web/app.js web/door.js web/i18n.js web/style.css | tail -1 | sed 's/^/before: /'
du -ch dist/app.js dist/door.js dist/i18n.js dist/style.css | tail -1 | sed 's/^/after:  /'
