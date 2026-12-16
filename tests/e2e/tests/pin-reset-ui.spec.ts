import { spawnSync } from 'child_process';
import * as fs from 'fs';
import * as path from 'path';
import { randomBytes } from 'crypto';
import type { Locator, Page } from '@playwright/test';
import { test, expect } from '../fixtures/device';
import { adminAccessToken } from '../helpers/auth';

/**
 * PRUI - the resident's password reset, through the BROWSER, starting where a
 * resident starts (the HA login page). K31 release gate step (REQUIRED).
 *
 *   PRUI-01  login page: "Forgot password?" points at /greenautarky-password-reset and opens it
 *   PRUI-02  the sticker PIN lists the disposable resident
 *   PRUI-03  the new password is set (success screen)
 *   PRUI-04  the login page accepts the NEW password (resident lands in the UI)
 *   PRUI-05  the resident (non-admin) SEES "Your password was reset on ..." in the UI
 *
 * DESTRUCTIVE (canary only): needs RESET_UI_DESTRUCTIVE=1. Creates ONE disposable non-admin
 * resident ("PRSTUI <hex>"), random passwords, deleted again in afterAll (afterAll asserts it is gone; a
 * killed run's leftover "PRSTUI" users are swept by the next beforeAll). Never sends a wrong PIN: the PIN is read
 * from the device over SSH and only the real one is ever typed. PIN, passwords and tokens
 * never reach argv, stdout or a committed file; screenshots mask every secret field.
 *
 * Env: DEVICE_URL / DEVICE_IP (ha-url.ts); HA_ADMIN_USER + HA_ADMIN_PASS (admin token for the
 * websocket user management - run-with-device-secrets.sh exports them); PINRESET_SSH_ARGS
 * (ssh options + target, whitespace-split, no secrets, e.g. "-o HostName=<ip> ... k31-cert");
 * PINRESET_BROWSER_HOST (name the browser uses for the device, e.g. ga-k31.local, mapped to DEVICE_IP inside the
 * browser: Core's login flow refuses a bare mesh IP as client_id - needed on any mesh-IP bench);
 * PINRESET_SHOTS (screenshot dir); PINRESET_RED=stub-401 (red proof: the users call is stubbed
 * as "invalid PIN" in the browser and never reaches the device).
 */

const PIN_FILE = process.env.PINRESET_PIN_FILE ||
  '/mnt/data/supervisor/homeassistant/.storage/greenautarky_secrets/onboarding_pin';
const SHOTS = process.env.PINRESET_SHOTS || path.join(__dirname, '..', 'test-results', 'pin-reset-ui');
const RESET_PATH = '/greenautarky-password-reset';
/** Core refuses a client_id without a port on a mesh IP; the browser drops :80 from the origin. */
const clientIdFor = (u: string) => { const x = new URL(u); return `${x.protocol}//${x.hostname}:${x.port || (x.protocol === 'https:' ? '443' : '80')}/`; };
/** Core's login flow answers 400 to a client_id that is a bare IP without a port (a mesh IP is no private
 *  address), and Chromium drops :80. A resident reaches the device by NAME; PINRESET_BROWSER_HOST names it and
 *  is mapped to DEVICE_IP inside the browser only (no /etc/hosts edit). */
const BROWSER_HOST = process.env.PINRESET_BROWSER_HOST || '';
const dlog = (...a: unknown[]) => fs.appendFileSync(path.join(SHOTS, 'diag.log'), a.join(' ') + '\n');
const hex = (n: number) => randomBytes(n).toString('hex');

function readPinOverSsh(): string {
  const args = (process.env.PINRESET_SSH_ARGS || '').split(/\s+/).filter(Boolean);
  if (!args.length) throw new Error('PINRESET_SSH_ARGS not set (ssh options + target)');
  const r = spawnSync('ssh', ['-o', 'BatchMode=yes', ...args, `tr -d '[:space:]-' < ${PIN_FILE}`], {
    encoding: 'utf8', timeout: 30_000,
  });
  const pin = (r.stdout || '').trim();
  // A malformed PIN would arm the real backoff: refuse to type anything that is not 6 digits.
  if (!/^\d{6}$/.test(pin)) throw new Error(`no 6-digit PIN readable over ssh (rc ${r.status})`);
  return pin;
}

/** One websocket command with an admin token (Node 22 global WebSocket). */
async function ws(wsUrl: string, token: string, cmds: object[]): Promise<any[]> {
  return new Promise((resolve, reject) => {
    const sock = new WebSocket(wsUrl);
    const out: any[] = [];
    let i = 0;
    const timer = setTimeout(() => { sock.close(); reject(new Error('websocket timeout')); }, 30_000);
    sock.onerror = () => { clearTimeout(timer); reject(new Error('websocket error')); };
    sock.onmessage = (ev: { data: unknown }) => {
      const m = JSON.parse(String(ev.data));
      if (m.type === 'auth_required') sock.send(JSON.stringify({ type: 'auth', access_token: token }));
      else if (m.type === 'auth_invalid') { clearTimeout(timer); sock.close(); reject(new Error('websocket auth refused')); }
      else if (m.type === 'auth_ok' || m.type === 'result') {
        if (m.type === 'result') out.push(m.success ? (m.result ?? {}) : { error: m.error });
        if (i >= cmds.length) { clearTimeout(timer); sock.close(); resolve(out); return; }
        sock.send(JSON.stringify({ id: i + 1, ...cmds[i] })); i++;
      }
    };
  });
}

/** Delete every leftover disposable resident ("PRSTUI <hex>") of an earlier killed run. */
async function sweepLeftovers(wsUrl: string, token: string): Promise<number> {
  const list = (await ws(wsUrl, token, [{ type: 'config/auth/list' }]))[0] as any[];
  const stale = (Array.isArray(list) ? list : []).filter((u) => /^PRSTUI [0-9a-f]{8}$/.test(u.name ?? '') && !u.is_owner);
  if (stale.length) await ws(wsUrl, token, stale.map((u) => ({ type: 'config/auth/delete', user_id: u.id })));
  return stale.length;
}

fs.mkdirSync(SHOTS, { recursive: true });
async function shot(page: Page, name: string, secretFields: Locator[] = []) {
  fs.mkdirSync(SHOTS, { recursive: true });
  await page.screenshot({ path: path.join(SHOTS, `${name}.png`), mask: secretFields, maskColor: '#444' });
}

if (BROWSER_HOST && process.env.DEVICE_IP) {
  test.use({ launchOptions: { args: [`--host-resolver-rules=MAP ${BROWSER_HOST} ${process.env.DEVICE_IP}`] } });
}

test.describe.serial('PRUI - resident password reset through the browser', () => {
  test.skip(!process.env.RESET_UI_DESTRUCTIVE, 'destructive (disposable resident): set RESET_UI_DESTRUCTIVE=1, canary only');

  let wsUrl = '', adminTok = '', uid = '', noteIdsBefore: string[] = [];
  const suffix = hex(4);
  const name = `PRSTUI ${suffix}`, user = `prstui-${suffix}`;
  const oldPw = `old-${hex(12)}`, newPw = `new-${hex(12)}`;
  let pin = '';

  test.beforeAll(async ({ deviceUrl }) => {
    pin = readPinOverSsh();
    wsUrl = deviceUrl.replace(/^http/, 'ws') + '/api/websocket';
    adminTok = await adminAccessToken(deviceUrl, clientIdFor(deviceUrl));
    await sweepLeftovers(wsUrl, adminTok);
    const before = (await ws(wsUrl, adminTok, [{ type: 'persistent_notification/get' }]))[0];
    noteIdsBefore = Object.keys(before ?? {});
    const [c] = await ws(wsUrl, adminTok, [{ type: 'config/auth/create', name, group_ids: ['system-users'] }]);
    uid = c?.user?.id ?? '';
    if (!uid) throw new Error('disposable resident not created');
    const [p] = await ws(wsUrl, adminTok, [{ type: 'config/auth_provider/homeassistant/create', user_id: uid, username: user, password: oldPw }]);
    if (p?.error) throw new Error('resident credentials not created');
  });

  test.afterAll(async () => {
    if (!uid) return;
    const now = (await ws(wsUrl, adminTok, [{ type: 'persistent_notification/get' }]).catch(() => [{}]))[0] ?? {};
    const mine = Object.keys(now).filter((id) => !noteIdsBefore.includes(id));
    const res = await ws(wsUrl, adminTok, [
      { type: 'config/auth/delete', user_id: uid },
      ...mine.map((id) => ({ type: 'call_service', domain: 'persistent_notification', service: 'dismiss', service_data: { notification_id: id } })),
    ]).catch((e) => [{ error: String(e) }]);
    dlog('cleanup results:', JSON.stringify(res).slice(0, 300), 'new notifications:', mine.length);
    const list = (await ws(wsUrl, adminTok, [{ type: 'config/auth/list' }]).catch(() => [[]]))[0] as any[];
    expect(list.map((u) => u.id), 'disposable resident still present').not.toContain(uid);
    expect(await sweepLeftovers(wsUrl, adminTok), 'leftover PRSTUI residents after the run').toBe(0);
  });

  test('PRUI-01..05 login page -> Forgot password -> PIN -> new password -> login -> notification', async ({ page, deviceUrl: apiUrl }) => {
    const deviceUrl = BROWSER_HOST ? `http://${BROWSER_HOST}` : apiUrl;
    const secrets = () => [page.locator('#pin'), page.locator('#new-pw'), page.locator('#confirm-pw')];
    if (process.env.PINRESET_RED === 'stub-401') {
      // red proof: the browser is told "invalid PIN"; nothing reaches the device
      await page.route('**/api/greenautarky_site/password_reset/users', (r) =>
        r.fulfill({ status: 401, contentType: 'application/json', body: '{"error":"invalid_pin"}' }));
    }

    // diagnostics for a dead frontend (no frame payloads: they carry the access token)
    page.on('websocket', (w) => { dlog('WS open', w.url().replace(/\?.*/, '')); w.on('close', () => dlog('WS close')); w.on('socketerror', (e) => dlog('WS error', String(e).slice(0, 120))); });
    page.on('request', (r) => { if (!/\.(js|png|svg|woff2?|css|json)$/.test(r.url().replace(/\?.*/, ''))) dlog('REQ', r.method(), r.url().replace(/\?.*/, '')); });
    page.on('requestfailed', (r) => dlog('REQFAIL', r.url().replace(/\?.*/, ''), r.failure()?.errorText));
    page.on('console', (m) => { if (m.type() === 'error') dlog('console.error', m.text().slice(0, 200)); });
    page.on('response', (r) => { if (r.status() >= 400) dlog('HTTP', r.status(), r.url().replace(/\?.*/, '')); });
    // PRUI-01: start where a resident starts
    await page.goto(`${deviceUrl}/`);
    const link = page.locator('a.forgot-password');
    await link.waitFor({ timeout: 30_000 });
    await shot(page, '01-login-page');
    expect(await link.getAttribute('href'), '"Forgot password?" does not point at our reset').toBe(RESET_PATH);
    await link.click();
    await page.waitForURL(`**${RESET_PATH}`);
    await page.locator('#step-pin').waitFor();
    await shot(page, '02-reset-pin-step', secrets());

    // PRUI-02: the real PIN
    await page.locator('#pin').fill(pin);
    // the page submits by itself at the 6th digit (a resident just types): one request, no click
    await page.locator('#step-password:not(.hidden)').waitFor({ timeout: 20_000 });
    const sel = page.locator('#user-select');
    await shot(page, '03-pin-accepted-user-list', secrets());
    await expect(sel.locator('option', { hasText: user })).toHaveCount(1);
    await sel.selectOption({ label: `${name} (${user})` });
    await shot(page, '04-user-picked', secrets());

    // PRUI-03
    await page.locator('#new-pw').fill(newPw);
    await page.locator('#confirm-pw').fill(newPw);
    await shot(page, '05-new-password-typed', secrets());
    await expect(page.locator('#btn-reset')).toBeEnabled();
    await page.locator('#btn-reset').click();
    await page.locator('#step-success:not(.hidden)').waitFor({ timeout: 20_000 });
    await shot(page, '06-reset-success', secrets());

    // PRUI-04: back through the login page with the NEW password
    await page.goto(`${deviceUrl}/`);
    const u = page.locator('input[name="username"]');
    const p = page.locator('input[name="password"]');
    await u.waitFor({ timeout: 30_000 });
    await u.fill(user);
    await p.fill(newPw);
    await shot(page, '07-login-filled', [p]);
    await p.press('Enter');
    await page.waitForURL((url) => !url.pathname.startsWith('/auth/'), { timeout: 30_000 });
    await page.waitForLoadState('networkidle').catch(() => undefined);
    await shot(page, '08-resident-after-login');

    // PRUI-05: the resident SEES the notice. The frontend lists persistent notifications behind
    // the sidebar bell; open it when the text is not already on screen.
    // A device whose customer onboarding is not completed sends EVERY resident into the wizard
    // ("Willkommen bei Ihrem KI-Butler"), where no notification is shown: that is a precondition
    // failure of the gate ordering (run this step after the onboarding step), named as such.
    if (await page.getByText(/Meinen KI-Butler einrichten/).first().isVisible().catch(() => false)) {
      await shot(page, '09-resident-in-onboarding-wizard');
      throw new Error('PRUI-05: the resident lands in the onboarding wizard (device onboarding not completed) - the notification cannot be seen there; run this gate step AFTER onboarding');
    }
    const notice = page.getByText(/Your password was reset on /);
    if (!(await notice.first().isVisible().catch(() => false))) {
      // open the sidebar (resident dashboards hide it behind a toggle) and the notification list
      await page.getByRole('button', { name: /sidebar toggle|seitenleiste/i }).first().click({ timeout: 10_000 }).catch(() => undefined);
      await shot(page, '09-sidebar-opened');
      const bell = page.getByText(/^(Benachrichtigungen|Notifications)$/).first();
      dlog('notification entry in sidebar:', String(await bell.isVisible().catch(() => false)));
      await bell.click({ timeout: 10_000 }).catch(() => undefined);
    }
    await expect(notice.first(), 'resident does not see the reset notification').toBeVisible({ timeout: 20_000 });
    await shot(page, '10-resident-sees-notification');
  });
});
