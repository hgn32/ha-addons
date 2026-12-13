#!/usr/bin/env bash
# nginx-gateway のイメージを、本番と同じ置き場所・同じ起動方法で動かして確かめる。
#   使い方: nginx_smoke_test.sh <イメージ> <期待する nginx の版>
#
# 設定は nginx-gateway/sample/ をそのまま /share/nginx に置き、本番と同じく
# /etc/nginx/nginx.conf -> /share/nginx/nginx.conf のリンクを張って `nginx -g 'daemon off;'` で起動する
# （run.sh の最後と同じ）。sample から変えるのは、つながる先が無い proxy_pass の宛先を
# コンテナ内の代役サーバーに向けることと、海外 IP からの接続を再現するために
# homeassistant.conf に realip の2行を足すことだけ。
# GeoIP DB は MaxMind の公式テスト DB（2.125.160.216 = GB）を本番と同じパスに置く。
# 443/8883/51820 を使うので、それらが空いているホストで実行すること。
set -euo pipefail

IMAGE=${1:?image}
VERSION=${2:?nginx version}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d)
NAME=nginx-smoke-$$
GEOIP_TEST_DB=https://raw.githubusercontent.com/maxmind/MaxMind-DB/main/test-data/GeoIP2-Country-Test.mmdb
FOREIGN_IP=2.125.160.216

fail() { echo "::error::smoke test: $*" >&2; docker logs "${NAME}" 2>&1 | tail -50 >&2 || true; exit 1; }
cleanup() { docker rm -f "${NAME}" >/dev/null 2>&1 || true; rm -rf "${WORK}"; }
trap cleanup EXIT
pass() { echo "ok: $*"; }

# --- 設定（sample）
cp -r "${ROOT}/nginx-gateway/sample" "${WORK}/share"
sed -i 's#http://192.168.1.100:8123#http://127.0.0.1:18123#' "${WORK}/share/http/homeassistant.conf"
sed -i 's#http://192.168.1.100:8080/#http://127.0.0.1:18080/#' "${WORK}/share/http/myservice.conf"
sed -i 's#a0d7b954-emqx:1883#127.0.0.1:11883#' "${WORK}/share/stream/mqtt.conf"
sed -i 's#ddad7758-wireguard-ui:51821#127.0.0.1:51821#' "${WORK}/share/stream/wireguard.conf"
sed -i 's#server_name example.com;#&\n    set_real_ip_from 127.0.0.1;\n    real_ip_header X-Forwarded-For;#' \
  "${WORK}/share/http/homeassistant.conf"
cat > "${WORK}/share/http/zz-smoke-upstream.conf" <<'EOF'
server { listen 127.0.0.1:18123; return 200 "ha-ok\n"; }
server { listen 127.0.0.1:18080; return 200 "svc-ok\n"; }
EOF
cat > "${WORK}/share/stream/zz-smoke-upstream.conf" <<'EOF'
server { listen 127.0.0.1:11883; return "mqtt-ok\n"; }
EOF
grep -q 'set_real_ip_from' "${WORK}/share/http/homeassistant.conf" || fail "failed to patch homeassistant.conf"

# --- 証明書と GeoIP DB
mkdir -p "${WORK}/ssl" "${WORK}/geoip"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=example.com \
  -addext 'subjectAltName=DNS:example.com,DNS:myservice.example.com' \
  -keyout "${WORK}/ssl/privkey.pem" -out "${WORK}/ssl/fullchain.pem" 2>/dev/null
curl -fsSL -o "${WORK}/geoip/GeoLite2-Country.mmdb" "${GEOIP_TEST_DB}"
chmod -R a+rX "${WORK}"

# --- 版とモジュール
docker run --rm --entrypoint nginx "${IMAGE}" -V 2>&1 | tee "${WORK}/V.txt"
grep -q "nginx version: nginx/${VERSION}\$" "${WORK}/V.txt" || fail "nginx -V is not ${VERSION}"
pass "nginx -V = ${VERSION}"

# --- 本番と同じ起動
docker run -d --name "${NAME}" --network host \
  -v "${WORK}/share:/share/nginx:ro" -v "${WORK}/ssl:/ssl:ro" -v "${WORK}/geoip:/var/lib/geoip:ro" \
  --entrypoint /bin/sh "${IMAGE}" \
  -c "ln -sf /share/nginx/nginx.conf /etc/nginx/nginx.conf && nginx -t && exec nginx -g 'daemon off;'" >/dev/null
for _ in $(seq 30); do
  curl -sk --noproxy "*" -o /dev/null --resolve example.com:443:127.0.0.1 https://example.com/ && break
  [[ "$(docker inspect -f '{{.State.Running}}' "${NAME}")" == true ]] || fail "nginx exited"
  sleep 1
done
docker logs "${NAME}" 2>&1 | grep -q 'test is successful' || fail "nginx -t did not succeed"
pass "nginx -t with sample config"

req() {  # host [追加の curl 引数...] -> "<HTTP版> <コード> <本文>"
  local host=$1; shift
  curl -sk --noproxy "*" --http2 --max-time 10 --resolve "${host}:443:127.0.0.1" \
    -w ' %{http_version} %{http_code}' "$@" "https://${host}/" || true
}

r=$(req example.com); [[ "${r}" == "ha-ok"$'\n'" 2 200" ]] || fail "example.com: '${r}'"
pass "HTTP/2 + TLS -> proxy to HA (local client)"

r=$(req example.com -H "X-Forwarded-For: ${FOREIGN_IP}" -o /dev/null)
[[ "${r}" == " 2 403" ]] || fail "foreign client: '${r}'"
pass "GeoIP2: ${FOREIGN_IP} (GB) -> 403"

r=$(req myservice.example.com); [[ "${r}" == "svc-ok"$'\n'" 2 200" ]] || fail "myservice: '${r}'"
pass "second vhost"

r=$(req unknown.example.com -o /dev/null); [[ "${r}" == *" 000" ]] || fail "default server: '${r}'"
pass "unknown host -> connection closed (444)"

r=$(timeout 10 openssl s_client -connect 127.0.0.1:8883 -servername example.com -quiet </dev/null 2>/dev/null || true)
[[ "${r}" == "mqtt-ok" ]] || fail "stream 8883: '${r}'"
pass "stream TLS + njs js_preread (local client allowed) -> upstream"

docker logs "${NAME}" 2>&1 | grep -E '\[(emerg|alert|crit)\]' && fail "nginx logged emerg/alert/crit"
[[ "$(docker inspect -f '{{.State.Running}}' "${NAME}")" == true ]] || fail "nginx is not running"
pass "nginx still running, no emerg/alert/crit"
echo "smoke test passed for ${IMAGE} (nginx ${VERSION})"
