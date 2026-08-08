#!/bin/bash
# benchmark.sh — load generator and timing harness for the asynchronous autograder.
#
# Spawns N concurrent clients. Each one submits a source file, receives a request
# ID, then polls until grading completes, timing the whole round trip. Reports
# throughput, success rate, and a latency distribution.
#
#   ./benchmark.sh -c 4                    # 4 concurrent clients, defaults elsewhere
#   ./benchmark.sh -c 8 -i 0.5 -f sol.cpp  # 8 clients, poll every 500ms
#   ./benchmark.sh -s "1 2 4 8" -o out.csv # sweep client counts, append to CSV
#
# Requires: bash 4+, bc, the ./client binary, and a running ./server.

set -u

HOST=127.0.0.1
PORT=5000
FILE=solution.cpp
CLIENTS=4
INTERVAL=1
TIMEOUT=60
SWEEP=""
CSV=""

usage() {
  cat <<EOF
Usage: $0 [options]
  -h HOST      server address            (default $HOST)
  -p PORT      server port               (default $PORT)
  -f FILE      source file to submit     (default $FILE)
  -c N         concurrent clients        (default $CLIENTS)
  -i SECONDS   polling interval          (default $INTERVAL)
  -t SECONDS   per-request timeout       (default $TIMEOUT)
  -s "1 2 4 8" sweep these client counts instead of a single run
  -o FILE.csv  append per-run summary rows to a CSV
EOF
  exit 1
}

while getopts "h:p:f:c:i:t:s:o:" opt; do
  case $opt in
    h) HOST=$OPTARG ;;
    p) PORT=$OPTARG ;;
    f) FILE=$OPTARG ;;
    c) CLIENTS=$OPTARG ;;
    i) INTERVAL=$OPTARG ;;
    t) TIMEOUT=$OPTARG ;;
    s) SWEEP=$OPTARG ;;
    o) CSV=$OPTARG ;;
    *) usage ;;
  esac
done

command -v bc >/dev/null || { echo "error: bc is required"; exit 1; }
[[ -x ./client ]] || { echo "error: ./client not found — build it first"; exit 1; }
[[ -f $FILE ]]    || { echo "error: source file '$FILE' not found"; exit 1; }

RESULTS=$(mktemp -d)
trap 'rm -rf "$RESULTS"' EXIT

# One client: submit, poll to completion, write "status elapsed reqID" to a file.
run_client() {
  local idx=$1 out="$RESULTS/c$1"
  local start end elapsed reqID resp deadline

  start=$(date +%s.%N)
  reqID=$(./client "$HOST" "$PORT" new "$FILE" 2>/dev/null | tr -dc '0-9')

  if [[ -z $reqID ]]; then
    echo "SUBMIT_FAIL 0 -" > "$out"
    return
  fi

  deadline=$(echo "$start + $TIMEOUT" | bc)
  while :; do
    resp=$(./client "$HOST" "$PORT" status "$reqID" 2>/dev/null | tr -d "\0")

    if [[ $resp == *"results"* ]]; then
      end=$(date +%s.%N)
      elapsed=$(echo "$end - $start" | bc)
      echo "OK $elapsed $reqID" > "$out"
      return
    fi

    if (( $(echo "$(date +%s.%N) > $deadline" | bc) )); then
      echo "TIMEOUT $TIMEOUT $reqID" > "$out"
      return
    fi
    sleep "$INTERVAL"
  done
}

# One run at a given concurrency level.
run_trial() {
  local n=$1
  local wall_start wall_end wall

  rm -f "$RESULTS"/c*
  echo "── $n concurrent client(s), polling every ${INTERVAL}s ──"

  wall_start=$(date +%s.%N)
  for ((i = 1; i <= n; i++)); do
    run_client "$i" &
  done
  wait
  wall_end=$(date +%s.%N)
  wall=$(echo "$wall_end - $wall_start" | bc)

  # Collect completed latencies, sorted, for percentiles.
  local times=() ok=0 fail=0 line status elapsed
  while read -r status elapsed _; do
    if [[ $status == OK ]]; then
      times+=("$elapsed"); ((ok++))
    else
      ((fail++))
    fi
  done < <(cat "$RESULTS"/c* 2>/dev/null)

  if (( ok == 0 )); then
    echo "  no successful responses (${fail} failed) — is the server running on $HOST:$PORT?"
    echo
    if [[ -n $CSV ]]; then
      [[ -f $CSV ]] || echo "clients,interval,completed,failed,wall_s,throughput_rps,avg_s,p50_s,p95_s,max_s" > "$CSV"
      printf "%s,%s,0,%s,%.3f,0,,,,\n" "$n" "$INTERVAL" "$fail" "$wall" >> "$CSV"
    fi
    return
  fi

  local sorted
  mapfile -t sorted < <(printf '%s\n' "${times[@]}" | sort -g)

  local sum=0 t
  for t in "${sorted[@]}"; do sum=$(echo "$sum + $t" | bc); done

  local avg min max p50 p95 tput
  avg=$(echo "scale=3; $sum / $ok" | bc)
  min=$(echo "scale=3; ${sorted[0]} / 1" | bc)
  max=$(echo "scale=3; ${sorted[-1]} / 1" | bc)
  p50=$(echo "scale=3; ${sorted[$(( (ok - 1) * 50 / 100 ))]} / 1" | bc)
  p95=$(echo "scale=3; ${sorted[$(( (ok - 1) * 95 / 100 ))]} / 1" | bc)
  tput=$(echo "scale=3; $ok / $wall" | bc)

  printf "  completed        : %d / %d\n" "$ok" "$n"
  printf "  wall clock       : %.2f s\n" "$wall"
  printf "  throughput       : %s req/s\n" "$tput"
  printf "  response time    : avg %.2f s  |  min %.2f  p50 %.2f  p95 %.2f  max %.2f\n" \
         "$avg" "$min" "$p50" "$p95" "$max"
  echo

  if [[ -n $CSV ]]; then
    [[ -f $CSV ]] || echo "clients,interval,completed,failed,wall_s,throughput_rps,avg_s,p50_s,p95_s,max_s" > "$CSV"
    printf "%s,%s,%s,%s,%.3f,%s,%s,%s,%s,%s\n" \
      "$n" "$INTERVAL" "$ok" "$fail" "$wall" "$tput" "$avg" "$p50" "$p95" "$max" >> "$CSV"
  fi
}

echo "target: $HOST:$PORT   file: $FILE"
echo

if [[ -n $SWEEP ]]; then
  for n in $SWEEP; do run_trial "$n"; done
  [[ -n $CSV ]] && echo "summary written to $CSV"
else
  run_trial "$CLIENTS"
  [[ -n $CSV ]] && echo "summary written to $CSV"
fi
