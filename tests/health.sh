#!/usr/bin/env bash
# Health watchdog, image prune, and the health log stay inside this project.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FAIL=0

fail() {
  printf 'FAIL %s\n' "$*" >&2
  FAIL=1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/state" "$tmp/logs"

cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -u
state=${FAKE_DOCKER_STATE:?}
cmd=$1
shift
case "$cmd" in
  ps)
    [[ "${1:-}" == "-aq" && -f "$state/ps" ]] && cat "$state/ps"
    exit 0
    ;;
  stats)
    printf '%s\n' 'webtop cpu=1.00% mem=10MiB / 1GiB'
    exit 0
    ;;
  inspect)
    fmt=""
    name=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -f|--format) fmt=$2; shift 2 ;;
        *) name=$1; shift ;;
      esac
    done
    if [[ "$fmt" == *".Output"* ]]; then
      [[ -f "$state/$name.output" ]] && cat "$state/$name.output"
      exit 0
    fi
    if [[ "$fmt" == *".Id"* ]]; then
      exit 1
    fi
    if [[ "$fmt" == *".Image"* ]]; then
      [[ -f "$state/$name.image" ]] && cat "$state/$name.image"
      exit 0
    fi
    if [[ "$fmt" == *"State.Status"* ]]; then
      [[ -f "$state/$name.inspect" ]] || exit 1
      cat "$state/$name.inspect"
      exit 0
    fi
    exit 1
    ;;
  image)
    sub=$1
    shift
    case "$sub" in
      ls)
        [[ -f "$state/images" ]] && cat "$state/images"
        ;;
      inspect)
        fmt=""
        name=""
        while [[ $# -gt 0 ]]; do
          case "$1" in
            -f|--format) fmt=$2; shift 2 ;;
            *) name=$1; shift ;;
          esac
        done
        if [[ "$fmt" == *".Id"* ]]; then
          [[ -f "$state/refs" ]] || exit 1
          awk -v n="$name" '$1 == n { print $2; found = 1 } END { exit !found }' "$state/refs"
          exit $?
        fi
        if [[ "$fmt" == *Labels* ]]; then
          [[ -f "$state/labels" ]] || { printf '|\n'; exit 0; }
          awk -v n="$name" '$1 == n { print $2; found = 1 } END { exit !found }' "$state/labels"
          exit $?
        fi
        exit 1
        ;;
      rmi)
        printf '%s\n' "$1" >>"$state/removed"
        ;;
      *) exit 1 ;;
    esac
    ;;
  restart)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --time) shift 2 ;;
        *) printf '%s\n' "$1" >>"$state/restarted"; shift ;;
      esac
    done
    ;;
  rmi)
    printf '%s\n' "$1" >>"$state/removed"
    ;;
  *) exit 0 ;;
esac
EOF
chmod 755 "$tmp/bin/docker"

export PATH="$tmp/bin:$PATH"
export FAKE_DOCKER_STATE="$tmp/state"
export WEBTOP_HEALTH_LOG="$tmp/logs/health.log"
export WEBTOP_ACCESS_LOG="$tmp/logs/access.log"
export WEBTOP_NGINX_ERROR_LOG="$tmp/logs/error.log"

grep -q 'listen 127.0.0.1:8090' "$ROOT/deploy/nginx/nginx.conf" || fail "nginx health port missing"
grep -q 'location = /healthz' "$ROOT/deploy/nginx/nginx.conf" || fail "nginx healthz missing"
awk '
  $0 ~ /listen 127.0.0.1:8090/ { hit = 1 }
  hit && /access_log off/ { off = 1 }
  hit && /^    }/ { exit }
  END { exit !off }
' "$ROOT/deploy/nginx/nginx.conf" || fail "nginx health server still logs"
grep -q 'mem_limit:' "$ROOT/deploy/docker-compose.yml" || fail "compose memory limit missing"
grep -q 'healthcheck:' "$ROOT/deploy/docker-compose.yml" || fail "compose healthcheck missing"
grep -q 'WEBTOP_MEM_LIMIT' "$ROOT/deploy/.env.example" || fail "WEBTOP_MEM_LIMIT missing from example"
grep -q 'IMAGE_PRUNE=on' "$ROOT/deploy/.env.example" || fail "IMAGE_PRUNE missing from example"
grep -q 'HEALTH_MAX_RESTARTS=3' "$ROOT/deploy/.env.example" || fail "HEALTH_MAX_RESTARTS missing from example"
grep -q 'NGINX_MEM_LIMIT=256m' "$ROOT/deploy/.env.example" || fail "NGINX_MEM_LIMIT missing from example"
grep -q 'CERTADMIN_MEM_LIMIT=256m' "$ROOT/deploy/.env.example" || fail "CERTADMIN_MEM_LIMIT missing from example"
python3 -m py_compile "$ROOT/deploy/certadmin/certadmin.py" || fail "certadmin did not compile"
python3 - <<'PY' || fail "healthz is not a secret-free probe"
import ast
from pathlib import Path
tree = ast.parse(Path("deploy/certadmin/certadmin.py").read_text())
found = False
for node in ast.walk(tree):
    if not isinstance(node, ast.FunctionDef) or node.name != "do_GET":
        continue
    body = node.body
    # First real action after parsing the path must return ok without audit().
    src = ast.get_source_segment(Path("deploy/certadmin/certadmin.py").read_text(), node)
    health = src.split("if path == \"/healthz\":", 1)[1].split("if path in", 1)[0]
    if "audit(" in health:
        raise SystemExit("healthz calls audit")
    if "ok" not in health:
        raise SystemExit("healthz does not return ok")
    found = True
if not found:
    raise SystemExit("do_GET missing")
PY

help=$(bash "$ROOT/webtop.sh" help 2>&1) || fail "help failed"
printf '%s\n' "$help" | grep -q 'health-watch' || fail "help missed health-watch"
printf '%s\n' "$help" | grep -q 'prune' || fail "help missed prune"

menu=$(bash "$ROOT/webtop.sh" <<'EOF' 2>&1
1

4

0
EOF
)
printf '%s\n' "$menu" | grep -q '헬스 상태' || fail "menu missed health: $menu"
printf '%s\n' "$menu" | grep -q '이미지 정리' || fail "menu missed prune: $menu"
printf '%s\n' "$menu" | grep -q '헬스 감시' || fail "menu missed the watchdog toggle: $menu"

out=$(bash "$ROOT/webtop.sh" health 2>&1 || true)
printf '%s\n' "$out" | grep -q '메모리 한도 webtop=' || fail "health missed the memory limit: $out"
printf '%s\n' "$out" | grep -Eq '디스크 여유 [0-9]+%' || fail "health missed disk free: $out"
printf '%s\n' "$out" | grep -q 'cpu=1.00%' || fail "health missed docker stats: $out"

printf 'running|unhealthy|false|1|2026-11-30T00:00:00.000000000Z\n' >"$tmp/state/webtop.inspect"
printf 'probe failed\n' >"$tmp/state/webtop.output"
: >"$tmp/state/restarted"
bash "$ROOT/webtop.sh" health-watch >/dev/null
grep -q '^webtop$' "$tmp/state/restarted" || fail "unhealthy webtop was not restarted"
grep -q 'reason=restart ' "$tmp/logs/health.log" || fail "restart was not logged"
grep -q 'output=probe failed' "$tmp/logs/health.log" || fail "health output was not logged"

# Three restarts already this hour: do not start again.
stamp=$(date '+%Y-%m-%dT%H:%M:%S%z')
: >"$tmp/logs/health.log"
for _ in 1 2 3; do
  printf '%s container=webtop reason=restart started=old output=again\n' "$stamp" >>"$tmp/logs/health.log"
done
: >"$tmp/state/restarted"
bash "$ROOT/webtop.sh" health-watch >/dev/null
[[ ! -s "$tmp/state/restarted" ]] || fail "backoff still restarted webtop"
grep -q 'reason=backoff ' "$tmp/logs/health.log" || fail "backoff was not logged"
before=$(grep -c 'reason=backoff ' "$tmp/logs/health.log")
bash "$ROOT/webtop.sh" health-watch >/dev/null
after=$(grep -c 'reason=backoff ' "$tmp/logs/health.log")
[[ "$before" -eq "$after" ]] || fail "backoff was logged again inside the hour"

printf 'running|healthy|true|4|2026-11-30T00:00:00.000000000Z\n' >"$tmp/state/webtop.inspect"
: >"$tmp/logs/health.log"
bash "$ROOT/webtop.sh" health-watch >/dev/null
grep -q 'reason=oom ' "$tmp/logs/health.log" || fail "OOM was not logged"
bash "$ROOT/webtop.sh" health-watch >/dev/null
[[ "$(grep -c 'reason=oom ' "$tmp/logs/health.log")" -eq 1 ]] || fail "OOM was logged twice for the same start"

tag=latest
nginx_tag=nginx
if [[ -f "$ROOT/deploy/.env" ]]; then
  raw=$(grep -E '^IMAGE_TAG=' "$ROOT/deploy/.env" | tail -n 1 || true)
  raw=${raw#IMAGE_TAG=}
  if [[ -n "$raw" ]]; then
    tag=$raw
  else
    variant=$(grep -E '^WEBTOP_VARIANT=' "$ROOT/deploy/.env" | tail -n 1 || true)
    variant=${variant#WEBTOP_VARIANT=}
    case "${variant:-selkies}" in
      kasm|kasmvnc|xfce) tag=kasm ;;
    esac
  fi
  raw=$(grep -E '^NGINX_IMAGE_TAG=' "$ROOT/deploy/.env" | tail -n 1 || true)
  raw=${raw#NGINX_IMAGE_TAG=}
  [[ -n "$raw" ]] && nginx_tag=$raw
fi
cat >"$tmp/state/images" <<EOF
sha256:old ghcr.io/krsuhjunho/webtop old
sha256:keep ghcr.io/krsuhjunho/webtop ${tag}
sha256:nginxpub ghcr.io/krsuhjunho/webtop ${nginx_tag}
sha256:nginxold webtop-nginx old
sha256:nginxkeep webtop-nginx local
sha256:other library/nginx latest
sha256:dangle <none> <none>
sha256:foreign <none> <none>
EOF
printf 'ghcr.io/krsuhjunho/webtop:%s sha256:keep\nghcr.io/krsuhjunho/webtop:%s sha256:nginxpub\nwebtop-nginx:local sha256:nginxkeep\n' "$tag" "$nginx_tag" >"$tmp/state/refs"
printf 'sha256:dangle webtop|nginx\nsha256:foreign other|app\n' >"$tmp/state/labels"
printf 'c1\n' >"$tmp/state/ps"
printf 'sha256:keep\n' >"$tmp/state/c1.image"
: >"$tmp/state/removed"
preview=$(bash "$ROOT/webtop.sh" prune 2>&1 || true)
printf '%s\n' "$preview" | grep -q 'sha256:old' || fail "preview missed an old webtop image: $preview"
printf '%s\n' "$preview" | grep -q 'sha256:nginxold' || fail "preview missed an old nginx image: $preview"
printf '%s\n' "$preview" | grep -q 'sha256:dangle' || fail "preview missed a dangling project image: $preview"
printf '%s\n' "$preview" | grep -q 'sha256:keep' && fail "preview listed the image in use"
printf '%s\n' "$preview" | grep -q 'sha256:nginxpub' && fail "preview listed the published nginx tag"
printf '%s\n' "$preview" | grep -q 'sha256:other' && fail "preview listed another project"
printf '%s\n' "$preview" | grep -q 'sha256:foreign' && fail "preview listed a foreign dangling image"
printf '%s\n' "$preview" | grep -q '미리보기입니다' || fail "noninteractive prune did not stay a preview"
[[ ! -s "$tmp/state/removed" ]] || fail "preview deleted images"
bash "$ROOT/webtop.sh" prune --yes >/dev/null
grep -qx 'sha256:old' "$tmp/state/removed" || fail "prune kept the old webtop image"
grep -qx 'sha256:nginxold' "$tmp/state/removed" || fail "prune kept the old nginx image"
grep -qx 'sha256:dangle' "$tmp/state/removed" || fail "prune kept the dangling project image"
grep -q 'sha256:keep' "$tmp/state/removed" && fail "prune deleted the current image"
grep -q 'sha256:nginxpub' "$tmp/state/removed" && fail "prune deleted the published nginx tag"
grep -q 'sha256:other' "$tmp/state/removed" && fail "prune deleted another project"

old_stamp=$(date -d '3 hours ago' '+%Y-%m-%dT%H:%M:%S%z')
new_stamp=$(date '+%Y-%m-%dT%H:%M:%S%z')
printf '%s container=webtop reason=restart started=a output=old-event\n' "$old_stamp" >"$tmp/logs/health.log"
printf '%s container=webtop reason=restart started=b output=new-event\n' "$new_stamp" >>"$tmp/logs/health.log"
ranged=$(bash "$ROOT/webtop.sh" logs health --since 1h 2>&1 || true)
printf '%s\n' "$ranged" | grep -q 'new-event' || fail "time range missed the new health line: $ranged"
printf '%s\n' "$ranged" | grep -q 'old-event' && fail "time range included the old health line: $ranged"
ranges=$(bash "$ROOT/webtop.sh" logs --ranges 2>&1 || true)
printf '%s\n' "$ranges" | grep -q '^health:' || fail "ranges missed health"

printf '%s container=webtop reason=restart started=a output=rotate-me\n' "$old_stamp" >"$tmp/logs/health.log"
touch -d '2026-11-20 00:00:00 +0900' "$tmp/logs/health.log"
bash "$ROOT/webtop.sh" logs rotate >/dev/null
[[ -f "$tmp/logs/health.log.1" ]] || fail "logs rotate did not rotate health.log"
grep -q 'rotate-me' "$tmp/logs/health.log.1" || fail "rotated health log lost its line"

env_file="$ROOT/deploy/.env"
backup=""
restore_env() {
  if [[ -n "$backup" ]]; then
    cp "$backup" "$env_file"
  else
    rm -f "$env_file"
  fi
}
if [[ -f "$env_file" ]]; then
  backup=$(mktemp)
  cp "$env_file" "$backup"
fi
trap 'restore_env; rm -rf "$tmp"' EXIT
cat >"$env_file" <<'EOF'
MAXMIND_ACCOUNT_ID=1
MAXMIND_LICENSE_KEY=dummy
CERTADMIN_PROXY_SECRET=0123456789abcdef0123456789abcdef
PUID=1000
PGID=1000
TZ=Asia/Tokyo
HTTP_PORT=
UPDATE_MODE=check
EOF
chmod 600 "$env_file"
cat >"$tmp/crontab" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "-l" ]]; then
  exit 1
fi
cp "$1" "${CRON_OUT:?}"
EOF
chmod 755 "$tmp/crontab"
export CRON_OUT="$tmp/installed.cron"
CRONTAB="$tmp/crontab" bash "$ROOT/webtop.sh" cron-install --schedule '0 6 * * 1' --mode check >/dev/null
grep -q 'health-watch' "$CRON_OUT" || fail "cron-install did not add health-watch"
grep -q 'logs rotate' "$CRON_OUT" || fail "cron-install dropped log rotation"
grep -q '\*/2 \* \* \* \*' "$CRON_OUT" || fail "health-watch is not every 2 minutes"

if [[ "$FAIL" -ne 0 ]]; then
  printf 'health regression failed\n' >&2
  exit 1
fi
printf 'health regression ok\n'
