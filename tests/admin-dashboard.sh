#!/usr/bin/env bash
# The /admin/ dashboard only reads files the host collector wrote.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FAIL=0

fail() {
  printf 'FAIL %s\n' "$*" >&2
  FAIL=1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/logs" "$tmp/admin/containers"

if grep -n 'docker.sock' "$ROOT/deploy/docker-compose.yml" | grep -vE '^[[:space:]]*[0-9]+:[[:space:]]*#'; then
  fail "compose publishes a docker.sock mount"
fi
grep -q './logs/admin:/admin-data:ro' "$ROOT/deploy/docker-compose.yml" || fail "admin data is not read-only"
grep -F -q 'upstream_time=' "$ROOT/deploy/nginx/nginx.conf" || fail "access log has no upstream time"
grep -q '/admin/certs' "$ROOT/deploy/certadmin/certadmin.py" || fail "cert page moved without a route"
! grep -q 'docker.sock' "$ROOT/deploy/certadmin/dashboard.py" || fail "dashboard mentions docker.sock"

python3 -m py_compile "$ROOT/deploy/certadmin/dashboard.py" "$ROOT/deploy/certadmin/certadmin.py" || fail "python compile failed"

ADMIN_DATA="$tmp/admin" ADMIN_LOG_DIR="$tmp/logs" python3 - "$ROOT" "$tmp" <<'PY' || fail "dashboard behavior"
import gzip
import json
import os
import sys
from datetime import datetime
from zoneinfo import ZoneInfo

sys.path.insert(0, os.path.join(sys.argv[1], "deploy", "certadmin"))
os.environ["ADMIN_DATA"] = os.path.join(sys.argv[2], "admin")
os.environ["ADMIN_LOG_DIR"] = os.path.join(sys.argv[2], "logs")
import importlib
import dashboard
importlib.reload(dashboard)

assert dashboard.mask_ip("203.0.113.9") == "203.0.113.0", dashboard.mask_ip("203.0.113.9")
secret = "-----BEGIN PRIVATE KEY-----\nSECRETKEYMATERIAL\n-----END PRIVATE KEY-----"
assert "SECRETKEYMATERIAL" not in dashboard.redact_line(secret)
assert dashboard.redact_line(secret) == "[redacted]"

line = (
    '2026-11-30T15:37:00+09:00 client=203.0.113.9 country="KR" '
    'method=GET uri="/admin/?token=abc" status=500 bytes=1 '
    'upstream_time=0.018'
)
text, code = dashboard.format_access(line)
assert code == 500
assert "203.0.113.9" not in text
assert "203.0.113.0" in text
assert "country=KR" in text
assert "status=500" in text
assert "upstream=0.018" in text
assert "token" not in text

old = "2026-11-01T01:00:00+09:00 client=198.51.100.8 country=\"JP\" method=GET uri=\"/old\" status=200 bytes=1 upstream_time=0.001\n"
path = os.path.join(os.environ["ADMIN_LOG_DIR"], "access.log.1.gz")
with gzip.open(path, "wt", encoding="utf-8") as handle:
    handle.write(old)
with open(os.path.join(os.environ["ADMIN_LOG_DIR"], "access.log"), "w", encoding="utf-8") as handle:
    handle.write(line + "\n")

start = datetime(2026, 11, 30, 15, 0, tzinfo=ZoneInfo("Asia/Tokyo"))
end = datetime(2026, 11, 30, 16, 0, tzinfo=ZoneInfo("Asia/Tokyo"))
lines, _more, _trunc, _span, outside = dashboard.collect_lines("access", start, end, False, 1)
assert not outside
assert any("203.0.113.0" in item for item in lines)
assert all("198.51.100.8" not in item for item in lines)
assert all("/old" not in item for item in lines)

wide_start = datetime(2026, 11, 1, 0, 0, tzinfo=ZoneInfo("Asia/Tokyo"))
lines, _more, _trunc, _span, outside = dashboard.collect_lines("access", wide_start, end, False, 1)
assert any("198.51.100.0" in item for item in lines), lines

meta = os.path.join(os.environ["ADMIN_DATA"], "meta")
rows = os.path.join(os.environ["ADMIN_DATA"], "rows")
with open(meta, "w", encoding="utf-8") as handle:
    handle.write("generated=2026-11-30T18:00:00+0900\n")
    handle.write("disk_free_pct=10\n")
    handle.write("disk_low=1\n")
    handle.write("rev=abc1234 (2026-11-30)\n")
    handle.write("variant=kasm\n")
    handle.write("update=업데이트 있음\n")
    handle.write("limit_webtop=8192m\n")
    handle.write("limit_nginx=256m\n")
    handle.write("limit_certadmin=256m\n")
with open(rows, "w", encoding="utf-8") as handle:
    handle.write("webtop|running|healthy|true|2|2026-11-30T00:00:00Z|1.00%|10MiB / 8GiB\n")
dashboard.build_status(os.environ["ADMIN_DATA"], meta, rows)
page = dashboard.page_status()
assert "15%" in page
assert "webtop" in page
assert "OOM" in page or "예" in page
update = dashboard.page_update()
assert "업데이트 있음" in update
assert "kasm" in update
assert "abc1234" in update
page = dashboard.page_status()
assert "badge healthy" in page
assert "#0f1419" in page
assert "cdn" not in page.lower()
assert "table class='log'" in dashboard.page_logs({"source": ["access"], "preset": ["1h"]})
os.environ["ADMIN_REQUESTS"] = os.path.join(sys.argv[2], "requests")
os.makedirs(os.environ["ADMIN_REQUESTS"], exist_ok=True)
importlib.reload(dashboard)
assert dashboard.submit_update("laptop") == "queued"
text = open(os.path.join(os.environ["ADMIN_REQUESTS"], "update.request"), encoding="utf-8").read()
assert text.startswith("action=update\n")
assert "cn=laptop\n" in text
assert "SECRET" not in text
assert dashboard.submit_update("laptop") == "pending"
assert dashboard.submit_action("restart", "laptop", "nginx") == "pending"
os.remove(os.path.join(os.environ["ADMIN_REQUESTS"], "update.request"))
assert dashboard.submit_action("restart", "laptop", "not-a-container") == "invalid"
assert dashboard.submit_action("restart", "laptop", "nginx") == "queued"
restart = open(os.path.join(os.environ["ADMIN_REQUESTS"], "restart.request"), encoding="utf-8").read()
assert restart.startswith("action=restart\n")
assert "target=nginx\n" in restart
os.remove(os.path.join(os.environ["ADMIN_REQUESTS"], "restart.request"))
assert dashboard.submit_action("check", "laptop") == "queued"
check = open(os.path.join(os.environ["ADMIN_REQUESTS"], "check.request"), encoding="utf-8").read()
assert check.startswith("action=check\n")
assert "target=" not in check
assert dashboard.submit_action("check", "laptop") == "pending"
os.remove(os.path.join(os.environ["ADMIN_REQUESTS"], "check.request"))
page = dashboard.page_actions("token")
assert "재시작 요청" in page
assert "스택 재생성" in page
assert "정리 미리보기" in page
assert "연결이 끊겼습니다" in page
status = os.path.join(os.environ["ADMIN_DATA"], "update-status.json")
with open(status, "w", encoding="utf-8") as handle:
    handle.write('{"state":"running"}\n')
assert dashboard.submit_update("laptop") == "running"
os.environ["CERTADMIN_PROXY_SECRET"] = "abcdef0123456789"
import certadmin
enroll = certadmin.page("기기 등록", "<p class='fp'><code>AA:BB</code></p><form><input type='hidden' name='csrf' value='keep'><button>인증서 만들기</button></form>")
certs = certadmin.page("인증서 관리", "<form method='post' action='/admin/issue'><input type='hidden' name='csrf' value='keep'></form>")
assert "#0f1419" in enroll and "#0f1419" in certs
assert "상태" in enroll and "로그" in enroll and "인증서" in enroll and "업데이트" in enroll and "작업" in enroll
assert "max-width:640px" in enroll
assert "keep" in enroll and "keep" in certs
assert "cdn" not in enroll.lower()
page = dashboard.page_update("tok")
assert "지금 확인" in page
assert "최대 1분" in page
from http.server import ThreadingHTTPServer
import threading
import urllib.error
import urllib.request
httpd = ThreadingHTTPServer(("127.0.0.1", 0), certadmin.Handler)
port = httpd.server_address[1]
thread = threading.Thread(target=httpd.serve_forever, daemon=True)
thread.start()
try:
    anon = urllib.request.Request(f"http://127.0.0.1:{port}/admin/update/version")
    try:
        urllib.request.urlopen(anon, timeout=3)
        raise SystemExit("version endpoint allowed an anonymous request")
    except urllib.error.HTTPError as exc:
        assert exc.code == 403, exc.code
    admin = urllib.request.Request(
        f"http://127.0.0.1:{port}/admin/update/version",
        headers={
            "X-Certadmin-Auth": "abcdef0123456789",
            "X-Client-Verify": "SUCCESS",
            "X-Client-DN": "OU=admin",
            "X-Client-CN": "laptop",
        },
    )
    with urllib.request.urlopen(admin, timeout=3) as resp:
        body = json.load(resp)
    assert "update" in body and "checked_at" in body
finally:
    httpd.shutdown()
print("dashboard checks ok")
PY

export WEBTOP_ADMIN_DIR="$tmp/hostadmin"
export WEBTOP_ADMIN_SKIP_APPLY=1
export WEBTOP_HEALTH_LOG="$tmp/host-health.log"
export WEBTOP_UPDATE_LOG="$tmp/host-update.log"
mkdir -p "$tmp/hostadmin/requests"
printf 'action=update\nat=2026-11-30T10:00:00+0900\ncn=laptop\nextra=secret\n' >"$tmp/hostadmin/requests/update.request"
bash "$ROOT/webtop.sh" admin-requests >/dev/null 2>&1 && fail "invalid request was accepted"
[[ ! -f "$tmp/hostadmin/requests/update.request" ]] || fail "invalid request was kept"
grep -q 'secret' "$tmp/host-update.log" && fail "invalid request leaked into the update log"
printf 'action=update\nat=2026-11-30T10:00:00+0900\ncn=laptop\n' >"$tmp/hostadmin/requests/update.request"
bash "$ROOT/webtop.sh" admin-requests >/dev/null || fail "valid request was not accepted"
[[ ! -f "$tmp/hostadmin/requests/update.request" ]] || fail "valid request was left in place"
python3 - "$tmp/hostadmin/update-status.json" <<'PY' || fail "run status was not success"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["state"] == "success", data
assert data["cn"] == "laptop"
assert "secret" not in json.dumps(data)
PY
grep -q 'state=success' "$tmp/hostadmin/update-run.log" || fail "run log missed success"
grep -q 'reason=update ' "$tmp/host-health.log" || fail "health log missed the request"
printf 'action=restart\nat=2026-11-30T10:00:00+0900\ncn=laptop\ntarget=evil\n' >"$tmp/hostadmin/requests/restart.request"
bash "$ROOT/webtop.sh" admin-requests >/dev/null 2>&1 && fail "bad restart target was accepted"
grep -q 'evil' "$tmp/host-health.log" "$tmp/host-update.log" && fail "bad target was logged"
printf 'action=restart\nat=2026-11-30T10:00:00+0900\ncn=laptop\ntarget=nginx\n' >"$tmp/hostadmin/requests/restart.request"
bash "$ROOT/webtop.sh" admin-requests >/dev/null || fail "restart request was not accepted"
python3 - "$tmp/hostadmin/update-status.json" <<'PY' || fail "restart status missing"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["state"] == "success", data
assert data["action"] == "restart"
assert data["target"] == "nginx"
PY
grep -q 'requests/restart.request' "$ROOT/webtop.sh" || fail "path unit does not watch restart requests"
mkdir -p "$tmp/bin" "$tmp/prune"
cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -u
if [[ "${1:-}" == "ps" ]]; then
  exit 0
fi
if [[ "${1:-}" == "image" && "${2:-}" == "ls" ]]; then
  printf '%s\n' 'sha256:old ghcr.io/krsuhjunho/webtop old'
  printf '%s\n' 'sha256:other library/nginx latest'
  exit 0
fi
exit 1
EOF
chmod 755 "$tmp/bin/docker"
printf 'action=prune-preview\nat=2026-11-30T10:00:00+0900\ncn=laptop\n' >"$tmp/hostadmin/requests/prune-preview.request"
PATH="$tmp/bin:$PATH" env -u WEBTOP_ADMIN_SKIP_APPLY bash "$ROOT/webtop.sh" admin-requests >/dev/null || fail "prune preview failed"
grep -q 'sha256:old' "$tmp/hostadmin/prune-preview.txt" || fail "preview missed our old image"
grep -q 'library/nginx' "$tmp/hostadmin/prune-preview.txt" && fail "preview listed another project"
now=$(date +%s)
python3 - "$now" "$tmp/hostadmin/version-check.json" <<'PY'
import json, sys
json.dump({"checked_at": int(sys.argv[1]), "checked_at_text": "keep", "result": "current", "rev": "abc1234 (2026-11-30)", "variant": "kasm", "update": "최신", "error": ""}, open(sys.argv[2], "w", encoding="utf-8"))
PY
printf 'action=check\nat=2026-11-30T10:00:00+0900\ncn=laptop\n' >"$tmp/hostadmin/requests/check.request"
env -u WEBTOP_ADMIN_SKIP_APPLY bash "$ROOT/webtop.sh" admin-requests >/dev/null || fail "recent check was not skipped"
[[ ! -f "$tmp/hostadmin/requests/check.request" ]] || fail "skipped check left the request file"
python3 - "$now" "$tmp/hostadmin/version-check.json" <<'PY' || fail "rate limit rewrote the cached check"
import json, sys
data = json.load(open(sys.argv[2], encoding="utf-8"))
assert data["checked_at"] == int(sys.argv[1]), data
assert data["result"] == "current"
assert data["rev"] == "abc1234 (2026-11-30)"
PY
grep -q 'requests/check.request' "$ROOT/webtop.sh" || fail "path unit does not watch check requests"

if [[ "$FAIL" -ne 0 ]]; then
  printf 'admin dashboard regression failed\n' >&2
  exit 1
fi
printf 'admin dashboard regression ok\n'
