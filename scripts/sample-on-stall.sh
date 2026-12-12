#!/bin/bash
# CI helper for the iPad UI tests. Usage: sample-on-stall.sh <simulator udid> <output dir>
#
# The app (in UI-test launches only) logs "WATCHDOG main thread hasn't answered for N s" while its
# main thread is stuck. A simulator app is a host process, so when a stall reaches 10 s this runs
# sample on it from the host and keeps the result, which shows where the main thread is.
# At most one sample per process every 20 s, and 8 in all.
udid="$1"; out="$2"
mkdir -p "$out"
last_pid=""; last_at=0; count=0
xcrun simctl spawn "$udid" log stream --level debug --style compact \
    --predicate 'subsystem == "com.toddw.Hashmark" AND category == "watchdog"' 2>/dev/null |
while IFS= read -r line; do
  case "$line" in *"hasn't answered for"*) ;; *) continue ;; esac
  secs=$(printf '%s' "$line" | sed -nE "s/.*hasn't answered for ([0-9]+)\.[0-9] s.*/\1/p")
  pid=$(printf '%s' "$line" | sed -nE 's/.*Hashmark\[([0-9]+):.*/\1/p')
  [ -n "$secs" ] && [ -n "$pid" ] || continue
  [ "$secs" -ge 10 ] || continue
  now=$(date +%s)
  if [ "$pid" = "$last_pid" ] && [ $((now - last_at)) -lt 20 ]; then continue; fi
  [ "$count" -lt 8 ] || continue
  last_pid="$pid"; last_at="$now"; count=$((count + 1))
  file="$out/stall-$(date +%H%M%S)-pid$pid-$secs-s.txt"
  echo "stall of $secs s in pid $pid: sampling to $file"
  sample "$pid" 5 -file "$file" > /dev/null 2>&1 &
done
