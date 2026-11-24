#!/bin/bash
# Render the whole wiki to static HTML so wiki.mcneel.com can be served
# without PHP (see "Static read-only mode" in README.md).
#
# Usage: conf/static/export.sh OUTDIR [REDIRECT_CONF]
#
#   OUTDIR         where to write the result; OUTDIR/site must not exist yet
#   REDIRECT_CONF  the redirect plugin's rules; defaults to
#                  conf/dokuwiki/conf/redirect.conf
#
# Needs docker, git and perl. DokuWiki itself runs only inside a container
# with networking disabled, so the PHP used for rendering is never reachable.
#
# Result:
#   OUTDIR/site/              document root for conf/static/lighttpd/lighttpd.conf
#   OUTDIR/redirects.conf     lighttpd url.redirect rules for the redirect plugin
#   OUTDIR/report.txt         HTTP status per page; anything not 200 was skipped

set -euo pipefail

if [ $# -lt 1 ]; then
    sed -n '5,9p' "$0"
    exit 1
fi

REPO=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$1"
OUT=$(cd "$1" && pwd)
REDIRECT_CONF=${2:-}
if [ -z "$REDIRECT_CONF" ] && [ -f "$REPO/conf/dokuwiki/conf/redirect.conf" ]; then
    REDIRECT_CONF=$REPO/conf/dokuwiki/conf/redirect.conf
fi
# Keep this in step with /var/www/dokuwiki/VERSION on the live server
DOKUWIKI_VERSION=${DOKUWIKI_VERSION:-2020-07-29}
# The plugins in this repo still use create_function, so they need PHP 7
PHP_IMAGE=${PHP_IMAGE:-php:7.4-cli}

if [ -e "$OUT/site" ]; then
    echo "$OUT/site already exists; move it out of the way first" >&2
    exit 1
fi

WORK=$OUT/work
DW=$WORK/dokuwiki
DATA=$WORK/data
rm -rf "$WORK"
mkdir -p "$DW" "$OUT/site"

#download and unpack DokuWiki
TGZ=$OUT/dokuwiki-$DOKUWIKI_VERSION.tgz
if [ ! -f "$TGZ" ]; then
    curl -fsSL -o "$TGZ" "https://download.dokuwiki.org/src/dokuwiki/dokuwiki-$DOKUWIKI_VERSION.tgz"
fi
tar xzf "$TGZ" --strip-components=1 -C "$DW"

#template and plugins from this repo, minus oauth (login) and gitbacked (would git pull/push)
cp -R "$REPO/conf/dokuwiki/lib/tpl/." "$DW/lib/tpl/"
for plugin in "$REPO"/conf/dokuwiki/lib/plugins/*; do
    case $(basename "$plugin") in
        oauth|gitbacked) ;;
        *) cp -R "$plugin" "$DW/lib/plugins/" ;;
    esac
done

#configuration: the live settings plus overrides for an anonymous, read-only render.
#local.php is deliberately not copied; it only holds the oauth settings.
cp "$REPO/conf/dokuwiki/conf/acl.auth.php" "$DW/conf/"
: > "$DW/conf/users.auth.php"
{
    cat "$REPO/conf/dokuwiki/conf/local.protected.php"
    cat <<'EOF'

// --- static export overrides (added by conf/static/export.sh) ---
$conf['savedir'] = '/tmp/data';
$conf['authtype'] = 'authplain';
$conf['baseurl'] = 'https://wiki.mcneel.com';
$conf['basedir'] = '/';
$conf['send404'] = 1;
$conf['gzip_output'] = 0;
// tag/topic lists: show the last-modified date, since there's no changelog to give the created date
$conf['plugin']['pagelist']['showdate'] = 2;
// hide every link that needs a running wiki (edit, login, history, ...)
$conf['disableactions'] = 'backlink,register,resendpwd,profile,profile_delete,edit,create,draft,preview,save,revert,source,revisions,diff,recent,subscribe,login,logout,admin,index,media,search,export_raw,export_xhtml,export_xhtmlbody';
EOF
} > "$DW/conf/local.protected.php"
if [ -n "$REDIRECT_CONF" ]; then
    cp "$REDIRECT_CONF" "$DW/conf/redirect.conf"
fi

#data directory: copies of pages and media (DokuWiki insists on write access,
#and the repo should never be written to). Pages are dated by last commit so
#"Last modified" and the sitemap are right.
mkdir -p "$DATA"/{meta,cache,index,locks,tmp,attic,media_meta,media_attic}
cp -R "$REPO/pages" "$DATA/pages"
cp -R "$REPO/media" "$DATA/media"
git -C "$REPO" -c core.quotepath=off log --format='@%ct' --name-only -- pages |
    DATA=$DATA perl -ne 'chomp;
        if (/^@(\d+)$/) { $t = $1 }
        elsif (length && !$seen{$_}++) { s{^pages/}{}; utime $t, $t, "$ENV{DATA}/pages/$_" }'

#render
cp "$REPO/conf/static/render.sh" "$WORK/"
docker run --rm --network none --user "$(id -u):$(id -g)" \
    -v "$WORK:/work" -v "$OUT:/out" \
    "$PHP_IMAGE" bash /work/render.sh

#static parts of lib/ (template images, plugin css and icons)
rsync -a --exclude '*.php' --exclude '_test/' "$DW/lib/" "$OUT/site/lib/"

#external images go through fetch.php (to resize them); link the original instead,
#the width/height attributes still size them
find "$OUT/site" -name '*.html' -exec perl -pi -e '
    s{https://wiki\.mcneel\.com/lib/exe/fetch\.php\?[^"]*?media=([^"&]+)[^"]*}{
        (my $u = $1) =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
        $u =~ s{^http://wiki\.mcneel\.com/}{https://wiki.mcneel.com/};
        $u =~ s/&/&amp;/g; $u =~ s/"/&quot;/g;
        $u
    }ge' {} +

#media, with %XX file names decoded so they match the (decoded) path lighttpd looks up
perl -MFile::Find -MFile::Copy -MFile::Path=make_path -MFile::Basename -e '
    my ($src, $dst) = @ARGV;
    find({ no_chdir => 1, wanted => sub {
        return unless -f;
        (my $rel = substr($File::Find::name, length $src)) =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
        make_path(dirname("$dst$rel"));
        copy($File::Find::name, "$dst$rel") or die "$rel: $!";
    }}, $src)' "$REPO/media" "$OUT/site/_media"

#redirect plugin rules -> lighttpd url.redirect entries, matching McNeel's
#modified plugin (lib/plugins/redirect/helper.php): each key is a prefix of the
#page id, * is a wildcard ($1.. in the target), whatever follows the match is
#appended to the target, and the first matching key in the file wins.
#Keys are parsed like DokuWiki's confToHash: an unescaped # starts a comment,
#and a repeated key keeps its first position but takes the last value.
{
    echo "# generated by conf/static/export.sh from ${REDIRECT_CONF:-nothing}"
    if [ -n "$REDIRECT_CONF" ]; then
        perl -ne '
            END {
                print "url.redirect += (\n";
                for my $key (@order) {
                    my $to = $to{$key};
                    # empty target: the plugin stops and does not redirect
                    next unless length $to;
                    my $wildcards = () = $key =~ /\*/g;
                    my $rest = "\$" . ($wildcards + 1);
                    my $from = join "([^?]*)", map { quotemeta tr{:}{/}r } split /\*/, lc($key), -1;
                    if ($to =~ m{^https?://}) {
                        $to .= $rest;
                    } else {
                        $to = "/" . lc($to) =~ tr{:}{/}r . $rest;
                    }
                    s/"/\\"/g for $from, $to;
                    # lighttpd reads %1 in a target as a capture; %% is a literal %
                    $to =~ s/%/%%/g;
                    print qq{    "(?i)^/$from([^?]*)(?:\\?.*)?\$" => "$to",\n};
                }
                print ")\n";
            }
            s/(?<![&\\])#.*$//; s/\\#/#/g; s/^\s+|\s+$//g;
            next unless length;
            my ($key, $to) = split /\s+/, $_, 2;
            # page ids never contain /, so these keys never match
            next if $key =~ m{/};
            push @order, $key unless exists $to{$key};
            $to{$key} = $to // "";' "$REDIRECT_CONF"
    fi
} > "$OUT/redirects.conf"

rm -rf "$WORK"
echo
echo "Pages rendered: $(grep -c '^200 ' "$OUT/report.txt") of $(wc -l < "$OUT/report.txt") (details in $OUT/report.txt)"
echo "Site: $OUT/site"
