#!/usr/bin/env bash
# Logreader certificates and the read-only certadmin API. No docker socket.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

grep -q 'docker.sock' "$ROOT/deploy/certadmin/certadmin.py" && fail "certadmin mentions docker.sock"
grep -q 'docker.sock' "$ROOT/deploy/certadmin/dashboard.py" && fail "dashboard mentions docker.sock"
python3 -m py_compile "$ROOT/deploy/certadmin/certadmin.py" "$ROOT/deploy/certadmin/dashboard.py"

repo="$tmp/repo"
mkdir -p "$repo/scripts" "$repo/deploy"
cp "$ROOT/webtop.sh" "$repo/webtop.sh"
cp "$ROOT/scripts/gen-certs.sh" "$repo/scripts/gen-certs.sh"
chmod 755 "$repo/webtop.sh" "$repo/scripts/gen-certs.sh"
pass=0123456789abcdef
"$repo/webtop.sh" ca >/dev/null 2>&1
"$repo/webtop.sh" client reader --logreader --p12-pass "$pass" >/tmp/logreader-issue.out 2>&1
subject=$(openssl x509 -in "$repo/deploy/certs/clients/reader.crt" -noout -subject)
printf '%s\n' "$subject" | grep -Eq 'OU *= *logreader' || fail "subject missing OU=logreader: $subject"
if "$repo/webtop.sh" client both --admin --logreader --p12-pass "$pass" >/tmp/logreader-both.out 2>&1; then
  fail "admin and logreader were issued together"
fi
grep -q '함께 쓸 수 없습니다' /tmp/logreader-both.out || fail "mutual exclusion was not explained"
"$repo/webtop.sh" client owner --admin --p12-pass "$pass" >/dev/null 2>&1
owner=$(openssl x509 -in "$repo/deploy/certs/clients/owner.crt" -noout -subject)
printf '%s\n' "$owner" | grep -Eq 'OU *= *admin' || fail "admin subject changed: $owner"
"$repo/webtop.sh" revoke reader >/dev/null 2>&1
grep -q '^R' "$repo/deploy/certs/index.txt" || fail "revoke did not mark the certificate"

mkdir -p "$tmp/admin/containers" "$tmp/logs" "$tmp/certs"
python3 - "$ROOT" "$tmp" <<'PY'
import json
import os
import sys
import threading
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone

root, tmp = sys.argv[1], sys.argv[2]
os.environ["CERTADMIN_PROXY_SECRET"] = "0123456789abcdef0123456789abcdef"
os.environ["LOGREADER_CNS"] = "listed"
os.environ["ADMIN_CNS"] = "boss"
os.environ["ADMIN_DATA"] = os.path.join(tmp, "admin")
os.environ["ADMIN_LOG_DIR"] = os.path.join(tmp, "logs")
os.environ["LOG_PATH"] = os.path.join(tmp, "logs", "certadmin.log")
os.environ["CERT_DIR"] = os.path.join(tmp, "certs")
sys.path.insert(0, os.path.join(root, "deploy", "certadmin"))
import certadmin
from http.server import ThreadingHTTPServer

secret = os.environ["CERTADMIN_PROXY_SECRET"]
now = datetime.now(timezone.utc)
old = (now - timedelta(hours=5)).strftime("%Y-%m-%dT%H:%M:%S+00:00")
fresh = now.strftime("%Y-%m-%dT%H:%M:%S+00:00")
access = os.path.join(tmp, "logs", "access.log")
with open(access, "w", encoding="utf-8") as handle:
    handle.write(old + " old-line\n")
    handle.write(fresh + " fresh-line token=abc\n")
    handle.write("no-stamp\n")
    handle.write(fresh + " " + secret + "\n")
status = {
    "generated": fresh,
    "disk_free_pct": 40,
    "disk_low": False,
    "containers": [{"name": "webtop", "status": "running", "health": "healthy", "oom": False, "restarts": 1, "started": fresh}],
}
with open(os.path.join(tmp, "admin", "status.json"), "w", encoding="utf-8") as handle:
    json.dump(status, handle)
open(os.path.join(tmp, "admin", "oom.log"), "w", encoding="utf-8").write(fresh + " oom-line\n")

httpd = ThreadingHTTPServer(("127.0.0.1", 0), certadmin.Handler)
port = httpd.server_address[1]
threading.Thread(target=httpd.serve_forever, daemon=True).start()

def call(path, headers, method="GET"):
    req = urllib.request.Request("http://127.0.0.1:%s%s" % (port, path), method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, dict(exc.headers), exc.read()

base = {
    "X-Certadmin-Auth": secret,
    "X-Client-Verify": "SUCCESS",
    "X-Client-DN": "CN=reader,OU=logreader,O=Webtop",
    "X-Client-CN": "reader",
    "X-Client-Role": "ignored",
}
status_code, _headers, body = call("/api/health", base)
assert status_code == 200, body
payload = json.loads(body)
assert payload["status"]["disk_free_pct"] == 40
assert payload["status"]["containers"][0]["oom"] is False
assert "oom" in payload["sources"]
assert "webtop" in payload["sources"]

status_code, headers, body = call("/api/health", base, method="HEAD")
assert status_code == 200, body
assert body == b"", body
assert int(headers.get("Content-Length", "0")) > 0

status_code, _headers, body = call("/api/logs?source=access&lines=10&since=1h", base)
assert status_code == 200, body
lines = json.loads(body)["lines"]
assert any("fresh-line" in line for line in lines), lines
assert all("old-line" not in line for line in lines), lines
assert secret not in body.decode()
assert "***" in body.decode()

status_code, headers, body = call("/api/logs?source=oom&format=text&lines=5", base)
assert status_code == 200
assert headers.get("Content-Type", "").startswith("text/plain")
assert b"oom-line" in body
assert not body.startswith(b"{")

for source in ("../.env", "..%2F.env", "access.log", "/logs/access.log", "containers/webtop.log"):
    status_code, _headers, body = call("/api/logs?source=" + source, base)
    assert status_code == 400, (source, status_code, body)

status_code, _headers, body = call("/api/logs?source=access&lines=0", base)
assert status_code == 400, body
status_code, _headers, body = call("/api/logs?source=access&lines=99999", base)
assert status_code == 200, body
status_code, _headers, body = call("/api/logs?source=access&since=nope", base)
assert status_code == 400, body
status_code, _headers, body = call("/api/logs?source=missing", base)
assert status_code == 400, body

normal = dict(base)
normal["X-Client-DN"] = "CN=laptop,O=Webtop"
normal["X-Client-CN"] = "laptop"
status_code, _headers, _body = call("/api/health", normal)
assert status_code == 403

bare = dict(base)
bare["X-Client-Verify"] = "NONE"
status_code, _headers, _body = call("/api/logs?source=access", bare)
assert status_code == 403

bad_secret = dict(base)
bad_secret["X-Certadmin-Auth"] = "wrong-secret-value"
status_code, _headers, _body = call("/api/health", bad_secret)
assert status_code == 403

admin = dict(base)
admin["X-Client-DN"] = "CN=owner,OU=admin,O=Webtop"
admin["X-Client-CN"] = "owner"
status_code, _headers, _body = call("/api/health", admin)
assert status_code == 200

listed = dict(base)
listed["X-Client-DN"] = "CN=listed,O=Webtop"
listed["X-Client-CN"] = "listed"
status_code, _headers, _body = call("/api/logs?source=access&lines=1", listed)
assert status_code == 200

# A logreader name must not open the admin UI even if the role header says admin.
status_code, _headers, body = call("/admin/", base)
assert status_code == 403, body
assert b"logreader" in body or "관리" in body.decode()

status_code, _headers, _body = call("/api/health", base, method="POST")
assert status_code == 405

httpd.shutdown()
print("api ok")
PY

printf 'ok\n'
