#!/bin/sh
# Build is already done. Confirm geoip2 modules and our rendered nginx.conf.
# usage: nginx-config-check.sh <image>
set -eu

image=${1:?}
cd "$(dirname "$0")/.."
root=$(pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

docker run --rm --entrypoint sh "$image" -c 'cat /etc/alpine-release; nginx -v'
docker run --rm --entrypoint sh "$image" -c '
  test -s /usr/lib/nginx/modules/ngx_http_geoip2_module.so
  test -s /usr/lib/nginx/modules/ngx_stream_geoip2_module.so
  grep -q ngx_http_geoip2_module /etc/nginx/modules/*http_geoip2.conf
  grep -q ngx_stream_geoip2_module /etc/nginx/modules/*stream_geoip2.conf
  nginx -t
'

(cd "$root/tests/geo" && go run . "$tmp/GeoLite2-Country.mmdb")
CERT_DIR="$tmp/certs" "$root/scripts/gen-certs.sh" init >/dev/null
CERT_DIR="$tmp/certs" "$root/scripts/gen-certs.sh" server --cn ci.local --san DNS:ci.local >/dev/null

# entrypoint.sh renders nginx.conf, checks the database, and runs nginx -t
# before exec. A second nginx -t is the process exit code.
docker run --rm \
  -e CERTADMIN_PROXY_SECRET=0123456789abcdef0123456789abcdef \
  -e ALLOWED_COUNTRIES=KR,JP \
  -e WEBTOP_UPSTREAM=127.0.0.1:9 \
  -e FILEBROWSER_UPSTREAM=127.0.0.1:9 \
  -e NGINX_RESOLVER=127.0.0.1 \
  -e HTTPS_PORT=443 \
  -e GEOIP_WAIT_SECONDS=5 \
  -v "$tmp/GeoLite2-Country.mmdb:/usr/share/GeoIP/GeoLite2-Country.mmdb:ro" \
  -v "$tmp/certs/ca/ca.crt:/etc/nginx/mtls/ca/ca.crt:ro" \
  -v "$tmp/certs/server:/etc/nginx/mtls/server:ro" \
  -v "$tmp/certs/crl:/etc/nginx/mtls/crl:ro" \
  "$image" nginx -t
