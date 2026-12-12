#!/bin/sh
# Decide whether the nginx image should be pushed.
# usage: nginx-publish-decide.sh <event> <local-fingerprint> <remote-fingerprint>
# exit 0 publish, exit 2 skip (scheduled run, fingerprint unchanged)
set -eu

event=${1:-}
local_fp=${2:-}
remote_fp=${3:-}

case "$event" in
  push|workflow_dispatch) exit 0 ;;
esac

if [ -n "$local_fp" ] && [ "$local_fp" = "$remote_fp" ]; then
  exit 2
fi
exit 0
