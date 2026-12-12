#!/usr/bin/env bash
# Role and GeoIP behavior of the nginx mTLS edge. The image is already built.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
image=${1:?}
tmp=$(mktemp -d)
pass=0123456789abcdef
cleanup() {
  docker rm -f lr-nginx >/dev/null 2>&1 || true
  docker network rm lr-us lr-kr >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  docker logs lr-nginx 2>&1 | tail -n 40 >&2 || true
  docker exec lr-nginx tail -n 30 /var/log/nginx/stream.log >&2 || true
  docker exec lr-nginx tail -n 30 /var/log/nginx/error.log >&2 || true
  exit 1
}

docker image inspect "$image" >/dev/null

(cd "$ROOT/tests/geo" && GOTOOLCHAIN=auto go run . "$tmp/GeoLite2-Country.mmdb")
export CERT_DIR="$tmp/certs" P12_PASS="$pass"
"$ROOT/scripts/gen-certs.sh" init >/dev/null 2>&1
"$ROOT/scripts/gen-certs.sh" server --cn ci.local --san DNS:ci.local,IP:203.0.113.2,IP:192.0.2.2 >/dev/null 2>&1
for name in reader owner user dead listed; do
  role=()
  case "$name" in
    reader) role=(--logreader) ;;
    owner) role=(--admin) ;;
  esac
  "$ROOT/scripts/gen-certs.sh" client "$name" --keep "${role[@]}" --p12-pass "$pass" >/dev/null 2>&1
  openssl pkcs12 -in "$CERT_DIR/clients/${name}.p12" -nocerts -nodes -passin "pass:${pass}" \
    -out "$CERT_DIR/clients/${name}.key" >/dev/null
  chmod 644 "$CERT_DIR/clients/${name}.key"
done
"$ROOT/scripts/gen-certs.sh" revoke dead >/dev/null 2>&1

docker network rm lr-us lr-kr >/dev/null 2>&1 || true
docker network create --subnet 203.0.113.0/24 lr-us >/dev/null
docker network create --subnet 192.0.2.0/24 lr-kr >/dev/null
docker run -d --name lr-nginx --network lr-us --ip 203.0.113.2 \
  -e CERTADMIN_PROXY_SECRET=0123456789abcdef0123456789abcdef \
  -e ALLOWED_COUNTRIES=KR,JP \
  -e LOGREADER_CNS=listed \
  -e WEBTOP_UPSTREAM=127.0.0.1:9 \
  -e FILEBROWSER_UPSTREAM=127.0.0.1:9 \
  -e NGINX_RESOLVER=127.0.0.11 \
  -e GEOIP_WAIT_SECONDS=15 \
  -v "$tmp/GeoLite2-Country.mmdb:/usr/share/GeoIP/GeoLite2-Country.mmdb:ro" \
  -v "$CERT_DIR/ca/ca.crt:/etc/nginx/mtls/ca/ca.crt:ro" \
  -v "$CERT_DIR/server:/etc/nginx/mtls/server:ro" \
  -v "$CERT_DIR/crl:/etc/nginx/mtls/crl:ro" \
  "$image" >/dev/null
docker network connect --ip 192.0.2.2 lr-kr lr-nginx
ready=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  if docker logs lr-nginx 2>&1 | grep -q 'geoip fail-closed'; then
    ready=1
    break
  fi
  sleep 0.4
done
[[ "$ready" -eq 1 ]] || fail "nginx did not finish entrypoint"
docker inspect -f '{{.State.Running}}' lr-nginx | grep -qx true || fail "nginx exited"

# Host packets into a docker bridge use that bridge gateway as the source.
# 203.0.113.1 is outside KR/JP. 192.0.2.1 is KR in the test database.
code() {
  local ip=$1 cert=$2 path=$3 method=${4:-GET}
  local args=(-sS -o /dev/null -w '%{http_code}' --max-time 15 --cacert "$CERT_DIR/ca/ca.crt" -X "$method")
  if [[ -n "$cert" ]]; then
    args+=(--cert "$CERT_DIR/clients/${cert}.crt" --key "$CERT_DIR/clients/${cert}.key")
  fi
  curl "${args[@]}" "https://${ip}${path}" || true
}

[[ "$(code 203.0.113.2 reader /api/health)" == "502" ]] || fail "US logreader /api/health was not proxied"
[[ "$(code 203.0.113.2 reader '/api/logs?source=nginx')" == "502" ]] || fail "US logreader /api/logs was not proxied"
[[ "$(code 203.0.113.2 reader /)" == "403" ]] || fail "US logreader reached /"
[[ "$(code 203.0.113.2 reader /admin/)" == "403" ]] || fail "US logreader reached /admin/"
[[ "$(code 203.0.113.2 reader /enroll/)" == "403" ]] || fail "US logreader reached /enroll/"
[[ "$(code 203.0.113.2 reader /fi/)" == "403" ]] || fail "US logreader reached /fi/"
[[ "$(code 203.0.113.2 reader /websockify)" == "403" ]] || fail "US logreader reached /websockify"
[[ "$(code 203.0.113.2 user /api/health)" == "403" ]] || fail "US normal cert read the API"
[[ "$(code 203.0.113.2 owner /api/health)" == "502" ]] || fail "US admin could not read the API"
[[ "$(code 203.0.113.2 owner /)" == "403" ]] || fail "US admin reached the desktop"
[[ "$(code 203.0.113.2 listed /api/health)" == "502" ]] || fail "LOGREADER_CNS was not allowed"
[[ "$(code 203.0.113.2 listed /)" == "403" ]] || fail "LOGREADER_CNS reached /"
missing=$(code 203.0.113.2 '' /api/health)
[[ "$missing" == "400" || "$missing" == "403" || "$missing" == "000" ]] || fail "missing cert was not rejected ($missing)"
revoked=$(code 203.0.113.2 dead /api/health)
[[ "$revoked" == "400" || "$revoked" == "403" || "$revoked" == "000" ]] || fail "revoked cert was not rejected ($revoked)"
[[ "$revoked" != "502" && "$missing" != "502" ]] || fail "unauthenticated API was proxied"
# 502 means nginx proxied to certadmin. 403 means nginx refused before that.
enroll=$(code 203.0.113.2 '' /enroll/)
[[ "$enroll" == "502" ]] || fail "foreign enroll download was geo-blocked ($enroll)"
[[ "$(code 203.0.113.2 '' /)" == "403" ]] || fail "foreign desktop opened without a cert"
[[ "$(code 203.0.113.2 reader /enroll/)" == "403" ]] || fail "logreader opened enroll"
[[ "$(code 203.0.113.2 owner /admin/dl/missing)" == "502" ]] || fail "admin download was geo-blocked"
[[ "$(code 203.0.113.2 reader /admin/dl/missing)" == "403" ]] || fail "logreader used the admin download"
[[ "$(code 203.0.113.2 user /admin/dl/missing)" == "403" ]] || fail "normal cert used the admin download"
[[ "$(code 203.0.113.2 reader /api/health POST)" == "403" ]] || fail "POST was allowed"
[[ "$(code 192.0.2.2 user /)" == "502" ]] || fail "KR client did not reach the desktop upstream"
[[ "$(code 192.0.2.2 reader /)" == "403" ]] || fail "KR logreader reached /"
[[ "$(code 192.0.2.2 reader /api/health)" == "502" ]] || fail "KR logreader could not read the API"
[[ "$(code 192.0.2.2 '' /)" == "403" ]] || fail "KR request without a cert was not refused"

printf 'ok\n'
