#!/usr/bin/env bash
URL="http://localhost:8080/health"
INITIAL_DELAY=5    # wait for the app to start
INTERVAL=2         # seconds between checks
TIMEOUT=2          # timeout of a single check, seconds
THRESHOLD=3        # consecutive failures = confirmed failure
WINDOW=120         # monitoring window, seconds

echo "$(date +%T) monitoring started, initial delay ${INITIAL_DELAY}s"
sleep "$INITIAL_DELAY"

fails=0
end=$((SECONDS + WINDOW))
while [ $SECONDS -lt $end ]; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "$TIMEOUT" "$URL")
  if [ "$code" = "200" ]; then
    fails=0
    echo "$(date +%T) OK ($code)"
  else
    fails=$((fails + 1))
    echo "$(date +%T) FAIL ($code) $fails/$THRESHOLD"
    if [ $fails -ge $THRESHOLD ]; then
      echo "$(date +%T) THRESHOLD REACHED -> deployment failed"
      exit 1
    fi
  fi
  sleep "$INTERVAL"
done
echo "$(date +%T) monitoring window finished, new version is healthy"
