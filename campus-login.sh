#!/bin/sh
set -u

PATH=/usr/sbin:/usr/bin:/sbin:/bin
CONFIG=/etc/campus-login.conf
PORTAL=172.18.18.61:8080
LOGTAG=campus-login

log() { logger -t "$LOGTAG" -- "$*"; }

if [ "${1:-}" != "--locked" ]; then
    exec flock -n /var/run/campus-login.lock "$0" --locked
fi

[ -r "$CONFIG" ] || { log "Configuration missing"; exit 1; }
. "$CONFIG"

year=$(date +%Y)
hour=$(date +%H)
case "$year:$hour" in
    20[2-9][5-9]:0[0-6]|20[3-9][0-9]:0[0-6]) exit 0 ;;
    20[2-9][5-9]:*|20[3-9][0-9]:*) ;;
    *) log "Clock not reliable; skipping"; exit 1 ;;
esac

tempdir=$(mktemp -d /tmp/campus-login.XXXXXX) || exit 1
trap 'rm -rf "$tempdir"' EXIT HUP INT TERM
urlencode() {
    lua -e 'local s=io.read("*a"); io.write((s:gsub("([^%w%-%_%.%~])",function(c) return string.format("%%%02X",string.byte(c)) end)))'
}

redirect=
for probe_ip in 223.5.5.5 119.29.29.29; do
    if ! curl --noproxy '*' -4 -sS --connect-timeout 4 --max-time 8 -o "$tempdir/probe" \
        -w '%{http_code}\n%{redirect_url}\n' \
        "http://$probe_ip/" > "$tempdir/probe-info" 2> "$tempdir/probe-error"; then
        log "Direct connectivity probe failed for $probe_ip"
        continue
    fi
    status=$(sed -n '1p' "$tempdir/probe-info")
    redirect=$(sed -n '2p' "$tempdir/probe-info")

    if [ -z "$redirect" ] && [ "$status" = 200 ]; then
        redirect=$(sed -n "s/.*location\.href='\(http[^']*\)'.*/\1/p" "$tempdir/probe" | head -n 1)
        if [ -z "$redirect" ]; then
            redirect=$(sed -n 's/.*location\.href="\(http[^"]*\)".*/\1/p' "$tempdir/probe" | head -n 1)
        fi
    fi
    case "$redirect" in
        "http://$PORTAL/eportal/index.jsp?"*) break ;;
        "") [ "$status" = 404 ] && exit 0 ;;
    esac
    log "Direct connectivity probe returned unexpected HTTP $status; trying next endpoint"
    redirect=
done
[ -n "$redirect" ] || { log "Direct connectivity probes failed; no login attempted"; exit 1; }

query=${redirect#*\?}
mac=$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^mac=//p' | head -n 1)
[ -n "$mac" ] || { log "Portal redirect has no MAC token"; exit 1; }
[ "$mac" = "$MAC_TOKEN" ] || { log "MAC token changed; fixed encrypted password may no longer work"; exit 1; }

encoded_query=$(printf '%s' "$query" | urlencode)
login_response="$tempdir/result"
log "Attempting portal login (MAC token matches)"
if ! curl --noproxy '*' -4 -sS --max-time 15 \
    --data-urlencode "userId=$USER_ID" \
    --data-urlencode "password=$PASSWORD_CIPHER" \
    --data-urlencode 'service=' \
    --data-urlencode "queryString=$encoded_query" \
    --data-urlencode 'operatorPwd=' \
    --data-urlencode 'operatorUserId=' \
    --data-urlencode 'validcode=' \
    --data-urlencode 'passwordEncrypt=true' \
    "http://$PORTAL/eportal/InterFace.do?method=login" \
    -o "$login_response"; then
    log "Login request failed"
    exit 1
fi

result=$(jsonfilter -i "$login_response" -e '@.result' 2>/dev/null)
if [ "$result" = success ]; then
    log "Portal reported login success"
else
    message=$(jsonfilter -i "$login_response" -e '@.message' 2>/dev/null | cut -c1-120)
    log "Portal login failed or needs additional verification (result=${result:-none}, message=${message:-none})"
    exit 1
fi
