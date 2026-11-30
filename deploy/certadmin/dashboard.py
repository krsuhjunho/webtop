"""Read-only /admin/ pages. The process never talks to Docker."""

import gzip
import html
import json
import os
import re
import sys
from collections import deque
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

ADMIN_DATA = os.environ.get("ADMIN_DATA", "/admin-data")
LOG_DIR = os.environ.get("ADMIN_LOG_DIR", "/logs")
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
    )
    return "<nav>" + " ".join(f"<a href='{href}'>{esc(label)}</a>" for href, label in links) + "</nav>"


def shell(title, body):
    return (
        "<!DOCTYPE html><html lang='ko'><meta charset='utf-8'>"
        "<meta name='viewport' content='width=device-width, initial-scale=1'>"
        f"<title>{esc(title)}</title><style>"
        "body{font-family:sans-serif;margin:0 auto;padding:1rem;max-width:52rem;line-height:1.45}"
        "nav a{display:inline-block;margin:0 .6rem .6rem 0}"
        "table{width:100%;border-collapse:collapse}"
        "td,th{border-bottom:1px solid #ddd;padding:.35rem;text-align:left;vertical-align:top}"
        "pre,code{font-family:ui-monospace,monospace}"
        "pre{white-space:pre-wrap;word-break:break-word;background:#f6f6f6;padding:.6rem;max-height:70vh;overflow:auto}"
        ".warn{color:#8a4b00;font-weight:700}"
        "form label{display:block;margin:.4rem 0}"
        "input,select,button{font:inherit;max-width:100%}"
        "</style><body>"
        f"<h1>{esc(title)}</h1>{nav()}{body}</body></html>"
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
                esc(item.get("health") or item.get("status")),
                esc(item.get("cpu")),
                esc(item.get("mem")),
                esc(item.get("restarts")),
                esc(oom),
                esc(item.get("started")),
            )
        )
    table = (
        "<table><tr><th>컨테이너</th><th>헬스</th><th>CPU</th><th>메모리</th><th>재시작</th><th>OOM</th><th>시작</th></tr>"
        + "".join(rows)
        + "</table>"
    )
    events = data.get("events") or []
    event_text = "\n".join(redact_line(str(line)) for line in events[-30:])
    limits = data.get("limits") or {}
    limit_text = " ".join(f"{esc(key)}={esc(value)}" for key, value in limits.items())
    body = (
        f"<p>수집 {esc(data.get('generated') or '-')}</p>"
        f"<p>한도 {limit_text}</p>{disk}{table}"
        "<h2>최근 헬스 기록</h2>"
        f"<pre>{esc(event_text) or '없음'}</pre>"
        "<p>이 화면은 보기만 합니다. 재시작이나 업데이트는 하지 않습니다.</p>"
    )
    return shell("상태", body)


def page_update():
    data = load_status() or {}
    version = data.get("version") or {}
    word = version.get("update") or "확인 안 됨"
    klass = " class='warn'" if word == "업데이트 있음" else ""
    body = (
        "<p>캐시만 봅니다. 이 페이지는 원격에 묻지 않습니다.</p>"
        f"<p>버전 {esc(version.get('rev') or 'unknown')}</p>"
        f"<p>변형 {esc(version.get('variant') or 'unknown')}</p>"
        f"<p{klass}>업데이트 {esc(word)}</p>"
        f"<p>수집 {esc(data.get('generated') or '-')}</p>"
    )
    return shell("업데이트", body)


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
            "<script>setInterval(function(){fetch('/admin/logs/poll?source='+encodeURIComponent(%s))"
            ".then(function(r){return r.json()}).then(function(j){"
            "document.getElementById('tail').textContent=(j.lines||[]).join('\\n')})},5000)</script>"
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
        + note
        + f"<pre id='tail'>{esc(chr(10).join(lines))}</pre>"
        + pager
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


def main(argv):
    if len(argv) >= 2 and argv[1] == "--redact":
        for line in sys.stdin:
            sys.stdout.write(redact_line(line) + "\n")
        return 0
    if len(argv) == 5 and argv[1] == "--build-status":
        build_status(argv[2], argv[3], argv[4])
        return 0
    sys.stderr.write("usage: dashboard.py --redact | --build-status DIR META ROWS\n")
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
