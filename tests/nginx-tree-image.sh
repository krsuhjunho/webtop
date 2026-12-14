#!/usr/bin/env bash
# If :nginx was published from an older deploy/nginx tree, update builds locally.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) fail "unsupported arch $(uname -m)" ;;
esac

mkdir -p "$tmp/bin" "$tmp/repo/deploy/nginx" "$tmp/repo/scripts"
cp "$ROOT/webtop.sh" "$tmp/repo/webtop.sh"
cp "$ROOT/deploy/docker-compose.yml" "$tmp/repo/deploy/docker-compose.yml"
cp "$ROOT/deploy/compose.nginx-build.yml" "$tmp/repo/deploy/compose.nginx-build.yml"
printf 'FROM alpine:latest\n' >"$tmp/repo/deploy/nginx/Dockerfile"
chmod 755 "$tmp/repo/webtop.sh"
git -C "$tmp/repo" init -q -b main
git -C "$tmp/repo" config user.email test@example.com
git -C "$tmp/repo" config user.name test
git -C "$tmp/repo" add webtop.sh deploy
git -C "$tmp/repo" commit -q -m base
tree=$(git -C "$tmp/repo" rev-parse "HEAD:deploy/nginx")
cat >"$tmp/repo/deploy/.env" <<'EOF'
WEBTOP_VARIANT=selkies
IMAGE_TAG=latest
PUID=1000
PGID=1000
MAXMIND_ACCOUNT_ID=1
MAXMIND_LICENSE_KEY=dummy
CERTADMIN_PROXY_SECRET=0123456789abcdef0123456789abcdef
EOF

cat >"$tmp/bin/docker" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${DOCKER_LOG:?}"
mode=${DOCKER_MODE:-stale}
args="$*"
if [[ "$args" == *"compose"* && "$args" == *"up"* ]]; then
  printf '%s\n' "$*" >> "${COMPOSE_LOG:?}"
  exit 0
fi
if [[ "$args" == *"io.webtop.nginx.source"* ]]; then
  if [[ "$mode" == "match" ]]; then
    printf '%s\n' "${NGINX_TREE:?}"
  else
    printf '%s\n' 'oldtree'
  fi
  exit 0
fi
if [[ "$args" == *":nginx"* && "$args" == *".Id"* ]]; then
  printf 'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n'
  exit 0
fi
if [[ "$args" == *"inspect webtop-nginx"* && "$args" == *".Image"* ]]; then
  printf 'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n'
  exit 0
fi
if [[ "$args" == *"image inspect"* && "$args" == *".Id"* ]]; then
  printf 'sha256:1111111111111111111111111111111111111111111111111111111111111111\n'
  exit 0
fi
if [[ "$args" == *"inspect webtop"* && "$args" == *".Image"* ]]; then
  printf 'sha256:1111111111111111111111111111111111111111111111111111111111111111\n'
  exit 0
fi
if [[ "$args" == *"image ls"* ]]; then
  exit 0
fi
exit 0
EOF
cat >"$tmp/bin/curl" <<EOF
#!/bin/bash
url=""
headers=0
for arg in "\$@"; do
  case "\$arg" in
    http*) url=\$arg ;;
    -D) headers=1 ;;
  esac
done
if [[ "\$url" == *"/token?"* ]]; then
  printf '%s\n' '{"token":"t"}'
  exit 0
fi
if [[ "\$url" == *"/tags/list"* ]]; then
  printf '%s\n' '{"tags":["latest","nginx"]}'
  exit 0
fi
if [[ "\$headers" -eq 1 ]]; then
  printf 'docker-content-digest: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
  exit 0
fi
case "\$url" in
  */manifests/latest)
    printf '%s\n' '{"manifests":[{"digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","platform":{"architecture":"${arch}","os":"linux"}}]}'
    ;;
  */manifests/sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
    printf '%s\n' '{"config":{"digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","size":1}}'
    ;;
  */manifests/nginx)
    printf '%s\n' '{"manifests":[{"digest":"sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","platform":{"architecture":"${arch}","os":"linux"}}]}'
    ;;
  */manifests/sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc)
    printf '%s\n' '{"config":{"digest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","size":1}}'
    ;;
  *) exit 1 ;;
esac
EOF
chmod 755 "$tmp/bin/docker" "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
export DOCKER_LOG="$tmp/docker.log"
export COMPOSE_LOG="$tmp/compose.log"
export NGINX_TREE="$tree"
export DOCKER_MODE=stale
export WEBTOP_NGINX_PUBLISH_TRIES=1
export WEBTOP_NGINX_PUBLISH_SLEEP=0
: >"$DOCKER_LOG"
: >"$COMPOSE_LOG"

"$tmp/repo/webtop.sh" update --yes >"$tmp/stale.out" 2>&1 || fail "stale nginx update failed: $(cat "$tmp/stale.out")"
grep -q 'compose.nginx-build.yml' "$COMPOSE_LOG" || fail "stale image was not built locally: $(cat "$COMPOSE_LOG")"
grep -q '이 서버에서 만듭니다' "$tmp/stale.out" || fail "stale update did not explain the local build"

export DOCKER_MODE=match
: >"$DOCKER_LOG"
: >"$COMPOSE_LOG"
"$tmp/repo/webtop.sh" update --yes >"$tmp/match.out" 2>&1 || fail "matching nginx update failed: $(cat "$tmp/match.out")"
if [[ -s "$COMPOSE_LOG" ]]; then
  fail "matching image still rebuilt nginx: $(cat "$COMPOSE_LOG")"
fi

grep -q 'logs_rotate_file "$dir/stream.log"' "$ROOT/webtop.sh" || fail "stream.log is not rotated with the nginx logs"

printf 'ok\n'
