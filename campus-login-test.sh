#!/bin/sh
set -eu
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir "$d/bin"

cat > "$d/config" <<'EOF'
USER_ID='test'
PASSWORD_CIPHER='cipher'
MAC_TOKEN='abc'
EOF
cat > "$d/portal.body" <<'EOF'
<script>top.self.location.href='http://172.18.18.61:8080/eportal/index.jsp?wlanuserip=x&wlanacname=y&ssid=&nasip=n&snmpagentip=&mac=abc&t=wireless-v2&url=u&apmac=&nasid=n&vid=v&port=p&nasportid=q'</script>
EOF
cat > "$d/other.body" <<'EOF'
<html><body>some unrelated page</body></html>
EOF

cat > "$d/bin/date" <<'EOF'
#!/bin/sh
case "$1" in
    +%Y) echo 2026 ;;
    +%H) echo "${TEST_HOUR:-07}" ;;
esac
EOF
cat > "$d/bin/curl" <<'SH'
#!/bin/sh
out=""
prev=""
for a in "$@"; do
    [ "$prev" = "-o" ] && out="$a"
    prev="$a"
done
case " $* " in
    *223.5.5.5*|*119.29.29.29*)
        echo probe >> "$TEST_DIR/calls"
        case "${TEST_MODE:-online}" in
            online) printf '404\n\n' ;;
            retry)
                case " $* " in *223.5.5.5*) exit 7 ;; esac
                printf '404\n\n'
                ;;
            failed) exit 7 ;;
            portal302)
                printf '302\nhttp://172.18.18.61:8080/eportal/index.jsp?wlanuserip=x&wlanacname=y&mac=%s\n' "${TEST_MAC:-abc}"
                ;;
            portal200)
                [ -n "$out" ] && cat "$TEST_DIR/portal.body" > "$out"
                printf '200\n\n'
                ;;
            portal200-other)
                [ -n "$out" ] && cat "$TEST_DIR/other.body" > "$out"
                printf '200\n\n'
                ;;
        esac
        ;;
    *method=login*)
        echo login >> "$TEST_DIR/calls"
        printf '%s\n' "$@" > "$TEST_DIR/login-args"
        [ -n "$out" ] && printf '{"result":"success"}' > "$out"
        ;;
esac
SH
cat > "$d/bin/logger" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 700 "$d/bin/"*

sed -e "s|^PATH=.*|PATH=$d/bin:/usr/sbin:/usr/bin:/sbin:/bin|" \
    -e "s|^CONFIG=.*|CONFIG=$d/config|" \
    "${1:-$(dirname "$0")/campus-login.sh}" > "$d/tested"
chmod 700 "$d/tested"
export TEST_DIR="$d"

# 1. Online: no login attempted.
TEST_HOUR=07 TEST_MODE=online "$d/tested" --locked
[ "$(grep -c '^probe$' "$d/calls")" = 1 ]
! grep -q '^login$' "$d/calls"
rm -f "$d/calls"

# 2. Night window: exit before any probe.
TEST_HOUR=06 TEST_MODE=portal200 "$d/tested" --locked
[ ! -e "$d/calls" ]

# 3. Portal answers HTTP 200 with a JavaScript redirect body: login attempted
#    exactly once and the encrypted queryString keeps the double-encoding that
#    the portal's own JS produces.
TEST_HOUR=07 TEST_MODE=portal200 "$d/tested" --locked
[ "$(grep -c '^login$' "$d/calls")" = 1 ]
grep -q 'queryString=wlanuserip%3Dx%26wlanacname%3Dy' "$d/login-args"
grep -q 'password=cipher' "$d/login-args"
grep -q 'passwordEncrypt=true' "$d/login-args"

# 4. Classic HTTP 302 redirect path still works.
rm -f "$d/calls"
TEST_HOUR=07 TEST_MODE=portal302 "$d/tested" --locked
[ "$(grep -c '^login$' "$d/calls")" = 1 ]

# 5. HTTP 200 page without a portal redirect: no login.
rm -f "$d/calls"
if TEST_HOUR=07 TEST_MODE=portal200-other "$d/tested" --locked; then exit 1; fi
! grep -q '^login$' "$d/calls"

# 6. MAC token changed: abort before submitting credentials.
rm -f "$d/calls"
TEST_HOUR=23 TEST_MODE=portal302 TEST_MAC=changed "$d/tested" --locked || true
! grep -q '^login$' "$d/calls"

# 7. A failed primary probe falls back to the second endpoint.
rm -f "$d/calls"
TEST_HOUR=07 TEST_MODE=retry "$d/tested" --locked
[ "$(grep -c '^probe$' "$d/calls")" = 2 ]
! grep -q '^login$' "$d/calls"

# 8. Two failed probes must never submit login credentials.
rm -f "$d/calls"
if TEST_HOUR=07 TEST_MODE=failed "$d/tested" --locked; then exit 1; fi
[ "$(grep -c '^probe$' "$d/calls")" = 2 ]
! grep -q '^login$' "$d/calls"

echo "Time window, direct probes, fallback, portal redirects and MAC guard passed."
