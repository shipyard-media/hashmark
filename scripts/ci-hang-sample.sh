#!/bin/bash
# Runs a command (an xcodebuild test run). If it prints nothing for HANG_SECONDS (default 150),
# the test host is hung: sample its stacks (they show what the main thread is blocked on), print
# them, and stop the run, instead of holding the job until its time limit.
# Usage: scripts/ci-hang-sample.sh xcodebuild test ...
quiet_limit=${HANG_SECONDS:-150}
log=$(mktemp)
"$@" > "$log" 2>&1 &
run=$!
tail -n +1 -f "$log" &
follow=$!
last=-1; quiet=0
while kill -0 "$run" 2>/dev/null; do
  sleep 10
  size=$(stat -f %z "$log")
  if [ "$size" = "$last" ]; then quiet=$((quiet + 10)); else quiet=0; last=$size; fi
  if [ "$quiet" -ge "$quiet_limit" ]; then
    echo "::error::no output for ${quiet}s: the test host is hung; sampling it"
    mkdir -p build
    for pid in $(pgrep -x Hashmark); do
      sample "$pid" 5 -file "build/hang-sample-$pid.txt" >/dev/null 2>&1
      echo "=== sample of Hashmark $pid (main thread first)"
      head -n 120 "build/hang-sample-$pid.txt"
    done
    pkill -x Hashmark
    kill "$run" 2>/dev/null
    wait "$run" 2>/dev/null
    kill "$follow" 2>/dev/null
    exit 124
  fi
done
wait "$run"
status=$?
sleep 1
kill "$follow" 2>/dev/null
exit $status
