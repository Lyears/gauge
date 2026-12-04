'use strict';

// Settings UI for the menubar popover — Minimal Bento (2-level flat IA):
//   Level 1 (Root):   Accounts | Preferences
//   Level 2 (Detail): Source Detail (Cards | Config), Add Subscription, New Account

(function () {
  const esc = (v) =>
    String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  async function api(path, options = {}) {
    const res = await fetch(path, { headers: { 'Content-Type': 'application/json' }, ...options });
    const text = await res.text();
    let body = null;
    if (text) {
      try { body = JSON.parse(text); } catch { body = text; }
    }
    if (!res.ok) throw new Error((body && body.error) || res.statusText || `HTTP ${res.status}`);
    return body;
  }

  function fmtAgo(iso) {
    if (!iso) return '';
    const s = Math.max(0, (Date.now() - new Date(iso).getTime()) / 1000);
    if (Number.isNaN(s)) return '';
    if (s < 60) return 'just now';
    const m = Math.floor(s / 60);
    if (m < 60) return `${m}m ago`;
    const h = Math.floor(m / 60);
    if (h < 24) return `${h}h ago`;
    return `${Math.floor(h / 24)}d ago`;
  }

  function fmtVal(v, unit) {
    if (typeof v !== 'number' || Number.isNaN(v)) return '—';
    if (unit === '%') return v.toLocaleString('en-US', { maximumFractionDigits: 0 });
    if (/^[A-Z]{3}$/.test(unit || '')) return v.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
    if (Math.abs(v) >= 1000) return v.toLocaleString('en-US', { maximumFractionDigits: 0 });
    return v.toLocaleString('en-US', { maximumFractionDigits: 1 });
  }

  function fmtMinutes(m) {
    const n = Number(m);
    if (!Number.isFinite(n) || n <= 0) return String(m);
    if (n >= 60 && n % 60 === 0) return `${n / 60}h`;
    return `${n}m`;
  }

  const SEVERITY = ['expired_auth', 'error', 'unconfigured', 'warning', 'running', 'idle', 'ok'];
  const STATE_TEXT = {
    ok: 'Live',
    warning: 'Low',
    running: 'Syncing',
    unconfigured: 'Not set up',
    expired_auth: 'Expired',
    error: 'Error',
    idle: 'Ready',
  };

  const CHEVRON = '<svg class="sx-chev" viewBox="0 0 20 20" width="13" height="13" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" d="m8 5 5 5-5 5"/></svg>';

  const FAMILY_ICONS = {
    gemini: '<svg viewBox="0 0 16 16" width="11" height="11" aria-hidden="true"><path fill="currentColor" d="M8 0l1.9 5.6L15.5 7.5 9.9 9.4 8 15l-1.9-5.6L.5 7.5l5.6-1.9Z"/></svg>',
    claude: '<svg viewBox="0 0 16 16" width="11" height="11" aria-hidden="true"><g stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M8 1.5v13M2.4 4.75l11.2 6.5M13.6 4.75l-11.2 6.5"/></g></svg>',
  };

  const SOURCE_META = {
    google: {
      code: 'IDE',
      icon: GaugeIcons.svg('google', 16),
      desc: 'Antigravity, Flow & Colab',
    },
    commandcode: {
      code: '',
      icon: GaugeIcons.svg('commandcode', 16),
      desc: '5-hour & weekly plan windows',
    },
    opendesign: {
      code: '',
      icon: GaugeIcons.svg('opendesign', 16),
      desc: 'Design Plan & USD balance',
    },
    gcp: {
      code: 'GCP',
      icon: GaugeIcons.svg('gcp', 16),
      desc: 'BigQuery billing & Gemini API calls',
    },
    general: {
      code: 'APP',
      icon: '<svg viewBox="0 0 18 18" width="15" height="15" aria-hidden="true"><circle cx="9" cy="9" r="5.5" fill="none" stroke="currentColor" stroke-width="1.65"/><path d="M9 3.5a5.5 5.5 0 0 1 0 11Z" fill="currentColor"/></svg>',
      desc: 'Theme & menu bar mark',
    },
  };

  const THEMES = [
    ['auto', 'System', 'Follow macOS'],
    ['light', 'Light', 'Warm paper'],
    ['dark', 'Dark', 'Obsidian'],
  ];
  const ICON_KEY = 'app_icon';
  const ICON_LABELS = { gauge: 'Gauge', classic: 'Classic' };
  const ICON_DESC = { gauge: 'Dial arc', classic: 'Classic G' };
  const TRAY_GLYPH_SVG = {
    gauge: '<svg viewBox="0 0 22 22" width="14" height="14" aria-hidden="true"><path d="M14.4 6.2A5.2 5.2 0 1 0 15.8 11.4" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round"/><circle cx="15.1" cy="5.8" r="1.4" fill="currentColor"/></svg>',
    classic: '<svg viewBox="0 0 22 22" width="14" height="14" aria-hidden="true"><path d="M15.4 7.6A5.6 5.6 0 1 0 16.5 11.5H11" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/><circle cx="11" cy="11" r="1.4" fill="currentColor"/></svg>',
  };

  function refreshMarks() {
    const bust = `/mark.svg?v=${Date.now()}`;
    document.querySelectorAll('img[src^="/mark.svg"]:not([data-icon-thumb])').forEach((img) => { img.src = bust; });
    document.querySelectorAll('link[rel~="icon"][href^="/mark.svg"]').forEach((link) => { link.href = bust; });
  }

  function presetsFor(f) {
    const min = Math.max(1, Number(f.min) || 1);
    const def = Number(f.default) || min;
    let candidates;
    if (def >= 180) candidates = [60, 180, 360, 720];
    else if (def >= 30) candidates = [15, 30, 45, 60, 120];
    else if (min <= 2) candidates = [2, 5, 15, 30];
    else if (min <= 5) candidates = [5, 10, 15, 30];
    else candidates = [10, 20, 30, 60];
    const out = candidates.filter((v) => v >= min);
    if (!out.includes(def)) out.push(def);
    return out.sort((a, b) => a - b).slice(0, 4);
  }

  function create(opts) {
    const root = opts.root;
    const toast = opts.toast || (() => {});

    let sections = [];
    let overview = null;
    let appVersion = '';
    let appUpdate = '';
    let route = null;
    let navStack = [];
    let rootTab = 'accounts';
    let reorderAccounts = false;
    let reorderCards = false;
    let editing = null;
    let confirmKey = null;
    let oauthInFlight = 0;
    let pendingDir = null;
    let pendingScroll = null;
    let checkingUpdate = false;

    root.classList.add('sx', 'sx-stack');

    root.addEventListener('error', (e) => {
      if (e.target && e.target.matches && e.target.matches('img[data-avatar]')) {
        e.target.remove();
      }
    }, true);
    root.addEventListener('load', (e) => {
      if (e.target && e.target.matches && e.target.matches('img[data-avatar]')) {
        e.target.parentElement?.querySelector('.sx-avatar-init')?.remove();
        e.target.parentElement?.classList.add('has-photo');
      }
    }, true);

    async function load() {
      const [settings, ov, upd] = await Promise.all([
        api('/api/settings'),
        api('/api/overview').catch(() => null),
        api('/api/update').catch(() => null),
      ]);
      sections = settings.sections || [];
      overview = ov;
      appVersion = (upd && upd.current) || '';
      appUpdate = upd && upd.available ? String(upd.latest || '') : '';
    }

    const SESSION_GROUP = 'flow-colab';
    const isGoogleGroup = (id) => id === 'google' || id === SESSION_GROUP || /^google-\d+$/.test(id || '');
    const isOAuthSlot = (id) => id === 'google' || /^google-\d+$/.test(id || '');

    function section(id) {
      if (id === SESSION_GROUP) return sections.find((s) => s.id === 'google');
      const direct = sections.find((s) => s.id === id);
      if (direct) return direct;
      const m = /^([a-z][a-z-]*)-(\d+)$/.exec(id || '');
      return m ? sections.find((s) => s.id === m[1]) : undefined;
    }

    function baseId(id) {
      if (id === SESSION_GROUP) return 'google';
      const m = /^([a-z][a-z-]*)-(\d+)$/.exec(id || '');
      return m ? m[1] : id;
    }

    function instanceOf(id) {
      const m = /^([a-z][a-z-]*)-(\d+)$/.exec(id || '');
      if (!m) return null;
      return sections.some((s) => s.id === m[1]) ? { base: m[1], slot: Number(m[2]) } : null;
    }

    function fieldSlot(key) {
      const m = /_(\d)$/.exec(key || '');
      return m ? Number(m[1]) : 0;
    }

    function parseRoute(str) {
      const clean = String(str || '').replace(/^\/+|\/+$/g, '');
      if (!clean) return null;
      if (clean === 'add') return { kind: 'add', id: 'add', depth: 1 };
      if (clean.startsWith('add/')) {
        const prov = clean.slice(4);
        if (prov === 'commandcode' || prov === 'opendesign') {
          return { kind: 'add-instance', id: prov, depth: 2 };
        }
        return { kind: 'add', id: 'add', depth: 1 };
      }
      if (clean === 'general' || clean === 'preferences') {
        rootTab = 'preferences';
        return null;
      }
      if (clean === 'general/network' || clean === 'network') {
        rootTab = 'preferences';
        pendingScroll = 'network';
        return null;
      }
      if (clean === 'general/webhook' || clean === 'webhook') {
        rootTab = 'preferences';
        pendingScroll = 'webhook';
        return null;
      }
      const [id, sub] = clean.split('/');
      const sec = section(id);
      if (!sec) return null;
      if (sec.id === 'general') {
        rootTab = 'preferences';
        if (sub === 'network' || sub === 'webhook') pendingScroll = sub;
        return null;
      }
      const tab = (sub === 'connection' || sub === 'schedule' || sub === 'config') ? 'config' : 'cards';
      return { kind: 'section', id, tab, depth: 1 };
    }

    function serializeRoute(r) {
      if (!r) return rootTab === 'preferences' ? 'general' : '';
      if (r.kind === 'add') return 'add';
      if (r.kind === 'add-instance') return `add/${r.id}`;
      if (r.kind === 'section') return r.tab === 'config' ? `${r.id}/connection` : r.id;
      return r.id || '';
    }

    function layoutGroups() {
      return (overview && overview.layout) || [];
    }

    function groupOf(id) {
      return layoutGroups().find((g) => g.id === id);
    }

    function accountsList() {
      return (overview && overview.accounts) || [];
    }

    function resolveGoogleAccount(id) {
      const g = groupOf(id);
      const inst = instanceOf(id);
      const slot = (g && g.slot) || (inst ? inst.slot : id === 'google' ? 1 : 0);
      const acc = accountsList().find((a) => a.slot === slot) || null;
      if (!slot) return null;
      if (g && (g.email || g.account_name || g.detail)) {
        return {
          slot,
          name: g.account_name || (acc && acc.name) || '',
          email: g.email || (acc && acc.email) || '',
          tier: g.detail || (acc && acc.tier) || '',
          signedIn: Boolean(g.email || g.account_name || acc),
          oauth: Boolean(acc && acc.oauth),
          duplicateOf: (acc && acc.duplicate_of) || 0,
          ideEmail: (acc && acc.ide_email) || '',
          ideUp: Boolean(acc && acc.ide_up),
          signInEmail: (acc && acc.sign_in_email) || '',
          authExpired: Boolean(acc && acc.auth_expired),
        };
      }
      if (acc) {
        return {
          slot,
          name: acc.name || '',
          email: acc.email || '',
          tier: acc.tier || '',
          signedIn: true,
          oauth: Boolean(acc.oauth),
          duplicateOf: acc.duplicate_of || 0,
          ideEmail: acc.ide_email || '',
          ideUp: Boolean(acc.ide_up),
          signInEmail: acc.sign_in_email || '',
          authExpired: Boolean(acc.auth_expired),
        };
      }
      return { slot, name: '', email: '', tier: '', signedIn: false, oauth: false, duplicateOf: 0, ideEmail: '', ideUp: false, signInEmail: '' };
    }

    function accountInitial(acc) {
      const s = (acc && (acc.name || acc.account_name || acc.email)) || 'G';
      return String(s).trim().charAt(0).toUpperCase() || 'G';
    }

    function titleFor(sec, id) {
      const g = groupOf(id) || (sec && groupOf(sec.id));
      if (g && g.title) return g.title;
      return sec ? sec.title : '';
    }

    function titleOfProvider(name) {
      const p = ((overview && overview.providers) || []).find((x) => x.name === name);
      return p ? p.title : name;
    }

    function providersForPage(sec, id) {
      if (!sec) return [];
      const g = groupOf(id);
      if (g && g.providers && g.providers.length) return g.providers;
      if (id && /^google-\d+$/.test(id)) return ['antigravity'];
      if (id === SESSION_GROUP) return ['google-flow', 'colab'];
      return sec.providers || [];
    }

    function runsForProviders(provs) {
      const runs = (overview && overview.runs) || [];
      return provs.map((p) => runs.find((r) => r.provider === p)).filter(Boolean);
    }

    function stateForProviders(provs) {
      if (!provs || !provs.length) return null;
      const runs = runsForProviders(provs);
      if (!runs.length) return { status: 'idle', run: null };
      const worst = runs.slice().sort((a, b) => SEVERITY.indexOf(a.status) - SEVERITY.indexOf(b.status))[0];
      return { status: worst.status, run: worst };
    }

    function navMeta(r) {
      if (!r) return { depth: 0, title: 'Settings', parent: null, providers: [] };
      if (r.kind === 'add') return { depth: 1, title: 'Add Subscription', parent: 'Settings', providers: [] };
      if (r.kind === 'add-instance') {
        const sec = section(r.id);
        return { depth: 2, title: `New ${sec ? sec.title : r.id}`, parent: 'Add Subscription', providers: [] };
      }
      const sec = section(r.id);
      const secTitle = titleFor(sec, r.id) || r.id;
      const provs = providersForPage(sec, r.id);
      return { depth: 1, title: secTitle, parent: 'Settings', providers: provs };
    }

    const instanceBaseKeys = ['commandcode_api_key', 'opendesign_control_key'];

    function fieldsForPage(sec, id) {
      const inst = instanceOf(id);
      return sec.fields.filter((f) => {
        if (f.key === ICON_KEY) return false;
        const slot = fieldSlot(f.key);
        if (inst) {
          if (slot) return slot === inst.slot;
          return !instanceBaseKeys.includes(f.key);
        }
        return !slot;
      });
    }

    function isScheduleField(f) {
      return f.kind === 'number' && f.key.startsWith('refresh_') && f.unit;
    }

    function fieldsForConnection(sec, id) {
      if (isGoogleGroup(id)) return [];
      return fieldsForPage(sec, id).filter((f) => !isScheduleField(f));
    }

    function fieldsForSchedule(sec, id) {
      const list = (isGoogleGroup(id) ? section('google').fields : fieldsForPage(sec, id)).filter(isScheduleField);
      if (!isGoogleGroup(id)) return list;
      const provs = providersForPage(sec, id);
      return list.filter((f) => provs.includes(f.key.replace(/^refresh_/, '').replace(/_minutes$/, '')));
    }

    function ideOffline() {
      return Boolean(overview && overview.sources && overview.sources.antigravity === 'ide_offline');
    }

    async function open(target) {
      try {
        await load();
      } catch (err) {
        root.innerHTML = `<div class="sx-empty-err">Cannot load settings: ${esc(err.message)}</div>`;
        return;
      }
      rootTab = 'accounts';
      pendingScroll = null;
      route = parseRoute(target);
      navStack = [];
      reorderAccounts = false;
      reorderCards = false;
      editing = null;
      confirmKey = null;
      pendingDir = null;
      shownKey = undefined;
      render();
    }

    function navigate(targetStr, dir = 'fwd') {
      const next = parseRoute(targetStr);
      if (dir === 'fwd') {
        const curStr = serializeRoute(route);
        if (curStr !== serializeRoute(next)) {
          if (navStack[navStack.length - 1] !== curStr) navStack.push(curStr);
        }
      }
      route = next;
      reorderAccounts = false;
      reorderCards = false;
      editing = null;
      confirmKey = null;
      pendingDir = dir;
      render();
    }

    function back() {
      if (!route) return false;
      let prevStr = navStack.length ? navStack.pop() : null;
      if (prevStr === null) {
        if (route.kind === 'add-instance') prevStr = 'add';
        else prevStr = '';
      }
      route = parseRoute(prevStr);
      reorderAccounts = false;
      reorderCards = false;
      editing = null;
      confirmKey = null;
      pendingDir = 'back';
      render();
      reloadSection();
      return true;
    }

    /* ---------- render helpers ---------- */

    function visSwitch(kind, id, on, label) {
      return `<label class="sx-switch" title="${esc(label)}"><input type="checkbox" data-vis="${kind}" data-vis-id="${esc(id)}" aria-label="${esc(label)}"${on ? ' checked' : ''} /><span></span></label>`;
    }

    function sourceBadge(id, large = false) {
      const base = baseId(id);
      const meta = SOURCE_META[base] || SOURCE_META.general;
      return `<span class="sx-badge${large ? ' sx-badge-lg' : ''}">${meta.icon}</span>`;
    }

    function planKind(tier) {
      if (!tier) return '';
      if (/ultra/i.test(tier)) return 'ultra';
      if (/pro/i.test(tier)) return 'pro';
      return 'free';
    }

    function planBadge(text) {
      if (!text) return '';
      const kind = planKind(text);
      return `<span class="sx-plan is-${kind}">${esc(text)}</span>`;
    }

    function groupBadge(g, large = false) {
      const avatar = g.id === SESSION_GROUP ? 'web' : g.slot;
      if (!isGoogleGroup(g.id) || !g.picture || !avatar) return sourceBadge(g.id, large);
      const acc = isOAuthSlot(g.id) ? resolveGoogleAccount(g.id) : null;
      const tier = isOAuthSlot(g.id) ? (g.detail || (acc && acc.tier) || '') : '';
      const kind = planKind(tier);
      return `
        <span class="sx-badge sx-badge-photo${large ? ' sx-badge-lg' : ''}"${kind ? ` data-tier="${kind}"` : ''}>
          ${SOURCE_META.google.icon}
          <img data-avatar src="/api/avatar/${avatar}?for=${encodeURIComponent(g.email || '')}" alt="" />
        </span>`;
    }

    function googleAvatar(acc, avatar) {
      const initial = accountInitial(acc);
      const kind = planKind(acc && acc.tier);
      return `
        <span class="sx-avatar"${kind ? ` data-tier="${kind}"` : ''}>
          <span class="sx-avatar-init">${esc(initial)}</span>
          <img data-avatar src="/api/avatar/${avatar || acc.slot}?for=${encodeURIComponent(acc.email || '')}" alt="" />
        </span>`;
    }

    const SET_UP = ['ok', 'warning', 'error', 'expired_auth'];
    function isSetUp(g) {
      if (!g) return false;
      if (instanceOf(g.id)) return true;
      if ((g.items || []).length) return true;
      return runsForProviders(g.providers || []).some((r) => SET_UP.includes(r.status));
    }

    function tag(text) {
      return text ? `<span class="sx-tag">${esc(text)}</span>` : '';
    }

    const BROKEN = ['expired_auth', 'error', 'unconfigured'];

    function browserCookiesEnabled() {
      const g = sections.find((s) => s.id === 'google');
      const f = g && (g.fields || []).find((x) => x.key === 'browser_cookies');
      return !f || (f.value || f.default || 'chrome') !== 'off';
    }

    function isAutoCookiePause(r) {
      return Boolean(
        r
        && (r.provider === 'google-flow' || r.provider === 'colab')
        && r.status === 'expired_auth'
        && browserCookiesEnabled()
        && !/update the cookie/i.test(String(r.error || '')),
      );
    }

    function issueText(provs) {
      const rank = (r) => (isAutoCookiePause(r) ? SEVERITY.indexOf('warning') : SEVERITY.indexOf(r.status));
      const r = runsForProviders(provs).filter((x) => BROKEN.includes(x.status))
        .sort((a, b) => rank(a) - rank(b))[0];
      if (!r) return null;
      if (r.provider === 'antigravity' && r.status === 'unconfigured' && ideOffline() && provs.includes('antigravity')) {
        return { status: 'unconfigured', text: 'IDE not running' };
      }
      const who = provs.length > 1 ? `${titleOfProvider(r.provider).replace(/^(Google|GCP)\s+/i, '')} ` : '';
      if (isAutoCookiePause(r)) {
        const text = `${who}cookie paused`;
        return { status: 'warning', text: text.charAt(0).toUpperCase() + text.slice(1) };
      }
      const text = r.status === 'expired_auth'
        ? `${who}sign-in expired`
        : r.status === 'unconfigured'
          ? (provs.length > 1 ? `${who}not set up` : 'Not set up')
          : `${who}error`;
      return { status: r.status, text: text.charAt(0).toUpperCase() + text.slice(1) };
    }

    function groupMetricSummary(g, provs) {
      const quotas = (overview && overview.quotas) || [];
      const items = g.items || [];
      const activeItems = items.filter((it) => !it.hidden);
      const pool = activeItems.length ? activeItems : items;
      const snaps = pool.map((it) => quotas.find((q) => q.provider === it.provider && q.metric === it.metric)).filter(Boolean);

      let minPct = null;
      for (const sn of snaps) {
        const series = sn.series && sn.series.length ? sn.series : [sn];
        for (const s of series) {
          if ((s.unit || '%') === '%' && s.total > 0) {
            const pct = Math.max(0, Math.min(100, (s.remaining / s.total) * 100));
            if (minPct === null || pct < minPct) minPct = pct;
          }
        }
      }

      const cards = pool.length > 1 ? `${pool.length} cards` : '';
      if (minPct !== null) return [ `${Math.round(minPct)}% left`, cards ].filter(Boolean).join(' · ');
      if (snaps.length) {
        const sn = snaps[0];
        return [ `${fmtVal(sn.remaining, sn.unit)} ${sn.unit || ''}`.trim(), cards ].filter(Boolean).join(' · ');
      }
      const st = stateForProviders(provs);
      return st ? (STATE_TEXT[st.status] || st.status) : 'Ready';
    }

    function sourceCodeFor(g) {
      if (g.id === SESSION_GROUP) return { text: 'CHROME', isPlan: false };
      if (isOAuthSlot(g.id)) {
        const acc = resolveGoogleAccount(g.id);
        const tier = g.detail || (acc && acc.tier) || '';
        if (tier) return { text: String(tier), isPlan: true };
        return { text: g.id === 'google' ? 'IDE' : 'OAUTH', isPlan: false };
      }
      const base = baseId(g.id);
      if (SOURCE_META[base]) return { text: SOURCE_META[base].code || '', isPlan: false };
      return { text: base.toUpperCase(), isPlan: false };
    }

    function renderSourceChip(code) {
      if (!code || !code.text) return '';
      return code.isPlan ? planBadge(code.text) : tag(code.text);
    }

    function statusPillFor(g, provs, issue) {
      if (g.hidden) return { cls: '', label: 'Hidden' };
      if (issue) {
        if (issue.status === 'expired_auth') return { cls: 'is-err', label: 'Expired' };
        if (issue.status === 'error') return { cls: 'is-err', label: 'Error' };
        if (issue.status === 'warning') return { cls: 'is-warn', label: 'Paused' };
        return { cls: '', label: 'Offline' };
      }
      const st = stateForProviders(provs);
      if (!st) return { cls: '', label: 'Ready' };
      if (st.status === 'ok') return { cls: 'is-ok', label: 'Live', dotOnly: true };
      if (st.status === 'warning') return { cls: 'is-warn', label: 'Low' };
      if (st.status === 'running') return { cls: 'is-ink', label: 'Syncing' };
      return { cls: '', label: STATE_TEXT[st.status] || 'Ready' };
    }

    function cardLiveValue(it) {
      const q = ((overview && overview.quotas) || []).find((x) => x.provider === it.provider && x.metric === it.metric);
      if (!q) return { sub: '', right: '' };
      if (q.series && q.series.length) {
        const sub = q.series.map((s) => s.label).join(' · ');
        let lowPct = null;
        for (const s of q.series) {
          if ((s.unit || '%') === '%' && s.total > 0) {
            const p = Math.max(0, Math.min(100, (s.remaining / s.total) * 100));
            if (lowPct === null || p < lowPct) lowPct = p;
          }
        }
        if (lowPct !== null) {
          return { sub, right: `<span class="sx-card-val">${Math.round(lowPct)}<i>%</i></span>` };
        }
      }
      const unit = q.unit || '';
      return {
        sub: q.reset_at ? 'Resets periodically' : (fmtAgo(q.updated_at) ? `Updated ${fmtAgo(q.updated_at)}` : ''),
        right: `<span class="sx-card-val">${fmtVal(q.remaining, unit)}${unit ? `<i>${esc(unit)}</i>` : ''}</span>`,
      };
    }

    function cardGlyph(it) {
      if (it.provider === 'antigravity') {
        const base = it.metric.split('@')[0];
        if (base === 'gemini_models') return FAMILY_ICONS.gemini;
        if (base === 'claude_models') return FAMILY_ICONS.claude;
      }
      return null;
    }

    function slotName(slot) {
      return slot === 1 ? 'the IDE account' : `account ${slot}`;
    }

    function sameEmail(a, b) {
      return Boolean(a && b && a.toLowerCase() === b.toLowerCase());
    }

    /* ---------- Level 1: Root (Accounts | Preferences) ---------- */

    function renderRootTabs(activeCount) {
      return `
        <div class="sx-tabs" role="tablist" aria-label="Settings">
          <button class="sx-tab" type="button" role="tab" data-root-tab="accounts" aria-selected="${rootTab === 'accounts'}">
            <span>Accounts</span>
            ${activeCount ? `<span class="sx-tab-count">${activeCount}</span>` : ''}
          </button>
          <button class="sx-tab" type="button" role="tab" data-root-tab="preferences" aria-selected="${rootTab === 'preferences'}">
            <span>Preferences</span>
          </button>
        </div>`;
    }

    function renderAttentionBanner(groups) {
      for (const g of groups) {
        const sec = section(g.id) || {};
        const provs = providersForPage(sec, g.id);
        const issue = issueText(provs);
        if (issue && (issue.status === 'expired_auth' || issue.status === 'error')) {
          const title = instanceOf(g.id) && !isGoogleGroup(g.id) ? sec.title : g.title;
          const action = issue.status === 'expired_auth' ? 'Re-auth' : 'Fix';
          return `
            <div class="sx-alert-banner" role="alert">
              <div class="sx-alert-copy">
                <b>${esc(title)} · ${esc(issue.text)}</b>
                <span>Open configuration to restore quota updates.</span>
              </div>
              <button class="sx-btn danger sm" type="button" data-nav="${esc(g.id)}/connection">${action}</button>
            </div>`;
        }
      }
      return '';
    }

    function renderAccountsTab(groups) {
      const banner = renderAttentionBanner(groups);
      const canReorder = groups.length > 1;

      const bar = `
        <div class="sx-sec-bar">
          <span class="sx-sec-title">Subscriptions</span>
          <div class="sx-sec-actions">
            ${canReorder ? `<button class="sx-text-btn${reorderAccounts ? ' is-active' : ''}" type="button" data-toggle-reorder="accounts">${reorderAccounts ? 'Done' : 'Reorder'}</button>` : ''}
            <button class="sx-add-pill" type="button" data-nav="add">+ Add</button>
          </div>
        </div>`;

      if (!groups.length) {
        return `
          ${bar}
          <div class="sx-empty-card">
            <b>No subscriptions connected</b>
            <p>Connect Google AI, Command Code, Open Design, or GCP to track usage right from the menu bar.</p>
            <button class="sx-btn primary" type="button" data-nav="add">+ Add subscription</button>
          </div>`;
      }

      if (reorderAccounts) {
        const rows = groups.map((g, idx) => {
          const sec = section(g.id) || {};
          const title = instanceOf(g.id) && !isGoogleGroup(g.id) ? sec.title : g.title;
          const code = sourceCodeFor(g);
          const sub = g.email || g.account_name || code.text;
          return `
            <div class="sx-row${g.hidden ? ' is-hidden' : ''}">
              ${groupBadge(g)}
              <span class="sx-label">
                <b>${esc(title)}</b>
                ${sub ? `<span class="sx-help">${esc(sub)}</span>` : ''}
              </span>
              <span class="sx-order-btns">
                <button class="sx-order-btn" type="button" data-move-group="${esc(g.id)}" data-dir="-1" title="Move up" aria-label="Move ${esc(title)} up"${idx === 0 ? ' disabled' : ''}>↑</button>
                <button class="sx-order-btn" type="button" data-move-group="${esc(g.id)}" data-dir="1" title="Move down" aria-label="Move ${esc(title)} down"${idx === groups.length - 1 ? ' disabled' : ''}>↓</button>
              </span>
              ${visSwitch('group', g.id, !g.hidden, `Show ${title} on Home`)}
            </div>`;
        }).join('');

        return `
          ${banner}
          ${bar}
          <div class="sx-card"><div class="sx-rows">${rows}</div></div>
          <p class="sx-tip">Order here controls how subscriptions stack in the Overview popover.</p>`;
      }

      const wideFlags = groups.map((g) => {
        const acc = isOAuthSlot(g.id) ? resolveGoogleAccount(g.id) : null;
        const email = g.email || (acc && acc.email) || '';
        return isGoogleGroup(g.id) || Boolean(email);
      });
      let compactRun = 0;
      for (let i = 0; i < wideFlags.length; i += 1) {
        if (wideFlags[i]) {
          if (compactRun % 2 === 1) wideFlags[i - 1] = true;
          compactRun = 0;
        } else {
          compactRun += 1;
        }
      }
      if (compactRun % 2 === 1) wideFlags[wideFlags.length - 1] = true;

      const cards = groups.map((g, idx) => {
        const sec = section(g.id) || {};
        const provs = providersForPage(sec, g.id);
        const isGoogle = isGoogleGroup(g.id);
        const acc = isOAuthSlot(g.id) ? resolveGoogleAccount(g.id) : null;
        const email = g.email || (acc && acc.email) || '';
        const title = instanceOf(g.id) && !isGoogle ? sec.title : g.title;
        const issue = issueText(provs);
        const pill = statusPillFor(g, provs, issue);
        const code = sourceCodeFor(g);
        const metric = groupMetricSummary(g, provs);

        let subText = metric;
        let subCls = '';
        if (acc && acc.duplicateOf) {
          subText = `Same as ${slotName(acc.duplicateOf)}`;
        } else if (issue) {
          subText = issue.text;
          subCls = issue.status === 'warning' ? ' is-warn' : (issue.status === 'unconfigured' ? '' : ' is-err');
        } else if (g.id === SESSION_GROUP && email) {
          subText = email;
        } else if (email) {
          subText = metric ? `${email} · ${metric}` : email;
        }

        const isWide = wideFlags[idx];
        const statusEl = pill.dotOnly
          ? `<span class="sx-status-dot ${pill.cls}" title="${esc(pill.label)}" aria-label="${esc(pill.label)}"></span>`
          : `<span class="sx-pill ${pill.cls}">${esc(pill.label)}</span>`;

        const tipParts = [
          title,
          email || g.account_name || '',
          [code.text, pill.label].filter(Boolean).join(' · '),
          issue ? issue.text : metric,
        ].filter(Boolean);

        return `
          <button class="sx-bento-card${isWide ? ' is-wide' : ''}${g.hidden ? ' is-hidden' : ''}" type="button" data-nav="${esc(g.id)}" title="${esc(tipParts.join(' — '))}">
            <div class="sx-acc-top">
              <div class="sx-acc-id">
                ${groupBadge(g)}
                ${renderSourceChip(code)}
              </div>
              ${statusEl}
            </div>
            <div class="sx-acc-body">
              <div class="sx-acc-title-row">
                <span class="sx-acc-name">${esc(title)}</span>
              </div>
              <span class="sx-acc-sub${subCls}">${esc(subText)}</span>
            </div>
          </button>`;
      }).join('');

      return `
        ${banner}
        ${bar}
        <div class="sx-bento-grid">${cards}</div>`;
    }

    function renderPreferencesTab() {
      const genSec = section('general');
      const theme = localStorage.getItem('gauge-theme') || 'auto';
      const iconField = genSec && genSec.fields.find((f) => f.key === ICON_KEY);
      const proxyField = genSec && genSec.fields.find((f) => f.key === 'proxy_url');
      const webhookField = genSec && genSec.fields.find((f) => f.key === 'webhook_url');

      const themeTiles = THEMES.map(([val, label, sub]) => {
        const swatch = val === 'auto'
          ? '<span class="sx-swatch is-auto" aria-hidden="true"><span class="sw-l"></span><span class="sw-d"></span></span>'
          : `<span class="sx-swatch is-${val}" aria-hidden="true"><i></i></span>`;
        return `
          <button class="sx-tile" type="button" role="radio" data-theme-choice="${val}" aria-checked="${val === theme}" title="Theme: ${esc(label)} (${esc(sub)})">
            ${swatch}
            <b>${esc(label)}</b>
            <span>${esc(sub)}</span>
          </button>`;
      }).join('');

      const iconTiles = iconField ? (iconField.options || []).map((o) => `
        <button class="sx-tile" type="button" role="radio" data-icon-choice="${esc(o)}" aria-checked="${o === iconField.value}" title="Menu bar icon: ${esc(ICON_LABELS[o] || o)}">
          <span class="sx-icon-stage">
            <img data-icon-thumb src="/mark.svg?icon=${encodeURIComponent(o)}" width="26" height="26" alt="" />
            <span class="sx-tray-pill">${TRAY_GLYPH_SVG[o] || ''}<span>09:41</span></span>
          </span>
          <b>${esc(ICON_LABELS[o] || o)}</b>
          <span>${esc(ICON_DESC[o] || '')}</span>
        </button>`).join('') : '';

      const proxyVal = proxyField && proxyField.configured ? proxyField.value : '';
      const networkCard = proxyField ? `
        <div class="sx-card sx-card-pad" data-pref-section="network" data-key="proxy_url">
          <div class="sx-card-head">
            <span class="sx-card-title">Network proxy</span>
            <span class="sx-pill" data-net-pill>Checking…</span>
          </div>
          <div class="sx-net-bar">
            <span class="sx-net-text" data-net-text>Reading active route…</span>
            <span class="sx-flag" aria-live="polite" style="margin-left:auto"></span>
          </div>
          <input class="sx-input" data-text="proxy_url" type="text" value="${esc(proxyVal)}"
            placeholder="${esc(proxyField.placeholder || 'Automatic (system proxy)')}" autocomplete="off" spellcheck="false" />
          <div class="sx-btn-row">
            <button class="sx-btn sm" type="button" data-proxy-test>Test route</button>
            <button class="sx-btn primary sm" type="button" data-proxy-detect>Detect local proxy</button>
          </div>
          <div class="sx-net-found" data-net-found hidden></div>
          <span class="sx-card-sub">Loopback calls to 127.0.0.1 (local IDE) always bypass the proxy.</span>
        </div>` : '';

      let webhookCard = '';
      if (webhookField) {
        const isEditing = editing === 'webhook_url';
        const isConfirming = confirmKey === 'clear:webhook_url';
        const whBody = isEditing ? `
          <div class="sx-editor">
            <input class="sx-input" data-secret="webhook_url" type="url" placeholder="${esc(webhookField.placeholder || 'https://hooks.example.com/...')}" autocomplete="off" spellcheck="false" />
            <div class="sx-editor-actions">
              <button class="sx-btn sm" type="button" data-cancel>Cancel</button>
              <button class="sx-btn primary sm" type="button" data-save-secret="webhook_url">Save</button>
            </div>
          </div>` : isConfirming ? `
          <div class="sx-confirm-bar" style="border-radius:10px">
            <span>Remove saved webhook URL?</span>
            <div class="sx-confirm-btns">
              <button class="sx-btn sm" type="button" data-cancel-confirm>Cancel</button>
              <button class="sx-btn danger-fill sm" type="button" data-clear-confirmed="webhook_url">Remove</button>
            </div>
          </div>` : `
          <div class="sx-secret">
            <span class="sx-secret-pill${webhookField.configured ? ' is-set' : ''}">${esc(webhookField.configured ? (webhookField.value || 'Saved') : 'Not configured')}</span>
            <div class="sx-secret-actions">
              ${webhookField.configured
                ? `<button class="sx-btn sm" type="button" data-edit="webhook_url">Replace</button>
                   <button class="sx-btn danger sm" type="button" data-confirm="clear:webhook_url">Remove</button>`
                : '<button class="sx-btn sm" type="button" data-edit="webhook_url">Set URL…</button>'}
            </div>
          </div>`;

        webhookCard = `
          <div class="sx-card sx-card-pad" data-pref-section="webhook" data-key="webhook_url">
            <div class="sx-card-head">
              <span class="sx-card-title">Alerts webhook</span>
              <span class="sx-pill ${webhookField.configured ? 'is-ok' : ''}">${webhookField.configured ? 'Active' : 'Off'}</span>
            </div>
            <span class="sx-card-sub">POSTs JSON when a subscription changes status or runs low.</span>
            ${whBody}
            <details class="sx-disclosure">
              <summary><span>Payload format</span><span>JSON ▾</span></summary>
              <pre class="sx-code">{
  "text": "Gauge · antigravity: Claude &amp; GPT at 12%",
  "provider": "antigravity",
  "message": "Claude &amp; GPT at 12%",
  "source": "gauge"
}</pre>
            </details>
          </div>`;
      }

      const aboutCard = appVersion ? `
        <div class="sx-card">
          <div class="sx-row">
            <span class="sx-badge"><img src="/mark.svg" width="16" height="16" alt="" /></span>
            <span class="sx-label">
              <b>Gauge</b>
              <span class="sx-help">${esc(appUpdate ? `Release ${appUpdate} available` : 'Up to date')}</span>
            </span>
            ${tag(appVersion)}
            <button class="sx-btn sm" type="button" data-check-update${checkingUpdate ? ' disabled' : ''}>${checkingUpdate ? 'Checking…' : 'Check'}</button>
          </div>
        </div>` : '';

      return `
        <div class="sx-card sx-card-pad">
          <div class="sx-card-head">
            <span class="sx-card-title">Appearance</span>
            <span class="sx-card-sub">Synced with Overview</span>
          </div>
          <div class="sx-radio-grid-3" role="radiogroup" aria-label="Theme">${themeTiles}</div>
        </div>
        ${iconTiles ? `
        <div class="sx-card sx-card-pad">
          <div class="sx-card-head">
            <span class="sx-card-title">Menu bar icon</span>
          </div>
          <div class="sx-radio-grid-2" role="radiogroup" aria-label="Icon">${iconTiles}</div>
        </div>` : ''}
        ${networkCard}
        ${webhookCard}
        ${aboutCard}`;
    }

    function renderIndex() {
      const groups = layoutGroups().filter((g) => section(g.id) && isSetUp(g));
      return `
        ${renderRootTabs(groups.length)}
        ${rootTab === 'accounts' ? renderAccountsTab(groups) : renderPreferencesTab()}`;
    }

    /* ---------- Level 2: Source Detail (Cards | Config) ---------- */

    function renderHero(sec, id) {
      if (id === SESSION_GROUP) {
        const g = groupOf(id) || {};
        const who = { name: g.account_name || '', email: g.email || '' };
        return `
          <div class="sx-hero-top">
            ${g.picture ? googleAvatar(who, 'web') : sourceBadge('google', true)}
            <div class="sx-hero-meta">
              <div class="sx-hero-name-row">
                <b>${esc(who.name || who.email || 'Flow & Colab')}</b>
                ${tag('CHROME')}
              </div>
              <span class="sx-hero-sub">${esc(who.email || 'Chrome Google session')}</span>
            </div>
          </div>`;
      }

      if (isOAuthSlot(id)) {
        const acc = resolveGoogleAccount(id);
        if (acc && acc.signedIn) {
          return `
            <div class="sx-hero-top">
              ${googleAvatar(acc)}
              <div class="sx-hero-meta">
                <div class="sx-hero-name-row">
                  <b>${esc(acc.name || acc.email || 'Google Account')}</b>
                  ${acc.tier ? planBadge(acc.tier) : tag(acc.slot === 1 ? 'IDE' : 'OAUTH')}
                </div>
                ${acc.email ? `<span class="sx-hero-sub">${esc(acc.email)}</span>` : ''}
              </div>
            </div>`;
        }
        const slot1 = !acc || acc.slot === 1;
        return `
          <div class="sx-hero-top">
            ${sourceBadge('google', true)}
            <div class="sx-hero-meta">
              <div class="sx-hero-name-row"><b>Google AI</b></div>
              <span class="sx-hero-sub">${slot1 ? 'Open Antigravity IDE or sign in' : 'Sign in with Google'}</span>
            </div>
            <button class="sx-btn primary sm" type="button" data-oauth-slot="${acc ? acc.slot : 1}">Sign in</button>
          </div>`;
      }

      const g = groupOf(id);
      const inst = instanceOf(id);
      const label = (g && g.account_name) || (inst ? `SLOT ${inst.slot}` : (SOURCE_META[baseId(id)]?.code || ''));
      return `
        <div class="sx-hero-top">
          ${sourceBadge(id, true)}
          <div class="sx-hero-meta">
            <div class="sx-hero-name-row">
              <b>${esc(sec.title)}</b>
              ${tag(label)}
            </div>
            ${sec.summary ? `<span class="sx-hero-sub">${esc(sec.summary)}</span>` : ''}
          </div>
        </div>`;
    }

    const FIX_TEXT = { expired_auth: 'Re-auth', error: 'Fix', unconfigured: 'Set up' };

    function healthMessage(r) {
      if (!BROKEN.includes(r.status)) return '';
      if (isAutoCookiePause(r)) {
        const text = 'Waiting for Chrome to refresh your Google session — open any Google page in Chrome.';
        return `<span class="sx-health-msg" title="${esc(text)}">${esc(text)}</span>`;
      }
      if (!r.error) return '';
      let text = r.error;
      if (r.status === 'unconfigured') {
        if (!(r.provider === 'antigravity' && ideOffline())) return '';
        text = 'IDE closed. Open it, or sign in under Config to read quota while closed.';
      }
      return `<span class="sx-health-msg" title="${esc(text)}">${esc(text)}</span>`;
    }

    function renderHealth(id, provs, activeTab) {
      if (!provs.length) return '';
      const runs = runsForProviders(provs);
      const list = provs.map((p) => runs.find((r) => r.provider === p) || { provider: p, status: 'idle' });
      const lines = list.map((r) => {
        const name = provs.length > 1 ? titleOfProvider(r.provider) : 'Collector';
        const autoCookie = isAutoCookiePause(r);
        const broken = BROKEN.includes(r.status);
        const dotClass = autoCookie ? 'warning' : r.status;
        const when = r.last_run ? fmtAgo(r.last_run) : (STATE_TEXT[r.status] || '');
        const fixLabel = r.provider === 'antigravity' && r.status === 'unconfigured' && ideOffline() ? 'Sign in' : FIX_TEXT[r.status];
        const right = autoCookie
          ? '<span class="sx-health-time">Auto-recovers</span>'
          : broken && activeTab !== 'config'
            ? `<button class="sx-health-fix is-${esc(r.status)}" type="button" data-detail-tab="config">${fixLabel}</button>`
            : `<span class="sx-health-time">${esc(r.status === 'running' ? 'Syncing' : when)}</span>`;
        return `
          <div class="sx-health-line">
            <span class="sx-dot ${esc(dotClass)}"></span>
            <span class="sx-health-name">${esc(name)}</span>
            ${right}
            ${healthMessage(r)}
          </div>`;
      }).join('');
      return `<div class="sx-health">${lines}</div>`;
    }

    function renderDetailCardsTab(g) {
      if (!g) {
        return `<div class="sx-card sx-card-pad"><span class="sx-card-sub">Cards appear after the first successful refresh.</span></div>`;
      }
      const items = g.items || [];
      const visCount = items.filter((it) => !it.hidden).length;
      const canReorder = items.length > 1;

      const rows = items.map((it, idx) => {
        const info = cardLiveValue(it);
        const glyph = cardGlyph(it);
        const lead = glyph
          ? `<span class="sx-fam-glyph">${glyph}</span>`
          : '<span class="sx-card-dot"></span>';
        const orderCtl = reorderCards ? `
          <span class="sx-order-btns">
            <button class="sx-order-btn" type="button" data-move-item="${esc(it.id)}" data-group-id="${esc(g.id)}" data-dir="-1" title="Move up" aria-label="Move ${esc(it.label)} up"${idx === 0 ? ' disabled' : ''}>↑</button>
            <button class="sx-order-btn" type="button" data-move-item="${esc(it.id)}" data-group-id="${esc(g.id)}" data-dir="1" title="Move down" aria-label="Move ${esc(it.label)} down"${idx === items.length - 1 ? ' disabled' : ''}>↓</button>
          </span>` : info.right;

        return `
          <div class="sx-row${it.hidden ? ' is-hidden' : ''}">
            ${lead}
            <span class="sx-label">
              <b>${esc(it.label)}</b>
              ${info.sub ? `<span class="sx-help">${esc(info.sub)}</span>` : ''}
            </span>
            ${orderCtl}
            ${visSwitch('item', it.id, !it.hidden, `Show ${it.label}`)}
          </div>`;
      }).join('');

      return `
        <div class="sx-card">
          <div class="sx-rows">
            <div class="sx-row">
              <span class="sx-label">
                <b>Show on Home</b>
                <span class="sx-help">${g.hidden ? 'Hidden from Overview; still refreshes in background.' : 'Visible in the Overview popover.'}</span>
              </span>
              ${visSwitch('group', g.id, !g.hidden, `Show ${g.title} on Home`)}
            </div>
          </div>
        </div>
        <div class="sx-sec-bar">
          <span class="sx-sec-title">Quota cards</span>
          <div class="sx-sec-actions">
            <span class="sx-sec-meta">${items.length ? `${visCount}/${items.length}` : '0'}</span>
            ${canReorder ? `<button class="sx-text-btn${reorderCards ? ' is-active' : ''}" type="button" data-toggle-reorder="cards">${reorderCards ? 'Done' : 'Reorder'}</button>` : ''}
          </div>
        </div>
        <div class="sx-card${g.hidden ? ' sx-dimmed' : ''}">
          <div class="sx-rows">
            ${rows || '<div class="sx-row"><span class="sx-help">Cards appear after the first successful refresh.</span></div>'}
          </div>
        </div>`;
    }

    function labelBlock(f) {
      return `<span class="sx-label"><b>${esc(f.label)}</b>${f.help ? `<span class="sx-help">${esc(f.help)}</span>` : ''}</span>`;
    }

    function renderSecret(f, autoOpen = false) {
      const key = esc(f.key);
      const isEditing = editing === f.key || (autoOpen && !f.configured);
      const isConfirming = confirmKey === `clear:${f.key}`;

      if (isEditing) {
        const ctl = f.multiline
          ? `<textarea class="sx-input" data-secret="${key}" rows="4" placeholder="${esc(f.placeholder || '')}" spellcheck="false"></textarea>`
          : `<input class="sx-input" data-secret="${key}" type="${f.key === 'webhook_url' ? 'url' : 'password'}" placeholder="${esc(f.placeholder || '')}" autocomplete="off" spellcheck="false" />`;
        return `
          <div class="sx-row stack" data-key="${key}">
            ${labelBlock(f)}
            <div class="sx-editor">
              ${ctl}
              <div class="sx-editor-actions">
                ${autoOpen && !f.configured ? '' : '<button class="sx-btn sm" type="button" data-cancel>Cancel</button>'}
                <button class="sx-btn primary sm" type="button" data-save-secret="${key}">Save</button>
              </div>
            </div>
          </div>`;
      }

      if (isConfirming) {
        return `
          <div class="sx-confirm-bar">
            <span>Remove saved <b>${esc(f.label)}</b>?</span>
            <div class="sx-confirm-btns">
              <button class="sx-btn sm" type="button" data-cancel-confirm>Cancel</button>
              <button class="sx-btn danger-fill sm" type="button" data-clear-confirmed="${key}">Remove</button>
            </div>
          </div>`;
      }

      const state = f.configured
        ? `<span class="sx-secret-pill is-set">${esc(f.value || 'Saved')}</span>`
        : `<span class="sx-secret-pill">${f.optional ? 'Not set' : 'Required'}</span>`;
      const buttons = f.configured
        ? `<button class="sx-btn sm" type="button" data-edit="${key}">Replace</button>
           <button class="sx-btn danger sm" type="button" data-confirm="clear:${key}">Remove</button>`
        : `<button class="sx-btn sm" type="button" data-edit="${key}">Set…</button>`;

      return `
        <div class="sx-row stack" data-key="${key}">
          ${labelBlock(f)}
          <div class="sx-secret">
            ${state}
            <div class="sx-secret-actions">${buttons}</div>
          </div>
        </div>`;
    }

    function renderField(f) {
      const key = esc(f.key);
      if (f.kind === 'switch') {
        const on = f.value === f.options[0];
        return `
          <div class="sx-row" data-key="${key}">
            ${labelBlock(f)}
            <label class="sx-switch"><input type="checkbox" data-switch="${key}"${on ? ' checked' : ''} /><span></span></label>
          </div>`;
      }
      if (f.kind === 'select') {
        return `
          <div class="sx-row" data-key="${key}">
            ${labelBlock(f)}
            <span class="sx-seg" role="radiogroup">${(f.options || []).map((o) =>
              `<button type="button" role="radio" data-select="${key}" data-value="${esc(o)}" aria-checked="${o === f.value}">${esc(o)}</button>`).join('')}</span>
          </div>`;
      }
      if (f.kind === 'secret') return renderSecret(f);

      const isNumber = f.kind === 'number';
      const value = f.configured ? f.value : '';
      const placeholder = f.placeholder || f.default || '';
      const input = `<input class="sx-input${isNumber ? ' num' : ''}" data-text="${key}" type="${isNumber ? 'number' : 'text'}"${isNumber ? ' step="any" inputmode="decimal"' : ''}
          value="${esc(value)}" placeholder="${esc(placeholder)}" autocomplete="off" spellcheck="false" />`;
      if (isNumber) {
        return `
          <div class="sx-row" data-key="${key}">
            ${labelBlock(f)}
            <span class="sx-flag" aria-live="polite"></span>
            <span class="sx-num">${input}${f.unit ? `<i>${esc(f.unit)}</i>` : ''}</span>
          </div>`;
      }
      if ((f.placeholder || '').length <= 18 && (value || '').length <= 18) {
        return `
          <div class="sx-row" data-key="${key}">
            ${labelBlock(f)}
            <span class="sx-flag" aria-live="polite"></span>
            <span class="sx-text">${input}</span>
          </div>`;
      }
      return `
        <div class="sx-row stack" data-key="${key}">
          <span class="sx-row-head">${labelBlock(f)}<span class="sx-flag" aria-live="polite"></span></span>
          ${input}
        </div>`;
    }

    function renderScheduleCard(sec, id) {
      const fields = fieldsForSchedule(sec, id);
      if (!fields.length) return '';
      const provs = providersForPage(sec, id);
      const runs = runsForProviders(provs);

      const blocks = fields.map((f) => {
        const key = esc(f.key);
        const prov = f.key.replace(/^refresh_/, '').replace(/_minutes$/, '');
        const run = runs.find((r) => r.provider === prov);
        const currentNum = Number(f.configured ? f.value : f.default);
        const presets = presetsFor(f);
        const defNum = Number(f.default);

        const chips = presets.map((v) => {
          const active = currentNum === v;
          return `<button type="button" class="sx-chip" data-preset="${v}" data-preset-key="${key}" data-default="${defNum}" aria-pressed="${active}">${fmtMinutes(v)}</button>`;
        }).join('');

        return `
          <div class="sx-sched-row" data-key="${key}">
            <div class="sx-sched-head">
              <span class="sx-label">
                <b>${esc(f.label)}</b>
                <span class="sx-help">Default ${esc(fmtMinutes(f.default))} · min ${esc(fmtMinutes(f.min || 1))}${run && run.last_run ? ` · ran ${esc(fmtAgo(run.last_run))}` : ''}</span>
              </span>
              <span class="sx-flag" aria-live="polite"></span>
              <span class="sx-num">
                <input class="sx-input num" data-text="${key}" type="number" step="1" min="${esc(f.min || 1)}" inputmode="numeric"
                  value="${esc(f.configured ? f.value : '')}" placeholder="${esc(f.default || '')}" autocomplete="off" />
                <i>min</i>
              </span>
            </div>
            <div class="sx-chips" role="group" aria-label="${esc(f.label)} presets">${chips}</div>
          </div>`;
      }).join('');

      return `
        <div class="sx-sec-bar"><span class="sx-sec-title">Refresh interval</span></div>
        <div class="sx-card"><div class="sx-rows">${blocks}</div></div>`;
    }

    function renderSignInCard(id) {
      const acc = resolveGoogleAccount(id);
      if (!acc) return '';
      const slot1 = acc.slot === 1;
      const email = slot1 ? acc.signInEmail : acc.email;
      const btn = (cls, text) => `<button class="sx-btn sm${cls}" type="button" data-oauth-slot="${acc.slot}">${text}</button>`;

      if (!acc.oauth) {
        return `
          <div class="sx-card">
            <div class="sx-rows">
              <div class="sx-row">
                <span class="sx-label">
                  <b>Google sign-in</b>
                  <span class="sx-help">${slot1 ? 'Optional fallback when Antigravity IDE is closed.' : 'Required to read this account.'}</span>
                </span>
                ${slot1 ? btn('', 'Set up') : btn(' primary', 'Sign in')}
              </div>
            </div>
          </div>`;
      }

      if (confirmKey === `sign-out:${acc.slot}`) {
        return `
          <div class="sx-card">
            <div class="sx-confirm-bar">
              <span>Sign out <b>${esc(email || 'Google account')}</b> from Gauge?</span>
              <div class="sx-confirm-btns">
                <button class="sx-btn sm" type="button" data-cancel-confirm>Cancel</button>
                <button class="sx-btn danger-fill sm" type="button" data-sign-out="${acc.slot}">Sign out</button>
              </div>
            </div>
          </div>`;
      }

      let help;
      if (acc.authExpired) help = 'Google rejected this sign-in. Sign in again to restore.';
      else if (acc.duplicateOf) help = `Same account as ${slotName(acc.duplicateOf)}.`;
      else if (slot1 && acc.ideEmail && email && !sameEmail(acc.ideEmail, email)) help = `Differs from IDE (${acc.ideEmail}); used when IDE is closed.`;
      else if (slot1) help = 'Fallback when IDE is closed or quota is stale.';
      else help = 'Read via Cloud Code API independently of the IDE.';

      const right = acc.authExpired
        ? btn(' primary', 'Re-auth')
        : (slot1 ? `<button class="sx-btn danger sm" type="button" data-confirm="sign-out:${acc.slot}">Sign out</button>` : '');

      return `
        <div class="sx-card">
          <div class="sx-rows">
            <div class="sx-row">
              <span class="sx-label">
                <span class="sx-hero-name-row">
                  <b>${esc(email || 'Google account')}</b>
                  ${acc.authExpired ? '' : tag('SIGNED IN')}
                </span>
                <span class="sx-help">${esc(help)}</span>
              </span>
              ${right}
            </div>
          </div>
        </div>`;
    }

    function renderIDECard() {
      const acc = resolveGoogleAccount('google');
      const src = overview && overview.sources && overview.sources.antigravity;
      const running = Boolean((acc && acc.ideUp) || src === 'local_ide');
      const email = acc && acc.ideEmail;
      const pill = running
        ? '<span class="sx-pill is-ok">Running</span>'
        : (src === 'cloud_api' || src === 'ide_offline' ? '<span class="sx-pill">Offline</span>' : '');
      const help = email
        ? (running ? 'Read locally over loopback; zero external requests.' : 'Cached from the last time the IDE ran.')
        : 'Open Antigravity IDE and sign in; Gauge detects it automatically.';
      return `
        <div class="sx-card">
          <div class="sx-rows">
            <div class="sx-row">
              <span class="sx-label">
                <b>${esc(email || 'No IDE account detected')}</b>
                <span class="sx-help">${esc(help)}</span>
              </span>
              ${pill}
            </div>
          </div>
        </div>`;
    }

    function renderCookiesCard() {
      const fields = section('google').fields;
      const chromeSwitch = fields.find((f) => f.key === 'browser_cookies');
      const cookieFields = fields.filter((f) => f.key === 'flow_cookie' || f.key === 'colab_cookie');
      const chromeOn = chromeSwitch && chromeSwitch.value === 'chrome';
      return `
        <div class="sx-sec-bar">
          <span class="sx-sec-title">Flow &amp; Colab cookies</span>
          ${chromeOn ? '<span class="sx-sec-meta">Chrome</span>' : ''}
        </div>
        <div class="sx-card">
          <div class="sx-rows">
            ${chromeSwitch ? renderField(chromeSwitch) : ''}
            <div class="${chromeOn ? 'sx-dimmed' : ''}">
              ${cookieFields.map(renderField).join('')}
            </div>
          </div>
        </div>`;
    }

    function renderConnectionCards(sec, id) {
      const inst = instanceOf(id);
      const provs = providersForPage(sec, id);
      const cookies = provs.includes('google-flow') || provs.includes('colab') ? renderCookiesCard() : '';

      if (id === SESSION_GROUP) return cookies;

      if (/^google-\d+$/.test(id)) {
        return `
          <div class="sx-sec-bar"><span class="sx-sec-title">Google sign-in</span></div>
          ${renderSignInCard(id)}
          ${cookies}`;
      }

      if (id === 'google') {
        return `
          <div class="sx-sec-bar"><span class="sx-sec-title">Antigravity IDE</span></div>
          ${renderIDECard()}
          <div class="sx-sec-bar"><span class="sx-sec-title">Cloud fallback</span></div>
          ${renderSignInCard('google')}
          ${cookies}`;
      }

      const fields = fieldsForConnection(sec, id);
      if (sec.id === 'gcp') {
        const exportKeys = ['gcp_project_id', 'gcp_billing_table', 'gcp_initial_credits', 'gcp_currency'];
        const exportFields = fields.filter((f) => exportKeys.includes(f.key));
        const authFields = fields.filter((f) => !exportKeys.includes(f.key));
        return `
          <div class="sx-sec-bar"><span class="sx-sec-title">BigQuery export</span></div>
          <div class="sx-card"><div class="sx-rows">${exportFields.map(renderField).join('')}</div></div>
          <div class="sx-sec-bar"><span class="sx-sec-title">Authentication</span></div>
          <div class="sx-card"><div class="sx-rows">${authFields.map(renderField).join('')}</div></div>
          <p class="sx-tip">Falls back to Application Default Credentials (gcloud auth) when empty.</p>`;
      }

      const autoOpenSecret = sec.id === 'commandcode' || sec.id === 'opendesign';
      return `
        <div class="sx-sec-bar"><span class="sx-sec-title">${inst ? 'Account credentials' : 'Credentials'}</span></div>
        <div class="sx-card"><div class="sx-rows">${fields.map((f) => (f.kind === 'secret' ? renderSecret(f, autoOpenSecret) : renderField(f))).join('')}</div></div>`;
    }

    function renderDangerCard(sec, id, g) {
      const inst = instanceOf(id);
      const isGoogleExtra = /^google-\d+$/.test(id) && g && g.slot > 1;
      if (!isGoogleExtra && !inst) return '';

      const who = (g && (g.account_name || g.email)) || titleFor(sec, id);
      const what = isGoogleExtra
        ? 'Removes this Google sign-in from Gauge only.'
        : 'Removes this account key and label from Gauge.';

      if (confirmKey === 'remove-account') {
        return `
          <div class="sx-card">
            <div class="sx-confirm-bar">
              <span>Remove <b>${esc(who)}</b> from this device?</span>
              <div class="sx-confirm-btns">
                <button class="sx-btn sm" type="button" data-cancel-confirm>Cancel</button>
                <button class="sx-btn danger-fill sm" type="button" ${isGoogleExtra ? `data-do-remove-account="${g.slot}"` : 'data-do-remove-instance'}>Remove</button>
              </div>
            </div>
          </div>`;
      }

      return `
        <div class="sx-card">
          <div class="sx-rows">
            <div class="sx-row">
              <span class="sx-label">
                <b>Remove account</b>
                <span class="sx-help">${esc(what)}</span>
              </span>
              <button class="sx-btn danger sm" type="button" data-confirm="remove-account">Remove…</button>
            </div>
          </div>
        </div>`;
    }

    function renderSection(sec, id, activeTab) {
      const provs = providersForPage(sec, id);
      const g = groupOf(id);
      const itemCount = g && g.items ? g.items.length : 0;

      const tabs = `
        <div class="sx-tabs" role="tablist" aria-label="Account sections">
          <button class="sx-tab" type="button" role="tab" data-detail-tab="cards" aria-selected="${activeTab === 'cards'}">
            <span>Cards</span>
            ${itemCount ? `<span class="sx-tab-count">${itemCount}</span>` : ''}
          </button>
          <button class="sx-tab" type="button" role="tab" data-detail-tab="config" aria-selected="${activeTab === 'config'}">
            <span>Config</span>
          </button>
        </div>`;

      const body = activeTab === 'cards'
        ? renderDetailCardsTab(g)
        : `
          ${renderScheduleCard(sec, id)}
          ${renderConnectionCards(sec, id)}
          ${renderDangerCard(sec, id, g)}`;

      return `
        <div class="sx-hero-card">
          ${renderHero(sec, id)}
          ${renderHealth(id, provs, activeTab)}
        </div>
        ${tabs}
        ${body}`;
    }

    /* ---------- Level 2: Add Subscription & Add Instance ---------- */

    function primaryConfigured(provider, secretKey) {
      const sec = section(provider);
      const keyField = sec && sec.fields.find((f) => f.key === secretKey);
      if (keyField && keyField.configured) return true;
      const g = groupOf(provider);
      if (g && g.items && g.items.length > 0) return true;
      const st = stateForProviders([provider]);
      return Boolean(st && st.status === 'ok');
    }

    function renderAdd() {
      const accounts = accountsList();
      const groups = layoutGroups();
      const ccPrimary = primaryConfigured('commandcode', 'commandcode_api_key') || isSetUp(groupOf('commandcode'));
      const ccExtras = groups.filter((g) => g.id.startsWith('commandcode-')).length;
      const ccCount = (ccPrimary ? 1 : 0) + ccExtras;
      const ccTotalSlots = groups.filter((g) => g.id === 'commandcode' || g.id.startsWith('commandcode-')).length;

      const odPrimary = primaryConfigured('opendesign', 'opendesign_control_key') || isSetUp(groupOf('opendesign'));
      const odExtras = groups.filter((g) => g.id.startsWith('opendesign-')).length;
      const odCount = (odPrimary ? 1 : 0) + odExtras;
      const odTotalSlots = groups.filter((g) => g.id === 'opendesign' || g.id.startsWith('opendesign-')).length;

      const gcpSec = section('gcp');
      const gcpProj = gcpSec && gcpSec.fields.find((f) => f.key === 'gcp_project_id');
      const gcpTbl = gcpSec && gcpSec.fields.find((f) => f.key === 'gcp_billing_table');
      const gcpReady = Boolean(gcpProj && gcpProj.configured && gcpTbl && gcpTbl.configured);

      const googleCount = Math.max(accounts.length, isSetUp(groupOf('google')) ? 1 : 0);
      const gcpSetUp = isSetUp(groupOf('gcp'));
      const countTag = (n) => tag(n ? `${n}/3` : 'NEW');
      const googleAtMax = accounts.length >= 3;
      const ccFull = ccTotalSlots >= 3 && ccPrimary;
      const odFull = odTotalSlots >= 3 && odPrimary;
      const ccTarget = ccPrimary ? 'add/commandcode' : 'commandcode/connection';
      const odTarget = odPrimary ? 'add/opendesign' : 'opendesign/connection';

      return `
        <p class="sx-tip">Connect a new provider or add another account slot.</p>
        <div class="sx-card">
          <div class="sx-rows">
            <div class="sx-row${googleAtMax ? ' is-disabled' : ' is-clickable'}" ${googleAtMax ? 'aria-disabled="true"' : 'data-oauth-slot="next" role="button" tabindex="0"'}>
              ${sourceBadge('google')}
              <span class="sx-label">
                <b>Google AI Account</b>
                <span class="sx-help">Antigravity quota via Google sign-in</span>
              </span>
              ${countTag(googleCount)}
              ${googleAtMax ? '' : CHEVRON}
            </div>
            <div class="sx-row${ccFull ? ' is-disabled' : ' is-clickable'}" ${ccFull ? 'aria-disabled="true"' : `data-nav="${ccTarget}" role="button" tabindex="0"`}>
              ${sourceBadge('commandcode')}
              <span class="sx-label">
                <b>Command Code</b>
                <span class="sx-help">${esc(SOURCE_META.commandcode.desc)}</span>
              </span>
              ${countTag(ccCount)}
              ${ccFull ? '' : CHEVRON}
            </div>
            <div class="sx-row${odFull ? ' is-disabled' : ' is-clickable'}" ${odFull ? 'aria-disabled="true"' : `data-nav="${odTarget}" role="button" tabindex="0"`}>
              ${sourceBadge('opendesign')}
              <span class="sx-label">
                <b>Open Design</b>
                <span class="sx-help">${esc(SOURCE_META.opendesign.desc)}</span>
              </span>
              ${countTag(odCount)}
              ${odFull ? '' : CHEVRON}
            </div>
            <div class="sx-row is-clickable" data-nav="${gcpReady ? 'gcp' : 'gcp/connection'}" role="button" tabindex="0">
              ${sourceBadge('gcp')}
              <span class="sx-label">
                <b>Google Cloud</b>
                <span class="sx-help">BigQuery billing &amp; Gemini API</span>
              </span>
              ${tag(gcpSetUp ? 'LIVE' : 'NEW')}
              ${CHEVRON}
            </div>
          </div>
        </div>`;
    }

    function renderAddInstance(provider) {
      const sec = section(provider);
      const title = sec ? sec.title : provider;
      const secretField = sec && sec.fields.find((f) => f.kind === 'secret');
      return `
        <div class="sx-card sx-card-pad">
          <div class="sx-hero-top">
            ${sourceBadge(provider, true)}
            <div class="sx-hero-meta">
              <div class="sx-hero-name-row"><b>New ${esc(title)}</b></div>
              <span class="sx-hero-sub">Tracked as its own card group in Overview.</span>
            </div>
          </div>
          <div class="sx-form">
            <label class="sx-field-block">
              <span class="sx-field-lbl">Account name</span>
              <input class="sx-input" data-new-instance-name type="text" placeholder="e.g. Work or Studio" autocomplete="off" spellcheck="false" />
            </label>
            <label class="sx-field-block">
              <span class="sx-field-lbl">${esc(secretField ? secretField.label : 'API key')} <i>(optional)</i></span>
              <input class="sx-input" data-new-instance-secret type="password" placeholder="${esc(secretField ? secretField.placeholder : '')}" autocomplete="off" spellcheck="false" />
              <span class="sx-help">Stored encrypted on this device. You can add or replace it later.</span>
            </label>
            <div class="sx-form-actions">
              <button class="sx-btn" type="button" data-back>Cancel</button>
              <button class="sx-btn primary" type="button" data-create-instance="${esc(provider)}">Add account</button>
            </div>
          </div>
        </div>`;
    }

    /* ---------- Network status & proxy test ---------- */

    async function netStatus() {
      try {
        const res = await api('/api/proxy');
        paintNet(res.config);
      } catch (err) {
        paintNet(null, err.message);
      }
    }

    function paintNet(cfg, error) {
      const pill = root.querySelector('[data-net-pill]');
      const text = root.querySelector('[data-net-text]');
      if (!pill || !text) return;
      if (!cfg) {
        pill.className = 'sx-pill';
        pill.textContent = 'Unknown';
        text.textContent = error || '';
        return;
      }
      const origin = { setting: 'custom', environment: 'env', system: 'system' }[cfg.source];
      if (cfg.url) {
        pill.className = 'sx-pill is-ok';
        pill.textContent = cfg.source === 'setting' ? 'Custom' : 'Automatic';
        text.textContent = `${cfg.url}${origin && cfg.source !== 'setting' ? ` · ${origin}` : ''}`;
      } else {
        pill.className = 'sx-pill';
        pill.textContent = 'Direct';
        text.textContent = cfg.source === 'setting' ? 'Proxy disabled' : 'No proxy configured';
      }
    }

    async function runProxyCheck() {
      const input = root.querySelector('[data-text="proxy_url"]');
      const proxy = input ? input.value.trim() : '';
      const found = root.querySelector('[data-net-found]');
      for (const b of root.querySelectorAll('[data-proxy-test], [data-proxy-detect]')) b.disabled = true;
      try {
        const res = await api('/api/proxy/test', { method: 'POST', body: JSON.stringify({ proxy }) });
        paintNet(res.config);
        const text = root.querySelector('[data-net-text]');
        if (text) {
          text.textContent = res.ok
            ? `Reached Google in ${Math.max(1, res.latency_ms)} ms`
            : `Failed — ${res.error || 'no response'}`;
          text.dataset.state = res.ok ? 'ok' : 'error';
        }
        if (found) {
          const cands = res.candidates || [];
          found.hidden = false;
          found.innerHTML = cands.length
            ? `<span class="sx-net-found-head">Detected local proxies</span><div class="sx-chips">${cands.map((c) => `
                <button class="sx-chip" type="button" data-proxy-use="${esc(c.url)}" title="Use ${esc(c.url)}">
                  ${esc(c.url.replace(/^http:\/\//, ''))}<i>${Math.max(1, c.latency_ms)}ms</i>
                </button>`).join('')}</div>`
            : '<span class="sx-card-sub">No local proxy answered on standard ports (Clash, Surge, v2rayN).</span>';
          if (opts.onRender) opts.onRender();
        }
      } catch (err) {
        toast(err.message);
        if (found) {
          found.hidden = false;
          found.innerHTML = `<span class="sx-card-sub">${esc(err.message)}</span>`;
        }
      } finally {
        for (const b of root.querySelectorAll('[data-proxy-test], [data-proxy-detect]')) b.disabled = false;
      }
    }

    /* ---------- main render ---------- */

    function renderDetailView(r) {
      if (!r) return '';
      if (r.kind === 'add') return renderAdd();
      if (r.kind === 'add-instance') return renderAddInstance(r.id);
      const sec = section(r.id);
      if (!sec) return '';
      return renderSection(sec, r.id, r.tab || 'cards');
    }

    let shownKey;
    function render() {
      const curKey = serializeRoute(route);
      const moved = shownKey !== curKey;
      shownKey = curKey;
      const scroller = opts.scroller || root;
      const top = scroller.scrollTop;
      const anim = moved && pendingDir ? ` sx-anim-${pendingDir}` : '';
      pendingDir = null;

      if (route) {
        root.innerHTML = `<div class="sx-detail${anim}">${renderDetailView(route)}</div>`;
      } else {
        root.innerHTML = `<nav class="sx-index${anim}">${renderIndex()}</nav>`;
      }

      if (moved) {
        scroller.scrollTop = 0;
        if (opts.onNavigate) opts.onNavigate(navMeta(route));
      } else {
        scroller.scrollTop = top;
      }
      if (opts.onRender) opts.onRender();

      if (!route && rootTab === 'preferences') {
        netStatus();
        if (pendingScroll) {
          const targetEl = root.querySelector(`[data-pref-section="${CSS.escape(pendingScroll)}"]`);
          pendingScroll = null;
          if (targetEl) requestAnimationFrame(() => targetEl.scrollIntoView({ behavior: 'smooth', block: 'nearest' }));
        }
      }
    }

    /* ---------- persistence & ordering ---------- */

    function fieldOf(key) {
      for (const s of sections) {
        const f = s.fields.find((x) => x.key === key);
        if (f) return f;
      }
      return null;
    }

    function flag(key, state, text) {
      const el = root.querySelector(`[data-key="${CSS.escape(key)}"] .sx-flag`);
      if (!el) return;
      el.dataset.state = state;
      el.textContent = text || '';
      if (state === 'saved') {
        setTimeout(() => {
          if (el.dataset.state === 'saved') {
            el.textContent = '';
            el.dataset.state = '';
          }
        }, 1600);
      }
    }

    async function save(key, value) {
      const f = fieldOf(key);
      try {
        if (value === '') await api(`/api/settings/${encodeURIComponent(key)}`, { method: 'DELETE' });
        else await api('/api/settings', { method: 'POST', body: JSON.stringify({ [key]: value }) });
        if (f) {
          f.configured = value !== '';
          f.value = value === '' ? (f.default || '') : (f.sensitive ? '••••' + value.slice(-4) : value);
        }
        if (opts.onSaved) opts.onSaved(key);
        return true;
      } catch (err) {
        toast(err.message);
        return false;
      }
    }

    function schedulePostSaveRefresh() {
      for (const delay of [1500, 4000]) {
        setTimeout(() => {
          if (!root.isConnected || document.hidden) return;
          if (opts.onSaved) opts.onSaved();
          reloadSection();
        }, delay);
      }
    }

    function triggersRefresh(key) {
      return key === 'proxy_url'
        || key === 'browser_cookies'
        || key === 'flow_cookie'
        || key === 'colab_cookie'
        || key.startsWith('antigravity_refresh_token')
        || key.startsWith('commandcode_api_key')
        || key.startsWith('opendesign_control_key')
        || key.startsWith('gcp_')
        || key === 'google_refresh_token';
    }

    async function saveText(input) {
      const key = input.dataset.text;
      const f = fieldOf(key);
      if (!f) return;
      const value = input.value.trim();
      const before = f.configured ? f.value : '';
      if (value === before) return;
      flag(key, 'saving', 'Saving…');
      const ok = await save(key, value);
      if (ok) {
        if (isScheduleField(f)) render();
        flag(key, 'saved', value === '' && f.default ? `Reset to ${f.default}` : 'Saved');
        if (key === 'proxy_url') netStatus();
        if (value === '' && f.default) {
          const cur = root.querySelector(`[data-text="${CSS.escape(key)}"]`);
          if (cur) cur.placeholder = f.default;
        }
        if (triggersRefresh(key)) schedulePostSaveRefresh();
      } else {
        flag(key, 'error', 'Not saved');
      }
    }

    async function saveLayout() {
      const body = {
        groups: layoutGroups().map((g) => ({
          id: g.id,
          hidden: !!g.hidden,
          items: (g.items || []).map((it) => ({ id: it.id, hidden: !!it.hidden })),
        })),
      };
      try {
        const res = await api('/api/display', { method: 'PUT', body: JSON.stringify(body) });
        if (overview && res && res.layout) overview.layout = res.layout;
        if (opts.onSaved) opts.onSaved();
        return true;
      } catch (err) {
        toast(err.message);
        return false;
      }
    }

    function setVisible(kind, id, visible) {
      if (kind === 'group') {
        const g = groupOf(id);
        if (g) g.hidden = !visible;
        return;
      }
      for (const g of layoutGroups()) {
        const it = g.items.find((x) => x.id === id);
        if (it) it.hidden = !visible;
      }
    }

    async function moveGroup(id, dir) {
      const all = layoutGroups();
      const visible = all.filter((g) => section(g.id) && isSetUp(g));
      const idx = visible.findIndex((g) => g.id === id);
      const nextIdx = idx + dir;
      if (idx < 0 || nextIdx < 0 || nextIdx >= visible.length) return;
      const reordered = visible.slice();
      const [moved] = reordered.splice(idx, 1);
      reordered.splice(nextIdx, 0, moved);
      const listed = new Set(reordered.map((g) => g.id));
      const queue = reordered.slice();
      overview.layout = all.map((g) => (listed.has(g.id) ? queue.shift() || g : g));
      if (await saveLayout()) render();
      else await reloadSection();
    }

    async function moveItem(groupId, itemId, dir) {
      const g = groupOf(groupId);
      if (!g || !g.items) return;
      const idx = g.items.findIndex((it) => it.id === itemId);
      const nextIdx = idx + dir;
      if (idx < 0 || nextIdx < 0 || nextIdx >= g.items.length) return;
      const [moved] = g.items.splice(idx, 1);
      g.items.splice(nextIdx, 0, moved);
      if (await saveLayout()) render();
      else await reloadSection();
    }

    async function reloadSection() {
      try {
        await load();
      } catch { /* keep last paint */ }
      render();
    }

    async function refreshProviders(names) {
      const results = await Promise.all(names.map((n) =>
        api(`/api/refresh/${encodeURIComponent(n)}`, { method: 'POST' }).catch((err) => ({ error: err.message }))));
      const bad = results.find((r) => r && r.error);
      toast(bad ? (bad.error === 'cooldown' ? 'Recently refreshed; try in a moment' : 'Still failing; check status') : 'Refreshed');
      if (opts.onSaved) opts.onSaved();
      await reloadSection();
    }

    async function refreshCurrent() {
      const m = navMeta(route);
      if (!m.providers || !m.providers.length) return;
      await refreshProviders(m.providers);
    }

    /* ---------- interactions ---------- */

    async function createInstance(provider, btn) {
      const nameEl = root.querySelector('[data-new-instance-name]');
      const secEl = root.querySelector('[data-new-instance-secret]');
      const name = (nameEl && nameEl.value.trim()) || '';
      const secret = (secEl && secEl.value.trim()) || '';
      if (!name) {
        toast('Give the account a name first');
        nameEl?.focus();
        return;
      }
      if (btn) btn.disabled = true;
      try {
        const res = await api(`/api/instances/${encodeURIComponent(provider)}`, {
          method: 'POST',
          body: JSON.stringify({ name }),
        });
        if (secret) {
          const baseKey = provider === 'commandcode' ? 'commandcode_api_key' : 'opendesign_control_key';
          await api('/api/settings', {
            method: 'POST',
            body: JSON.stringify({ [`${baseKey}_${res.slot}`]: secret }),
          });
          api(`/api/refresh/${encodeURIComponent(provider)}`, { method: 'POST' }).catch(() => {});
        }
        await load();
        if (opts.onSaved) opts.onSaved();
        navStack = [''];
        navigate(`${res.provider}-${res.slot}`, 'fwd');
        toast(`Added ${name}`);
      } catch (err) {
        toast(err.message);
        if (btn) btn.disabled = false;
      }
    }

    root.addEventListener('click', async (e) => {
      if (e.target.closest('.sx-switch')) return;

      const nav = e.target.closest('[data-nav]');
      if (nav && nav.getAttribute('aria-disabled') !== 'true') {
        navigate(nav.dataset.nav, 'fwd');
        return;
      }
      if (e.target.closest('[data-back]')) {
        back();
        return;
      }

      const t = e.target.closest('button, input, [data-oauth-slot]');
      if (!t) return;
      if (t.getAttribute('aria-disabled') === 'true') return;
      const d = t.dataset;

      if (d.rootTab) {
        if (rootTab === d.rootTab) return;
        rootTab = d.rootTab;
        reorderAccounts = false;
        editing = null;
        confirmKey = null;
        render();
        return;
      }
      if (d.detailTab && route && route.kind === 'section') {
        if (route.tab === d.detailTab) return;
        route = { ...route, tab: d.detailTab };
        reorderCards = false;
        editing = null;
        confirmKey = null;
        render();
        return;
      }
      if (d.toggleReorder === 'accounts') {
        reorderAccounts = !reorderAccounts;
        render();
        return;
      }
      if (d.toggleReorder === 'cards') {
        reorderCards = !reorderCards;
        render();
        return;
      }
      if (d.moveGroup) {
        await moveGroup(d.moveGroup, Number(d.dir));
        return;
      }
      if (d.moveItem) {
        await moveItem(d.groupId, d.moveItem, Number(d.dir));
        return;
      }
      if (d.themeChoice) {
        const theme = d.themeChoice;
        const el = document.documentElement;
        if (theme === 'auto') delete el.dataset.theme;
        else el.dataset.theme = theme;
        localStorage.setItem('gauge-theme', theme);
        if (opts.onTheme) opts.onTheme(theme);
        root.querySelectorAll('[data-theme-choice]').forEach((b) => b.setAttribute('aria-checked', String(b.dataset.themeChoice === theme)));
        return;
      }
      if (d.iconChoice) {
        if (t.getAttribute('aria-checked') === 'true') return;
        if (await save(ICON_KEY, d.iconChoice)) {
          root.querySelectorAll('[data-icon-choice]').forEach((b) => b.setAttribute('aria-checked', String(b === t)));
          refreshMarks();
        }
        return;
      }
      if ('checkUpdate' in d) {
        if (checkingUpdate) return;
        checkingUpdate = true;
        render();
        try {
          const upd = await api('/api/update/check', { method: 'POST' });
          appVersion = (upd && upd.current) || appVersion;
          appUpdate = upd && upd.available ? String(upd.latest || '') : '';
          toast(appUpdate ? `Release ${appUpdate} available` : 'Gauge is up to date');
        } catch (err) {
          toast(err.message);
        } finally {
          checkingUpdate = false;
          render();
        }
        return;
      }
      if (d.select) {
        if (await save(d.select, d.value)) {
          root.querySelectorAll(`[data-select="${CSS.escape(d.select)}"]`).forEach((b) => b.setAttribute('aria-checked', String(b === t)));
        }
        return;
      }
      if (d.preset !== undefined) {
        const key = d.presetKey;
        const f = fieldOf(key);
        const val = Number(d.preset) === Number(d.default) ? '' : String(d.preset);
        if (val === '' && f && !f.configured) return;
        if (await save(key, val)) {
          render();
          flag(key, 'saved', val === '' ? `Default (${d.default}m)` : 'Saved');
        }
        return;
      }
      if (d.edit) {
        editing = d.edit;
        confirmKey = null;
        render();
        root.querySelector(`[data-secret="${CSS.escape(d.edit)}"]`)?.focus();
        return;
      }
      if ('cancel' in d) {
        editing = null;
        render();
        return;
      }
      if (d.saveSecret) {
        const input = root.querySelector(`[data-secret="${CSS.escape(d.saveSecret)}"]`);
        const value = input ? input.value.trim() : '';
        if (!value) {
          toast('Paste a value first');
          input?.focus();
          return;
        }
        t.disabled = true;
        if (await save(d.saveSecret, value)) {
          editing = null;
          const refreshes = triggersRefresh(d.saveSecret);
          toast(refreshes ? 'Saved · refreshing…' : 'Saved');
          await reloadSection();
          if (refreshes) schedulePostSaveRefresh();
        } else {
          t.disabled = false;
        }
        return;
      }
      if (d.confirm) {
        confirmKey = d.confirm;
        editing = null;
        render();
        return;
      }
      if ('cancelConfirm' in d) {
        confirmKey = null;
        render();
        return;
      }
      if (d.clearConfirmed) {
        t.disabled = true;
        if (await save(d.clearConfirmed, '')) {
          confirmKey = null;
          toast('Removed');
          await reloadSection();
        } else {
          t.disabled = false;
        }
        return;
      }
      if ('proxyTest' in d || 'proxyDetect' in d) {
        if (t.disabled) return;
        const detecting = 'proxyDetect' in d;
        t.textContent = detecting ? 'Detecting…' : 'Testing…';
        await runProxyCheck();
        if (t.isConnected) t.textContent = detecting ? 'Detect local proxy' : 'Test route';
        return;
      }
      if (d.proxyUse) {
        if (await save('proxy_url', d.proxyUse)) {
          toast('Proxy set · refreshing…');
          render();
          schedulePostSaveRefresh();
        }
        return;
      }
      if (d.oauthSlot) {
        startOAuth(d.oauthSlot);
        return;
      }
      if (d.createInstance) {
        createInstance(d.createInstance, t);
        return;
      }
      if ('doRemoveInstance' in d) {
        const inst = route && instanceOf(route.id);
        if (!inst) return;
        t.disabled = true;
        try {
          await api(`/api/instances/${encodeURIComponent(inst.base)}/${inst.slot}`, { method: 'DELETE' });
          toast('Account removed');
          if (opts.onSaved) opts.onSaved();
          await load();
          navStack = [];
          route = null;
          pendingDir = 'back';
          confirmKey = null;
          render();
        } catch (err) {
          toast(err.message);
          t.disabled = false;
        }
        return;
      }
      if (d.signOut) {
        t.disabled = true;
        try {
          await api(`/api/accounts/${d.signOut}`, { method: 'DELETE' });
          toast('Signed out');
          confirmKey = null;
          await reloadSection();
          if (opts.onSaved) opts.onSaved();
        } catch (err) {
          toast(err.message);
          t.disabled = false;
        }
        return;
      }
      if (d.doRemoveAccount) {
        t.disabled = true;
        try {
          await api(`/api/accounts/${d.doRemoveAccount}`, { method: 'DELETE' });
          toast('Account removed');
          if (opts.onSaved) opts.onSaved();
          await load();
          navStack = [];
          route = null;
          pendingDir = 'back';
          confirmKey = null;
          render();
        } catch (err) {
          toast(err.message);
          t.disabled = false;
        }
      }
    });

    root.addEventListener('change', (e) => {
      const t = e.target;
      if (t.dataset.vis) {
        setVisible(t.dataset.vis, t.dataset.visId, t.checked);
        saveLayout().then((ok) => {
          if (!ok) t.checked = !t.checked;
          render();
        });
        return;
      }
      if (t.dataset.switch) {
        const f = fieldOf(t.dataset.switch);
        if (!f) return;
        const value = t.checked ? f.options[0] : f.options[1];
        save(t.dataset.switch, value).then((ok) => {
          if (!ok) t.checked = !t.checked;
          else {
            render();
            if (triggersRefresh(t.dataset.switch)) schedulePostSaveRefresh();
          }
        });
      } else if (t.dataset.text) {
        saveText(t);
      }
    });

    root.addEventListener('keydown', (e) => {
      const t = e.target;
      if ((e.key === 'Enter' || e.key === ' ') && t.matches('[data-nav], [data-oauth-slot]') && t.tagName !== 'BUTTON') {
        e.preventDefault();
        t.click();
        return;
      }
      if (e.key === 'Enter' && (t.matches('[data-new-instance-name]') || t.matches('[data-new-instance-secret]'))) {
        e.preventDefault();
        root.querySelector('[data-create-instance]')?.click();
        return;
      }
      if (e.key === 'Enter' && t.dataset.text) {
        e.preventDefault();
        t.blur();
      } else if (e.key === 'Enter' && t.dataset.secret && t.tagName === 'INPUT') {
        e.preventDefault();
        root.querySelector(`[data-save-secret="${CSS.escape(t.dataset.secret)}"]`)?.click();
      } else if (e.key === 'Escape' && (t.dataset.secret || t.dataset.text)) {
        if (t.dataset.secret) {
          e.stopPropagation();
          editing = null;
          render();
        } else {
          const f = fieldOf(t.dataset.text);
          t.value = f && f.configured ? f.value : '';
          t.blur();
        }
      }
    });

    async function startOAuth(slotMode) {
      let path = '/api/oauth/start';
      let slot = 1;
      const added = slotMode === 'next' || Boolean(route && route.kind === 'add');
      if (slotMode === 'next') {
        const used = new Set(accountsList().map((a) => a.slot));
        slot = [1, 2, 3].find((s) => !used.has(s)) || 0;
        if (!slot) {
          toast('Three accounts is the limit');
          return;
        }
      } else {
        slot = Number(slotMode) || 1;
      }
      if (slot > 1) path += `?slot=${slot}`;

      try {
        const res = await api(path);
        await openConsent(res.url);
        toast('Finish sign-in in your browser');
        oauthInFlight += 1;
        let ticks = 0;
        let finished = false;
        const stopOAuth = (timer) => {
          if (finished) return;
          finished = true;
          clearInterval(timer);
          oauthInFlight = Math.max(0, oauthInFlight - 1);
        };
        const timer = setInterval(async () => {
          let st = null;
          try {
            st = await api(`/api/oauth/status?state=${encodeURIComponent(res.state || '')}`);
          } catch (_) { /* keep polling */ }
          if (st && st.done) {
            stopOAuth(timer);
            if (!st.ok) {
              toast(`Sign-in failed: ${st.message}`);
              await reloadSection();
              if (opts.onSaved) opts.onSaved();
              return;
            }
            toast((st.message || 'Google account connected').replace(/ You can close this tab.*$/, ''));
            if (added && opts.onAdded) {
              if (opts.onSaved) opts.onSaved();
              opts.onAdded();
              return;
            }
            await reloadSection();
            if (opts.onSaved) opts.onSaved();
            setTimeout(async () => { await reloadSection(); if (opts.onSaved) opts.onSaved(); }, 4000);
            return;
          }
          if (++ticks >= 120) stopOAuth(timer);
        }, 1500);
      } catch (err) {
        toast(`Sign-in failed: ${err.message}`);
      }
    }

    async function openConsent(url) {
      const runtime = await import('/wails/runtime.js');
      await runtime.Browser.OpenURL(url);
    }

    return {
      open,
      back,
      reload: reloadSection,
      refreshCurrent,
      current: () => serializeRoute(route),
      isBusy: () => Boolean(editing) || oauthInFlight > 0,
    };
  }

  window.GaugeSettings = { create };
})();
