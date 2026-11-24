#!/bin/bash
# Runs inside the container started by export.sh: builds the index, then
# saves every page as /out/site/<path>.html. The PHP server below listens on
# the container's loopback only, and the container has no network.

set -euo pipefail

DW=/tmp/dokuwiki
SITE=/out/site
BASE=http://127.0.0.1:8080
export SITE BASE

#work on the container's own filesystem: the indexer rewrites its files after
#every page, which is very slow on a docker bind mount. Media is only read, so
#it stays on the mount.
cp -R /work/dokuwiki "$DW"
mkdir /tmp/data
for dir in /work/data/*; do
    case $(basename "$dir") in
        media) ln -s "$dir" /tmp/data/media ;;
        *) cp -Rp "$dir" /tmp/data/ ;;
    esac
done

#tag lists ({{topic>...}}) and tag pages are built from the index
echo "Building index..."
php "$DW/bin/indexer.php" -q

PHP_CLI_SERVER_WORKERS=8 php -S 127.0.0.1:8080 -t "$DW" > /work/php-server.log 2>&1 &
until curl -s -o /dev/null "$BASE/robots.txt"; do sleep 1; done

#fetch_page FILE_PATH [QUERY]: FILE_PATH is the page path under pages/ without
#.txt, possibly %XX encoded. Saves the decoded path so lighttpd finds it.
fetch_page() {
    local path id out code
    path=$(printf '%b' "${1//\%/\\x}")
    id=${path//\//:}
    out=$SITE/$path.html
    mkdir -p "$(dirname "$out")"
    code=$(curl -s -o "$out.tmp" -w '%{http_code}' --get --data-urlencode "id=$id" ${2:+--data "$2"} "$BASE/doku.php")
    if [ "$code" = 200 ]; then
        mv "$out.tmp" "$out"
    else
        rm -f "$out.tmp"
    fi
    echo "$code $id${2:+?$2}"
}
export -f fetch_page

echo "Rendering pages..."
(cd /tmp/data/pages && find . -name '*.txt' | sed 's|^\./||; s|\.txt$||') |
    xargs -r -d '\n' -P 8 -n 1 bash -c 'fetch_page "$1"' _ > /out/report.txt

#tag links look like https://wiki.mcneel.com/tag/foo?do=showtag&amp;tag=Foo;
#the web server drops the query, so save that view as tag/foo.html
echo "Rendering tag pages..."
{ grep -rhoE 'href="(https://wiki\.mcneel\.com)?/tag/[^"?]+\?do=showtag&amp;tag=[^"]+"' "$SITE" || true; } | sort -u |
    sed -E 's|^href="(https://wiki\.mcneel\.com)?/([^"?]+)\?do=showtag&amp;tag=([^"]+)"$|\2 do=showtag\&tag=\3|' | sort -u -k1,1 |
    while read -r path query; do echo "$path"; echo "$query"; done |
    xargs -r -d '\n' -P 8 -n 2 bash -c 'fetch_page "$1" "$2"' _ >> /out/report.txt

#namespace URLs (/rhino/) are served from _ns.html, a copy of the page DokuWiki
#picks for "rhino:" (rhino:start, else rhino:rhino, else rhino). DokuWiki ids
#can't start with _, so the name can't clash with a real page.
cp "$SITE/homepage.html" "$SITE/_ns.html"
(cd "$SITE" && find . -mindepth 1 -type d | sed 's|^\./||') |
    while read -r ns; do
        for page in "$ns/start" "$ns/$(basename "$ns")" "$ns"; do
            if [ -f "$SITE/$page.html" ]; then
                cp "$SITE/$page.html" "$SITE/$ns/_ns.html"
                break
            fi
        done
    done

#the css/js bundles are the same for every page; the web server maps
#/lib/exe/css.php to css.css, js.php to js.js and jquery.php to jquery.js
mkdir -p "$SITE/lib/exe"
for asset in css js jquery; do
    ext=js
    [ "$asset" = css ] && ext=css
    url=$(grep -oE "/lib/exe/$asset\.php[^\"]*" "$SITE/homepage.html" | head -n 1 | sed 's/&amp;/\&/g')
    curl -fs -o "$SITE/lib/exe/$asset.$ext" "$BASE$url"
done
curl -fs -o "$SITE/sitemap.xml.gz" "$BASE/doku.php?do=sitemap" || echo "WARNING: sitemap not generated"

echo
echo "Links in the output that still expect PHP (should be few or none):"
grep -rhoE '(href|src)="[^"]*(\?do=|\.php)[^"]*"' "$SITE" --include='*.html' |
    sed -E 's/[?&].*//' | sort | uniq -c | sort -rn | head -20 || true
