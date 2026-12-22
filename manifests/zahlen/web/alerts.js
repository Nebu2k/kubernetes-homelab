'use strict';

// Profit check for Apple Ads, apart from app.js so that alerts_test.mjs can
// run it without a browser. Takes data.json, returns the warnings.
//
// The rule, decided 04.12.2026: pay for ads only where a sale earns more than
// it costs. There is no job on the Mac any more that pauses campaigns; this
// page is where a loss shows up.
//   - Advanced bills every tap, bought or not, so a switched-on Advanced
//     campaign is a warning by itself.
//   - Per app, the spend of the last 30 days of ads data is set against its
//     new downloads from ads times what a first download brought on average
//     over the last 12 months of sales. Re-downloads earn nothing, which is
//     why the new downloads count and not all installs (Basic bills both).
//   - An account whose spend cannot be read, whose data stopped coming, or
//     that is missing although it has campaigns, makes the check incomplete,
//     and that is said too.
(function (root) {
  const WINDOW = 30;
  const BASIS = 365;
  const STALE = 3;
  const EUR = new Intl.NumberFormat('de-DE', { style: 'currency', currency: 'EUR' });
  const NF = new Intl.NumberFormat('de-DE');
  const DAY = new Intl.DateTimeFormat('de-DE', { day: '2-digit', month: '2-digit', year: 'numeric', timeZone: 'UTC' });
  const STATUS = { RUNNING: 'läuft', ON_HOLD: 'angehalten', LIMITED: 'eingeschränkt', ENABLED: 'aktiv', PAUSED: 'pausiert' };

  const addDays = (iso, n) => {
    const d = new Date(`${iso}T00:00:00Z`);
    d.setUTCDate(d.getUTCDate() + n);
    return d.toISOString().slice(0, 10);
  };
  const fmtDay = (iso) => DAY.format(new Date(`${iso}T00:00:00Z`));

  function adsAlerts(data) {
    const accounts = data.ads_accounts || [];
    const result = { warnings: [], window: null };
    if (!accounts.length) return result;

    const names = new Map((data.apps || []).map((a) => [a.id, a.name.split(':')[0].trim()]));
    const appName = (id) => names.get(id) || `App ${id}`;
    const warn = (kind, app, text) => result.warnings.push({ kind, app, text });
    const today = String(data.meta.generated_at).slice(0, 10);

    for (const a of accounts) {
      if (a.report !== 'ok') {
        warn('unreadable', null, `Werbekonto „${a.name}“: Ausgaben per API nicht lesbar, die Prüfung ist unvollständig.`);
      } else if (!a.to || a.to < addDays(today, -STALE)) {
        warn('stale', null, `Werbekonto „${a.name}“: Ausgaben nur bis ${a.to ? fmtDay(a.to) : '–'}, der tägliche Abruf kommt nicht mehr an.`);
      }
    }

    // `state` is Apple's switch from today's campaign query; without it (the
    // query failed) the last reported status has to do.
    const kinds = new Map(accounts.map((a) => [String(a.id), a.kind]));

    // Campaigns of an account that is not in the list: its spend is no longer
    // read. This happened to Basic from 16.12.2026 on, and nothing said so.
    const orphans = new Map();
    for (const c of Object.values(data.ads_campaigns || {})) {
      const id = String(c.account);
      if (kinds.has(id) || c.deleted) continue;
      orphans.set(id, (orphans.get(id) || new Set()).add(appName(c.app)));
    }
    for (const [id, apps] of orphans) {
      warn('missing', null, `Werbekonto ${id} (${[...apps].join(', ')}) fehlt im Abruf, seine Ausgaben werden nicht mehr geprüft.`);
    }

    for (const c of Object.values(data.ads_campaigns || {})) {
      if (kinds.get(String(c.account)) !== 'Advanced' || c.deleted) continue;
      const on = c.state ? c.state !== 'PAUSED' : !['PAUSED', 'DELETED'].includes(c.status);
      if (!on) continue;
      const shown = c.status && c.status !== c.state ? `, Apple zeigt „${STATUS[c.status] || c.status}“` : '';
      warn('taps', c.app, `Advanced-Kampagne „${c.name}“ (${appName(c.app)}) ist eingeschaltet${shown}. ` +
        'Advanced rechnet jeden Tipp ab, auch ohne Kauf. In Apple Ads pausieren.');
    }

    const ads = data.ads || [];
    if (!ads.length) return result;
    const end = ads.reduce((m, r) => (r[0] > m ? r[0] : m), ads[0][0]);
    const from = addDays(end, -(WINDOW - 1));
    result.window = { from, to: end };

    // Only campaigns that are not paused now: a loss from one that is already
    // paused needs no action, and the table below still shows it.
    const campaigns = data.ads_campaigns || {};
    const paused = (id) => {
      const c = campaigns[id] || {};
      return c.deleted || (c.state ? c.state === 'PAUSED' : ['PAUSED', 'DELETED'].includes(c.status));
    };
    const spend = new Map();
    for (const r of ads) {
      if (r[0] < from || r[0] > end || paused(r[2])) continue;
      const t = spend.get(r[1]) || { eur: 0, inst: 0, newdl: 0 };
      t.eur += r[4]; t.inst += r[7]; t.newdl += r[8];
      spend.set(r[1], t);
    }

    const salesTo = data.meta.daily_to;
    const salesFrom = addDays(salesTo, -(BASIS - 1));
    const sales = new Map();
    for (const r of data.daily || []) {
      if (r[0] < salesFrom || r[0] > salesTo || !spend.has(r[1])) continue;
      const t = sales.get(r[1]) || { dl: 0, eur: 0 };
      t.dl += r[3] + r[4] + r[5];
      t.eur += r[10];
      sales.set(r[1], t);
    }

    for (const [app, t] of spend) {
      if (t.eur < 0.01) continue;
      const s = sales.get(app);
      const redl = t.inst - t.newdl;
      const extra = redl > 0 ? ` (dazu ${NF.format(redl)} erneute Downloads ohne Erlös)` : '';
      const head = `${appName(app)}: ${EUR.format(t.eur)} Apple Ads in 30 Tagen für ${NF.format(t.newdl)} neue Downloads${extra}`;
      if (!s || s.dl <= 0) {
        warn('loss', app, `${head}, aber in 12 Monaten kein Verkauf, aus dem sich ein Erlös je Download ergibt. Werbung pausieren, bis es einen gibt.`);
        continue;
      }
      const perDownload = s.eur / s.dl;
      const earned = t.newdl * perDownload;
      if (t.eur <= earned + 0.005) continue;
      const each = t.newdl ? `, je neuem Download ${EUR.format(t.eur / t.newdl)}` : '';
      warn('loss', app, `${head}${each}. Ein Download bringt im Schnitt ${EUR.format(perDownload)} ` +
        `(12 Monate), also etwa ${EUR.format(t.eur - earned)} Verlust. ` +
        `Höchstbetrag je Installation in Apple Ads unter ${EUR.format(perDownload)} setzen oder pausieren.`);
    }
    return result;
  }

  root.zahlenAdsAlerts = adsAlerts;
})(typeof window !== 'undefined' ? window : globalThis);
