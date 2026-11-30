'use strict';

const $ = (sel, root = document) => root.querySelector(sel);
const esc = (v) =>
  String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function fmtNumber(v, unit) {
  if (unit === '%') return v.toLocaleString('en-US', { maximumFractionDigits: 0 });
  if (/^[A-Z]{3}$/.test(unit || '')) return v.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  if (Math.abs(v) >= 1000) return v.toLocaleString('en-US', { maximumFractionDigits: 0 });
  return v.toLocaleString('en-US', { maximumFractionDigits: 1 });
}

function fmtDuration(seconds) {
  seconds = Math.max(0, Math.round(seconds));
  if (seconds < 60) return `${seconds}s`;
  const m = Math.floor(seconds / 60);
  if (m < 60) return `${m}m`;
  const h = Math.floor(m / 60);
  if (h < 24) return m % 60 ? `${h}h ${m % 60}m` : `${h}h`;
  return `${Math.floor(h / 24)}d ${h % 24}h`;
}

function toneFor(pct) {
  if (pct <= 5) return 'danger';
  if (pct < 25) return 'warning';
  return 'ok';
}

function refreshTickers() {
  const now = Date.now();
  document.querySelectorAll('[data-in]').forEach((el) => {
    const target = new Date(el.dataset.in).getTime();
    const ms = target - now;
    el.textContent = Number.isNaN(ms) ? '—' : ms <= 0 ? 'due' : fmtDuration(ms / 1000);
    el.classList.toggle('soon', ms > 0 && ms <= 3600000);
    el.classList.toggle('urgent', ms > 0 && ms <= 900000);
  });
  document.querySelectorAll('[data-ago]').forEach((el) => {
    const ms = now - new Date(el.dataset.ago).getTime();
    el.textContent = Number.isNaN(ms) ? '—' : ms < 5000 ? 'now' : `${fmtDuration(ms / 1000)} ago`;
  });
}

let timer = null;
function toast(text) {
  const el = $('#toast');
  text = String(text).replace(/\s+/g, ' ').trim();
  el.textContent = text.length > 90 ? text.slice(0, 89) + '…' : text;
  el.hidden = false;
  clearTimeout(timer);
  timer = setTimeout(() => { el.hidden = true; }, 2400);
}

async function api(path, options = {}) {
  const res = await fetch(path, { headers: { 'Content-Type': 'application/json' }, ...options });
  const text = await res.text();
  let body = null;
  if (text) {
    try { body = JSON.parse(text); } catch { body = text; }
  }
  if (!res.ok) throw new Error((body && body.error) || res.statusText);
  return body;
}

/* ---------- theme ---------- */

const THEMES = ['auto', 'light', 'dark'];
const THEME_LABELS = { auto: 'Follow system', light: 'Light', dark: 'Dark' };
const THEME_ICONS = {
  // Half-filled disc: no choice made, the system decides.
  auto: '<svg viewBox="0 0 20 20" width="15" height="15" aria-hidden="true">' +
    '<circle cx="10" cy="10" r="6.2" fill="none" stroke="currentColor" stroke-width="1.6"/>' +
    '<path d="M10 3.8a6.2 6.2 0 0 1 0 12.4Z" fill="currentColor"/></svg>',
  light: '<svg viewBox="0 0 20 20" width="15" height="15" aria-hidden="true">' +
    '<circle cx="10" cy="10" r="3.6" fill="currentColor"/>' +
    '<g stroke="currentColor" stroke-width="1.6" stroke-linecap="round">' +
    '<path d="M10 2.2v1.8M10 16v1.8M2.2 10h1.8M16 10h1.8M4.5 4.5l1.3 1.3M14.2 14.2l1.3 1.3M15.5 4.5l-1.3 1.3M5.8 14.2l-1.3 1.3"/>' +
    '</g></svg>',
  dark: '<svg viewBox="0 0 20 20" width="15" height="15" aria-hidden="true">' +
    '<path d="M10 3.2a6.8 6.8 0 1 0 6.8 6.8A5.4 5.4 0 0 1 10 3.2Z" fill="currentColor"/></svg>',
};

// storedTheme prefers an explicit ?theme= (used for screenshots and links) and
// falls back to the same localStorage key the dashboard uses.
function storedTheme() {
  const forced = new URLSearchParams(location.search).get('theme');
  if (THEMES.includes(forced)) return forced;
  const stored = localStorage.getItem('gauge-theme');
  return THEMES.includes(stored) ? stored : 'auto';
}

let currentTheme = 'auto';

function paintThemeButton(theme) {
  for (const id of ['#theme', '#settings-theme']) {
    const btn = $(id);
    if (!btn) continue;
    btn.innerHTML = THEME_ICONS[theme];
    btn.title = `Theme: ${THEME_LABELS[theme]}`;
    btn.setAttribute('aria-label', btn.title);
  }
}

// applyTheme drops data-theme for auto so app.css falls back to
// prefers-color-scheme, exactly like the browser build.
function applyTheme(theme) {
  const root = document.documentElement;
  if (theme === 'auto') delete root.dataset.theme;
  else root.dataset.theme = theme;
  localStorage.setItem('gauge-theme', theme);
  currentTheme = theme;
  paintThemeButton(theme);
}

function cycleTheme() {
  const next = THEMES[(THEMES.indexOf(currentTheme) + 1) % THEMES.length];
  applyTheme(next);
  toast(`Theme: ${THEME_LABELS[next]}`);
}

applyTheme(storedTheme());
$('#theme').addEventListener('click', cycleTheme);

/* ---------- render ---------- */

function meter(pct, tone) {
  const segments = 40;
  const lit = Math.round((Math.max(0, Math.min(100, pct)) / 100) * segments);
  let html = '';
  for (let i = 0; i < segments; i++) html += `<i class="${i < lit ? 'on' : ''}"></i>`;
  return `<div class="meter" data-tone="${esc(tone)}" role="img" aria-label="${pct.toFixed(0)}% remaining">${html}</div>`;
}

// metricFamily strips the "@N" slot suffix the collector appends to extra
// accounts, so "claude_models@2" still reads as the claude family.
function metricFamily(metric) {
  return String(metric || '').split('@')[0];
}

// tint is the meter colour of a card: the model family for Antigravity, the
// source for everything else.
function tintFor(sn) {
  if (metricFamily(sn.metric) === 'claude_models') return 'claude';
  if (sn.provider === 'commandcode' || sn.provider === 'opendesign') return sn.provider;
  return 'gemini';
}

const familyIcons = {
  gemini: GaugeIcons.svg('gemini', 13),
  claude: GaugeIcons.svg('claude', 13),
};

const shortNames = {
  compute_units: 'Colab',
  flow_credits: 'Flow credits',
  gemini_cli_requests: 'CLI calls',
  paid_api_requests_10m: 'API calls · 10m',
  credits_remaining: 'Credits',
  month_to_date_cost: 'Cost',
};

// renderAccountLine is the Google identity under the subscription title:
// avatar, name, email and the exact plan.
function renderAccountLine(a, detail, avatar) {
  if (!a) return '';
  const tier = detail || a.tier || '';
  const kind = /ultra/i.test(tier) ? 'ultra' : /pro/i.test(tier) ? 'pro' : 'free';
  return `
    <div class="src-account">
      <span class="avatar" data-tier="${kind}"><img src="/api/avatar/${avatar || a.slot}?for=${encodeURIComponent(a.email || '')}" alt="" onerror="this.remove()" /></span>
      <span class="who"><b>${esc(a.account_name || a.name || a.email || '')}</b>${(a.account_name || a.name) && a.email ? `<span>${esc(a.email)}</span>` : ''}</span>
      ${detail ? `<span class="plan ${kind === 'ultra' ? '' : kind}">${esc(detail)}</span>` : ''}
    </div>`;
}

function renderWindow(series) {
  const unit = series.unit || '%';
  const pct = series.total > 0 ? Math.max(0, Math.min(100, (series.remaining / series.total) * 100)) : 0;
  const tone = unit === '%' ? toneFor(pct) : 'ok';
  const reset = series.reset_at ? `<b data-in="${series.reset_at}"></b>` : 'not started';
  return `
    <div class="win">
      <div class="win-top">
        <span class="win-name">${esc(series.label || 'current')}</span>
        <span class="win-reset"><span class="clock">◷</span>${reset}</span>
        <span class="win-pct ${tone === 'ok' ? '' : tone}">${fmtNumber(series.remaining, unit)}<i>${unit === '%' ? '% left' : esc(unit)}</i></span>
      </div>
      ${meter(pct, tone)}
    </div>`;
}

// renderPool is one card with quota windows (an Antigravity model pool, a
// Command Code plan), titled with the card label.
function renderPool(sn, label) {
  const series = sn.series && sn.series.length
    ? sn.series
    : [{ label: 'current', remaining: sn.remaining, total: sn.total, unit: sn.unit, reset_at: sn.reset_at }];
  const tint = tintFor(sn);
  const head = label
    ? `<div class="fam-head">${familyIcons[tint] ? `<span class="fam-logo">${familyIcons[tint]}</span>` : ''}<span class="fam-name">${esc(label)}</span></div>`
    : '';
  return `<div class="fam" data-family="${esc(tint)}">${head}${series.map(renderWindow).join('')}</div>`;
}

function isStaleCard(sn) {
  return sn.status === 'error' || sn.status === 'expired_auth';
}

function isSessionProvider(provider) {
  return provider === 'google-flow' || provider === 'colab';
}

function isAutoCookiePause(sn, runs) {
  if (!sn || sn.status !== 'expired_auth' || !isSessionProvider(sn.provider)) return false;
  const run = (runs || []).find((r) => r.provider === sn.provider);
  return !/update the cookie/i.test(String((run && run.error) || ''));
}

function staleReason(cards, runs) {
  const seen = new Set();
  const parts = [];
  let allAutoCookie = true;
  for (const c of cards) {
    const sn = c.sn || c;
    if (!isStaleCard(sn) || seen.has(sn.provider)) continue;
    seen.add(sn.provider);
    if (isAutoCookiePause(sn, runs)) {
      parts.push('Waiting on Chrome Google cookie · auto-refreshes when Chrome visits Google');
      continue;
    }
    allAutoCookie = false;
    const run = (runs || []).find((r) => r.provider === sn.provider);
    if (sn.status === 'expired_auth') {
      parts.push('Sign-in expired');
    } else if (run && run.error) {
      parts.push(friendlyError(run.error));
    }
  }
  if (allAutoCookie && parts.length) return parts[0];
  const detail = parts.length ? parts.join(' · ') : 'Last refresh failed; numbers may be old';
  return `${detail} — click to open Settings`;
}

function stalePill(groupId, cards, runs) {
  const stale = cards.filter((c) => isStaleCard(c.sn || c));
  if (!stale.length) return '';
  const soft = stale.every((c) => isAutoCookiePause(c.sn || c, runs));
  const tip = staleReason(stale, runs);
  const route = soft ? groupId : `${groupId}/connection`;
  return `<button class="src-stale${soft ? ' is-soft' : ''}" type="button" data-settings="${esc(route)}" title="${esc(tip)}">stale</button>`;
}

function renderMini(sn, label, badge = '') {
  return `
    <div class="mini">
      <span class="label">${esc(label)}</span>
      ${badge}
      <span class="spacer"></span>
      <span class="note">${sn.reset_at ? `resets in <b data-in="${sn.reset_at}"></b>` : `<b data-ago="${sn.updated_at}"></b>`}</span>
      <span class="value">${fmtNumber(sn.remaining, sn.unit)}<span>${esc(sn.unit || '')}</span></span>
    </div>`;
}

// renderGroups stacks the visible subscriptions in the user's order; inside
// each, the visible cards in the user's order. A subscription with several
// identities renders one section per identity instead of one shared block.
function renderGroups(overview) {
  const quotas = overview.quotas || [];
  const runs = overview.runs || [];
  const find = (it) => quotas.find((q) => q.provider === it.provider && q.metric === it.metric);
  return (overview.layout || []).filter((g) => !g.hidden).map((g) => {
    const cards = g.items.filter((it) => !it.hidden).map((it) => ({ it, sn: find(it) })).filter((c) => c.sn);
    if (!cards.length) return '';
    // Flow & Colab get a group of their own when the browser session belongs
    // to an account no Antigravity group shows; it names that account.
    const isSession = g.id === 'flow-colab';
    const isGoogle = isSession || g.id === 'google' || /^google-\d+$/.test(g.id);
    const user = !isGoogle && cards[0].sn.account
      ? `<span class="src-user">${esc(cards[0].sn.account.split('@')[0])}</span>` : '';
    // Flow and Colab live visually under Google AI but authenticate through
    // browser cookies rather than Antigravity. Keep the group-header stale
    // badge scoped to Antigravity and tag Flow/Colab on their own rows so a
    // stale cookie never makes fresh model quotas look outdated.
    const separateSessionStale = cards.some((c) => c.sn.provider === 'antigravity');
    const headerCards = separateSessionStale
      ? cards.filter((c) => !isSessionProvider(c.sn.provider))
      : cards;
    return `
      <section class="src" data-group="${esc(g.id)}"${g.slot ? ` data-slot="${g.slot}"` : ''}>
        <div class="src-head">
          <span class="src-name">${esc(g.title)}</span>
          ${stalePill(g.id, headerCards, runs)}
          ${user}
        </div>
        ${isGoogle ? renderAccountLine(g, g.detail, isSession ? 'web' : '') : ''}
        ${bodyFor(cards, g.id, runs, separateSessionStale)}
      </section>`;
  }).join('');
}

function bodyFor(cards, groupId, runs, separateSessionStale) {
  const pools = cards.filter((c) => c.sn.series && c.sn.series.length).length;
  return cards.map(({ it, sn }) => {
    if (sn.series && sn.series.length) {
      // A lone plan card needs no label under the subscription title, but an
      // Antigravity pool keeps its name even when it is the only card left: a
      // second Google identity hides Flow and Colab, and dropping the label
      // made its pool look unlike the same pool on the primary identity.
      return renderPool(sn, it.provider === 'antigravity' || pools > 1 || cards.length > 1 ? it.label : '');
    }
    const badge = separateSessionStale && isSessionProvider(sn.provider)
      ? stalePill(groupId, [sn], runs)
      : '';
    return renderMini(sn, shortNames[sn.metric] || it.label, badge);
  }).join('');
}

// STATE_WORD is the short label the startup list puts next to a source.
const STATE_WORD = {
  ok: 'Ready',
  running: 'Checking…',
  unconfigured: 'Set up',
  expired_auth: 'Reconnect',
  error: 'Failed',
  idle: 'Waiting',
};

const SETUP_META = {
  google: {
    tint: 'var(--gemini)',
    desc: 'Antigravity, Flow & Colab',
    icon: GaugeIcons.svg('google', 15),
  },
  commandcode: {
    tint: 'var(--commandcode)',
    desc: '5-hour & weekly plan windows',
    icon: GaugeIcons.svg('commandcode', 15),
  },
  opendesign: {
    tint: 'var(--opendesign)',
    desc: 'Design Plan & USD balance',
    icon: GaugeIcons.svg('opendesign', 15),
  },
  gcp: {
    tint: 'var(--gcp)',
    desc: 'BigQuery billing & Gemini API',
    icon: GaugeIcons.svg('gcp', 15),
  },
};

const SETUP_CHEVRON = '<svg class="setup-chev" viewBox="0 0 20 20" width="13" height="13" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" d="m8 5 5 5-5 5"/></svg>';

// SEVERITY puts the state worth fixing first, the same order Settings uses.
const SEVERITY = ['expired_auth', 'error', 'unconfigured', 'running', 'idle', 'ok'];

// NETWORK_ERROR matches the transport failures a proxy fixes; anything else is
// a credential or upstream problem the user has to see verbatim.
const NETWORK_ERROR = /timeout|deadline|no route|network is unreachable|connection refused|proxyconnect|dial tcp|tls handshake|no such host|EOF/i;

const NETWORK_SETTINGS = 'general/network';

// startupState summarises one run state per subscription. A fresh install has
// no snapshots at all, and "warming up" would hide seven unconfigured sources
// behind one reassuring sentence.
function startupState(overview) {
  const runs = overview.runs || [];
  const ideClosed = Boolean(overview.sources && overview.sources.antigravity === 'ide_offline');
  const rows = (overview.layout || [])
    .filter((g) => g.providers && g.providers.length)
    .map((g) => {
      const own = g.providers
        .map((name) => runs.find((r) => r.provider === name))
        .filter(Boolean)
        .sort((a, b) => SEVERITY.indexOf(a.status) - SEVERITY.indexOf(b.status));
      const run = own[0] || null;
      const status = run ? run.status : 'idle';
      const error = String((run && run.error) || '');
      const base = g.id.replace(/-\d+$/, '');
      const meta = SETUP_META[base] || SETUP_META.google;
      const directToConn = status === 'unconfigured' || status === 'expired_auth' || status === 'error';
      return {
        id: g.id,
        route: directToConn ? `${g.id}/connection` : g.id,
        title: g.title,
        status,
        word: status === 'unconfigured' && base === 'google' ? (ideClosed ? 'IDE closed' : 'Sign in') : (STATE_WORD[status] || status),
        detail: error,
        note: status === 'error' || status === 'expired_auth' ? friendlyError(error)
          : status === 'unconfigured' && base === 'google'
            ? 'Open the IDE, or sign in with Google'
            : meta.desc,
        network: NETWORK_ERROR.test(error),
        meta,
      };
    });
  const failing = rows.filter((r) => r.status === 'error' || r.status === 'expired_auth').length;
  const setup = rows.filter((r) => r.status === 'unconfigured').length;
  const running = rows.some((r) => r.status === 'running' || r.status === 'idle');
  const collecting = running && !failing && !setup;
  const network = rows.some((r) => r.network);
  const word = network ? 'network unreachable'
    : failing ? 'refresh failed'
      : setup ? 'setup needed'
        : collecting ? 'checking…'
          : rows.length ? 'no data yet' : 'starting…';
  return { rows, word, network, collecting, running };
}

function friendlyError(message) {
  const text = String(message || '').replace(/\s+/g, ' ').trim();
  if (NETWORK_ERROR.test(text)) return 'No connection — check proxy settings';
  return text.replace(/^[a-z][a-z ]*: /i, '').slice(0, 120);
}

function renderStartup(overview) {
  const { rows, network, collecting } = startupState(overview);
  const heading = network
    ? 'Cannot reach upstream'
    : collecting
      ? 'Checking local accounts…'
      : 'Connect a source';
  const sub = network
    ? 'Your network could not reach the provider API.'
    : collecting
      ? 'Looking for local IDE, CLI and browser sessions.'
      : 'Pick a subscription to start tracking quota.';
  const list = rows.map((r) => `
    <button class="setup-row" type="button" data-settings="${esc(r.route)}" title="${esc(r.detail || '')}">
      <span class="setup-badge" style="--tint: ${r.meta.tint}">${r.meta.icon}</span>
      <span class="setup-main">
        <span class="setup-name">${esc(r.title)}</span>
        ${r.note ? `<span class="setup-note${r.status === 'error' || r.status === 'expired_auth' ? ' is-err' : ''}">${esc(r.note)}</span>` : ''}
      </span>
      <span class="setup-word is-${esc(r.status)}">${esc(r.word)}</span>
      ${SETUP_CHEVRON}
    </button>`).join('');
  const foot = network
    ? `<div class="setup-banner">
         <span>Proxy may be required on this network.</span>
         <button class="setup-banner-btn" type="button" data-settings="${NETWORK_SETTINGS}">Check proxy</button>
       </div>`
    : `<div class="setup-foot">Behind a proxy? <button class="setup-link" type="button" data-settings="${NETWORK_SETTINGS}">Configure network</button></div>`;
  return `
    <div class="setup">
      <div class="setup-intro">
        <div class="setup-head">${esc(heading)}</div>
        <div class="setup-sub">${esc(sub)}</div>
      </div>
      <div class="setup-list">${list}</div>
      ${foot}
    </div>`;
}

// Keep the refresh button spinning for at least one full revolution (matching
// the 800ms CSS keyframe) so short refreshes and clicks always give crisp
// motion feedback instead of snapping back mid-turn.
const SPIN_MS = 800;
let manualRefreshing = false;
let bgRefreshing = false;
let spinUntil = 0;
let spinStopTimer = 0;
let latestOverview = null;

function syncRefreshSpin() {
  const btn = $('#refresh-all');
  if (!btn) return;
  const active = manualRefreshing || bgRefreshing;
  clearTimeout(spinStopTimer);
  if (active) {
    if (!btn.classList.contains('spinning')) {
      spinUntil = Date.now() + SPIN_MS;
      btn.classList.add('spinning');
    } else {
      spinUntil = Math.max(spinUntil, Date.now() + 120);
    }
    btn.title = 'Refreshing…';
    btn.setAttribute('aria-label', 'Refreshing');
    return;
  }
  const remain = spinUntil - Date.now();
  if (remain > 20) {
    spinStopTimer = setTimeout(syncRefreshSpin, remain);
    return;
  }
  btn.classList.remove('spinning');
  btn.title = 'Refresh';
  btn.setAttribute('aria-label', 'Refresh');
}

function paintSyncFooter(overview) {
  const syncEl = $('#sync');
  if (!syncEl) return;
  const active = manualRefreshing || bgRefreshing;
  const quotas = (overview && overview.quotas) || [];
  const times = quotas.map((q) => new Date(q.updated_at).getTime()).filter((n) => !Number.isNaN(n));
  const latest = times.length ? Math.max(...times) : null;
  if (active) {
    syncEl.innerHTML = latest
      ? `<span class="sync-live"><i class="sync-dot" aria-hidden="true"></i>refreshing…</span> · <b data-ago="${new Date(latest).toISOString()}"></b>`
      : '<span class="sync-live"><i class="sync-dot" aria-hidden="true"></i>refreshing…</span>';
    return;
  }
  const st = overview ? startupState(overview) : { word: 'syncing…' };
  syncEl.innerHTML = latest
    ? `updated <b data-ago="${new Date(latest).toISOString()}"></b>`
    : esc(st.word);
}

let fastPollTimer = 0;
function scheduleFastPoll(delay = 1500) {
  if (fastPollTimer) return;
  fastPollTimer = setTimeout(() => {
    fastPollTimer = 0;
    if (!document.hidden) load();
  }, delay);
}

function render(overview) {
  latestOverview = overview;
  const quotas = overview.quotas || [];
  const root = $('#pop-body');
  const sources = renderGroups(overview);
  const st = startupState(overview);
  root.innerHTML = sources
    || (quotas.length
      ? '<div class="mini notice">Every card is hidden. Turn some on in Settings.</div>'
      : renderStartup(overview));

  bgRefreshing = Array.isArray(overview.refreshing) && overview.refreshing.length > 0;
  syncRefreshSpin();
  paintSyncFooter(overview);
  refreshTickers();
  if (bgRefreshing) scheduleFastPoll(900);
  else if (!quotas.length && st.running) scheduleFastPoll(2000);
  if (!document.body.classList.contains('settings-open')) fitWindow();
  syncScrollDepth();
}

async function load() {
  try {
    render(await api('/api/overview'));
  } catch {
    /* keep the last paint; the next tick retries */
  }
}

// settleHome re-reads Home a few times after an addition. The first read is
// usually still the list the collector is about to replace, and the 20 s tick
// would leave the new cards looking missing until then.
let settleTimer = 0;
function settleHome(times = 8) {
  clearTimeout(settleTimer);
  const tick = () => {
    load();
    if (--times > 0) settleTimer = setTimeout(tick, 1200);
  };
  tick();
}

/* ---------- settings view ---------- */

// The settings pages are drawn by web/settings-ui.js; this file only swaps
// the list for them and keeps the window fitted.
const settingsUI = GaugeSettings.create({
  root: $('#settings-root'),
  scroller: $('#settings-root'),
  toast,
  onNavigate(meta) {
    const m = typeof meta === 'string' ? { title: meta || 'Settings', depth: meta ? 1 : 0 } : (meta || { depth: 0, title: 'Settings' });
    const eyebrow = $('#settings-eyebrow');
    const title = $('#settings-title');
    const themeBtn = $('#settings-theme');
    const refreshBtn = $('#settings-refresh');
    const homeBtn = $('#settings-home');
    const backBtn = $('#close-settings');

    title.textContent = m.title || 'Settings';
    if (m.depth > 0 && m.parent) {
      eyebrow.textContent = m.parent;
      eyebrow.hidden = false;
    } else {
      eyebrow.textContent = '';
      eyebrow.hidden = true;
    }
    const atRoot = !m.depth;
    themeBtn.hidden = !atRoot;
    homeBtn.hidden = atRoot;
    refreshBtn.hidden = !(m.providers && m.providers.length);
    backBtn.title = atRoot ? 'Back to Usage' : `Back to ${m.parent || 'Settings'}`;
    backBtn.setAttribute('aria-label', backBtn.title);
    requestAnimationFrame(syncScrollDepth);
  },
  onTheme(theme) {
    currentTheme = theme;
    paintThemeButton(theme);
  },
  onSaved() {
    load();
    requestAnimationFrame(syncScrollDepth);
  },
  onAdded() {
    // A source that was just added has cards on Home, nowhere else. The
    // collector that fills them runs after the callback answers, so Home is
    // re-read until they arrive instead of sitting on the old list.
    closeSettings();
    settleHome();
  },
  onRender() {
    fitWindow();
  },
});

async function openSettings(initialRoute) {
  await settingsUI.open(initialRoute);
  $('#list-scroll').hidden = true;
  $('#view-settings').hidden = false;
  document.body.classList.add('settings-open');
  fitWindow();
  syncScrollDepth();
}

function closeSettings() {
  $('#view-settings').hidden = true;
  $('#list-scroll').hidden = false;
  document.body.classList.remove('settings-open');
  fitWindow();
}

$('#open-settings').addEventListener('click', () => openSettings());
// The startup list and its proxy hint open the page that fixes them.
$('#pop-body').addEventListener('click', (e) => {
  const row = e.target.closest('[data-settings]');
  if (row) openSettings(row.dataset.settings);
});
$('#close-settings').addEventListener('click', () => {
  if (!settingsUI.back()) closeSettings();
});
$('#settings-eyebrow').addEventListener('click', () => settingsUI.back());
$('#settings-theme').addEventListener('click', () => {
  cycleTheme();
  settingsUI.reload();
});
$('#settings-home').addEventListener('click', closeSettings);
$('#settings-refresh').addEventListener('click', async (e) => {
  const btn = e.currentTarget;
  if (btn.disabled) return;
  btn.disabled = true;
  btn.classList.add('spinning');
  const minDone = new Promise((resolve) => setTimeout(resolve, SPIN_MS));
  try {
    await settingsUI.refreshCurrent();
  } finally {
    await minDone;
    btn.classList.remove('spinning');
    btn.disabled = false;
  }
});

function refreshSummaryToast(runs) {
  const active = (runs || []).filter((r) => r.status !== 'unconfigured');
  if (!active.length) return 'Refreshed';
  let ok = 0;
  let failed = 0;
  let cookiePaused = 0;
  let cooldown = 0;
  for (const r of active) {
    if (r.error === 'cooldown') cooldown++;
    else if (isAutoCookiePause(r, runs)) cookiePaused++;
    else if (r.status === 'error' || r.status === 'expired_auth') failed++;
    else if (r.status === 'ok') ok++;
  }
  if (ok === 0 && failed === 0 && cookiePaused === 0 && cooldown > 0) return 'Recently refreshed · try in a moment';
  if (failed > 0 && ok > 0) return `Updated · ${failed} ${failed === 1 ? 'source' : 'sources'} stale`;
  if (failed > 0) return 'Still failing — click stale to check settings';
  if (cookiePaused > 0) return 'Refreshed · waiting on Chrome cookie';
  return 'Refreshed';
}

$('#refresh-all').addEventListener('click', async (e) => {
  const btn = e.currentTarget;
  if (btn.disabled) return;
  btn.disabled = true;
  manualRefreshing = true;
  syncRefreshSpin();
  paintSyncFooter(latestOverview);
  refreshTickers();
  try {
    const res = await api('/api/refresh-all', { method: 'POST' });
    await load();
    toast(refreshSummaryToast(res && res.runs));
  } catch (err) {
    toast(`Refresh failed: ${err.message}`);
  } finally {
    manualRefreshing = false;
    syncRefreshSpin();
    paintSyncFooter(latestOverview);
    refreshTickers();
    btn.disabled = false;
  }
});

// syncScrollDepth flags the scroll areas that still have content below the
// fold; popover.css fades that edge so a half-cut row never looks clipped.
function syncScrollDepth() {
  document.querySelectorAll('.scroll-wrap').forEach((wrap) => {
    const area = wrap.querySelector('.scroll-area');
    if (!area) return;
    wrap.classList.toggle('has-more', area.scrollHeight - area.clientHeight - area.scrollTop > 1);
  });
}

document.addEventListener('scroll', syncScrollDepth, { capture: true, passive: true });
// A genuine external resize (display scale change, menu bar shift) re-measures,
// while our own AppKit animation frames and settled target echoes are ignored so
// they never trigger a mid-animation re-measure loop.
let resizeFitTimer = 0;
window.addEventListener('resize', () => {
  syncScrollDepth();
  if (lastSentHeight > 0 && Math.abs(Math.round(window.innerHeight) - lastSentHeight) <= 1) {
    finishWindowResize();
    return;
  }
  if (isResizingWindow) return;
  clearTimeout(resizeFitTimer);
  resizeFitTimer = setTimeout(() => fitWindow(), 120);
});
// Scroll events are enough in the webview; the ticker is a cheap backstop for
// the cases where layout moves without a scroll (late fonts, resized cards).
setInterval(syncScrollDepth, 1000);

// fitWindow asks the shell to size the popover to the rendered content. AppKit's
// 180ms top-anchored frame animation is the sole animation clock; .panel fills
// 100% of the window height with no competing CSS height transition. Past
// POPOVER_MAX_HEIGHT the list or form scrolls inside.
const POPOVER_MIN_HEIGHT = 320;
const POPOVER_MAX_HEIGHT = 780;
const RESIZE_MS = 180;

let fitRaf = 0;
let fitTimer = 0;
let lastSentHeight = 0;
let isResizingWindow = false;
let resizeSettleTimer = 0;

function finishWindowResize() {
  if (!isResizingWindow) return;
  isResizingWindow = false;
  clearTimeout(resizeSettleTimer);
  resizeSettleTimer = 0;
  document.body.classList.remove('is-resizing');
  syncScrollDepth();
}

function measureWindowHeight(panel) {
  const root = document.documentElement;
  const body = document.body;
  const scrollers = [document.querySelector('#pop-body'), document.querySelector('#settings-root')].filter(Boolean);
  const offsets = scrollers.map((el) => el.scrollTop);

  root.classList.add('is-measuring');
  const content = panel.getBoundingClientRect().height;
  root.classList.remove('is-measuring');

  // Lifting the cap scrolls the list back to the top; put it back where it was.
  scrollers.forEach((el, i) => { el.scrollTop = offsets[i]; });

  if (content < 1) return null;
  const style = getComputedStyle(body);
  const inset = (parseFloat(style.paddingTop) || 0) + (parseFloat(style.paddingBottom) || 0);
  return Math.max(POPOVER_MIN_HEIGHT, Math.min(POPOVER_MAX_HEIGHT, Math.ceil(content + inset)));
}

function applyWindowHeight() {
  const panel = document.querySelector('.panel');
  if (!panel) return;
  const windowHeight = measureWindowHeight(panel);
  syncScrollDepth();
  if (windowHeight == null || windowHeight === lastSentHeight) return;
  lastSentHeight = windowHeight;
  if (!document.hidden) {
    isResizingWindow = true;
    document.body.classList.add('is-resizing');
    clearTimeout(resizeSettleTimer);
    resizeSettleTimer = setTimeout(finishWindowResize, RESIZE_MS + 60);
  }
  fetch('/api/ui/height', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ height: windowHeight }),
  }).catch(() => {});
}

function fitWindow({ immediate = false } = {}) {
  cancelAnimationFrame(fitRaf);
  fitRaf = 0;
  clearTimeout(fitTimer);
  fitTimer = 0;
  if (immediate) {
    applyWindowHeight();
    return;
  }
  // Hidden WKWebView windows throttle requestAnimationFrame; use a macrotask so
  // off-screen updates pre-size the window before the next open.
  if (document.hidden) {
    fitTimer = setTimeout(() => {
      fitTimer = 0;
      applyWindowHeight();
    }, 0);
    return;
  }
  fitRaf = requestAnimationFrame(() => {
    fitRaf = 0;
    applyWindowHeight();
  });
}

document.fonts?.ready?.then(() => fitWindow());
// Late content (avatars, a settings page that renders after its fetch) still
// has to reach the shell: measure whenever the rendered body changes height,
// ignoring frames emitted by our own window resize animation.
if (typeof ResizeObserver === 'function') {
  const observer = new ResizeObserver(() => {
    if (isResizingWindow) return;
    fitWindow();
  });
  [$('#pop-body'), $('#settings-root')].forEach((el) => { if (el) observer.observe(el); });
}

/* ---------- auto-update ---------- */

const SMART_AUTO_RESTART_WINDOW_MS = 8000;
const RECENT_INPUT_GUARD_MS = 2000;

let updateState = null;
let updatePollTimer = null;
let lastUpdateErr = '';
let updateClickedAt = null;
let lastInputAt = 0;
let updateCommitting = false;

window.addEventListener('keydown', () => { lastInputAt = Date.now(); }, true);

function isInputFocused() {
  const el = document.activeElement;
  if (!el) return false;
  const tag = el.tagName;
  return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || Boolean(el.isContentEditable);
}

function isUserBusyForAutoRestart() {
  if (settingsUI.isBusy && settingsUI.isBusy()) return true;
  if (isInputFocused()) return true;
  return false;
}

function captureHandoffState() {
  const settingsOpen = document.body.classList.contains('settings-open');
  const scroller = settingsOpen ? $('#settings-root') : $('#pop-body');
  return {
    popover_open: !document.hidden,
    settings_open: settingsOpen,
    settings_route: settingsOpen && settingsUI.current ? settingsUI.current() : '',
    scroll_top: scroller ? Math.round(scroller.scrollTop) : 0,
  };
}

function renderUpdatePill(u) {
  const pill = $('#update-pill');
  if (!pill) return;

  const state = updateCommitting ? 'installing' : (u && u.state) || 'idle';
  const show = Boolean(
    u && (
      u.available
      || state === 'downloading'
      || state === 'verifying'
      || state === 'ready_to_restart'
      || state === 'installing'
    ),
  );
  pill.hidden = !show;
  if (!show) return;

  const busy = state === 'downloading' || state === 'verifying' || state === 'installing';
  pill.classList.toggle('is-busy', busy);
  pill.classList.toggle('is-ready', state === 'ready_to_restart');
  pill.disabled = busy;

  if (state === 'downloading') {
    const pct = Math.max(0, Math.min(99, Number(u.progress) || 0));
    pill.textContent = `↓ ${pct}%`;
    pill.title = `Downloading v${u.latest} (${pct}%)`;
  } else if (state === 'verifying') {
    pill.textContent = '↓ 99%';
    pill.title = `Verifying signature for v${u.latest}…`;
  } else if (state === 'ready_to_restart') {
    pill.textContent = `↻ ${u.latest}`;
    pill.title = `v${u.latest} ready — click to restart cleanly`;
  } else if (state === 'installing') {
    pill.textContent = 'restarting…';
    pill.title = `Installing v${u.latest} and restarting…`;
  } else {
    pill.textContent = `↑ ${u.latest}`;
    pill.title = u.can_apply
      ? `Update to v${u.latest} — click to download & restart`
      : `v${u.latest} available — click to open GitHub release`;
  }
  pill.setAttribute('aria-label', pill.title);

  if (state === 'error' && u.error && u.error !== lastUpdateErr) {
    lastUpdateErr = u.error;
    toast(`Update failed: ${u.error}`);
  } else if (state !== 'error') {
    lastUpdateErr = '';
  }
}

async function commitUpdateRestart() {
  if (updateCommitting) return;
  updateCommitting = true;
  if (updateState) renderUpdatePill({ ...updateState, state: 'installing' });
  try {
    const next = await api('/api/update/commit', {
      method: 'POST',
      body: JSON.stringify({ app_state: captureHandoffState() }),
    });
    updateState = next;
    renderUpdatePill(next);
  } catch (err) {
    updateCommitting = false;
    if (updateState) renderUpdatePill(updateState);
    toast(`Restart paused: ${err.message}`);
  }
}

function scheduleUpdatePoll(fast) {
  clearTimeout(updatePollTimer);
  updatePollTimer = setTimeout(pollUpdate, fast ? 450 : 60000);
}

async function pollUpdate() {
  try {
    const u = await api('/api/update');
    updateState = u;
    renderUpdatePill(u);

    if (u && u.state === 'ready_to_restart' && !updateCommitting) {
      const withinWindow = updateClickedAt !== null && (Date.now() - updateClickedAt) <= SMART_AUTO_RESTART_WINDOW_MS;
      const recentlyTyped = (Date.now() - lastInputAt) < RECENT_INPUT_GUARD_MS;
      if (withinWindow && !recentlyTyped && !isUserBusyForAutoRestart()) {
        updateClickedAt = null;
        void commitUpdateRestart();
        return;
      }
    }

    const busy = u && (u.state === 'downloading' || u.state === 'verifying' || u.state === 'installing');
    scheduleUpdatePoll(busy);
  } catch {
    scheduleUpdatePoll(false);
  }
}

async function restoreUpdateHandoff() {
  try {
    const res = await api('/api/update/handoff');
    const h = res && res.handoff;
    if (!h) return;
    const st = h.app_state || {};
    if (st.settings_open && !settingsParam) {
      await openSettings(st.settings_route || undefined);
      if (st.scroll_top > 0) {
        const scroller = $('#settings-root');
        if (scroller) {
          requestAnimationFrame(() => {
            scroller.scrollTop = st.scroll_top;
            syncScrollDepth();
          });
        }
      }
    } else if (st.scroll_top > 0) {
      const targetScroll = st.scroll_top;
      requestAnimationFrame(() => {
        const scroller = $('#pop-body');
        if (scroller) {
          scroller.scrollTop = targetScroll;
          syncScrollDepth();
        }
      });
    }
    if (h.to_version) {
      toast(`Updated to v${h.to_version}`);
    }
  } catch {
    /* non-critical */
  }
}

$('#update-pill')?.addEventListener('click', async () => {
  const u = updateState;
  if (!u || updateCommitting) return;
  if (u.state === 'downloading' || u.state === 'verifying' || u.state === 'installing') return;

  if (u.state === 'ready_to_restart') {
    if (settingsUI.isBusy && settingsUI.isBusy()) {
      toast('Finish editing or sign-in before restarting');
      return;
    }
    await commitUpdateRestart();
    return;
  }

  if (!u.available) return;

  if (!u.can_apply) {
    if (u.release_url) window.open(u.release_url, '_blank', 'noopener');
    return;
  }

  try {
    lastUpdateErr = '';
    updateClickedAt = Date.now();
    const next = await api('/api/update/apply', { method: 'POST' });
    updateState = next;
    renderUpdatePill(next);
    scheduleUpdatePoll(true);
  } catch (err) {
    updateClickedAt = null;
    toast(`Update failed: ${err.message}`);
  }
});

paintThemeButton(currentTheme);
// ?settings=1 opens the settings index, ?settings=<section> one section
// (screenshots and links use it).
const settingsParam = new URLSearchParams(location.search).get('settings');
if (settingsParam) {
  document.body.classList.add('settings-open');
  openSettings(settingsParam === '1' ? undefined : settingsParam);
}
load().then(restoreUpdateHandoff);
pollUpdate();
setInterval(load, 20000);
setInterval(refreshTickers, 1000);
// Showing the popover re-measures: the first paint happens while the window is
// still hidden, where layout can be empty and every measurement too small.
// A short follow-up poll picks up any background refresh RefreshStale started
// when the window opened. Listen to both visibilitychange and focus because
// macOS WKWebView menubar windows may not always toggle document.hidden.
let showFollowupTimer = 0;
let lastShowSync = 0;
function syncOnShow() {
  const now = Date.now();
  if (now - lastShowSync < 250) return;
  lastShowSync = now;
  clearTimeout(showFollowupTimer);
  load();
  pollUpdate();
  if (document.body.classList.contains('settings-open')) settingsUI.reload();
  fitWindow();
  showFollowupTimer = setTimeout(() => {
    if (!document.hidden) load();
  }, 350);
}
document.addEventListener('visibilitychange', () => {
  if (document.hidden) fitWindow({ immediate: true });
  else syncOnShow();
});
window.addEventListener('focus', syncOnShow);
syncScrollDepth();
