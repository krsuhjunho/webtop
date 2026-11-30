#!/usr/bin/env bash
# The certadmin image must contain every local module it imports.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
app="$ROOT/deploy/certadmin"

python3 - "$app" <<'PY'
import ast
import pathlib
import sys

app = pathlib.Path(sys.argv[1])
docker = (app / "Dockerfile").read_text()
tree = ast.parse((app / "certadmin.py").read_text())
mods = set()
for node in ast.walk(tree):
    if isinstance(node, ast.Import):
        for alias in node.names:
            mods.add(alias.name.split(".", 1)[0])
    elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
        mods.add(node.module.split(".", 1)[0])
copies_all = "*.py" in docker or "\nCOPY . " in docker or "\nCOPY ./" in docker
missing = []
for mod in sorted(mods):
    filename = f"{mod}.py"
    if not (app / filename).is_file():
        continue
    if copies_all:
        continue
    if filename not in docker:
        missing.append(filename)
if missing:
    raise SystemExit("Dockerfile does not copy " + ", ".join(missing))
if "dashboard" not in mods:
    raise SystemExit("certadmin.py no longer imports dashboard")
print("dockerfile copies local imports")
PY

docker build -t webtop-certadmin:ci "$app"
docker run --rm --network none webtop-certadmin:ci python -c 'import certadmin'
echo "certadmin image import ok"
