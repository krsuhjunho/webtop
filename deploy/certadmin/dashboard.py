"""Read-only /admin/ pages. The process never talks to Docker."""

import gzip
import html
import json
import os
import re
import sys
import time
from collections import deque
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

ADMIN_DATA = os.environ.get("ADMIN_DATA", "/admin-data")
LOG_DIR = os.environ.get("ADMIN_LOG_DIR", "/logs")
ADMIN_REQUESTS = os.environ.get("ADMIN_REQUESTS", "/admin-requests")


def check_max_age():
    raw = os.environ.get("ADMIN_CHECK_MAX_AGE", "600")
    try:
        age = int(raw)
    except (TypeError, ValueError):
        age = 600
    if age < 60:
        return 60
    if age > 86400:
        return 86400
    return age
LINE_CAP = 200
TAIL_CAP = 80
SCAN_CAP = 30000
PAGE_MAX = 20
JST = ZoneInfo("Asia/Tokyo")

FILE_SOURCES = {
    "access": "access.log",
    "error": "error.log",
    "certadmin": "certadmin.log",
    "update": "update.log",
    "login": "login-check.cache",
    "health": "health.log",
}
CONTAINER_FILES = {
    "webtop": "webtop.log",
    "filebrowser": "webtop-filebrowser.log",
    "nginx": "webtop-nginx.log",
    "certadmin-container": "webtop-certadmin.log",
    "geoipupdate": "webtop-geoipupdate.log",
}
EXPORT_FILES = (
    "webtop.log",
    "webtop-nginx.log",
    "webtop-certadmin.log",
    "webtop-filebrowser.log",
    "webtop-geoipupdate.log",
)
SOURCE_LABELS = (
    ("all", "전체 컨테이너"),
    ("webtop", "webtop"),
    ("access", "nginx access"),
    ("error", "nginx error"),
    ("certadmin", "certadmin"),
    ("filebrowser", "filebrowser"),
    ("update", "update"),
    ("login", "login-check"),
    ("errors", "에러만"),
)
PRESETS = (
    ("today", "오늘"),
    ("yesterday", "어제"),
    ("1h", "최근 1시간"),
    ("6h", "최근 6시간"),
    ("24h", "최근 24시간"),
    ("custom", "직접 입력"),
)
IP_RE = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
KEY_RE = re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")


def esc(value):
    return html.escape("" if value is None else str(value), quote=True)


def mask_ip(ip):
    ip = (ip or "").strip()
    parts = ip.split(".")
    if len(parts) == 4 and all(part.isdigit() and 0 <= int(part) <= 255 for part in parts):
        parts[3] = "0"
        return ".".join(parts)
    if ":" in ip and re.fullmatch(r"[0-9A-Fa-f:]+", ip):
        groups = [part for part in ip.split(":") if part != ""]
        keep = groups[:4] or ["0"]
        return ":".join(keep + ["0"])
    return "***"


def redact_line(line):
    text = line.rstrip("\n")
    if KEY_RE.search(text) or "PRIVATE KEY" in text:
        return "[redacted]"
    if "BEGIN CERTIFICATE" in text and "PRIVATE" in text:
        return "[redacted]"
    text = IP_RE.sub(lambda match: mask_ip(match.group(0)), text)
    if len(text) > 500:
        text = text[:500] + "…"
    return text


def qget(query, key, default=""):
    if not query:
        return default
    values = query.get(key) or []
    if isinstance(values, str):
        return values or default
    if not values:
        return default
    return values[-1]


def nav():
    links = (
        ("/admin/status", "상태"),
        ("/admin/logs", "로그"),
        ("/admin/certs", "인증서"),
        ("/admin/update", "업데이트"),
        ("/admin/actions", "작업"),
    )
    return "<nav>" + " ".join(f"<a href='{href}'>{esc(label)}</a>" for href, label in links) + "</nav>"


def shell(title, body):
    return (
        "<!DOCTYPE html><html lang='ko'><meta charset='utf-8'>"
        "<meta name='viewport' content='width=device-width, initial-scale=1'>"
        f"<title>{esc(title)}</title><style>"
        ":root{--bg:#0f1419;--card:#1a2332;--text:#e7ecf3;--muted:#9aa7b8;--line:#2c3a4d;"
        "--ok:#3dd68c;--warn:#f5c451;--bad:#ff6b6b;--down:#8b97a8}"
        "body{background:var(--bg);color:var(--text);font-family:sans-serif;margin:0 auto;"
        "padding:1rem;max-width:56rem;line-height:1.45}"
        "nav{display:flex;flex-wrap:wrap;gap:.4rem;margin:.4rem 0 1rem}"
        "nav a{color:var(--text);text-decoration:none;background:var(--card);border:1px solid var(--line);"
        "border-radius:999px;padding:.45rem .75rem}"
        "h1,h2{margin:.2rem 0 .6rem}h2{font-size:1.05rem}"
        ".card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:1rem;margin:0 0 1rem}"
        ".muted{color:var(--muted)}.warn{color:var(--warn);font-weight:700}"
        ".badge{display:inline-block;border-radius:999px;padding:.1rem .55rem;font-size:.85rem}"
        ".badge.healthy{background:#143d2c;color:var(--ok)}"
        ".badge.starting{background:#3d3414;color:var(--warn)}"
        ".badge.unhealthy{background:#3d1418;color:var(--bad)}"
        ".badge.down{background:#2a313b;color:var(--down)}"
        ".table-wrap{overflow:auto;max-height:70vh}"
        "table{width:100%;border-collapse:collapse}"
        "td,th{border-bottom:1px solid var(--line);padding:.4rem;text-align:left;vertical-align:top}"
        "table.log{font-family:ui-monospace,monospace;font-size:.85rem}"
        "table.log th{position:sticky;top:0;background:#243044}"
        "table.log td{white-space:pre-wrap;word-break:break-word}"
        "pre,code{font-family:ui-monospace,monospace}"
        "pre{white-space:pre-wrap;word-break:break-word;background:#121a24;padding:.6rem;max-height:40vh;overflow:auto}"
        "input,select,button{font:inherit;max-width:100%;background:#121a24;color:var(--text);"
        "border:1px solid var(--line);border-radius:8px;padding:.35rem .5rem}"
        "button{background:#24406a;cursor:pointer}"
        "a{color:#9dc1ff}"
        "form{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:1rem;margin:0 0 1rem}"
        "form label{display:block;margin:.45rem 0}"
        ".fp{background:#121a24;border:1px solid var(--line);border-radius:8px;padding:.6rem;word-break:break-all}"
        "details{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:.6rem .8rem;margin:.5rem 0}"
        "summary{cursor:pointer;font-weight:600}"
        "@media(max-width:640px){nav{flex-direction:column}h1{font-size:1.3rem}"
        "input,select,button{width:100%;box-sizing:border-box}}"
        "</style><body>"
        f"<h1>{esc(title)}</h1>{nav()}{body}</body></html>"
    )


def badge(health, status):
    key = (health or "").lower()
    labels = {"healthy": "정상", "starting": "시작 중", "unhealthy": "비정상"}
    if key in labels:
        return f"<span class='badge {key}'>{labels[key]}</span>"
    if (status or "").lower() == "running":
        return "<span class='badge healthy'>실행</span>"
    return "<span class='badge down'>중지</span>"


def log_table(lines):
    rows = []
    for index, line in enumerate(lines, 1):
        rows.append(f"<tr><td>{index}</td><td>{esc(line)}</td></tr>")
    if not rows:
        rows.append("<tr><td></td><td class='muted'>줄 없음</td></tr>")
    return (
        "<div class='table-wrap'><table class='log'><thead><tr><th>#</th><th>내용</th></tr></thead>"
        "<tbody id='logbody'>"
        + "".join(rows)
        + "</tbody></table></div>"
    )


def load_status():
    path = os.path.join(ADMIN_DATA, "status.json")
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return None
    return data if isinstance(data, dict) else None


def page_status():
    data = load_status()
    if not data:
        return shell("상태", "<p>스냅샷이 없습니다. 호스트의 <code>webtop health-watch</code> 가 약 2분마다 만듭니다.</p>")
    pct = data.get("disk_free_pct")
    low = bool(data.get("disk_low")) or (isinstance(pct, int) and pct < 15)
    disk = f"디스크 여유 {esc(pct)}%" if pct is not None else "디스크 여유 알 수 없음"
    if low:
        disk = f"<p class='warn'>{disk}. 15% 미만입니다.</p>"
    else:
        disk = f"<p>{disk}</p>"
    rows = []
    for item in data.get("containers") or []:
        if not isinstance(item, dict):
            continue
        oom = "예" if item.get("oom") else ""
        rows.append(
            "<tr><td>{}</td><td>{}</td><td>{}</td><td>{}</td><td>{}</td><td>{}</td><td>{}</td></tr>".format(
                esc(item.get("name")),
                badge(item.get("health"), item.get("status")),
                esc(item.get("cpu")),
                esc(item.get("mem")),
                esc(item.get("restarts")),
                esc(oom),
                esc(item.get("started")),
            )
        )
    table = (
        "<div class='table-wrap'><table><thead><tr><th>컨테이너</th><th>헬스</th><th>CPU</th><th>메모리</th>"
        "<th>재시작</th><th>OOM</th><th>시작</th></tr></thead><tbody>"
        + "".join(rows)
        + "</tbody></table></div>"
    )
    events = data.get("events") or []
    event_text = "\n".join(redact_line(str(line)) for line in events[-30:])
    limits = data.get("limits") or {}
    limit_text = " ".join(f"{esc(key)}={esc(value)}" for key, value in limits.items())
    body = (
        "<section class='card'>"
        f"<p class='muted'>수집 {esc(data.get('generated') or '-')}</p>"
        f"<p>한도 {limit_text}</p>{disk}</section>"
        f"<section class='card'>{table}</section>"
        "<section class='card'><h2>최근 헬스 기록</h2>"
        f"<pre>{esc(event_text) or '없음'}</pre></section>"
        "<p class='muted'>컨테이너는 여기서 재시작하지 않습니다.</p>"
    )
    return shell("상태", body)


def load_run():
    path = os.path.join(ADMIN_DATA, "update-status.json")
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return None
    return data if isinstance(data, dict) else None


def load_version_check():
    path = os.path.join(ADMIN_DATA, "version-check.json")
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return None
    return data if isinstance(data, dict) else None


def version_view():
    cached = load_version_check() or {}
    status = (load_status() or {}).get("version") or {}
    checked = cached.get("checked_at")
    try:
        checked = int(checked)
    except (TypeError, ValueError):
        checked = 0
    age = int(time.time()) - checked if checked else -1
    run = load_run() or {}
    pending = os.path.exists(os.path.join(ADMIN_REQUESTS, "check.request")) or (
        run.get("action") == "check" and run.get("state") in ("running", "queued")
    )
    word = cached.get("update") or status.get("update") or "확인 안 됨"
    return {
        "rev": cached.get("rev") or status.get("rev") or "unknown",
        "variant": cached.get("variant") or status.get("variant") or "unknown",
        "update": word,
        "checked_at": cached.get("checked_at_text") or "",
        "age": age,
        "result": cached.get("result") or "",
        "error": cached.get("error") or "",
        "pending": pending,
        "state": "queued" if pending else "idle",
    }


def version_json():
    view = version_view()
    view["pending"] = bool(view["pending"])
    view["max_age"] = check_max_age()
    return json.dumps(view, ensure_ascii=False)


def page_update(token="", result=""):
    view = version_view()
    word = view["update"]
    klass = " class='warn'" if word == "업데이트 있음" else ""
    run = load_run() or {}
    state = run.get("state") or ""
    notice = {
        "queued": "요청을 남겼습니다. 호스트가 곧 실행합니다.",
        "pending": "이미 대기 중인 요청이 있습니다.",
        "running": "업데이트가 이미 실행 중입니다.",
        "invalid": "요청을 남기지 못했습니다.",
    }.get(result, "")
    form = ""
    if state != "running" and result != "pending":
        form = (
            "<form method='post' action='/admin/update'>"
            f"<input type='hidden' name='csrf' value='{esc(token)}'>"
            "<p>저장소와 이미지를 업데이트합니다. 그동안 접속이 잠깐 끊길 수 있습니다.</p>"
            "<label><input type='checkbox' name='confirm' value='yes'> 실행을 확인합니다</label>"
            "<button>업데이트 요청</button></form>"
        )
    token_js = json.dumps(token)
    body = (
        "<section class='card' id='version'>"
        "<p class='muted'>처음에는 캐시를 보여 줍니다. 확인은 호스트가 하고, 이 페이지는 원격에 직접 묻지 않습니다.</p>"
        "<p id='ver-state' class='muted'></p>"
        f"<p>버전 <span id='ver-rev'>{esc(view['rev'])}</span></p>"
        f"<p>변형 <span id='ver-variant'>{esc(view['variant'])}</span></p>"
        f"<p id='ver-update'{klass}>업데이트 <span id='ver-word'>{esc(word)}</span></p>"
        f"<p class='muted'>마지막 확인 <span id='ver-at'>{esc(view['checked_at'] or '없음')}</span></p>"
        "<p class='muted'>호스트 트리거가 cron 이면 결과는 최대 1분이 걸릴 수 있습니다.</p>"
        "<form id='check-form' method='post' action='/admin/update/check'>"
        f"<input type='hidden' name='csrf' value='{esc(token)}'>"
        "<button>지금 확인</button></form>"
        "</section>"
        "<section class='card'><h2>업데이트 요청</h2>"
        f"<p>{esc(notice)}</p>{form}"
        "<pre id='run'></pre></section>"
        "<script>"
        f"var checkToken={token_js};var checkMaxAge={check_max_age()};var checkAge={view['age']};"
        f"var checkPending={'true' if view['pending'] else 'false'};"
        "function text(id,value){var el=document.getElementById(id);if(el)el.textContent=value||'';}"
        "function applyVersion(j){text('ver-rev',j.rev||'unknown');text('ver-variant',j.variant||'unknown');"
        "text('ver-word',j.update||'확인 안 됨');text('ver-at',j.checked_at||'없음');"
        "var word=document.getElementById('ver-update');if(word)word.className=(j.update==='업데이트 있음')?'warn':'';}"
        "function show(value){text('run',value);}"
        "function pollRun(){fetch('/admin/update/poll').then(function(r){return r.json()}).then(function(j){"
        "show(j.text||'');if(j.state==='running'||j.state==='queued')setTimeout(pollRun,3000);})"
        ".catch(function(){show('연결이 끊겼습니다. 다시 연결합니다.');setTimeout(pollRun,3000);});}"
        "function pollVersion(left){fetch('/admin/update/version').then(function(r){return r.json()}).then(function(j){"
        "applyVersion(j);text('ver-state',(j.state==='running'||j.state==='queued'||j.pending)?'확인 중…':'');"
        "if((j.state==='running'||j.state==='queued'||j.pending)&&left>0)setTimeout(function(){pollVersion(left-1);},3000);"
        "}).catch(function(){text('ver-state','연결이 끊겼습니다. 다시 연결합니다.');"
        "if(left>0)setTimeout(function(){pollVersion(left-1);},3000);});}"
        "function askCheck(){text('ver-state','확인 중…');"
        "fetch('/admin/update/check',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},"
        "body:'ajax=1&csrf='+encodeURIComponent(checkToken)}).then(function(){pollVersion(30);})"
        ".catch(function(){text('ver-state','연결이 끊겼습니다. 다시 연결합니다.');pollVersion(30);});}"
        "if(checkPending){text('ver-state','확인 중…');pollVersion(30);}"
        "else if(checkAge<0||checkAge>checkMaxAge){askCheck();}"
        "pollRun();</script>"
    )
    return shell("업데이트", body)


def update_poll_json():
    run = load_run() or {}
    lines = []
    path = os.path.join(ADMIN_DATA, "update-run.log")
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = [redact_line(line) for line in deque(handle, maxlen=40)]
    except OSError:
        lines = []
    state = str(run.get("state") or "")
    text = "\n".join(
        [
            f"상태 {state or '-'}",
            f"작업 {run.get('action') or '-'}",
            f"대상 {run.get('target') or '-'}",
            f"시작 {run.get('started') or '-'}",
            f"끝 {run.get('finished') or '-'}",
            f"이전 {run.get('before') or '-'}",
            f"이후 {run.get('after') or '-'}",
            f"요청자 {run.get('cn') or '-'}",
            run.get("error") or "",
            *lines,
            *preview_lines(),
        ]
    ).strip()
    return json.dumps({"state": state, "text": text}, ensure_ascii=False)


def preview_lines():
    path = os.path.join(ADMIN_DATA, "prune-preview.txt")
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return [redact_line(line) for line in deque(handle, maxlen=60)]
    except OSError:
        return []


CN_RE = re.compile(r"^[A-Za-z0-9._@-]{1,64}$")
AT_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4}$")


def safe_cn(cn):
    text = (cn or "").strip()
    if CN_RE.fullmatch(text):
        return text
    return "-"


REQUEST_FILES = {
    "check": "check.request",
    "update": "update.request",
    "restart": "restart.request",
    "recreate": "recreate.request",
    "prune-preview": "prune-preview.request",
    "prune": "prune.request",
}
RESTART_TARGETS = ("webtop", "nginx", "certadmin", "filebrowser")


def pending_request():
    os.makedirs(ADMIN_REQUESTS, exist_ok=True)
    return any(os.path.exists(os.path.join(ADMIN_REQUESTS, name)) for name in REQUEST_FILES.values())


def submit_action(action, cn, target=""):
    if action not in REQUEST_FILES:
        return "invalid"
    if action == "restart":
        if target not in RESTART_TARGETS:
            return "invalid"
    elif target:
        return "invalid"
    run = load_run() or {}
    if run.get("state") == "running":
        return "running"
    if pending_request():
        return "pending"
    stamp = datetime.now(JST).strftime("%Y-%m-%dT%H:%M:%S%z")
    lines = [f"action={action}", f"at={stamp}", f"cn={safe_cn(cn)}"]
    if action == "restart":
        lines.append(f"target={target}")
    path = os.path.join(ADMIN_REQUESTS, REQUEST_FILES[action])
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")
    os.replace(tmp, path)
    return "queued"


def submit_update(cn):
    return submit_action("update", cn)


def page_actions(token="", result=""):
    run = load_run() or {}
    state = run.get("state") or ""
    notice = {
        "queued": "요청을 남겼습니다. 호스트가 곧 실행합니다.",
        "pending": "이미 대기 중인 요청이 있습니다.",
        "running": "다른 작업이 실행 중입니다.",
        "invalid": "확인에 실패했거나 대상이 올바르지 않습니다.",
    }.get(result, "")
    options = "".join(f"<option value='{esc(name)}'>{esc(name)}</option>" for name in RESTART_TARGETS)
    blocked = state == "running" or result == "pending"
    forms = ""
    if not blocked:
        forms = (
            "<form method='post' action='/admin/actions'>"
            f"<input type='hidden' name='csrf' value='{esc(token)}'>"
            "<input type='hidden' name='action' value='restart'>"
            f"<label>다시 시작할 컨테이너 <select name='target'>{options}</select></label>"
            "<label><input type='checkbox' name='confirm' value='yes'> 이 컨테이너 재시작을 확인합니다</label>"
            "<button>재시작 요청</button></form>"
            "<form method='post' action='/admin/actions'>"
            f"<input type='hidden' name='csrf' value='{esc(token)}'>"
            "<input type='hidden' name='action' value='recreate'>"
            "<p>스택을 중지한 뒤 다시 시작합니다. 접속이 끊깁니다.</p>"
            "<label><input type='checkbox' name='confirm' value='yes'> 스택 재생성을 확인합니다</label>"
            "<button>스택 재생성 요청</button></form>"
            "<form method='post' action='/admin/actions'>"
            f"<input type='hidden' name='csrf' value='{esc(token)}'>"
            "<input type='hidden' name='action' value='prune-preview'>"
            "<label><input type='checkbox' name='confirm' value='yes'> 지울 이미지 목록만 확인합니다</label>"
            "<button>정리 미리보기</button></form>"
            "<form method='post' action='/admin/actions'>"
            f"<input type='hidden' name='csrf' value='{esc(token)}'>"
            "<input type='hidden' name='action' value='prune'>"
            "<p>우리 이미지 중 컨테이너가 쓰지 않는 것만 지웁니다.</p>"
            "<label><input type='checkbox' name='confirm' value='yes'> 이미지 정리를 확인합니다</label>"
            "<button>정리 실행</button></form>"
        )
    body = (
        "<section class='card'><h2>호스트 작업</h2>"
        "<p class='muted'>요청 파일만 남깁니다. 도커 소켓은 이 컨테이너에 없습니다.</p>"
        f"<p>{esc(notice)}</p>{forms}"
        "<pre id='run'></pre></section>"
        "<script>function show(text){var el=document.getElementById('run');if(el)el.textContent=text||'';}"
        "function poll(){fetch('/admin/actions/poll').then(function(r){return r.json()}).then(function(j){"
        "show(j.text||'');if(j.state==='running'||j.state==='queued')setTimeout(poll,3000);})"
        ".catch(function(){show('연결이 끊겼습니다. 다시 연결합니다.');setTimeout(poll,3000);});}"
        "poll();</script>"
    )
    return shell("작업", body)


def _safe_join(root, name):
    if not name or "/" in name or name.startswith("."):
        return None
    path = os.path.join(root, name)
    root_real = os.path.realpath(root)
    path_real = os.path.realpath(path)
    if path_real != root_real and not path_real.startswith(root_real + os.sep):
        return None
    return path


def log_files(basename):
    root = LOG_DIR
    found = []
    try:
        names = os.listdir(root)
    except OSError:
        names = []
    numbered = []
    for name in names:
        if name == basename:
            continue
        rest = ""
        if name.startswith(basename + "."):
            rest = name[len(basename) + 1 :]
        else:
            continue
        gz = rest.endswith(".gz")
        if gz:
            rest = rest[:-3]
        if rest.isdigit():
            numbered.append((int(rest), name))
    for _index, name in sorted(numbered, reverse=True):
        path = _safe_join(root, name)
        if path and os.path.isfile(path):
            found.append(path)
    current = _safe_join(root, basename)
    if current and os.path.isfile(current):
        found.append(current)
    return found


def export_path(filename):
    if filename not in EXPORT_FILES:
        return None
    path = _safe_join(os.path.join(ADMIN_DATA, "containers"), filename)
    if path and os.path.isfile(path):
        return path
    return None


def iter_file_lines(path):
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rt", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            yield line.rstrip("\n")


def parse_stamp(line):
    token = (line or "").split(" ", 1)[0]
    if not token:
        return None
    if token.endswith("Z") and "T" in token:
        base = token[:-1]
        for fmt in ("%Y-%m-%dT%H:%M:%S", "%Y-%m-%dT%H:%M:%S.%f"):
            try:
                return datetime.strptime(base, fmt).replace(tzinfo=timezone.utc)
            except ValueError:
                continue
    for fmt in ("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%S.%f%z"):
        try:
            return datetime.strptime(token, fmt)
        except ValueError:
            continue
    return None


def fmt_jst(moment):
    return moment.astimezone(JST).strftime("%m/%d %H:%M")


def span_for_paths(paths):
    first = None
    last = None
    if not paths:
        return None
    for line in iter_file_lines(paths[0]):
        first = parse_stamp(line)
        if first:
            break
    for line in deque(iter_file_lines(paths[-1]), maxlen=1):
        last = parse_stamp(line)
    if not first or not last:
        return None
    return f"{fmt_jst(first)} ~ {fmt_jst(last)}"


def source_paths(source):
    if source == "all":
        paths = []
        for name in EXPORT_FILES:
            path = export_path(name)
            if path:
                paths.append(path)
        return paths
    if source == "errors":
        paths = []
        for key in ("access", "error", "certadmin", "health"):
            paths.extend(log_files(FILE_SOURCES[key]))
        return paths
    if source in FILE_SOURCES:
        return log_files(FILE_SOURCES[source])
    if source in CONTAINER_FILES:
        path = export_path(CONTAINER_FILES[source])
        return [path] if path else []
    return []


def source_span(source):
    text = span_for_paths(source_paths(source))
    return text or "데이터 없음"


def parse_user_time(text, now):
    text = (text or "").strip()
    if not text:
        return None
    now = now.astimezone(JST)
    match = re.fullmatch(r"(\d{1,2}):(\d{2})", text)
    if match:
        hour, minute = int(match.group(1)), int(match.group(2))
        if hour > 23 or minute > 59:
            return None
        return now.replace(hour=hour, minute=minute, second=0, microsecond=0)
    match = re.fullmatch(r"(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})", text)
    if match:
        month, day, hour, minute = (int(match.group(i)) for i in range(1, 5))
        try:
            return datetime(now.year, month, day, hour, minute, tzinfo=JST)
        except ValueError:
            return None
    match = re.fullmatch(r"(\d{4})-(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})", text)
    if match:
        year, month, day, hour, minute = (int(match.group(i)) for i in range(1, 6))
        try:
            return datetime(year, month, day, hour, minute, tzinfo=JST)
        except ValueError:
            return None
    return None


def window_for(preset, start_text, end_text, now=None):
    now = now or datetime.now(JST)
    now = now.astimezone(JST)
    if preset == "today":
        start = now.replace(hour=0, minute=0, second=0, microsecond=0)
        return start, now
    if preset == "yesterday":
        end = now.replace(hour=0, minute=0, second=0, microsecond=0)
        return end - timedelta(days=1), end
    if preset in ("1h", "6h", "24h"):
        hours = int(preset[:-1])
        return now - timedelta(hours=hours), now
    start = parse_user_time(start_text, now)
    if start is None:
        return None
    end = parse_user_time(end_text, now) if end_text.strip() else now
    if end is None:
        return None
    return start, end


def format_access(line):
    status = re.search(r"status=(\d+)", line)
    if not status:
        return redact_line(line), None
    code = int(status.group(1))
    client = re.search(r"client=([^\s]+)", line)
    country = re.search(r'country="([^"]*)"', line)
    method = re.search(r"method=([A-Z]+)", line)
    uri = re.search(r'uri="([^"]*)"', line)
    upstream = re.search(r"upstream_time=([0-9.]+)", line)
    moment = parse_stamp(line)
    when = fmt_jst(moment) if moment else (line.split(" ", 1)[0] if line else "")
    path = (uri.group(1) if uri else "-").split("?", 1)[0]
    text = "{}  ip={}  country={}  {} {}  status={}  upstream={}".format(
        when,
        mask_ip(client.group(1) if client else ""),
        country.group(1) if country else "-",
        method.group(1) if method else "-",
        path,
        code,
        upstream.group(1) if upstream else "-",
    )
    return text, code


def line_is_error(line):
    if "status=" in line and "client=" in line:
        _text, code = format_access(line)
        return code is not None and code >= 400
    if "reason=oom" in line or "reason=restart" in line or "reason=backoff" in line:
        return True
    return re.search(r"\b(error|fatal|crit|emerg|oom)\b", line.lower()) is not None


def display_line(source, line, path):
    if source in ("access", "errors") and "status=" in line and "client=" in line:
        text, _code = format_access(line)
        return text
    prefix = ""
    if source == "all":
        prefix = "[" + os.path.basename(path).removesuffix(".log") + "] "
    return prefix + redact_line(line)


def collect_lines(source, start, end, errors_only, page):
    page = max(1, min(page, PAGE_MAX))
    need = page * LINE_CAP
    matched = []
    unstamped = []
    scanned = 0
    truncated = False
    saw_inside = False
    newest = None
    oldest = None
    want_errors = errors_only or source == "errors"
    for path in source_paths(source):
        for line in iter_file_lines(path):
            scanned += 1
            if scanned > SCAN_CAP:
                truncated = True
                break
            moment = parse_stamp(line)
            if moment is None:
                unstamped.append((path, line))
                continue
            oldest = oldest or moment
            newest = moment
            if moment < start or moment > end:
                continue
            saw_inside = True
            if want_errors and not line_is_error(line):
                continue
            matched.append(display_line(source, line, path))
            if len(matched) > need:
                break
        if truncated or len(matched) > need:
            break
    if oldest is None and unstamped:
        saw_inside = True
        for path, line in unstamped:
            if want_errors and not line_is_error(line):
                continue
            matched.append(display_line(source, line, path))
            if len(matched) > need:
                break
    start_at = (page - 1) * LINE_CAP
    page_lines = matched[start_at:start_at + LINE_CAP]
    has_more = len(matched) > start_at + LINE_CAP
    span = f"{fmt_jst(oldest)} ~ {fmt_jst(newest)}" if oldest and newest else None
    return page_lines, has_more, truncated, span, not saw_inside and not page_lines


def tail_lines(source):
    paths = source_paths(source if source != "errors" else "error")
    if source == "all":
        paths = source_paths("all")
    if not paths:
        return []
    path = paths[-1]
    buf = deque(maxlen=TAIL_CAP)
    for line in iter_file_lines(path):
        buf.append(display_line(source, line, path))
    return list(buf)


def page_logs(query):
    source = qget(query, "source", "access")
    known = {key for key, _label in SOURCE_LABELS}
    if source not in known:
        source = "access"
    preset = qget(query, "preset", "1h")
    if preset not in {key for key, _label in PRESETS}:
        preset = "1h"
    errors_only = qget(query, "errors") == "1"
    live = qget(query, "live") == "1"
    try:
        page = int(qget(query, "page", "1") or "1")
    except ValueError:
        page = 1
    start_text = qget(query, "start")
    end_text = qget(query, "end")
    window = window_for(preset, start_text, end_text)
    note = ""
    lines = []
    has_more = False
    if window is None:
        note = "<p class='warn'>시작 시각을 읽지 못했습니다. 예: 11-30 14:00, 2026-11-30 14:00, 14:00</p>"
    else:
        start, end = window
        lines, has_more, truncated, span, outside = collect_lines(source, start, end, errors_only, page)
        shown = span or source_span(source)
        if not lines and outside:
            note = f"<p class='warn'>요청한 기간은 데이터 밖입니다. {esc(shown)}</p>"
        elif not lines:
            note = f"<p>그 기간의 줄이 없습니다. {esc(shown)}</p>"
        else:
            note = f"<p>가진 기간 {esc(shown)}</p>"
        if truncated:
            note += "<p>줄이 많아 앞부분만 봅니다.</p>"
    options = "".join(
        f"<option value='{esc(key)}'{' selected' if key == source else ''}>{esc(label)}</option>"
        for key, label in SOURCE_LABELS
    )
    presets = "".join(
        f"<option value='{esc(key)}'{' selected' if key == preset else ''}>{esc(label)}</option>"
        for key, label in PRESETS
    )
    ranges = "".join(f"<li>{esc(label)}: {esc(source_span(key))}</li>" for key, label in SOURCE_LABELS)
    checked_err = " checked" if errors_only else ""
    checked_live = " checked" if live else ""
    pager = ""
    if page > 1:
        pager += f"<a href='?source={esc(source)}&preset={esc(preset)}&errors={'1' if errors_only else '0'}&page={page - 1}'>이전</a> "
    if has_more:
        pager += f"<a href='?source={esc(source)}&preset={esc(preset)}&errors={'1' if errors_only else '0'}&page={page + 1}'>다음</a>"
    script = ""
    if live:
        script = (
            "<script>function fill(lines){var body=document.getElementById('logbody');if(!body)return;"
            "while(body.firstChild)body.removeChild(body.firstChild);"
            "(lines||[]).forEach(function(line,i){var tr=document.createElement('tr');"
            "var a=document.createElement('td');var b=document.createElement('td');"
            "a.textContent=String(i+1);b.textContent=line;tr.appendChild(a);tr.appendChild(b);body.appendChild(tr);});}"
            "setInterval(function(){fetch('/admin/logs/poll?source='+encodeURIComponent(%s))"
            ".then(function(r){return r.json()}).then(function(j){fill(j.lines||[])})"
            ".catch(function(){})},5000)</script>"
            % json.dumps(source)
        )
    body = (
        "<ul>" + ranges + "</ul>"
        "<form method='get' action='/admin/logs'>"
        f"<label>원본 <select name='source'>{options}</select></label>"
        f"<label>기간 <select name='preset'>{presets}</select></label>"
        f"<label>시작 <input name='start' value='{esc(start_text)}' placeholder='11-30 14:00'></label>"
        f"<label>끝 <input name='end' value='{esc(end_text)}' placeholder='비우면 지금'></label>"
        f"<label><input type='checkbox' name='errors' value='1'{checked_err}> 에러만</label>"
        f"<label><input type='checkbox' name='live' value='1'{checked_live}> 실시간</label>"
        "<button>보기</button></form>"
        + "<section class='card'>"
        + note
        + log_table(lines)
        + pager
        + "</section>"
        + script
    )
    return shell("로그", body)


def poll_json(query):
    source = qget(query, "source", "access")
    known = {key for key, _label in SOURCE_LABELS}
    if source not in known:
        source = "access"
    payload = {"lines": tail_lines(source)}
    return json.dumps(payload, ensure_ascii=False)


def build_status(admin_dir, meta_path, rows_path):
    meta = {}
    try:
        with open(meta_path, encoding="utf-8") as handle:
            for line in handle:
                if "=" not in line:
                    continue
                key, value = line.rstrip("\n").split("=", 1)
                meta[key] = value
    except OSError:
        meta = {}
    containers = []
    try:
        with open(rows_path, encoding="utf-8") as handle:
            for line in handle:
                parts = line.rstrip("\n").split("|")
                if len(parts) < 8:
                    continue
                name, status, health, oom, restarts, started, cpu, mem = parts[:8]
                try:
                    restart_count = int(restarts)
                except ValueError:
                    restart_count = 0
                containers.append(
                    {
                        "name": name,
                        "status": status,
                        "health": health,
                        "oom": oom == "true",
                        "restarts": restart_count,
                        "started": started,
                        "cpu": cpu,
                        "mem": mem,
                    }
                )
    except OSError:
        containers = []
    events = []
    health_log = os.path.join(os.path.dirname(admin_dir.rstrip(os.sep)), "health.log")
    try:
        with open(health_log, encoding="utf-8", errors="replace") as handle:
            events = [redact_line(line) for line in deque(handle, maxlen=20)]
    except OSError:
        events = []
    try:
        pct = int(meta.get("disk_free_pct", ""))
    except ValueError:
        pct = None
    payload = {
        "generated": meta.get("generated", ""),
        "disk_free_pct": pct,
        "disk_low": meta.get("disk_low") == "1" or (pct is not None and pct < 15),
        "limits": {
            "webtop": meta.get("limit_webtop", ""),
            "nginx": meta.get("limit_nginx", ""),
            "certadmin": meta.get("limit_certadmin", ""),
        },
        "version": {
            "rev": meta.get("rev", ""),
            "variant": meta.get("variant", ""),
            "update": meta.get("update", ""),
        },
        "containers": containers,
        "events": events,
    }
    dest = os.path.join(admin_dir, "status.json")
    tmp = dest + ".tmp"
    os.makedirs(admin_dir, exist_ok=True)
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False)
        handle.write("\n")
    os.replace(tmp, dest)


def one_line(value):
    return (value or "").replace("\n", " ").replace("\r", "")[:160]


def write_run_status(directory, state, started, finished, before, after, cn, error, action="", target=""):
    if state not in ("queued", "running", "success", "failed"):
        raise SystemExit("bad state")
    cn = safe_cn(cn)
    if action not in ("", "check", "update", "restart", "recreate", "prune-preview", "prune"):
        action = "-"
    if target not in ("", "webtop", "nginx", "certadmin", "filebrowser"):
        target = "-"
    payload = {
        "state": state,
        "action": action,
        "target": target,
        "started": one_line(started),
        "finished": one_line(finished),
        "before": one_line(before),
        "after": one_line(after),
        "cn": cn,
        "error": one_line(error),
    }
    os.makedirs(directory, exist_ok=True)
    dest = os.path.join(directory, "update-status.json")
    tmp = dest + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False)
        handle.write("\n")
    os.replace(tmp, dest)
    stamp = one_line(finished) or one_line(started) or "-"
    with open(os.path.join(directory, "update-run.log"), "a", encoding="utf-8") as handle:
        handle.write(
            f"{stamp} state={state} action={action} target={target or '-'} cn={cn} "
            f"before={payload['before']} after={payload['after']}\n"
        )


def write_version_check(directory, checked_at, checked_text, result, error, rev, variant, update):
    if result not in ("current", "behind", "dirty", "error", "skipped"):
        result = "error"
    try:
        stamp = int(checked_at)
    except (TypeError, ValueError):
        stamp = 0
    payload = {
        "checked_at": stamp,
        "checked_at_text": one_line(checked_text),
        "result": result,
        "error": one_line(error),
        "rev": one_line(rev),
        "variant": one_line(variant),
        "update": one_line(update),
    }
    os.makedirs(directory, exist_ok=True)
    dest = os.path.join(directory, "version-check.json")
    tmp = dest + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False)
        handle.write("\n")
    os.replace(tmp, dest)


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


# Fixed names only. Request paths are never joined onto these.
API_SOURCES = {
    "webtop": ("admin", os.path.join("containers", "webtop.log")),
    "nginx": ("admin", os.path.join("containers", "webtop-nginx.log")),
    "access": ("logs", "access.log"),
    "error": ("logs", "error.log"),
    "stream": ("logs", "stream.log"),
    "health": ("logs", "health.log"),
    "update": ("logs", "update.log"),
    "certadmin": ("logs", "certadmin.log"),
    "oom": ("admin", "oom.log"),
}


def api_source_path(source):
    spec = API_SOURCES.get(source)
    if spec is None:
        return None
    base = os.path.realpath(ADMIN_DATA if spec[0] == "admin" else LOG_DIR)
    path = os.path.realpath(os.path.join(base, spec[1]))
    if path != base and not path.startswith(base + os.sep):
        return None
    return path


def parse_lines(raw):
    if raw is None or raw == "":
        return 200
    if not re.fullmatch(r"[0-9]+", str(raw)):
        raise ApiError(400, "bad lines")
    count = int(raw)
    if count < 1:
        raise ApiError(400, "bad lines")
    return min(count, 2000)


def parse_since(raw):
    raw = (raw or "").strip()
    if not raw:
        return None
    match = re.fullmatch(r"(\d{1,6})([hm])", raw)
    if match:
        amount = int(match.group(1))
        seconds = amount * 3600 if match.group(2) == "h" else amount * 60
        return time.time() - seconds
    token = raw.replace("Z", "+00:00")
    if re.fullmatch(r".*[+-]\d{4}$", token):
        token = token[:-2] + ":" + token[-2:]
    try:
        return datetime.fromisoformat(token).timestamp()
    except ValueError as exc:
        raise ApiError(400, "bad since") from exc


def line_epoch(line):
    token = line.split(" ", 1)[0].strip()
    if not token:
        return None
    token = token.replace("Z", "+00:00")
    if re.fullmatch(r".*[+-]\d{4}$", token):
        token = token[:-2] + ":" + token[-2:]
    try:
        return datetime.fromisoformat(token).timestamp()
    except ValueError:
        return None


def read_tail(path):
    if not path:
        return []
    try:
        with open(path, "rb") as handle:
            handle.seek(0, os.SEEK_END)
            size = handle.tell()
            handle.seek(max(0, size - 2_000_000))
            data = handle.read()
    except OSError:
        return []
    text = data.decode("utf-8", "replace")
    if size > 2_000_000 and "\n" in text:
        text = text.split("\n", 1)[1]
    return text.splitlines()


def redact_api_line(line):
    text = redact_line(line)
    secret = os.environ.get("CERTADMIN_PROXY_SECRET", "")
    if secret:
        text = text.replace(secret, "***")
    return text


def api_health():
    status = None
    path = os.path.join(ADMIN_DATA, "status.json")
    try:
        with open(path, encoding="utf-8") as handle:
            status = json.loads(handle.read(1_000_000))
    except (OSError, json.JSONDecodeError):
        status = None
    return {"status": status, "sources": list(API_SOURCES)}


def api_logs(query):
    source = qget(query, "source", "access")
    if source not in API_SOURCES or api_source_path(source) is None:
        raise ApiError(400, "bad source")
    fmt = qget(query, "format", "json") or "json"
    if fmt not in ("json", "text"):
        raise ApiError(400, "bad format")
    limit = parse_lines(qget(query, "lines", ""))
    cutoff = parse_since(qget(query, "since", ""))
    rows = []
    for line in read_tail(api_source_path(source)):
        if cutoff is not None:
            stamp = line_epoch(line)
            if stamp is not None and stamp < cutoff:
                continue
        rows.append(redact_api_line(line))
    rows = rows[-limit:]
    if fmt == "text":
        body = "\n".join(rows)
        if rows:
            body += "\n"
        return body, "text/plain; charset=utf-8"
    payload = {"source": source, "lines": rows}
    return json.dumps(payload, ensure_ascii=False) + "\n", "application/json; charset=utf-8"


def main(argv):
    if len(argv) >= 2 and argv[1] == "--redact":
        for line in sys.stdin:
            sys.stdout.write(redact_line(line) + "\n")
        return 0
    if len(argv) == 5 and argv[1] == "--build-status":
        build_status(argv[2], argv[3], argv[4])
        return 0
    if argv[1] == "--write-run-status" and len(argv) in (10, 12):
        write_run_status(*argv[2:])
        return 0
    if len(argv) == 10 and argv[1] == "--write-version-check":
        write_version_check(*argv[2:])
        return 0
    sys.stderr.write("usage: dashboard.py --redact | --build-status DIR META ROWS | --write-run-status ...\n")
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
