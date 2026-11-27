#!/bin/sh
# Run test binaries detached, headless, and never hang:
#   tools/watch-tests.sh <log> <binary>...
# Each output line is timestamped into <log>. A test that makes no progress for
# $STALL seconds (default 20) gets SIGSEGV: Zig's handler prints the stuck
# thread's stack trace into the log, and the run moves on. "DONE" ends the log.
log=$1; shift
stall=${STALL:-20}
: > "$log"
setsid sh -c '
log=$1; stall=$2; shift 2
for bin in "$@"; do
  echo "== $bin" >> "$log"
  env -u WAYLAND_DISPLAY PIPEWIRE_REMOTE=/nonexistent "$bin" 2>&1 |
    while IFS= read -r l; do echo "$(date +%s) $l"; done >> "$log" &
  pipe=$!
  last=$(wc -c < "$log"); idle=0
  while kill -0 $pipe 2>/dev/null; do
    sleep 1
    now=$(wc -c < "$log")
    if [ "$now" = "$last" ]; then idle=$((idle+1)); else idle=0; last=$now; fi
    if [ $idle -ge "$stall" ]; then
      echo "$(date +%s) STALL ${stall}s: SIGSEGV for a stack trace" >> "$log"
      pkill -SEGV -f "^$bin" ; sleep 3; pkill -KILL -f "^$bin"; idle=0
    fi
  done
done
echo "$(date +%s) DONE" >> "$log"
' sh "$log" "$stall" "$@" < /dev/null > /dev/null 2>&1 &
