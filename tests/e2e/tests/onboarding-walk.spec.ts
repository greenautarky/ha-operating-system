import { randomUUID } from 'crypto';
import { mkdirSync, writeFileSync, rmSync } from 'fs';
import { dirname, join } from 'path';
import type { Page } from '@playwright/test';

import { test, expect, sshCmd } from '../fixtures/device';
import { getGAOnboardingStatus } from '../helpers/ha-api';
import { adminAccessToken } from '../helpers/auth';
import { ws, clientIdFor } from '../helpers/ha-ws';
import {
  KNOWN_STEPS, WalkTracker, parseTiers, parseExpectedTiers, walkProblems,
  backupProblems, backupSlug, restoreProblems, waitForDashboard,
} from '../helpers/onboarding-walk';
import type { AuthUser, OnboardingStatus, Step } from '../helpers/onboarding-walk';

/**
 * ONBW - the customer onboarding wizard, walked through the BROWSER from the first page to the
 * resident's own login. release gate step (REQUIRED; tests/e2e/run-onboarding-gate.sh).
 *
 *   ONBW-01  full backup of the device is taken and verified BEFORE anything is reset
 *   ONBW-02  the wizard is walked page by page, following the pages the build really shows
 *            (an unknown page, a page shown twice, or a page that does not advance = FAIL)
 *   ONBW-03  the onboarding status says completed=true
 *   ONBW-04  the new account is a resident: non-admin, non-owner, group system-users
 *   ONBW-05  the stored telemetry consent tiers exist (the page writes them over the websocket, so
 *            steps_done does NOT list "telemetry": the store is the truth)
 *   ONBW-06  the resident logs in through the login page and the frontend reports is_admin=false
 *   ONBW-07  (afterAll, always) the backup is restored and the device is verified to be where it was
 *
 * DESTRUCTIVE (bench device only). It resets the onboarding state, restarts Core, completes the
 * onboarding and creates one account, then restores the full backup. It never runs without BOTH
 * ONBOARDING_WALK=1 and RESET_ONBOARDING=1 (the latter is also the guard inside the resetOnboarding
 * fixture) and refuses before the first change when the backup is not usable.
 *
 * Env: DEVICE_IP / DEVICE_URL, DEVICE_PIN + HA_ADMIN_PASS (run-with-device-secrets.sh), SCREENSHOT_DIR,
 *   RELEASE, E2E_SSH_ARGS (ssh options + target, no secrets; fixtures/device.ts),
 *   ONBOARDING_BROWSER_HOST (else PINRESET_BROWSER_HOST): the NAME the browser uses for the device,
 *     mapped to DEVICE_IP inside the browser only. Core's login flow refuses a bare mesh IP as client_id;
 *     a resident reaches the device by name. Needed on any mesh-IP bench (2026-12-20 run 1).
 *   WALK_EXPECT_STEPS ("ga-setup-welcome,...") pins the exact page sequence of a release;
 *   WALK_EXPECT_TIERS ("tier1=true,tier2=false") pins the consent the default answers must store;
 *   WALK_ACCOUNT_FILE (0600) receives the throwaway account for a resident-view phase.
 * The throwaway account's secret never reaches stdout, argv or a screenshot of typed digits.
 * Run with --retries=0 --project=desktop.
 */
const BROWSER_HOST = process.env.ONBOARDING_BROWSER_HOST || process.env.PINRESET_BROWSER_HOST || '';
if (BROWSER_HOST && process.env.DEVICE_IP) {
  test.use({ launchOptions: { args: [`--host-resolver-rules=MAP ${BROWSER_HOST} ${process.env.DEVICE_IP}`] } });
}

const STORE_DIR = '/mnt/data/supervisor/homeassistant/.storage';
const SHOTS = process.env.SCREENSHOT_DIR || join(__dirname, '..', 'test-results', 'onboarding-walk');
const RELEASE = process.env.RELEASE || 'unreleased';
const STEP_TIMEOUT: Record<string, number> = { 'ga-setup-create-user': 60_000, 'ga-setup-pin': 25_000 };
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function waitForStatus(url: string, ms: number): Promise<OnboardingStatus | null> {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    try { return await getGAOnboardingStatus(url); } catch { await sleep(3000); }
  }
  return null;
}
const readTiers = () => parseTiers((() => { try { return sshCmd(`cat ${STORE_DIR}/greenautarky_telemetry 2>/dev/null || true`); } catch { return ''; } })());
async function authUsers(url: string): Promise<AuthUser[]> {
  const tok = await adminAccessToken(url, clientIdFor(url));
  const list = (await ws(url.replace(/^http/, 'ws') + '/api/websocket', tok, [{ type: 'config/auth/list' }]))[0];
  return Array.isArray(list) ? (list as AuthUser[]) : [];
}

test.describe.serial('ONBW - onboarding wizard walk, backup first, restore after', () => {
  test.skip(!process.env.ONBOARDING_WALK, 'Set ONBOARDING_WALK=1: resets and completes the onboarding of a BENCH device (backup + restore)');

  const email = `e2e-walk-${Date.now()}@example.invalid`;
  const secret = `Ee2!${randomUUID()}`;
  let slug = '', resetDone = false;
  let pre: OnboardingStatus = {};
  let tiersBefore = { tier1: null as boolean | null, tier2: null as boolean | null };
  let deviceUrlSaved = '';

  test.beforeAll(async ({ deviceUrl }) => {
    if (test.info().project.name !== 'desktop') return; // one walk: no backup for the other projects
    test.setTimeout(30 * 60_000); // a full backup of a loaded device takes minutes
    deviceUrlSaved = deviceUrl;
    // ONBW-01: nothing is touched before the opt-ins hold and a verified FULL backup exists.
    if (!process.env.RESET_ONBOARDING) throw new Error('ONBOARDING_WALK resets the device: set RESET_ONBOARDING=1 too, bench device only');
    if (!process.env.DEVICE_IP) throw new Error('DEVICE_IP not set');
    mkdirSync(SHOTS, { recursive: true });
    rmSync(join(SHOTS, 'restore-verified.json'), { force: true });
    pre = await getGAOnboardingStatus(deviceUrl);
    tiersBefore = readTiers();
    const made = sshCmd(`ha backups new --name onboarding-gate-${Date.now()} --raw-json`, 20 * 60_000);
    const s = backupSlug(made);
    if (!s) throw new Error('full backup was not created (no slug in the answer): nothing was reset');
    slug = s;
    writeFileSync(join(SHOTS, 'backup-slug.txt'), slug + '\n'); // survives a killed run: restore by hand from it
    const problems = backupProblems(sshCmd(`ha backups info ${slug} --raw-json`));
    if (problems.length) throw new Error(`backup ${slug} is not a usable full backup: ${problems.join('; ')} - nothing was reset`);
  });

  test.afterAll(async () => {
    test.setTimeout(45 * 60_000); // a full restore restarts every container
    if (!slug) return;
    if (!resetDone) { // nothing changed on the device: keep no stray backup
      try { sshCmd(`ha backups remove ${slug}`, 120_000); } catch { /* reported by the next run */ }
      return;
    }
    // ONBW-07: restore the full backup, then prove the device is where it was.
    sshCmd(`ha backups restore ${slug} --raw-json`, 25 * 60_000);
    const post = await waitForStatus(deviceUrlSaved, 10 * 60_000);
    const users = await authUsers(deviceUrlSaved);
    const problems = restoreProblems(pre, post, users, email, tiersBefore, readTiers());
    expect(problems, `restore of backup ${slug} not verified (the backup is KEPT)`).toEqual([]);
    writeFileSync(join(SHOTS, 'restore-verified.json'), JSON.stringify({ slug, at: new Date().toISOString(), post }));
    try { sshCmd(`ha backups remove ${slug}`, 120_000); } catch { /* a leftover backup is not a failure */ }
  });

  test('ONBW-02..06 wizard -> completed -> resident non-admin -> consent stored -> resident login', async ({ page, browser, deviceUrl, resetOnboarding }, testInfo) => {
    test.setTimeout(1_500_000);
    test.skip(testInfo.project.name !== 'desktop', 'one walk, desktop project');
    const pin = process.env.DEVICE_PIN;
    expect(pin, 'DEVICE_PIN required (run-with-device-secrets.sh)').toBeTruthy();
    const base = BROWSER_HOST ? `http://${BROWSER_HOST}` : deviceUrl;

    // The destructive fixture keeps its own guard (RESET_ONBOARDING) - it is called, never bypassed.
    resetDone = true;
    // The reset only rewrites the wizard store: remove the old consent store (the backup holds it) so the
    // tiers read after the walk can only come from the walk itself.
    sshCmd(`rm -f ${STORE_DIR}/greenautarky_telemetry`);
    resetOnboarding();
    const st0 = await getGAOnboardingStatus(deviceUrl);
    expect(st0.completed, 'the reset did not open the wizard').toBe(false);

    let n = 0;
    const shot = async (name: string, p: Page = page) => {
      n += 1;
      await p.screenshot({ path: `${SHOTS}/${String(n).padStart(2, '0')}-${name}-${RELEASE}.png` });
    };
    const visibleSetupTags = () => page.evaluate(() => {
      const seen = new Set<string>();
      const walk = (root: Document | ShadowRoot | Element) => {
        for (const el of Array.from(root.querySelectorAll('*'))) {
          if (el.localName.startsWith('ga-setup-') && (el as HTMLElement).getClientRects().length) seen.add(el.localName);
          if ((el as HTMLElement).shadowRoot) walk((el as HTMLElement).shadowRoot!);
        }
      };
      walk(document);
      return [...seen];
    }).catch(() => [] as string[]);
    const current = async (): Promise<Step | null> => {
      for (const s of KNOWN_STEPS) if (await page.locator(s).first().isVisible().catch(() => false)) return s;
      return null;
    };

    const tracker = new WalkTracker();
    await page.goto(`${base}/greenautarky-setup.html`);
    await page.waitForSelector('ha-panel-greenautarky-setup, ga-setup-welcome', { timeout: 60_000 });

    let acted: Step | null = null, actedAt = 0, noStepSince = 0;
    const walkEnd = Date.now() + 8 * 60_000;
    while (Date.now() < walkEnd) {
      await sleep(1500);
      const step = await current();
      if (!step) {
        if ((await getGAOnboardingStatus(deviceUrl).catch(() => null))?.completed === true) break;
        if (!/greenautarky-setup/.test(page.url())) break; // left the wizard
        noStepSince ||= Date.now();
        if (Date.now() - noStepSince > 45_000) {
          await shot('NO-KNOWN-STEP-evidence');
          throw new Error(`no known wizard page for 45 s after ${tracker.visited.join(' > ') || 'start'}; visible ga-setup-* elements: ${(await visibleSetupTags()).join(', ') || 'none'} - unknown step, the walk must be updated deliberately`);
        }
        continue;
      }
      noStepSince = 0;
      if (step === acted) { // acted on, and the wizard still shows it
        if (Date.now() - actedAt > (STEP_TIMEOUT[step] ?? 30_000)) {
          await shot(`STUCK-${step}-evidence`);
          throw new Error(`wizard did not leave ${step} within ${(STEP_TIMEOUT[step] ?? 30_000) / 1000} s after it was submitted (after ${tracker.visited.join(' > ')}) - the wizard loops, STOPPING without a retry`);
        }
        continue;
      }
      tracker.enter(step); // unknown / repeated / out-of-order page: throws
      await sleep(1500);
      if (step === 'ga-setup-welcome') {
        await shot('welcome');
        await page.getByRole('button', { name: /einrichten|start|begin/i }).first().click();
      } else if (step === 'ga-setup-pin') {
        await shot('pin-empty');
        await page.locator('ga-setup-pin input').first().fill(pin!);
        // the typed digits are never screenshotted; the step auto-submits at 6 digits.
        // A rejected PIN is never retried (wrong PINs count toward the lockout).
        const gone = await page.locator('ga-setup-pin').waitFor({ state: 'hidden', timeout: 25_000 }).then(() => true, () => false);
        if (!gone) { await shot('pin-rejected-or-stuck'); throw new Error('PIN step did not advance - stopping, NOT retrying (lockout counter)'); }
      } else if (step === 'ga-setup-gdpr') {
        await shot('privacy-unchecked');
        await page.locator('ga-setup-gdpr ha-checkbox').first().click();
        await shot('privacy-checked');
        await page.locator('ga-setup-gdpr ha-button:not(.back)').first().click();
      } else if (step === 'ga-setup-create-user') {
        await shot('account-empty');
        await page.locator('ga-setup-create-user input[type="email"]').first().fill(email);
        const pw = page.locator('ga-setup-create-user input[type="password"]');
        await pw.nth(0).fill(secret);
        await pw.nth(1).fill(secret);
        await sleep(800);
        await shot('account-filled-password-masked');
        if (process.env.WALK_ACCOUNT_FILE) {
          mkdirSync(dirname(process.env.WALK_ACCOUNT_FILE), { recursive: true });
          writeFileSync(process.env.WALK_ACCOUNT_FILE, JSON.stringify({ username: email, password: secret }), { mode: 0o600 });
        }
        const resp = page.waitForResponse((r) => r.url().includes('/api/greenautarky_site/create_user'), { timeout: 60_000 });
        await page.locator('ga-setup-create-user ha-button').filter({ hasText: /erstellen|weiter|continue|create/i }).first().click();
        const r = await resp.catch(() => null);
        if (!r || r.status() !== 200) {
          await shot('account-FAILED-evidence');
          throw new Error(`account step failed (status ${r ? r.status() : 'no response'}) - known dead end on retry, STOPPING`);
        }
      } else if (step === 'ga-setup-info-pages') {
        await shot('info-page');
        await page.locator('ga-setup-info-pages ha-button').first().click();
      } else if (step === 'ga-setup-analytics') {
        await shot('telemetry-consent-defaults');
        await page.locator('ga-setup-analytics ha-button').filter({ hasText: /fertig|weiter/i }).first().click();
      } else if (step === 'ga-setup-ethernet') {
        await shot('network-ethernet-page');
        await page.locator('ga-setup-ethernet ha-button').first().click();
      }
      acted = step; actedAt = Date.now();
    }
    // ONBW-03b: the visible outcome. A screenshot of the loading splash is no landing (2026-12-22).
    const dashProblems: string[] = [];
    const landing = await waitForDashboard(page, 120_000);
    await shot(landing.problems.length ? 'final-landing-NOT-RENDERED-evidence' : 'final-landing');
    dashProblems.push(...landing.problems.map((x) => `wizard landing: ${x}`));

    // ONBW-03/04/05: judged from the device, never from what the page claims.
    let status: OnboardingStatus | null = null;
    for (const end = Date.now() + 60_000; Date.now() < end;) {
      status = await getGAOnboardingStatus(deviceUrl).catch(() => null);
      if (status?.completed === true) break;
      await sleep(3000);
    }
    let tiers = readTiers();
    for (const end = Date.now() + 30_000; (tiers.tier1 === null || tiers.tier2 === null) && Date.now() < end;) { await sleep(3000); tiers = readTiers(); }
    const users = await authUsers(deviceUrl);

    // ONBW-06: the resident logs in through the real login page (a fresh browser context).
    const ctx = await browser.newContext();
    const rp = await ctx.newPage();
    let residentIsAdmin: boolean | null = null;
    try {
      await rp.goto(`${base}/`);
      await rp.waitForSelector('input[name="username"], input[type="text"]', { timeout: 60_000 });
      await rp.locator('input[name="username"], input[type="text"]').first().fill(email);
      await rp.locator('input[type="password"]').first().fill(secret);
      await rp.locator('input[type="password"]').first().press('Enter');
      await rp.waitForFunction(() => !/auth\/authorize|login/.test(location.pathname + location.search), null, { timeout: 60_000 }).catch(() => undefined);
      // ONBW-06b: the resident sees the rendered dashboard (room tab/heading + heating-plan card, splash gone,
      // non-admin) before the screenshot is taken; the history curves are deliberately not asserted.
      const resDash = await waitForDashboard(rp, 120_000);
      residentIsAdmin = resDash.reading?.isAdmin ?? null;
      await shot(resDash.problems.length ? 'resident-DASHBOARD-NOT-RENDERED-evidence' : 'resident-after-login', rp);
      dashProblems.push(...resDash.problems.map((x) => `resident dashboard: ${x}`));
    } finally { await ctx.close(); }

    console.log('steps visited:', tracker.visited.join(' > '), '| completed:', String(status?.completed),
      '| consent tiers:', JSON.stringify(tiers), '| resident is_admin:', String(residentIsAdmin), '| backup:', slug);
    const problems = walkProblems({
      visited: tracker.visited, status, users, email, tiers, residentIsAdmin,
      expectedSteps: process.env.WALK_EXPECT_STEPS ? process.env.WALK_EXPECT_STEPS.split(',').map((s) => s.trim()) : null,
      expectedTiers: parseExpectedTiers(process.env.WALK_EXPECT_TIERS),
    });
    expect([...problems, ...dashProblems], 'onboarding walk is not a pass').toEqual([]);
  });
});
