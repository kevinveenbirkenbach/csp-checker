// files/health-csp.js
//
// CSP Checker (URL-only)
//
// - NOT backward compatible: accepts ONLY full URLs (http:// or https://)
// - Does NOT probe ports 80/443
// - Navigates exactly to the given URL
// - Treats 2xx as healthy; every other status must be declared via --accept-status
// - Follows redirect chains and judges the document they land on
// - Collects CSP violations via CDP + DOM events, those of same-site frames included
// - Collects "blocked" network failures (e.g., ORB) unless ignored via --ignore-network-blocks-from
//
// Usage examples:
//   node health-csp.js http://baserow.infinito.example/
//   node health-csp.js --short -- http://baserow.infinito.example/login https://example.org/
//   node health-csp.js --ignore-network-blocks-from cdn.example.org -- https://example.org/
//   node health-csp.js --accept-status auth.example.org=401,403 -- https://auth.example.org/
//
// Exit codes:
//   0  -> no violations on all URLs
//   >0 -> at least one URL had violations or was unreachable

const puppeteer = require('puppeteer');
const { domainToASCII } = require('url');

const NO_CONTENT = 204;
const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
const DOCUMENT_STATUS_WAIT_MS = 2000;
const PAGE_CLOSE_WAIT_MS = 500;
const PAGE_RELEASE_WAIT_MS = 30000;
const BROWSER_CLOSE_WAIT_MS = 5000;
// Exception: Chromium drops the oldest issue of a page once it holds this many, without a word
const MOST_ISSUES_KEPT = 1000;
const MOST_RESOURCES_PRINTED = 200;
const MOST_CHARACTERS_PER_LINE = 2000;
const HIGHEST_EXIT_CODE = 255;
const BLOCKED_WITHOUT_URL = new Map([
  ['kInlineViolation', 'inline'],
  ['kEvalViolation', 'eval'],
  ['kWasmEvalViolation', 'wasm-eval'],
  ['kTrustedTypesSinkViolation', 'trusted-types-sink'],
  ['kTrustedTypesPolicyViolation', 'trusted-types-policy']
]);

/**
 * Close a browser context or the browser without waiting forever.
 *
 * Closing does not return while a page is committing a navigation,
 * which both the abort path and a page that navigates again after
 * domcontentloaded reach.
 *
 * @param {import('puppeteer').BrowserContext | import('puppeteer').Browser} closable context or browser to close
 * @param {number} timeoutMs milliseconds to wait before giving up on the close
 * @returns {Promise<void>} resolves on close or on the deadline, never rejects
 */
function closeBounded(closable, timeoutMs) {
  return Promise.race([
    closable.close().catch(() => {}),
    new Promise(resolve => setTimeout(resolve, timeoutMs).unref()),
  ]);
}

/**
 * Parse CLI args:
 *  - --short
 *  - --proxy <server>  (Chromium --proxy-server value, e.g. socks5://127.0.0.1:9050)
 *  - --proxy-bypass <hosts>  (Chromium --proxy-bypass-list value, e.g. .example.org,auth.example.net)
 *  - --confine-to <suffix>   (a target whose host ends with <suffix> must end on such a host)
 *  - --confine-allow <host ...>  (final hosts --confine-to accepts outside <suffix>)
 *  - --timeout <ms>    (navigation budget per URL until domcontentloaded, default 20000)
 *  - --concurrency <n> (URLs checked in parallel, one page each, default 1)
 *  - --ignore-network-blocks-from <domain ...>
 *  - --accept-status <host>=<code>[,<code>] ...
 *  - remaining positional args are target URLs (MUST be full URLs)
 */
/**
 * Comparable form of a host: lowercase ASCII, no trailing dot, no IPv6 brackets.
 *
 * Args:
 *   host: a hostname as given on the CLI or by URL.hostname.
 */
function bareHost(host) {
  const h = String(host).toLowerCase().replace(/\.$/, '').replace(/^\[(.*)\]$/, '$1');
  return domainToASCII(h) || h;
}

/**
 * @param {string} text line that can hold what a page wrote
 * @returns {string} the line with each control character spelled out, such as \u000a, and
 *   each "#[", which begins a command in the log of a GitHub job; a longer line is cut
 */
function printable(text) {
  const line = String(text);
  const spelled = line.slice(0, MOST_CHARACTERS_PER_LINE).replace(
    /[\p{Cc}\p{Cf}\u2028\u2029]|#(?=\[)/gu,
    char => `\\u${char.codePointAt(0).toString(16).padStart(4, '0')}`,
  );
  const cut = Math.max(line.length, spelled.length) > MOST_CHARACTERS_PER_LINE;
  return `${spelled.slice(0, MOST_CHARACTERS_PER_LINE)}${cut ? ` (cut, ${line.length} characters)` : ''}`;
}

function parseArgs(argv) {
  const args = argv.slice(2); // skip node + script
  const result = {
    shortMode: false,
    proxy: '',
    proxyBypass: '',
    confineTo: '',
    confineAllow: new Set(),
    timeoutMs: 20000,
    concurrency: 1,
    ignoreDomains: [],
    acceptStatus: new Map(),
    urls: [],
  };

  let i = 0;
  const value = flag => {
    if (i >= args.length || String(args[i]).startsWith('--')) {
      console.error(`${flag} expects a value.`);
      process.exit(1);
    }
    return String(args[i++]);
  };
  while (i < args.length) {
    const token = args[i];

    // Explicit separator: everything after -- is treated as URLs
    if (token === '--') {
      i += 1;
      while (i < args.length) {
        result.urls.push(args[i]);
        i += 1;
      }
      break;
    }

    if (token === '--short') {
      result.shortMode = true;
      i += 1;
      continue;
    }

    if (token === '--proxy') {
      i += 1;
      if (i < args.length) {
        result.proxy = String(args[i]);
        i += 1;
      }
      continue;
    }

    if (token === '--proxy-bypass') {
      i += 1;
      result.proxyBypass = value(token);
      continue;
    }

    if (token === '--confine-to') {
      i += 1;
      result.confineTo = value(token).toLowerCase().replace(/\.$/, '');
      continue;
    }

    if (token === '--confine-allow') {
      i += 1;
      while (i < args.length && !String(args[i]).startsWith('--')) {
        result.confineAllow.add(bareHost(args[i]));
        i += 1;
      }
      continue;
    }

    if (token === '--timeout') {
      i += 1;
      result.timeoutMs = Number(args[i]);
      i += 1;
      continue;
    }

    if (token === '--concurrency') {
      i += 1;
      result.concurrency = Number(value(token));
      continue;
    }

    if (token === '--ignore-network-blocks-from') {
      i += 1;
      while (i < args.length && !String(args[i]).startsWith('--')) {
        result.ignoreDomains.push(args[i]);
        i += 1;
      }
      continue;
    }

    if (token === '--accept-status') {
      i += 1;
      while (i < args.length && !String(args[i]).startsWith('--')) {
        const [host, codes] = String(args[i]).split('=');
        if (host && codes) {
          const accepted = result.acceptStatus.get(host) || new Set();
          for (const code of codes.split(',')) {
            const parsed = Number(code);
            if (Number.isInteger(parsed)) accepted.add(parsed);
          }
          result.acceptStatus.set(host, accepted);
        }
        i += 1;
      }
      continue;
    }

    // Positional URL
    result.urls.push(token);
    i += 1;
  }

  return result;
}

const {
  shortMode, proxy, proxyBypass, confineTo, confineAllow, timeoutMs, concurrency, ignoreDomains, acceptStatus,
  urls,
} = parseArgs(process.argv);

if (!Number.isInteger(timeoutMs) || timeoutMs <= 0) {
  console.error('--timeout expects a positive integer number of milliseconds.');
  process.exit(1);
}

if (!Number.isInteger(concurrency) || concurrency <= 0) {
  console.error('--concurrency expects a positive integer number of URLs to check in parallel.');
  process.exit(1);
}

if (confineTo && !/^(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/.test(confineTo)) {
  console.error('--confine-to expects a domain suffix with a leading dot, e.g. .onion');
  process.exit(1);
}

function isHttpUrl(s) {
  try {
    const u = new URL(s);
    return u.protocol === 'http:' || u.protocol === 'https:';
  } catch {
    return false;
  }
}

if (urls.length === 0) {
  console.error('No URLs specified. Please pass full URLs as CLI arguments (http:// or https://).');
  process.exit(1);
}

const badUrls = urls.filter(u => !isHttpUrl(u));
if (badUrls.length > 0) {
  console.error('URL-only mode: the following inputs are not valid http(s) URLs:');
  for (const u of badUrls) console.error(`  - ${u}`);
  process.exit(1);
}

// Helper: determine whether a URL should be ignored based on its hostname
function shouldIgnoreUrl(urlStr, ignoreList) {
  try {
    const u = new URL(urlStr);
    const host = u.hostname.toLowerCase();
    return ignoreList.some(dom => {
      const d = String(dom).toLowerCase();
      return host === d || host.endsWith(`.${d}`);
    });
  } catch {
    const lower = String(urlStr).toLowerCase();
    return ignoreList.some(dom => lower.includes(String(dom).toLowerCase()));
  }
}

// Helper to filter resources in short mode: one example per type/policy
function filterShort(resources) {
  const seen = new Set();
  return resources.filter(res => {
    let key;
    switch (res.type) {
      case 'network':
        key = 'network';
        break;
      case 'csp-cdp':
      case 'csp-dom':
        key = `${res.type}|${res.effectiveDirective}`;
        break;
      default:
        key = res.type;
    }
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

/**
 * Create a new page that is fully configured for CSP/network collection.
 * Returns:
 *  - page
 *  - blockedResources (array)
 *  - client (CDP session)
 */
async function createInstrumentedPage(context, ignoreDomainsList) {
  const page = await context.newPage();

  // Auto-dismiss/accept dialogs so they can't block DOMContentLoaded.
  // For SSO "notice" popups etc, accepting is fine.
  page.on('dialog', async (dialog) => {
    try {
      await dialog.accept();
    } catch {
      // ignore
    }
  });

  await page.setUserAgent({ userAgent: 'CSP-CheckerBot (https://github.com/kevinveenbirkenbach/csp-checker)' });

  const blockedResources = [];

  const client = await page.target().createCDPSession();

  // 1) DOM: Listen for CSP violations in-page
  await page.evaluateOnNewDocument(() => {
    window.__cspViolations = [];
    document.addEventListener('securitypolicyviolation', e => {
      window.__cspViolations.push({
        blockedURI: e.blockedURI || '(inline)',
        violatedDirective: e.violatedDirective,
        effectiveDirective: e.effectiveDirective,
        sourceFile: e.sourceFile,
        lineNumber: e.lineNumber,
        columnNumber: e.columnNumber,
      });
    });
  });

  // 2) Network: the status of a navigation that never commits, and block reasons
  let documentRequestId = null;
  let documentStatus = null;
  const documentStatusWaiters = [];
  await client.send('Network.enable');
  const { frameTree } = await client.send('Page.getFrameTree');
  let documentUrl = null;
  client.on('Network.requestWillBeSent', event => {
    if (event.type !== 'Document' || event.frameId !== frameTree.frame.id) return;
    documentRequestId = event.requestId;
    documentUrl = event.request.url;
  });
  client.on('Network.responseReceivedExtraInfo', event => {
    if (event.requestId !== documentRequestId) return;
    if (REDIRECT_STATUSES.has(event.statusCode)) return;
    documentStatus = event.statusCode;
    documentStatusWaiters.splice(0).forEach(resolve => resolve(documentStatus));
  });

  const awaitDocumentStatus = timeoutMs => {
    if (documentStatus !== null) return Promise.resolve(documentStatus);
    return new Promise(resolve => {
      const timer = setTimeout(() => resolve(null), timeoutMs);
      documentStatusWaiters.push(status => {
        clearTimeout(timer);
        resolve(status);
      });
    });
  };

  page.on('requestfailed', request => {
    const failure = request.failure();
    const reason = failure ? failure.errorText : 'unknown';
    const url = request.url();

    // Only consider "blocked" type failures (e.g., ORB / blocked by client)
    if (reason && reason.toLowerCase().includes('blocked')) {
      if (ignoreDomainsList.length > 0 && shouldIgnoreUrl(url, ignoreDomainsList)) {
        return; // suppressed
      }
      blockedResources.push({
        type: 'network',
        url,
        reason,
      });
    }
  });

  return { page, blockedResources, client, awaitDocumentStatus, documentUrl: () => documentUrl };
}

/**
 * @param {Promise} work what a page can keep from ending
 * @param {number} ms longest wait
 * @returns {Promise} the result of the work, or an error when it takes longer
 */
function bounded(work, ms) {
  let timer;
  const late = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`no answer within ${ms} ms`)), ms);
  });
  return Promise.race([work, late]).finally(() => clearTimeout(timer));
}

// Retry page.evaluate on "Execution context was destroyed" thrown by mid-navigation races.
async function safeEvaluate(page, fn, { retries = 3, settleMs = 750 } = {}) {
  for (let attempt = 0; attempt <= retries; attempt += 1) {
    try {
      return await bounded(page.evaluate(fn), timeoutMs);
    } catch (err) {
      const msg = String((err && err.message) || err);
      const isContextDestroyed = msg.includes('Execution context was destroyed')
        || msg.includes('Target closed');
      if (!isContextDestroyed || attempt === retries) throw err;
      await page
        .waitForNavigation({ timeout: 5000, waitUntil: 'domcontentloaded' })
        .catch(() => {});
      await new Promise(r => setTimeout(r, settleMs));
    }
  }
  return undefined;
}

/**
 * @param {import('puppeteer').Page} page page that fills the list itself
 * @returns {Promise<object[]>} its entries as violations of the page, each value as text
 */
async function claimedViolations(page) {
  const claimed = await safeEvaluate(page, () => window.__cspViolations || []);
  return [claimed].flat().map(violation => {
    const facts = Object.entries(typeof violation === 'object' ? { ...violation } : {})
      .map(([name, value]) => [name, typeof value === 'string' ? value : JSON.stringify(value)]);
    return { ...Object.fromEntries(facts), type: 'csp-dom' };
  });
}

/**
 * @param {import('puppeteer').CDPSession} client session of the page, without Audits enabled so far
 * @returns {Promise<object[]>} the violations the browser itself has seen in the document and its
 *   same-site frames, where no script of the page can remove one
 */
async function observedViolations(client) {
  const observed = [];
  let handedOver = 0;
  client.on('Audits.issueAdded', ({ issue }) => {
    handedOver += 1;
    const violation = issue.details.contentSecurityPolicyIssueDetails;
    if (!violation) return;
    const source = violation.sourceCodeLocation;
    observed.push({
      type: 'csp-cdp',
      blockedURI: violation.blockedURL || BLOCKED_WITHOUT_URL.get(violation.contentSecurityPolicyViolationType) || 'unknown',
      effectiveDirective: violation.violatedDirective,
      source: source ? `${source.url}:${source.lineNumber + 1}:${source.columnNumber}` : 'unknown',
    });
  });
  // Exception: Audits.enable hands over what the browser kept since the last navigation before it answers
  await bounded(client.send('Audits.enable'), timeoutMs);
  return handedOver < MOST_ISSUES_KEPT ? observed : [{ type: 'csp-unknown' }, ...observed];
}

function acceptsStatus(url, status) {
  try {
    return Boolean(acceptStatus.get(new URL(url).hostname)?.has(status));
  } catch {
    return false;
  }
}

/**
 * Whether a target under --confine-to ended on a host outside it that
 * --confine-allow does not list.
 *
 * Args:
 *   targetHost: host of the URL the checker was asked to visit.
 *   finalUrl: URL of the document the navigation ended on.
 */
function leftConfinement(targetHost, finalUrl) {
  if (!confineTo || !bareHost(targetHost).endsWith(confineTo)) return false;
  if (!isHttpUrl(finalUrl)) return false;
  const finalHost = bareHost(new URL(finalUrl).hostname);
  return !finalHost.endsWith(confineTo) && !confineAllow.has(finalHost);
}

/**
 * Navigate to an URL using a fresh instrumented page.
 * Returns:
 *  - { response, page, blockedResources, client }
 */
async function gotoUrl(context, url, opts, ignoreDomainsList) {
  const { page, blockedResources, client, awaitDocumentStatus, documentUrl } = await createInstrumentedPage(
    context,
    ignoreDomainsList,
  );

  try {
    const res = await page.goto(url, opts);
    if (!res) throw new Error('No response');

    const status = res.status();
    if (status >= 300 && !acceptsStatus(url, status)) {
      throw new Error(`Status ${status}`);
    }

    return { response: res, page, blockedResources, client };
  } catch (err) {
    const status = await awaitDocumentStatus(DOCUMENT_STATUS_WAIT_MS);
    if (status === NO_CONTENT) return { documentless: status, finalUrl: documentUrl() };
    throw err;
  }
}

/**
 * Check one URL on a page in its own browser context and report each line through report.say.
 *
 * @param {import('puppeteer').Browser} browser browser that creates the context
 * @param {string} url target URL
 * @param {{say: function(string, string): void, context: ?import('puppeteer').BrowserContext, releaseMs: number}} report
 *   say takes the console method and the text of one line; context receives the
 *   context the caller closes after printing, bounded by releaseMs
 * @returns {Promise<boolean>} whether the URL counts as one error
 */
async function checkUrl(browser, url, report) {
  const { say } = report;
  const opts = { waitUntil: 'domcontentloaded', timeout: timeoutMs };

  let response, page, blockedResources, client, documentless, finalUrl;
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    say('error', `${url}: ❌ Invalid URL`);
    return true;
  }

  try {
    report.context = await browser.createBrowserContext();
    ({ response, page, blockedResources, client, documentless, finalUrl } = await gotoUrl(
      report.context, url, opts, ignoreDomains,
    ));
    const scheme = parsed.protocol.replace(':', '').toUpperCase();
    if (documentless) {
      if (leftConfinement(parsed.hostname, finalUrl)) {
        say('error', `${parsed.host}: ❌ left ${confineTo}: ended at ${finalUrl}`);
        return true;
      }
      say('log', `${parsed.host}: ✅ reachable via ${scheme} (${documentless}), no document to check`);
      return false;
    }
    say('log', `${parsed.host}: ✅ reachable via ${scheme} (${response.status()})`);
  } catch (err) {
    say('error', `${parsed.host}: ❌ Unable to reach ${url} (${err.message})`);
    return true;
  }
  report.releaseMs = PAGE_RELEASE_WAIT_MS;

  try {
    const claimed = await claimedViolations(page);
    const observed = await observedViolations(client);
    const known = new Set(observed.map(violation => `${violation.effectiveDirective}|${violation.blockedURI}`));
    blockedResources.push(
      ...observed,
      ...claimed.filter(violation => !known.has(`${violation.effectiveDirective}|${violation.blockedURI}`)),
    );
  } catch (err) {
    say('error', `${parsed.host}: ❌ Unable to read the violations of ${url} (${err.message})`);
    return true;
  }

  const redirectChain = response.request().redirectChain();
  if (redirectChain.length > 0) {
    say('log', `${parsed.host}: ↪️ followed ${redirectChain.length} redirect(s) to ${page.url()}`);
  }

  const leftNetwork = leftConfinement(parsed.hostname, page.url());
  if (leftNetwork) {
    say('error', `${parsed.host}: ❌ left ${confineTo}: ended at ${page.url()}`);
  }

  if (blockedResources.length === 0) {
    say('log', `${parsed.host}: ✅ No CSP or network blocks detected.`);
    return leftNetwork;
  }

  say('warn', `${parsed.host}: ❌ Blocked resources detected:`);
  const toPrint = shortMode ? filterShort(blockedResources) : blockedResources;
  toPrint.slice(0, MOST_RESOURCES_PRINTED).forEach(res => {
    switch (res.type) {
      case 'network':
        say('log', `  [NETWORK] ${res.url} (${res.reason})`);
        break;
      case 'csp-cdp':
        say('log', `  [CSP CDP] Blocked URI: ${res.blockedURI}`);
        say('log', `            Effective:   ${res.effectiveDirective}`);
        say('log', `            Source:      ${res.source}`);
        break;
      case 'csp-unknown':
        say('log', `  [CSP CDP] The browser keeps only the last ${MOST_ISSUES_KEPT} issues of a page, earlier ones can be missing`);
        break;
      case 'csp-dom':
        say('log', `  [CSP DOM] Blocked URI: ${res.blockedURI}`);
        say('log', `            Directive:   ${res.violatedDirective}`);
        say('log', `            Effective:   ${res.effectiveDirective}`);
        say('log', `            Source:      ${res.sourceFile}:${res.lineNumber}:${res.columnNumber}`);
        break;
    }
  });
  if (toPrint.length > MOST_RESOURCES_PRINTED) {
    say('log', `  ... and ${toPrint.length - MOST_RESOURCES_PRINTED} more`);
  }
  return true;
}

(async () => {
  const browser = await puppeteer.launch({
    headless: true,
    // Chromium 113+ Chrome Root Store ignores host NSS DB; bypass cert validation.
    acceptInsecureCerts: true,
    args: [
      '--no-sandbox',
      '--disable-setuid-sandbox',
      '--disable-dev-shm-usage',
      '--ignore-certificate-errors',
      '--disable-features=HttpsUpgrades,HttpsFirstBalancedModeAutoEnable',
      `--user-data-dir=${process.env.HOME || '/tmp'}/.config/chromium-profile`,
      ...(proxy ? [`--proxy-server=${proxy}`] : []),
      ...(proxy && proxyBypass ? [`--proxy-bypass-list=${proxyBypass}`] : []),
    ],
  });

  const reports = [];
  let nextIndex = 0;
  let printedCount = 0;
  let halted = false;

  const printReady = () => {
    while (reports[printedCount]) {
      const { text, fatal } = reports[printedCount];
      if (text) process.stdout.write(text);
      if (fatal) throw fatal;
      printedCount += 1;
    }
  };

  const worker = async () => {
    while (!halted && nextIndex < urls.length) {
      const index = nextIndex;
      nextIndex += 1;
      const lines = [];
      const say = concurrency === 1
        ? (method, text) => console[method](printable(text))
        : (method, text) => lines.push(`${printable(text)}\n`);
      const report = { say, context: null, releaseMs: PAGE_CLOSE_WAIT_MS };
      let failed = false;
      let fatal = null;
      try {
        failed = await checkUrl(browser, urls[index], report);
      } catch (err) {
        fatal = err;
        halted = true;
      }
      reports[index] = { text: lines.join(''), failed, fatal };
      printReady();
      if (report.context) await closeBounded(report.context, report.releaseMs);
    }
  };

  await Promise.all(Array.from({ length: Math.min(concurrency, urls.length) }, worker));

  const errorCount = reports.filter(report => report.failed).length;
  await closeBounded(browser, BROWSER_CLOSE_WAIT_MS);
  process.exit(Math.min(errorCount, HIGHEST_EXIT_CODE));
})().catch(err => {
  // Last-resort guard
  console.error(printable(`Fatal: ${err && err.message ? err.message : String(err)}`));
  process.exit(2);
});
