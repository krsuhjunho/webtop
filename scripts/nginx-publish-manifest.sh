#!/bin/sh
# Print the amd64 and arm64 digests for the nginx manifest, one per line.
# A missing per-arch file is filled from the published tag.
# usage: nginx-publish-manifest.sh <artifact-dir> <image> <tag>
set -eu

root=${1:?}
image=${2:?}
tag=${3:?}

read_digest() {
  name=$1
  path="$root/$name/digest"
  if [ -f "$path" ]; then
    tr -d '[:space:]' <"$path"
    return 0
  fi
  printf ''
}

amd=$(read_digest nginx-amd64)
arm=$(read_digest nginx-arm64)

if [ -z "$amd" ] || [ -z "$arm" ]; then
  raw=$(docker buildx imagetools inspect --raw "${image}:${tag}")
  filled=$(printf '%s' "$raw" | python3 -c '
import json, sys
amd, arm = sys.argv[1], sys.argv[2]
data = json.load(sys.stdin)
for item in data.get("manifests", []):
    plat = item.get("platform") or {}
    if plat.get("os") != "linux":
        continue
    digest = item.get("digest") or ""
    if plat.get("architecture") == "amd64" and not amd:
        amd = digest
    if plat.get("architecture") == "arm64" and not arm:
        arm = digest
print(amd)
print(arm)
' "$amd" "$arm")
  amd=$(printf '%s\n' "$filled" | sed -n '1p')
  arm=$(printf '%s\n' "$filled" | sed -n '2p')
fi

case "$amd" in
  sha256:*) ;;
  *) echo "missing amd64 digest: ${amd}" >&2; exit 1 ;;
esac
case "$arm" in
  sha256:*) ;;
  *) echo "missing arm64 digest: ${arm}" >&2; exit 1 ;;
esac
printf '%s\n%s\n' "$amd" "$arm"
