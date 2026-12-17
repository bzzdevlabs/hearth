#!/bin/zsh
# Create a fresh work folder for one run of one task and print its path.
#   prepare.sh <runs root> <label> <task>
cd "$(dirname "$0")"
ROOT=$1; LABEL=$2; TASK=$3
[ -d "tasks/$TASK/seed" ] || { echo "unknown task $TASK" >&2; exit 1; }
W="$ROOT/$LABEL/$TASK/work"
rm -rf "$ROOT/$LABEL/$TASK"; mkdir -p "$W"; cp -R "tasks/$TASK/seed/." "$W/"
echo "$W"
