#!/usr/bin/env bash
set -euo pipefail

# Param $1: image to test
# Param $2: network that holds the fixtures
IMAGE="$1"
NETWORK="$2"
FAILED=0

# Param $1: what was expected
miss() {
  echo "FAILED: $1"
  FAILED=$((FAILED + 1))
}

# Param $1: exit code the checker has to end with
# Param $2: text the report has to hold
# Param $3...: arguments of the checker
# Returns the report in REPORT
expect() {
  local code="$1" text="$2" got=0
  shift 2
  REPORT="$(timeout 300s docker run --rm --network "${NETWORK}" "${IMAGE}" "$@" 2>&1)" || got=$?
  cut -c1-300 <<<"${REPORT}" | tail -n 12
  if [[ "${got}" -ne "${code}" ]]; then
    miss "exit code ${code} for ${*: -1}, got ${got}"
  elif [[ "${REPORT}" != *"${text}"* ]]; then
    miss "the report of ${*: -1} to hold '${text}'"
  fi
}

echo "a page cannot keep its violation from the checker"
expect 1 "[CSP CDP] Blocked URI: inline" "http://web-hiding/stopped.html"
expect 1 "[CSP CDP] Blocked URI: inline" "http://web-hiding/emptied.html"

echo "a violation inside a frame counts for the page that shows it"
expect 1 "waiting.html:" "http://web-hiding/framing.html"

echo "a page with a clean frame stays clean"
expect 0 "web-hiding: ✅ No CSP or network blocks detected." "http://web-hiding/"

echo "a frame that answers 204 does not speak for the page around it"
expect 1 "Status 500" "http://web-hiding/failing"

echo "a page cannot flood the report"
expect 1 "... and 801 more" "http://web-hiding/flooding.html"
if [[ "${REPORT}" != *"[CSP CDP] Blocked URI: inline"* ]]; then
  miss "the violation the browser saw to stand in the flooded report"
fi
if [[ "${#REPORT}" -gt 2000000 ]]; then
  miss "a report of bounded length, got ${#REPORT} characters"
fi

echo "a page with more violations than the browser keeps says so"
expect 1 "keeps only the last 1000 issues" --short "http://web-hiding/crowding.html"

echo "as many failures as an exit code has values are still a failure"
mapfile -t UNREACHABLE < <(printf 'http://127.0.0.1:1/?%s\n' {1..256})
expect 255 "Unable to reach" --concurrency 32 -- "${UNREACHABLE[@]}"

if [[ "${FAILED}" -gt 0 ]]; then
  echo "${FAILED} expectations failed"
  exit 1
fi
