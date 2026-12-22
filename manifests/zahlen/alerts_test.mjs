// Tests for web/alerts.js, the Apple Ads profit check of the page. It is the
// only warning left since the guard on the Mac was retired (04.12.2026), so a
// loss it misses goes unnoticed. Runs without a browser:
//   node --test manifests/zahlen/alerts_test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

createRequire(import.meta.url)('./web/alerts.js');
const check = globalThis.zahlenAdsAlerts;

const ADV = { id: '1', name: 'Sebastian Peters', kind: 'Advanced', report: 'ok', campaigns: 'ok', to: '2026-12-03' };
const BASIC = { id: '2', name: 'Search Ads Basic', kind: 'Basic', report: 'ok', campaigns: 'refused', to: '2026-12-03' };

// One paid app, 0.70 EUR per first download over the year (7 sold, 4.90 EUR).
function world({ ads = [], campaigns = {}, accounts = [ADV, BASIC], daily } = {}) {
  return {
    meta: { generated_at: '2026-12-04T15:34:08Z', daily_to: '2026-12-02' },
    apps: [{ id: '42', name: 'YatzySheet: Dice Score Sheet' }],
    daily: daily || [['2026-06-01', '42', 'DE', 7, 0, 0, 0, 0, 0, 0, 4.9, 0, 0]],
    ads, ads_campaigns: campaigns, ads_accounts: accounts
  };
}
const basic = (status = 'RUNNING') => ({ 9: { name: 'YatzySheet - 42', app: '42', account: '2', status, deleted: false } });
// [day, app, campaign, country, spend, impressions, taps, installs, new downloads]
const spend = (eur, inst, newdl, day = '2026-12-01', campaign = '9') => [day, '42', campaign, 'US', eur, 100, 5, inst, newdl];

test('no ad account: nothing to check, nothing to warn', () => {
  assert.deepEqual(check(world({ accounts: [] })), { warnings: [], window: null });
});

test('a switched-on Advanced campaign warns even without any spend', () => {
  const r = check(world({ campaigns: { 7: { name: 'Get rich', app: '42', account: '1', status: 'ON_HOLD', state: 'ENABLED', deleted: false } } }));
  assert.equal(r.warnings.length, 1);
  assert.equal(r.warnings[0].kind, 'taps');
  assert.match(r.warnings[0].text, /„Get rich“ \(YatzySheet\) ist eingeschaltet, Apple zeigt „angehalten“/);
});

test('a paused Advanced campaign is quiet, even while Apple still shows it as limited', () => {
  // Measured 04.12.2026: status PAUSED, displayStatus LIMITED right after pausing.
  const r = check(world({ campaigns: { 7: { name: 'TravelSheet Welt', app: '42', account: '1', status: 'LIMITED', state: 'PAUSED', deleted: false } } }));
  assert.deepEqual(r.warnings, []);
});

test('without today\'s state the reported status decides', () => {
  const on = check(world({ campaigns: { 7: { name: 'A', app: '42', account: '1', status: 'RUNNING', deleted: false } } }));
  const off = check(world({ campaigns: { 7: { name: 'A', app: '42', account: '1', status: 'PAUSED', deleted: false } } }));
  assert.equal(on.warnings.length, 1);
  assert.equal(off.warnings.length, 0);
});

test('Basic at a profit: no warning, and the window is the last 30 days of ads data', () => {
  const r = check(world({ ads: [spend(1.8, 3, 3)], campaigns: basic() }));
  assert.deepEqual(r.warnings, []);
  assert.deepEqual(r.window, { from: '2026-11-02', to: '2026-12-01' });
});

test('Basic paying more per new download than a download brings warns with the loss and the ceiling', () => {
  const r = check(world({ ads: [spend(2.61, 3, 3)], campaigns: basic() }));
  assert.equal(r.warnings.length, 1);
  // Intl puts a no-break space before the euro sign.
  const t = r.warnings[0].text.replace(/ /g, ' ');
  assert.match(t, /^YatzySheet: 2,61 € Apple Ads in 30 Tagen für 3 neue Downloads, je neuem Download 0,87 €/);
  assert.match(t, /im Schnitt 0,70 €/);
  assert.match(t, /etwa 0,51 € Verlust/);
  assert.match(t, /unter 0,70 € setzen/);
});

test('re-downloads earn nothing, so they do not offset the spend', () => {
  // 4 installs at 0.50 each would be a profit; only one of them is new.
  const r = check(world({ ads: [spend(2.0, 4, 1)], campaigns: basic() }));
  assert.equal(r.warnings.length, 1);
  assert.match(r.warnings[0].text, /für 1 neue Downloads \(dazu 3 erneute Downloads ohne Erlös\)/);
});

test('spend outside the 30 days or of a paused campaign is not counted', () => {
  const old = check(world({ ads: [spend(9, 0, 0, '2026-10-01'), spend(0.3, 1, 1, '2026-12-03')], campaigns: basic() }));
  assert.deepEqual(old.warnings, []);
  const paused = check(world({ ads: [spend(9, 0, 0)], campaigns: basic('PAUSED') }));
  assert.deepEqual(paused.warnings, []);
});

test('spend for an app that has never sold warns', () => {
  const r = check(world({ ads: [spend(1, 1, 1)], campaigns: basic(), daily: [] }));
  assert.equal(r.warnings.length, 1);
  assert.match(r.warnings[0].text, /kein Verkauf/);
});

test('an unreadable or stale account makes the check say it is incomplete', () => {
  const r = check(world({ accounts: [{ ...ADV, report: 'refused' }, { ...BASIC, to: '2026-11-28' }] }));
  assert.deepEqual(r.warnings.map((w) => w.kind), ['unreadable', 'stale']);
  assert.match(r.warnings[1].text, /nur bis 28\.11\.2026/);
});

test('campaigns of an account that is missing from the list say so, once per account', () => {
  // 16.12.2026: Basic dropped out of Apple's account list, and the page went on
  // reporting "im Gewinn" from data that had stopped.
  const campaigns = { ...basic(), 10: { name: 'Zweite - 42', app: '42', account: '2', status: 'LIMITED', deleted: false } };
  const r = check(world({ accounts: [ADV], campaigns }));
  assert.deepEqual(r.warnings.map((w) => w.kind), ['missing']);
  assert.match(r.warnings[0].text, /^Werbekonto 2 \(YatzySheet\) fehlt im Abruf/);
});
