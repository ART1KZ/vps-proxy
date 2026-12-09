#!/usr/bin/env bash
# End-to-end test in Docker: installs vps-proxy into a systemd container ("the VPS"),
# then connects a real Xray client using the vless:// link that proxyctl prints.
#
# Usage: test/e2e.sh [domain|cloudflare] [base-image] [RU_TRAFFIC: block|warp]
#   test/e2e.sh domain ubuntu:24.04
#   test/e2e.sh domain debian:12
#   test/e2e.sh cloudflare ubuntu:22.04   # against test/cf-mock.py, a fake Cloudflare API
# Needs Docker with privileged containers (systemd inside). Certificates are self-signed
# (TEST_SELF_SIGNED=1): Let's Encrypt cannot reach a container.
set -euo pipefail

MODE=${1:-domain}
BASE=${2:-ubuntu:24.04}
RU=${3:-block}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
NET=vpsproxy-test VPS=vpsproxy-vps CLI=vpsproxy-client
DOMAIN_NAME=proxy.test
CDN_NAME=proxy-cdn.example.test   # what install.sh derives for proxy.example.test in zone example.test
[[ $MODE == cloudflare ]] && DOMAIN_NAME=proxy.example.test
CF_MOCK=http://127.0.0.1:8787

pass=0 fail=0
check() { # description, command...
  local d=$1; shift
  if "$@" >/tmp/vpsproxy-check.log 2>&1; then
    echo "  PASS  $d"; pass=$((pass + 1))
  else
    echo "  FAIL  $d"; sed 's/^/        /' /tmp/vpsproxy-check.log | tail -n 15; fail=$((fail + 1))
  fi
}
cleanup() {
  docker rm -f "$VPS" "$CLI" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap '[[ ${KEEP:-0} == 1 ]] || cleanup' EXIT   # KEEP=1 leaves the containers for debugging
cleanup

echo "== build images ($BASE)"
docker build -q -t "vpsproxy-vps:${BASE//[:\/]/-}" --build-arg "BASE=$BASE" -f "$HERE/Dockerfile.vps" "$HERE" >/dev/null
docker build -q -t vpsproxy-client -f "$HERE/Dockerfile.client" "$HERE" >/dev/null
docker network create "$NET" >/dev/null

echo "== start VPS container"
docker run -d --name "$VPS" --hostname vps --privileged --cgroupns=host \
  -v /sys/fs/cgroup:/sys/fs/cgroup:rw --network "$NET" -v "$ROOT":/src:ro \
  "vpsproxy-vps:${BASE//[:\/]/-}" >/dev/null
for _ in $(seq 1 30); do
  state=$(docker exec "$VPS" systemctl is-system-running 2>/dev/null || true)
  [[ $state == running || $state == degraded ]] && break
  sleep 1
done
IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$VPS")
echo "   VPS IP: $IP"

env_args=(-e NONINTERACTIVE=1 -e TEST_SELF_SIGNED=1 -e "SERVER_IP=$IP" -e "RU_TRAFFIC=$RU" -e FIRST_USER=alice)
cf_env=(-e "CF_API_BASE=$CF_MOCK/client/v4")
case $MODE in
  domain)
    docker exec "$VPS" sh -c "echo '$IP $DOMAIN_NAME' >> /etc/hosts"
    env_args+=(-e "DOMAIN=$DOMAIN_NAME"); HOST=$DOMAIN_NAME ;;
  cloudflare)
    docker cp "$HERE/cf-mock.py" "$VPS":/cf-mock.py >/dev/null
    docker exec -d "$VPS" python3 /cf-mock.py 8787 example.test
    sleep 1
    env_args+=(-e "DOMAIN=$DOMAIN_NAME" -e CF_TOKEN=testtoken "${cf_env[@]}"); HOST=$DOMAIN_NAME ;;
  *) echo "unknown mode $MODE"; exit 2 ;;
esac

if [[ $MODE == cloudflare ]]; then
  echo "== install.sh while the zone is still pending (must stop and show the NS servers)"
  set +e
  pending_out=$(docker exec "${env_args[@]}" "$VPS" bash /src/install.sh 2>&1); pending_rc=$?
  set -e
  check "pending zone stops the install" test "$pending_rc" -ne 0
  check "pending zone message lists Cloudflare NS" grep -q 'anna.ns.cloudflare.com' <<<"$pending_out"
  check "pending zone is not remembered in state" bash -c "! docker exec $VPS test -f /etc/vps-proxy/state.env"
  check "wrong token is refused clearly" bash -c "docker exec -e NONINTERACTIVE=1 -e TEST_SELF_SIGNED=1 -e SERVER_IP=$IP -e RU_TRAFFIC=block -e DOMAIN=$DOMAIN_NAME -e CF_TOKEN=bad ${cf_env[*]} $VPS bash /src/install.sh 2>&1 | grep -q 'Токен не видит зону'"
  docker exec "$VPS" curl -fsS -X POST -d '{"status":"active"}' "$CF_MOCK/__status" >/dev/null
fi

echo "== install.sh refuses to run without a domain"
base_env=(-e NONINTERACTIVE=1 -e TEST_SELF_SIGNED=1 -e "SERVER_IP=$IP" -e RU_TRAFFIC=block)
check "no domain: refused with a pointer to a free subdomain" bash -c "docker exec ${base_env[*]} -e DOMAIN= $VPS bash /src/install.sh 2>&1 | grep -q 'DuckDNS'"
check "IP instead of a domain: refused" bash -c "docker exec ${base_env[*]} -e DOMAIN=$IP $VPS bash /src/install.sh 2>&1 | grep -q 'Нужен домен, а не IP'"

echo "== run install.sh (mode $MODE)"
docker exec "${env_args[@]}" "$VPS" bash /src/install.sh | tail -n 25

echo "== start client"
docker run -d --init --name "$CLI" --network "$NET" --add-host "$DOMAIN_NAME:$IP" --add-host "$CDN_NAME:$IP" \
  vpsproxy-client sleep infinity >/dev/null
docker cp "$HERE/link2client.sh" "$CLI":/link2client.sh >/dev/null
docker exec "$VPS" cat /etc/vps-proxy/cert/fullchain.pem | docker exec -i "$CLI" sh -c 'cat > /ca.pem'

start_client() { # user [link-number: 1 = direct, 2 = CDN] [connect-to address]
  local link; link=$(docker exec "$VPS" proxyctl link "$1" --no-qr | sed -n "${2:-1}p")
  [[ -n $link ]] || { echo "no link #${2:-1} for $1"; return 1; }
  start_link "$link" "${3:-}"
}
start_link() { # vless-link [connect-to address]
  local link=$1
  docker exec "$CLI" sh -c "pkill -x xray; while pgrep -x xray >/dev/null; do sleep 0.2; done
    /link2client.sh '$link' '${2:-}' /ca.pem > /c.json && (xray run -c /c.json > /xray.log 2>&1 &)"
  # Make sure *this* client owns the SOCKS port, not a leftover one.
  for _ in $(seq 1 25); do
    docker exec "$CLI" bash -c '</dev/tcp/127.0.0.1/1080' 2>/dev/null && return 0
    sleep 0.2
  done
  echo "client for $1 did not start:"; docker exec "$CLI" cat /xray.log; return 1
}
# Run a pipeline inside a container: the test host needs nothing but Docker.
in_cli() { docker exec "$CLI" sh -c "$1"; }
in_vps() { docker exec "$VPS" sh -c "$1"; }
through_tunnel() { docker exec "$CLI" curl -fsS --max-time 20 -x socks5h://127.0.0.1:1080 "$@"; }

echo "== checks"
LINK=$(docker exec "$VPS" proxyctl link alice --no-qr | sed -n 1p)
echo "   link: ${LINK:0:60}…"
check "link has xhttp + tls + secret path" bash -c "[[ '$LINK' == vless://*'@$HOST:443?'*type=xhttp* && '$LINK' == *security=tls* && '$LINK' == *path=%2Fapi%2F* ]]"
check "decoy website answers 200 over valid TLS" docker exec "$CLI" sh -c "curl -fsS --cacert /ca.pem https://$HOST/ | grep -q '&copy;'"
check "foreign SNI gets no page" bash -c "! docker exec $CLI curl -sk --max-time 5 --resolve other.example:443:$IP https://other.example/"
check "bare IP without SNI is rejected" bash -c "! docker exec $CLI curl -sk --max-time 5 https://$IP/"
SUB=$(docker exec "$VPS" proxyctl link alice --sub)
check "subscription URL serves alice's profiles" bash -c "docker exec $CLI curl -fsS --cacert /ca.pem '$SUB' | base64 -d | grep -q '^vless://'"
check "Happ gets routing with the subscription (Russia direct)" in_cli "curl -fsSI -A 'Happ/3.10.0/Android' --cacert /ca.pem '$SUB' | tr -d '\r' | sed -n 's|^routing: happ://routing/onadd/||Ip' | base64 -d | jq -e '.DirectSites | index(\"geosite:category-ru\")'"
check "v2RayTun gets its own routing format" in_cli "curl -fsSI -A 'v2raytun/android' --cacert /ca.pem '$SUB' | tr -d '\r' | sed -n 's|^routing: ||Ip' | base64 -d | jq -e '.rules | length > 0'"
check "other apps get no routing header" bash -c "! docker exec $CLI curl -fsSI -A 'v2rayNG/1.9' --cacert /ca.pem '$SUB' | grep -qi '^routing:'"
check "subscription has a title for the app" bash -c "docker exec $CLI curl -fsSI --cacert /ca.pem '$SUB' | grep -qi '^profile-title: base64:'"
check "unknown subscription id is a 404" bash -c "[[ \$(docker exec $CLI curl -s -o /dev/null -w '%{http_code}' --cacert /ca.pem '${SUB%/*}/0000') == 404 ]]"
check "random path is a plain 404" bash -c "[[ \$(docker exec $CLI curl -s -o /dev/null -w '%{http_code}' --cacert /ca.pem https://$HOST/api/nope) == 404 ]]"

start_client alice
check "tunnel works for alice (HTTPS site)" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
check "tunnel works for alice (plain HTTP)" through_tunnel -o /dev/null http://example.com/
check "private IPs are blocked through tunnel" bash -c "! docker exec $CLI curl -fsS --max-time 8 -x socks5h://127.0.0.1:1080 http://$IP/"

docker exec "$VPS" proxyctl add bob >/dev/null
check "proxyctl list shows alice and bob" bash -c "[[ \$(docker exec $VPS proxyctl list | tr '\n' ' ') == 'alice bob ' ]]"
check "duplicate user is refused" bash -c "! docker exec $VPS proxyctl add bob"
check "bad user name is refused" bash -c "! docker exec $VPS proxyctl add 'b a d'"
start_client bob
check "tunnel works for bob" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
BOB_SUB=$(docker exec "$VPS" proxyctl link bob --sub)
docker exec "$VPS" proxyctl del bob >/dev/null
sleep 1
check "deleted user's subscription is gone" bash -c "[[ \$(docker exec $CLI curl -s -o /dev/null -w '%{http_code}' --cacert /ca.pem '$BOB_SUB') == 404 ]]"
check "deleted user bob is cut off" bash -c "! docker exec $CLI curl -fsS --max-time 8 -x socks5h://127.0.0.1:1080 https://www.cloudflare.com/cdn-cgi/trace"

echo "== re-run install.sh (must keep address, path and users)"
docker exec "${env_args[@]}" "$VPS" bash /src/install.sh >/dev/null
LINK2=$(docker exec "$VPS" proxyctl link alice --no-qr | sed -n 1p)
check "alice's link is unchanged after re-run" bash -c "[[ '$LINK' == '$LINK2' ]]"
start_client alice
check "tunnel still works after re-run" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
check "proxyctl status reports xray and nginx" bash -c "docker exec $VPS proxyctl status | grep -q 'xray работает'"
check "nginx config passes nginx -t" docker exec "$VPS" nginx -t
if [[ $MODE == cloudflare ]]; then
  recs() { in_vps "curl -fsS $CF_MOCK/__records | jq -r '[.result[] | select(.type==\"A\") | \"\\(.name) \\(.content) \\(.proxied)\"] | sort | join(\",\")'"; }
  check "two A records: direct (grey) + CDN (orange), no duplicates after re-run" \
    bash -c "[[ '$(recs)' == '$CDN_NAME $IP true,$DOMAIN_NAME $IP false' ]]"
  check "Cloudflare SSL mode set to Full (strict)" in_vps "curl -fsS $CF_MOCK/__settings | jq -e '.result.ssl == \"strict\"'"
  check "proxyctl gives a second, CDN link" bash -c "docker exec $VPS proxyctl link alice --no-qr | sed -n 2p | grep -q '@$CDN_NAME:443?.*mode=packet-up'"
  check "subscription holds both profiles" bash -c "[[ \$(docker exec $CLI curl -fsS --cacert /ca.pem '$SUB' | base64 -d | grep -c '^vless://') == 2 ]]"
  check "subscription is served from the CDN name" bash -c "[[ '$SUB' == https://$CDN_NAME/* ]]"
  # A stand-in for Cloudflare inside the client container: it accepts the client over HTTP/2 on
  # 127.0.0.1:443 and talks to the origin over HTTP/1.1 + TLS with the CDN name, like Cloudflare does.
  docker exec "$VPS" cat /etc/vps-proxy/cert/key.pem | docker exec -i "$CLI" sh -c 'cat > /fakecf.key'
  docker exec -i "$CLI" sh -c 'cat > /etc/nginx/nginx.conf' <<EOF
events {}
http {
  upstream origin { server $IP:443; keepalive 16; }
  server {
    listen 127.0.0.1:443 ssl http2;
    ssl_certificate /ca.pem; ssl_certificate_key /fakecf.key;
    location / {
      proxy_pass https://origin;
      proxy_http_version 1.1;
      proxy_set_header Host $CDN_NAME;
      proxy_set_header Connection "";
      proxy_ssl_server_name on;
      proxy_ssl_name $CDN_NAME;
      proxy_buffering off;
      proxy_request_buffering off;
      proxy_read_timeout 100s;
      client_max_body_size 0;
    }
  }
}
EOF
  docker exec "$CLI" nginx
  start_client alice 2 127.0.0.1
  check "CDN profile works through a Cloudflare-like HTTP/1.1 hop" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
  start_client alice 2
  check "CDN profile also works straight to the server (HTTP/2)" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace

  echo "== CDN_ENCRYPTION=yes on the existing install"
  XCFG=/usr/local/etc/xray/config.json
  links() { docker exec "$VPS" proxyctl link "$1" --no-qr; }
  OLD_CDN_LINK=$(links alice | sed -n 2p)
  docker exec "${env_args[@]}" -e CDN_ENCRYPTION=yes "$VPS" bash /src/install.sh >/dev/null
  ENC_LINK=$(links alice | sed -n 2p)
  check "CDN_ENCRYPTION=yes re-run keeps the direct link" bash -c "[[ '$(links alice | sed -n 1p)' == '$LINK' ]]"
  check "CDN link carries encryption" bash -c "[[ '$ENC_LINK' == *encryption=mlkem768x25519plus.random.* ]]"
  check "two inbounds with the same users" in_vps "jq -e '[.inbounds[] | select(.tag==\"xhttp-in\" or .tag==\"xhttp-cdn-in\") | [.settings.clients[].id]] | length == 2 and .[0] == .[1]' $XCFG"
  check "encrypted inbound requires the key" in_vps "jq -e '.inbounds[] | select(.tag==\"xhttp-cdn-in\") | .settings.decryption | startswith(\"mlkem768x25519plus.random.\")' $XCFG"
  start_client alice 2 127.0.0.1
  check "encrypted CDN profile works through a Cloudflare-like HTTP/1.1 hop" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
  NOKEY_LINK=$(sed -E 's/encryption=[^&]*&//' <<<"$ENC_LINK")
  check "test link without the key really has no key" bash -c "[[ '$NOKEY_LINK' != *encryption=* ]]"
  start_link "$NOKEY_LINK" 127.0.0.1
  check "CDN path refuses a client without the key" bash -c "! docker exec $CLI curl -fsS --max-time 8 -x socks5h://127.0.0.1:1080 https://www.cloudflare.com/cdn-cgi/trace"
  start_link "$OLD_CDN_LINK" 127.0.0.1
  check "old unencrypted CDN link no longer works through the CDN name" bash -c "! docker exec $CLI curl -fsS --max-time 8 -x socks5h://127.0.0.1:1080 https://www.cloudflare.com/cdn-cgi/trace"

  docker exec "${env_args[@]}" "$VPS" bash /src/install.sh >/dev/null
  check "re-run without the variable keeps encryption and the same CDN link" bash -c "[[ '$(links alice | sed -n 2p)' == '$ENC_LINK' ]]"
  docker exec "$VPS" proxyctl add carol >/dev/null
  start_client carol 2 127.0.0.1
  check "new user works on the encrypted CDN profile" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
  docker exec "$VPS" proxyctl del carol >/dev/null
  check "proxyctl del removes the user from both inbounds" in_vps "! grep -q carol $XCFG"

  echo "== CDN_ENCRYPTION=no turns it off"
  docker exec "${env_args[@]}" -e CDN_ENCRYPTION=no "$VPS" bash /src/install.sh >/dev/null
  check "CDN_ENCRYPTION=no: one inbound again" in_vps "jq -e '[.inbounds[] | select(.tag==\"xhttp-cdn-in\")] | length == 0' $XCFG"
  check "CDN_ENCRYPTION=no: CDN link without encryption" bash -c "links() { docker exec $VPS proxyctl link \$1 --no-qr; }; links alice | sed -n 2p | grep -q 'encryption=none'"
  start_client alice 2 127.0.0.1
  check "CDN profile works again without encryption" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
fi
if [[ $MODE == domain ]]; then
  enc_out=$(docker exec "${env_args[@]}" -e CDN_ENCRYPTION=yes "$VPS" bash /src/install.sh 2>&1)
  check "CDN_ENCRYPTION=yes without Cloudflare is skipped with a warning" grep -q 'CDN_ENCRYPTION=yes' <<<"$enc_out"
  check "CDN_ENCRYPTION=yes without Cloudflare adds no inbound" in_vps "jq -e '[.inbounds[] | select(.tag==\"xhttp-cdn-in\")] | length == 0' /usr/local/etc/xray/config.json"
  start_client alice
  check "direct profile still works after that" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
fi
case $RU in
  warp)
    check "WARP egress answers" docker exec "$VPS" sh -c "curl -fsS --max-time 10 -x socks5h://127.0.0.1:40000 https://www.cloudflare.com/cdn-cgi/trace | grep -q warp=on"
    check ".ru site through the tunnel works (via WARP)" through_tunnel -o /dev/null https://ya.ru/ ;;
  block)
    check ".ru site through the tunnel is blocked" bash -c "! docker exec $CLI curl -fsS --max-time 8 -x socks5h://127.0.0.1:1080 -o /dev/null https://ya.ru/"
    check "non-Russian site still works" through_tunnel -o /dev/null https://www.cloudflare.com/cdn-cgi/trace ;;
esac

echo
echo "== $pass passed, $fail failed"
[[ $fail == 0 ]]
