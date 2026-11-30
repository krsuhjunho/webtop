#!/usr/bin/env bash
# Two-level menu: groups, dotted shortcut, stop confirmation, TTY colors.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FAIL=0

fail() {
  printf 'FAIL %s\n' "$*" >&2
  FAIL=1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/login-check.cache" <<'EOF'
repo=behind
image=current
EOF

export WEBTOP_LOGIN_CACHE="$tmp/login-check.cache"

help=$(bash "$ROOT/webtop.sh" help 2>&1) || fail "help failed"
printf '%s\n' "$help" | grep -q '상태/모니터링' || fail "help missed the monitoring group"
printf '%s\n' "$help" | grep -q '3.1' || fail "help missed the dotted shortcut"
printf '%s\n' "$help" | grep -q 'precheck' || fail "help dropped precheck"

pre=$(bash "$ROOT/webtop.sh" precheck 2>&1 || true)
printf '%s\n' "$pre" | grep -q '도구 확인' || fail "precheck command stopped working"

rev=$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || true)
flat=$(bash "$ROOT/webtop.sh" <<'EOF' 2>&1
9
1

0
EOF
)
printf '%s\n' "$flat" | grep -q '상태/모니터링' || fail "main menu missed groups: $flat"
printf '%s\n' "$flat" | grep -q '로그 보기' || fail "submenu missed logs: $flat"
printf '%s\n' "$flat" | grep -q '없는 번호입니다: 9' || fail "bad number was accepted: $flat"
printf '%s\n' "$flat" | grep -q '25) 스크립트 업데이트' && fail "flat menu is still drawn"
printf '%s\n' "$flat" | grep -q $'\033' && fail "piped menu printed color"
printf '%s\n' "$flat" | grep -q '업데이트 있음' || fail "header ignored the cache: $flat"
if [[ -n "$rev" ]]; then
  printf '%s\n' "$flat" | grep -q "$rev" || fail "header missed the commit: $flat"
fi

short=$(bash "$ROOT/webtop.sh" <<'EOF' 2>&1
5.1

0
EOF
)
printf '%s\n' "$short" | grep -q '도구 확인' || fail "shortcut 5.1 did not run precheck: $short"
printf '%s\n' "$short" | grep -q '설치/초기 설정' || fail "shortcut did not open its submenu: $short"
printf '%s\n' "$short" | grep -q '종료합니다' || fail "shortcut session did not exit: $short"

bad=$(bash "$ROOT/webtop.sh" <<'EOF' 2>&1
3.9
0
EOF
)
printf '%s\n' "$bad" | grep -q '없는 번호입니다: 3.9' || fail "bad shortcut was accepted: $bad"
printf '%s\n' "$bad" | grep -q '폐기할 장치' && fail "bad shortcut started revoke"

python3 - "$ROOT/webtop.sh" "$tmp/login-check.cache" <<'PY' || fail "interactive stop confirm failed"
import os, pty, select, sys, time, fcntl, termios
script, cache = sys.argv[1], sys.argv[2]
master, slave = pty.openpty()
def preexec():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
env = os.environ.copy()
env["WEBTOP_LOGIN_CACHE"] = cache
proc = os.fork()
if proc == 0:
    os.dup2(slave, 0)
    os.dup2(slave, 1)
    os.dup2(slave, 2)
    os.close(master)
    os.close(slave)
    preexec()
    os.execvpe("bash", ["bash", script], env)
os.close(slave)
buf = b""
seen = 0
def pump(sec):
    global buf
    end = time.time() + sec
    while time.time() < end:
        r, _, _ = select.select([master], [], [], 0.1)
        if master in r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                return
            if not chunk:
                return
            buf += chunk
def wait_for(text, sec):
    global seen
    end = time.time() + sec
    needle = text.encode()
    while time.time() < end:
        pump(0.1)
        idx = buf.find(needle, seen)
        if idx >= 0:
            seen = idx + len(needle)
            return True
    sys.stderr.write(buf.decode("utf-8", "replace"))
    return False
if not wait_for("번호:", 3):
    raise SystemExit("no menu")
if b"\x1b" not in buf:
    raise SystemExit("tty menu had no color")
if "업데이트 있음".encode() not in buf:
    raise SystemExit("tty header missed the cached update")
os.write(master, b"2\n")
if not wait_for("중지", 3):
    raise SystemExit("no stack menu")
os.write(master, b"2\n")
if not wait_for("스택을 중지할까요", 3):
    raise SystemExit("stop did not ask")
os.write(master, b"n\n")
if not wait_for("취소했습니다", 3):
    raise SystemExit("stop was not cancelled")
if not wait_for("Enter를 누르면 메뉴로", 3):
    raise SystemExit("stop did not return to the submenu pause")
os.write(master, b"\n")
if not wait_for("스택 관리", 3):
    raise SystemExit("did not stay in the stack menu")
os.write(master, b"0\n")
if not wait_for("설치/초기 설정", 3):
    raise SystemExit("did not return to the main menu")
os.write(master, b"0\n")
if not wait_for("종료합니다", 3):
    raise SystemExit("did not exit")
os.close(master)
_, status = os.waitpid(proc, 0)
if os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0:
    raise SystemExit(0)
raise SystemExit(f"menu exit {status}")
PY

if [[ "$FAIL" -ne 0 ]]; then
  printf 'menu regression failed\n' >&2
  exit 1
fi
printf 'menu regression ok\n'
