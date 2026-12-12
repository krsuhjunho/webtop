#!/usr/bin/env bash
# Nginx publish decision, update check, and the published image tag.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

decide() {
  set +e
  sh "$ROOT/scripts/nginx-publish-decide.sh" "$@"
  local rc=$?
  set -e
  printf '%s' "$rc"
}

[[ "$(decide push same same)" == "0" ]] || fail "push should publish"
[[ "$(decide workflow_dispatch same same)" == "0" ]] || fail "manual run should publish"
[[ "$(decide schedule same same)" == "2" ]] || fail "unchanged schedule should skip"
[[ "$(decide schedule left right)" == "0" ]] || fail "changed schedule should publish"
[[ "$(decide schedule "" "")" == "0" ]] || fail "empty fingerprint should publish"

# shellcheck disable=SC2016 # The compose file keeps this default expression.
grep -q 'image: ghcr.io/krsuhjunho/webtop:${NGINX_IMAGE_TAG:-nginx}' "$ROOT/deploy/docker-compose.yml" \
  || fail "compose nginx image is not the GHCR tag"
grep -q 'build: ./nginx' "$ROOT/deploy/compose.nginx-build.yml" \
  || fail "local nginx build file missing"
if grep -n 'build: ./nginx' "$ROOT/deploy/docker-compose.yml"; then
  fail "default compose still builds nginx"
fi
grep -q 'ghcr.io/krsuhjunho/webtop:nginx' "$ROOT/.github/workflows/nginx.yml" \
  || fail "workflow does not publish the nginx tag"
grep -q 'cron: "30 4 \* \* \*"' "$ROOT/.github/workflows/nginx.yml" \
  || fail "workflow is not daily"
grep -q 'linux/arm64' "$ROOT/.github/workflows/nginx.yml" || fail "workflow missed arm64"
grep -q 'pull_request' "$ROOT/.github/workflows/nginx.yml" || fail "workflow missed pull requests"
grep -q 'FROM alpine:latest' "$ROOT/deploy/nginx/Dockerfile" || fail "nginx base is not alpine:latest"
grep -q 'alpine:latest' "$ROOT/.github/workflows/nginx.yml" || fail "workflow does not pull alpine:latest"
if grep -R -n 'alpine:3.22' "$ROOT/deploy/nginx" "$ROOT/.github/workflows/nginx.yml" "$ROOT/README.md"; then
  fail "alpine:3.22 is still referenced"
fi
grep -q 'nginx-config-check.sh' "$ROOT/.github/workflows/nginx.yml" || fail "workflow does not check our nginx config"

case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) fail "unsupported arch $(uname -m)" ;;
esac

mkdir -p "$tmp/bin" "$tmp/repo/deploy"
cat >"$tmp/bin/docker" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${DOCKER_LOG:?}"
mode=${DOCKER_MODE:-current}
args="$*"
if [[ "$args" == *"image inspect"* && "$args" == *":nginx"* && "$args" == *".Id"* ]]; then
  if [[ "$mode" == "absent" ]]; then
    exit 1
  fi
  if [[ "$mode" == "behind" ]]; then
    printf 'sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\n'
  else
    printf 'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n'
  fi
  exit 0
fi
if [[ "$args" == *"image inspect"* && "$args" == *":nginx"* ]]; then
  [[ "$mode" == "absent" ]] && exit 1
  exit 0
fi
if [[ "$args" == *"inspect webtop-nginx"* && "$args" == *".Image"* ]]; then
  [[ "$mode" == "absent" ]] && exit 1
  if [[ "$mode" == "behind" ]]; then
    printf 'sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\n'
  else
    printf 'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n'
  fi
  exit 0
fi
if [[ "$args" == *"inspect webtop-nginx"* ]]; then
  [[ "$mode" == "absent" ]] && exit 1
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
if [[ "$args" == *"State.Running"* ]]; then
  printf 'true\n'
  exit 0
fi
if [[ "$args" == *".Image"* ]]; then
  printf 'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n'
  exit 0
fi
exit 0
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${CURL_LOG:?}"
url=""
headers=0
for arg in "$@"; do
  case "$arg" in
    http*) url=$arg ;;
    -D) headers=1 ;;
  esac
done
if [[ "$url" == *"/token?"* ]]; then
  printf '%s\n' '{"token":"t"}'
  exit 0
fi
if [[ "$url" == *"/tags/list"* ]]; then
  printf '%s\n' '{"tags":["latest","nginx"]}'
  exit 0
fi
if [[ "$headers" -eq 1 ]]; then
  case "$url" in
    */manifests/latest) printf 'docker-content-digest: sha256:indexdesk\n'; exit 0 ;;
    */manifests/nginx)
      [[ "${NGINX_MANIFEST:-ok}" == "missing" ]] && exit 1
      printf 'docker-content-digest: sha256:indexnginx\n'
      exit 0
      ;;
    *) printf 'docker-content-digest: sha256:archdigest\n'; exit 0 ;;
  esac
fi
case "$url" in
  */manifests/latest)
    printf '%s\n' "{\"manifests\":[{\"digest\":\"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"platform\":{\"architecture\":\"${arch}\",\"os\":\"linux\"}}]}"
    ;;
  */manifests/sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
    printf '%s\n' '{"config":{"digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","size":1}}'
    ;;
  */manifests/nginx)
    [[ "${NGINX_MANIFEST:-ok}" == "missing" ]] && exit 1
    printf '%s\n' "{\"manifests\":[{\"digest\":\"sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\",\"platform\":{\"architecture\":\"${arch}\",\"os\":\"linux\"}}]}"
    ;;
  */manifests/sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc)
    printf '%s\n' '{"config":{"digest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","size":1}}'
    ;;
  *) exit 1 ;;
esac
EOF
chmod 755 "$tmp/bin/docker" "$tmp/bin/curl"
# The curl stub is not bash-exported with the host arch unless it is written in.
sed -i "s/\${arch}/${arch}/g" "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
export DOCKER_LOG="$tmp/docker.log"
export CURL_LOG="$tmp/curl.log"
: >"$DOCKER_LOG"
: >"$CURL_LOG"

cp "$ROOT/webtop.sh" "$tmp/repo/webtop.sh"
chmod 755 "$tmp/repo/webtop.sh"
cat >"$tmp/repo/deploy/.env" <<'EOF'
WEBTOP_VARIANT=selkies
IMAGE_TAG=latest
PUID=1000
PGID=1000
EOF

export DOCKER_MODE=behind
set +e
behind_out=$("$tmp/repo/webtop.sh" check-update image 2>&1)
behind_rc=$?
set -e
[[ "$behind_rc" -eq 10 ]] || { printf '%s\n' "$behind_out" >&2; fail "nginx drift was not an update (rc=$behind_rc)"; }
printf '%s\n' "$behind_out" | grep -q 'nginx 원격 nginx: sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' || fail "report missed the nginx digest: $behind_out"
printf '%s\n' "$behind_out" | grep -q '새 버전이 있습니다' || fail "behind check did not warn"

export DOCKER_MODE=current
set +e
current_out=$("$tmp/repo/webtop.sh" check-update image 2>&1)
current_rc=$?
set -e
[[ "$current_rc" -eq 0 ]] || { printf '%s\n' "$current_out" >&2; fail "matching nginx was not current (rc=$current_rc)"; }
printf '%s\n' "$current_out" | grep -q '이미지는 최신입니다' || fail "current check did not say so"

export NGINX_MANIFEST=missing
set +e
missing_out=$("$tmp/repo/webtop.sh" check-update image 2>&1)
missing_rc=$?
set -e
[[ "$missing_rc" -eq 0 ]] || { printf '%s\n' "$missing_out" >&2; fail "missing nginx tag failed the desktop check (rc=$missing_rc)"; }
printf '%s\n' "$missing_out" | grep -q '데스크톱 이미지만 확인합니다' || fail "missing tag was not reported: $missing_out"
unset NGINX_MANIFEST

printf 'NGINX_BUILD=local\n' >>"$tmp/repo/deploy/.env"
export DOCKER_MODE=behind
set +e
local_out=$("$tmp/repo/webtop.sh" check-update image 2>&1)
local_rc=$?
set -e
[[ "$local_rc" -eq 0 ]] || { printf '%s\n' "$local_out" >&2; fail "local nginx build still tracked GHCR (rc=$local_rc)"; }
printf '%s\n' "$local_out" | grep -q 'NGINX_BUILD=local' || fail "local build was not mentioned"

export DOCKER_MODE=current
ver=$("$tmp/repo/webtop.sh" version)
printf '%s\n' "$ver" | grep -q '^nginx: image sha256:bbbbbbbb' || fail "version missed the running nginx image: $ver"

mkdir -p "$tmp/arts/nginx-amd64" "$tmp/arts/nginx-arm64"
printf 'sha256:newamd\n' >"$tmp/arts/nginx-amd64/digest"
printf 'sha256:newarm\n' >"$tmp/arts/nginx-arm64/digest"
both=$(sh "$ROOT/scripts/nginx-publish-manifest.sh" "$tmp/arts" ghcr.io/krsuhjunho/webtop nginx)
[[ "$(printf '%s\n' "$both" | sed -n '1p')" == "sha256:newamd" ]] || fail "manifest kept amd64: $both"
[[ "$(printf '%s\n' "$both" | sed -n '2p')" == "sha256:newarm" ]] || fail "manifest kept arm64: $both"

rm -f "$tmp/arts/nginx-amd64/digest"
cat >"$tmp/bin/docker" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "buildx" ]]; then
  printf '%s\n' '{"manifests":[{"digest":"sha256:oldamd","platform":{"architecture":"amd64","os":"linux"}},{"digest":"sha256:oldarm","platform":{"architecture":"arm64","os":"linux"}}]}'
  exit 0
fi
exit 1
EOF
chmod 755 "$tmp/bin/docker"
filled=$(PATH="$tmp/bin:$PATH" sh "$ROOT/scripts/nginx-publish-manifest.sh" "$tmp/arts" ghcr.io/krsuhjunho/webtop nginx)
[[ "$(printf '%s\n' "$filled" | sed -n '1p')" == "sha256:oldamd" ]] || fail "manifest did not reuse amd64: $filled"
[[ "$(printf '%s\n' "$filled" | sed -n '2p')" == "sha256:newarm" ]] || fail "manifest dropped the new arm64 digest: $filled"

printf 'ok\n'
