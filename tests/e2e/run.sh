#!/usr/bin/env bash
set -euo pipefail

PROJECT="csp-e2e"
IMAGE="csp-checker:e2e"
COMPOSE_FILE="tests/e2e/docker-compose.yml"

log() { printf "\n== %s ==\n" "$*"; }

cleanup() {
  log "Cleanup"
  docker compose -p "${PROJECT}" -f "${COMPOSE_FILE}" down -v --remove-orphans >/dev/null 2>&1 || true
}
trap cleanup EXIT

log "Build image"
docker build --pull --build-arg "BUILD_TS=$(date +%s)" -t "${IMAGE}" .

log "Test 0: the image holds the newest system packages and no package manager of Node.js"
OUTDATED="$(docker run --rm --user 0:0 --entrypoint sh "${IMAGE}" -c 'apk update >&2 && apk version --limit "<"')"
echo "${OUTDATED}"
if [[ "${OUTDATED}" == *" < "* ]]; then
  echo "Expected no system package older than the one the distribution offers"
  exit 1
fi
if ! docker run --rm --entrypoint sh "${IMAGE}" -c '! command -v npm && ! command -v npx'; then
  echo "Expected neither npm nor npx, the checker starts without them"
  exit 1
fi

log "Ensure self-signed cert for TLS fixture exists"
TLS_CERTS_DIR="tests/e2e/web-tls-selfsigned/certs"
mkdir -p "${TLS_CERTS_DIR}"
if [[ ! -f "${TLS_CERTS_DIR}/server.crt" ]] || [[ ! -f "${TLS_CERTS_DIR}/server.key" ]]; then
  echo "generating new self-signed cert"
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
    -subj "/CN=web-tls-selfsigned" \
    -addext "subjectAltName=DNS:web-tls-selfsigned" \
    -keyout "${TLS_CERTS_DIR}/server.key" \
    -out    "${TLS_CERTS_DIR}/server.crt" >/dev/null 2>&1
  chmod 644 "${TLS_CERTS_DIR}/server.key" "${TLS_CERTS_DIR}/server.crt"
else
  echo "reusing existing self-signed cert"
fi

log "Start E2E web fixtures (nginx)"
docker compose -p "${PROJECT}" -f "${COMPOSE_FILE}" up -d

NETWORK="${PROJECT}_default"

# small wait loop for nginx readiness (curl -k so the same loop covers http + https-selfsigned)
log "Wait for nginx services"
for svc_pair in "web-ok:http" "web-bad:http" "web-spoofing:http" "web-hiding:http" "web-404-by-design:http" "web-401-by-design:http" "web-304-revalidated:http" "web-204-bodyless:http" "web-200-download:http" "web-redirect-to-bad:http" "web-http-only:http" "web-tls-selfsigned:https" "web-redirecting:http" "web-redirect-away:http" "web-slow:http"; do
  svc="${svc_pair%:*}"
  proto="${svc_pair#*:}"
  for i in {1..30}; do
    if docker run --rm --network "${NETWORK}" curlimages/curl:8.10.1 -kS "${proto}://${svc}/" >/dev/null 2>&1; then
      echo "OK: ${svc}"
      break
    fi
    sleep 0.2
    if [[ "${i}" -eq 30 ]]; then
      echo "ERROR: ${svc} not reachable"
      docker compose -p "${PROJECT}" -f "${COMPOSE_FILE}" logs
      exit 1
    fi
  done
done

log "Test 1: web-ok should exit 0 and report no violations"
set +e
OUT_OK="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-ok/" 2>&1)"
RC_OK=$?
set -e
echo "${OUT_OK}"
if [[ "${RC_OK}" -ne 0 ]]; then
  echo "Expected exit code 0 for web-ok, got ${RC_OK}"
  exit 1
fi
echo "${OUT_OK}" | grep -q "web-ok: ✅ No CSP or network blocks detected\." \
  || { echo "Expected 'No CSP' line for web-ok"; exit 1; }

log "Test 2: web-bad should exit >0 and report CSP violations"
set +e
OUT_BAD="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-bad/" 2>&1)"
RC_BAD=$?
set -e
echo "${OUT_BAD}"
if [[ "${RC_BAD}" -eq 0 ]]; then
  echo "Expected non-zero exit code for web-bad, got 0"
  exit 1
fi
echo "${OUT_BAD}" | grep -q "web-bad: ❌ Blocked resources detected:" \
  || { echo "Expected 'Blocked resources detected' line for web-bad"; exit 1; }

# Ensure we saw at least one CSP event printed (DOM or CDP)
echo "${OUT_BAD}" | grep -Eq "\[CSP (DOM|CDP)\]" \
  || { echo "Expected CSP DOM or CSP CDP output for web-bad"; exit 1; }

log "Test 3: --short should reduce duplicate CSP DOM entries (2 inline scripts -> 1 line expected)"
set +e
OUT_SHORT="$(docker run --rm --network "${NETWORK}" "${IMAGE}" --short "http://web-bad/" 2>&1)"
RC_SHORT=$?
set -e
echo "${OUT_SHORT}"
if [[ "${RC_SHORT}" -eq 0 ]]; then
  echo "Expected non-zero exit code for web-bad in short mode, got 0"
  exit 1
fi

# Count DOM lines; should be 1 in short mode for the same directive
DOM_COUNT="$(echo "${OUT_SHORT}" | grep -c "^\s*\[CSP DOM\]" || true)"
if [[ "${DOM_COUNT}" -gt 1 ]]; then
  echo "Expected <= 1 '[CSP DOM]' entry in --short mode, got ${DOM_COUNT}"
  exit 1
fi

log "Test 3b: a page cannot write lines of its own into the report"
for concurrency in 1 2; do
  set +e
  OUT_SPOOFED="$(docker run --rm --network "${NETWORK}" "${IMAGE}" --concurrency "${concurrency}" -- "http://web-spoofing/" 2>&1)"
  RC_SPOOFED=$?
  set -e
  echo "${OUT_SPOOFED}" | cat -v
  if [[ "${RC_SPOOFED}" -ne 1 ]]; then
    echo "Expected exit code 1 for web-spoofing with --concurrency ${concurrency}, got ${RC_SPOOFED}"
    exit 1
  fi
  if [[ "$(wc -l <<<"${OUT_SPOOFED}")" -ne 10 || "${OUT_SPOOFED}" == *[$'\r\033']* || "${OUT_SPOOFED}" == *$'\xe2\x80\xae'* ]]; then
    echo "Expected the ten lines of the checker without a control character from the page"
    exit 1
  fi
  if [[ "${OUT_SPOOFED}" == *"[NETWORK]"* || "${OUT_SPOOFED}" == *"##["* ]]; then
    echo "Expected no network block and no command, the page only claims them"
    exit 1
  fi
done

log "Test 3c: a page that breaks the list of violations does not end the run"
for expectation in \
  "number=[CSP DOM] Blocked URI: undefined" \
  "refusing=refusing.html (written by the page)" \
  "endless=endless.html (no answer within 5000 ms)"; do
  broken="${expectation%%=*}"
  report="${expectation#*=}"
  set +e
  OUT_BROKEN="$(docker run --rm --network "${NETWORK}" "${IMAGE}" --timeout 5000 -- "http://web-spoofing/${broken}.html" "http://web-ok/" 2>&1)"
  RC_BROKEN=$?
  set -e
  echo "${OUT_BROKEN}"
  if [[ "${RC_BROKEN}" -ne 1 || "${OUT_BROKEN}" != *"web-spoofing: ❌ "* ]]; then
    echo "Expected ${broken}.html to count as the one error, got ${RC_BROKEN}"
    exit 1
  fi
  if [[ "${OUT_BROKEN}" != *"${report}"* ]]; then
    echo "Expected ${broken}.html to be reported as '${report}'"
    exit 1
  fi
  if [[ "${OUT_BROKEN}" != *"web-ok: ✅ No CSP or network blocks detected."* ]]; then
    echo "Expected web-ok to be checked after ${broken}.html"
    exit 1
  fi
done

log "Test 3d: a page cannot talk its way to a healthy verdict"
bash tests/e2e/verdicts.sh "${IMAGE}" "${NETWORK}"

log "Test 4: http-only service must not hang (regression test)"
# URL-only mode: we always pass the exact URL; ensure it finishes quickly and exits 0.
set +e
OUT_HTTP_ONLY="$(timeout 15s docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-http-only/" 2>&1)"
RC_HTTP_ONLY=$?
set -e
echo "${OUT_HTTP_ONLY}"

if [[ "${RC_HTTP_ONLY}" -ne 0 ]]; then
  echo "Expected exit code 0 for web-http-only, got ${RC_HTTP_ONLY}"
  exit 1
fi

# Must say reachable via HTTP
echo "${OUT_HTTP_ONLY}" | grep -q "web-http-only: ✅ reachable via HTTP" \
  || { echo "Expected 'reachable via HTTP' for web-http-only"; exit 1; }

log "Test 5: self-signed HTTPS must be reachable (acceptInsecureCerts regression)"
# Guards against Chromium 113+ Chrome Root Store ignoring host NSS DB; needs Puppeteer cert-bypass.
set +e
OUT_TLS="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "https://web-tls-selfsigned/" 2>&1)"
RC_TLS=$?
set -e
echo "${OUT_TLS}"
if [[ "${RC_TLS}" -ne 0 ]]; then
  echo "Expected exit code 0 for self-signed HTTPS, got ${RC_TLS}"
  echo "If the message above is 'ERR_CERT_AUTHORITY_INVALID', the Puppeteer launch is missing acceptInsecureCerts."
  exit 1
fi
echo "${OUT_TLS}" | grep -q "web-tls-selfsigned: ✅ reachable via HTTPS" \
  || { echo "Expected 'reachable via HTTPS' line for web-tls-selfsigned"; exit 1; }

log "Test 6: post-DOMContentLoaded navigation must not crash with 'Execution context was destroyed'"
set +e
OUT_REDIR="$(timeout 30s docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-redirecting/" 2>&1)"
RC_REDIR=$?
set -e
echo "${OUT_REDIR}"
if echo "${OUT_REDIR}" | grep -q "Execution context was destroyed"; then
  echo "Regression: 'Execution context was destroyed' was not retried"
  exit 1
fi
if [[ "${RC_REDIR}" -ne 0 ]]; then
  echo "Expected exit code 0 for web-redirecting after navigation retry, got ${RC_REDIR}"
  exit 1
fi
echo "${OUT_REDIR}" | grep -q "web-redirecting: ✅ reachable via HTTP" \
  || { echo "Expected 'reachable via HTTP' line for web-redirecting"; exit 1; }

log "Wait for socks proxy + proxied fixture"
for i in {1..30}; do
  if docker run --rm --network "${NETWORK}" curlimages/curl:8.10.1 \
      -fsS --socks5-hostname socks-proxy:1080 "http://web-proxied/" >/dev/null 2>&1; then
    echo "OK: web-proxied via socks-proxy"
    break
  fi
  sleep 0.2
  if [[ "${i}" -eq 30 ]]; then
    echo "ERROR: web-proxied not reachable via socks-proxy"
    docker compose -p "${PROJECT}" -f "${COMPOSE_FILE}" logs socks-proxy web-proxied
    exit 1
  fi
done

log "Test 7: --proxy reaches an isolated fixture through SOCKS; direct access must fail"
set +e
OUT_NOPROXY="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-proxied/" 2>&1)"
RC_NOPROXY=$?
set -e
echo "${OUT_NOPROXY}"
if [[ "${RC_NOPROXY}" -eq 0 ]]; then
  echo "Expected non-zero exit code without --proxy (fixture must be isolated), got 0"
  exit 1
fi

set +e
OUT_PROXY="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --proxy "socks5://socks-proxy:1080" "http://web-proxied/" 2>&1)"
RC_PROXY=$?
set -e
echo "${OUT_PROXY}"
if [[ "${RC_PROXY}" -ne 0 ]]; then
  echo "Expected exit code 0 with --proxy socks5://socks-proxy:1080, got ${RC_PROXY}"
  exit 1
fi
echo "${OUT_PROXY}" | grep -q "web-proxied: ✅" \
  || { echo "Expected success line for web-proxied via --proxy"; exit 1; }

log "Test 7b: --proxy-bypass reaches a listed host directly while the proxy serves the rest"
WEB_OK_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' csp-e2e-web-ok)"
set +e
OUT_NOBYPASS="$(timeout 60s docker run --rm --network "${NETWORK}" --add-host "bypassed.test:${WEB_OK_IP}" "${IMAGE}" --proxy "socks5://socks-proxy:1080" "http://bypassed.test/" 2>&1)"
RC_NOBYPASS=$?
set -e
echo "${OUT_NOBYPASS}"
if [[ "${RC_NOBYPASS}" -eq 0 ]]; then
  echo "Expected bypassed.test to fail through the proxy, which cannot resolve it, got 0"
  exit 1
fi

set +e
OUT_BYPASS="$(timeout 60s docker run --rm --network "${NETWORK}" --add-host "bypassed.test:${WEB_OK_IP}" "${IMAGE}" --proxy "socks5://socks-proxy:1080" --proxy-bypass "bypassed.test" "http://bypassed.test/" "http://web-proxied/" 2>&1)"
RC_BYPASS=$?
set -e
echo "${OUT_BYPASS}"
if [[ "${RC_BYPASS}" -ne 0 ]]; then
  echo "Expected exit code 0 with --proxy-bypass bypassed.test, got ${RC_BYPASS}"
  exit 1
fi
echo "${OUT_BYPASS}" | grep -q "bypassed.test: ✅" \
  || { echo "Expected success line for bypassed.test reached directly"; exit 1; }
echo "${OUT_BYPASS}" | grep -q "web-proxied: ✅" \
  || { echo "Expected success line for web-proxied still reached via --proxy"; exit 1; }

log "Test 7c: --confine-to fails a target that ends outside its suffix unless --confine-allow lists the host"
AWAY_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' csp-e2e-web-redirect-away)"
REDIRECTING_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' csp-e2e-web-redirecting)"
set +e
OUT_LEFT="$(timeout 120s docker run --rm --network "${NETWORK}" --add-host "away.test:${AWAY_IP}" "${IMAGE}" --confine-to .test -- "http://away.test/" "http://away.test/bodyless" "http://away.test/bad" "http://web-redirect-away/" 2>&1)"
RC_LEFT=$?
set -e
echo "${OUT_LEFT}"
if [[ "${RC_LEFT}" -ne 3 ]]; then
  echo "Expected exactly one error per leaving target (3), got ${RC_LEFT}"
  exit 1
fi
echo "${OUT_LEFT}" | grep -q "away.test: ❌ left .test: ended at http://web-ok/" \
  || { echo "Expected a confinement finding for away.test"; exit 1; }
echo "${OUT_LEFT}" | grep -q "away.test: ❌ left .test: ended at http://web-204-bodyless/" \
  || { echo "Expected a confinement finding for a redirect into a bodyless response"; exit 1; }
echo "${OUT_LEFT}" | grep -q "away.test: ❌ left .test: ended at http://web-redirect-to-bad/landed" \
  || { echo "Expected a confinement finding next to the CSP finding"; exit 1; }
if echo "${OUT_LEFT}" | grep -q "web-redirect-away: ❌ left"; then
  echo "Expected a target outside the suffix to stay unconfined"
  exit 1
fi

set +e
OUT_ALLOWED="$(timeout 60s docker run --rm --network "${NETWORK}" --add-host "away.test:${AWAY_IP}" --add-host "stay.test:${REDIRECTING_IP}" "${IMAGE}" --confine-to .test. --confine-allow WEB-OK. -- "http://away.test/" "http://stay.test/" 2>&1)"
RC_ALLOWED=$?
set -e
echo "${OUT_ALLOWED}"
if [[ "${RC_ALLOWED}" -ne 0 ]]; then
  echo "Expected exit code 0 with --confine-allow web-ok, got ${RC_ALLOWED}"
  exit 1
fi
if echo "${OUT_ALLOWED}" | grep -q "❌ left"; then
  echo "Expected no confinement finding for an allowed host or a target that stays inside"
  exit 1
fi

set +e
OUT_NODOT="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --confine-to test -- "http://web-ok/" 2>&1)"
RC_NODOT=$?
set -e
echo "${OUT_NODOT}"
if [[ "${RC_NODOT}" -eq 0 ]]; then
  echo "Expected --confine-to without a leading dot to be rejected, got 0"
  exit 1
fi
echo "${OUT_NODOT}" | grep -q -- "--confine-to expects a domain suffix with a leading dot" \
  || { echo "Expected the --confine-to validation message"; exit 1; }

set +e
OUT_EMPTYLABEL="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --confine-to ..test -- "http://web-ok/" 2>&1)"
RC_EMPTYLABEL=$?
OUT_NOVALUE="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-ok/" --confine-to 2>&1)"
RC_NOVALUE=$?
set -e
echo "${OUT_EMPTYLABEL}"
echo "${OUT_NOVALUE}"
if [[ "${RC_EMPTYLABEL}" -eq 0 ]] || ! echo "${OUT_EMPTYLABEL}" | grep -q -- "--confine-to expects a domain suffix"; then
  echo "Expected --confine-to with an empty label to be rejected"
  exit 1
fi
if [[ "${RC_NOVALUE}" -eq 0 ]] || ! echo "${OUT_NOVALUE}" | grep -q -- "--confine-to expects a value"; then
  echo "Expected --confine-to without a value to be rejected instead of silently disabling confinement"
  exit 1
fi

log "Test 8: --timeout bounds the navigation; an invalid value is rejected"
set +e
OUT_TIMEOUT="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --timeout 1 "http://web-ok/" 2>&1)"
RC_TIMEOUT=$?
set -e
echo "${OUT_TIMEOUT}"
if [[ "${RC_TIMEOUT}" -eq 0 ]]; then
  echo "Expected non-zero exit code with --timeout 1, got 0"
  exit 1
fi
echo "${OUT_TIMEOUT}" | grep -q "Navigation timeout of 1 ms exceeded" \
  || { echo "Expected the 1 ms budget to reach page.goto"; exit 1; }

set +e
OUT_LONG="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --timeout 45000 "http://web-ok/" 2>&1)"
RC_LONG=$?
set -e
echo "${OUT_LONG}"
if [[ "${RC_LONG}" -ne 0 ]]; then
  echo "Expected exit code 0 with --timeout 45000, got ${RC_LONG}"
  exit 1
fi

for invalid in abc 0 -5 1.5; do
  set +e
  OUT_INVALID="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --timeout "${invalid}" "http://web-ok/" 2>&1)"
  RC_INVALID=$?
  set -e
  echo "${OUT_INVALID}"
  if [[ "${RC_INVALID}" -ne 1 ]]; then
    echo "Expected exit code 1 for --timeout ${invalid}, got ${RC_INVALID}"
    exit 1
  fi
  echo "${OUT_INVALID}" | grep -q -- "--timeout expects a positive integer number of milliseconds." \
    || { echo "Expected the --timeout validation message for ${invalid}"; exit 1; }
done

log "Test 9: --timeout budgets a slow page, and the default stays 20000 ms"
set +e
OUT_SLOW_SHORT="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --timeout 2000 "http://web-slow/?delay=5" 2>&1)"
RC_SLOW_SHORT=$?
set -e
echo "${OUT_SLOW_SHORT}"
if [[ "${RC_SLOW_SHORT}" -eq 0 ]]; then
  echo "Expected a 2000 ms budget to fail a page that answers after 5 s, got 0"
  exit 1
fi
echo "${OUT_SLOW_SHORT}" | grep -q "Navigation timeout of 2000 ms exceeded" \
  || { echo "Expected the 2000 ms navigation timeout for the slow page"; exit 1; }

set +e
OUT_SLOW_LONG="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --timeout 15000 "http://web-slow/?delay=5" 2>&1)"
RC_SLOW_LONG=$?
set -e
echo "${OUT_SLOW_LONG}"
if [[ "${RC_SLOW_LONG}" -ne 0 ]]; then
  echo "Expected a 15000 ms budget to reach a page that answers after 5 s, got ${RC_SLOW_LONG}"
  exit 1
fi
echo "${OUT_SLOW_LONG}" | grep -q "web-slow: ✅ reachable via HTTP" \
  || { echo "Expected 'reachable via HTTP' for the slow page with a 15000 ms budget"; exit 1; }

set +e
OUT_SLOW_DEFAULT="$(timeout 90s docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-slow/?delay=30" 2>&1)"
RC_SLOW_DEFAULT=$?
set -e
echo "${OUT_SLOW_DEFAULT}"
if [[ "${RC_SLOW_DEFAULT}" -eq 0 ]]; then
  echo "Expected the default budget to fail a page that answers after 30 s, got 0"
  exit 1
fi
echo "${OUT_SLOW_DEFAULT}" | grep -q "Navigation timeout of 20000 ms exceeded" \
  || { echo "Expected the default navigation budget to stay 20000 ms"; exit 1; }

log "Test: a 4xx root fails by default and passes when --accept-status declares it healthy"
set +e
OUT_404_DEFAULT="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-404-by-design/" 2>&1)"
RC_404_DEFAULT=$?
set -e
echo "${OUT_404_DEFAULT}"
if [[ "${RC_404_DEFAULT}" -eq 0 ]]; then
  echo "Expected a 404 root to fail without --accept-status, got 0"
  exit 1
fi
echo "${OUT_404_DEFAULT}" | grep -q "Status 404" \
  || { echo "Expected the failure to name the status code; ERR_INVALID_RESPONSE here means the fixture lost its default_type and the browser refused the body before any status was observed"; exit 1; }

set +e
OUT_404_ACCEPTED="$(docker run --rm --network "${NETWORK}" "${IMAGE}" \
  --accept-status "web-404-by-design=404" -- "http://web-404-by-design/" 2>&1)"
RC_404_ACCEPTED=$?
set -e
echo "${OUT_404_ACCEPTED}"
if [[ "${RC_404_ACCEPTED}" -ne 0 ]]; then
  echo "Expected the declared status to be accepted, got ${RC_404_ACCEPTED}"
  exit 1
fi
echo "${OUT_404_ACCEPTED}" | grep -q "web-404-by-design: ✅ No CSP or network blocks detected\." \
  || { echo "Expected the page's CSP to still be checked, not skipped"; exit 1; }

log "Test: a URL's verdict does not depend on the URLs checked before or beside it"
REVISITED_URLS=(
  "http://web-304-revalidated/" "http://web-redirect-to-bad/" "http://web-slow/?delay=2" "http://web-slow/?delay=2"
  "http://web-304-revalidated/" "http://web-redirect-to-bad/"
)
for concurrency in 1 4; do
  set +e
  OUT_REVISIT="$(timeout 300s docker run --rm --network "${NETWORK}" "${IMAGE}" --concurrency "${concurrency}" -- "${REVISITED_URLS[@]}" 2>&1)"
  RC_REVISIT=$?
  set -e
  echo "${OUT_REVISIT}"
  if [[ "${RC_REVISIT}" -ne 2 ]]; then
    echo "Expected only the two web-redirect-to-bad visits to fail, on their CSP, got ${RC_REVISIT} with --concurrency ${concurrency}"
    exit 1
  fi
  for host in web-304-revalidated web-redirect-to-bad; do
    UNPAIRED="$(echo "${OUT_REVISIT}" | grep "^${host}: " | sort | uniq -c | awk '$1 != 2')"
    if [[ -n "${UNPAIRED}" ]]; then
      echo "Expected both visits of ${host} to report the same lines with --concurrency ${concurrency}; a 304 or a timeout on the second visit means state leaked from the first:"
      echo "${UNPAIRED}"
      exit 1
    fi
  done
done

log "Test: a 200 that aborts is not a 204 and must still fail"
set +e
OUT_DL="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-200-download/" 2>&1)"
RC_DL=$?
set -e
echo "${OUT_DL}"
if [[ "${RC_DL}" -eq 0 ]]; then
  echo "A download aborts the navigation too; only 204 declares an empty document"
  exit 1
fi

log "Test: a 204 is healthy and says it checked nothing"
set +e
OUT_204="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-204-bodyless/" 2>&1)"
RC_204=$?
set -e
echo "${OUT_204}"
if [[ "${RC_204}" -ne 0 ]]; then
  echo "204 declares an empty document; the 2xx contract calls that healthy, got rc=${RC_204}"
  exit 1
fi
echo "${OUT_204}" | grep -q "web-204-bodyless: ✅ reachable via HTTP (204), no document to check" \
  || { echo "Expected the 204 to be reported as reachable AND as having checked nothing"; exit 1; }
if echo "${OUT_204}" | grep -q "web-204-bodyless: ✅ No CSP"; then
  echo "No document was committed, so claiming a clean CSP result would be a false green"
  exit 1
fi

log "Test: many URLs in one run keep their own verdict and one failure still fails"
set +e
OUT_MANY="$(timeout 120s docker run --rm --network "${NETWORK}" "${IMAGE}" \
  "http://web-ok/" "http://web-204-bodyless/" "http://web-200-download/" \
  "http://web-204-bodyless/" 2>&1)"
RC_MANY=$?
set -e
echo "${OUT_MANY}"
if [[ "${RC_MANY}" -eq 0 ]]; then
  echo "One unreachable host among many must still make the whole run fail"
  exit 1
fi
echo "${OUT_MANY}" | grep -q "web-ok: ✅ reachable via HTTP (200)" \
  || { echo "A healthy host must stay healthy when checked alongside others"; exit 1; }
echo "${OUT_MANY}" | grep -q "web-200-download: ❌" \
  || { echo "The aborting download must still be reported as unreachable"; exit 1; }
SEEN_204="$(echo "${OUT_MANY}" | grep -c "web-204-bodyless: ✅ reachable via HTTP (204), no document to check")"
if [[ "${SEEN_204}" -ne 2 ]]; then
  echo "The 204 verdict must hold on every visit, got ${SEEN_204} of 2;"
  echo "a lower count means per-page state leaked between URLs of one run"
  exit 1
fi

log "Test: --concurrency 4 reports the sequential verdicts in input order, one unbroken block per URL"
CONCURRENT_URLS=(
  "http://web-slow/?delay=3" "http://away.test/" "http://away.test/bodyless" "http://away.test/bad"
  "http://web-redirect-away/" "http://web-ok/" "http://web-204-bodyless/" "http://web-200-download/"
  "http://web-bad/" "http://web-redirect-to-bad/" "http://web-204-bodyless/"
)
set +e
OUT_SEQUENTIAL="$(timeout 300s docker run --rm --network "${NETWORK}" --add-host "away.test:${AWAY_IP}" "${IMAGE}" --confine-to .test -- "${CONCURRENT_URLS[@]}" 2>&1)"
RC_SEQUENTIAL=$?
OUT_CONCURRENT="$(timeout 300s docker run --rm --network "${NETWORK}" --add-host "away.test:${AWAY_IP}" "${IMAGE}" --concurrency 4 --confine-to .test -- "${CONCURRENT_URLS[@]}" 2>&1)"
RC_CONCURRENT=$?
set -e
echo "${OUT_SEQUENTIAL}"
echo "${OUT_CONCURRENT}"
if echo "${OUT_SEQUENTIAL}${OUT_CONCURRENT}" | grep -q "Navigation timeout"; then
  echo "A redirect into a page an earlier URL loaded, next to a download, must not hang page.goto"
  exit 1
fi
if [[ "${RC_SEQUENTIAL}" -ne 6 ]] || [[ "${RC_CONCURRENT}" -ne "${RC_SEQUENTIAL}" ]]; then
  echo "Expected six failing URLs in both runs, got ${RC_SEQUENTIAL} sequential and ${RC_CONCURRENT} with --concurrency 4"
  exit 1
fi
verdicts() { grep -E '^[^ ]+: (✅|❌|↪)'; }
if ! diff <(echo "${OUT_SEQUENTIAL}" | verdicts | sort) <(echo "${OUT_CONCURRENT}" | verdicts | sort); then
  echo "Expected --concurrency 4 to report exactly the sequential run's verdict lines"
  exit 1
fi
EXPECTED_HOSTS="$(printf '%s\n' "${CONCURRENT_URLS[@]}" | cut -d/ -f3 | uniq)"
SEEN_HOSTS="$(echo "${OUT_CONCURRENT}" | verdicts | cut -d: -f1 | uniq)"
if [[ "${SEEN_HOSTS}" != "${EXPECTED_HOSTS}" ]]; then
  echo "Expected the blocks in input order, the slow first URL included, none split by another host"
  exit 1
fi
if ! echo "${OUT_CONCURRENT}" | awk '/^ / { if (!open) bad = 1; next } { open = ($0 ~ /Blocked resources detected:$/) } END { exit bad }'; then
  echo "Expected every detail line directly under its own 'Blocked resources detected' header"
  exit 1
fi

log "Test: an invalid --concurrency is rejected"
for invalid in abc 0 -2 1.5; do
  set +e
  OUT_INVALID="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" --concurrency "${invalid}" "http://web-ok/" 2>&1)"
  RC_INVALID=$?
  set -e
  echo "${OUT_INVALID}"
  if [[ "${RC_INVALID}" -ne 1 ]]; then
    echo "Expected exit code 1 for --concurrency ${invalid}, got ${RC_INVALID}"
    exit 1
  fi
  echo "${OUT_INVALID}" | grep -q -- "--concurrency expects a positive integer number of URLs to check in parallel." \
    || { echo "Expected the --concurrency validation message for ${invalid}"; exit 1; }
done

set +e
OUT_CONCURRENCY_NOVALUE="$(timeout 60s docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-ok/" --concurrency 2>&1)"
RC_CONCURRENCY_NOVALUE=$?
set -e
echo "${OUT_CONCURRENCY_NOVALUE}"
if [[ "${RC_CONCURRENCY_NOVALUE}" -ne 1 ]] || ! echo "${OUT_CONCURRENCY_NOVALUE}" | grep -q -- "--concurrency expects a value"; then
  echo "Expected --concurrency without a value to be rejected"
  exit 1
fi

log "Test: 401 is no longer healthy by default and must be declared"
set +e
OUT_401_DEFAULT="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-401-by-design/" 2>&1)"
RC_401_DEFAULT=$?
set -e
echo "${OUT_401_DEFAULT}"
if [[ "${RC_401_DEFAULT}" -eq 0 ]]; then
  echo "Expected 401 to fail without --accept-status, got 0"
  exit 1
fi
echo "${OUT_401_DEFAULT}" | grep -q "Status 401" \
  || { echo "Expected the failure to name status 401"; exit 1; }

set +e
OUT_401_ACCEPTED="$(docker run --rm --network "${NETWORK}" "${IMAGE}" \
  --accept-status "web-401-by-design=401" -- "http://web-401-by-design/" 2>&1)"
RC_401_ACCEPTED=$?
set -e
echo "${OUT_401_ACCEPTED}"
if [[ "${RC_401_ACCEPTED}" -ne 0 ]]; then
  echo "Expected the declared 401 to be accepted, got ${RC_401_ACCEPTED}"
  exit 1
fi
echo "${OUT_401_ACCEPTED}" | grep -q "web-401-by-design: ✅ No CSP or network blocks detected\." \
  || { echo "Expected the login wall's own CSP to still be checked"; exit 1; }

log "Test: a violation on a redirect target is reported, not discarded"
set +e
OUT_REDIR_BAD="$(docker run --rm --network "${NETWORK}" "${IMAGE}" "http://web-redirect-to-bad/" 2>&1)"
RC_REDIR_BAD=$?
set -e
echo "${OUT_REDIR_BAD}"
if [[ "${RC_REDIR_BAD}" -eq 0 ]]; then
  echo "Expected the redirect target's CSP violation to fail the run, got 0"
  exit 1
fi
echo "${OUT_REDIR_BAD}" | grep -q "followed 1 redirect(s) to http://web-redirect-to-bad/landed" \
  || { echo "Expected the redirect to be named with its final URL"; exit 1; }
echo "${OUT_REDIR_BAD}" | grep -q "web-redirect-to-bad: ❌ Blocked resources detected" \
  || { echo "Expected the violation behind the redirect to be reported, not swallowed"; exit 1; }

log "All E2E tests passed ✅"
