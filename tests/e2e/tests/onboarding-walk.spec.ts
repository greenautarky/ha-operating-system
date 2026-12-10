import { randomUUID } from 'crypto';
import { mkdirSync, writeFileSync } from 'fs';
import { dirname } from 'path';
import type { Page } from '@playwright/test';

import { test, expect } from '../fixtures/device';
import { getGAOnboardingStatus } from '../helpers/ha-api';

/**
 * ONE full walk through the customer onboarding wizard, a screenshot of every
 * page BEFORE it is acted on (gate norm: a person reviews each page per release).
 *
 * Opt-in: ONBOARDING_WALK=1. It is NOT destructive in the reset sense (no SSH, no
 * state wipe) but it COMPLETES the customer onboarding of the device and creates
 * one resident account, so it only runs on a bench device whose wizard is still
 * open. Needs DEVICE_PIN (run-with-device-secrets.sh) and SCREENSHOT_DIR + RELEASE.
 *
 * The resident account is a throwaway generated HERE at run time; its secret goes
 * to a 0600 file (WALK_ACCOUNT_FILE) for the resident-view phase, never to stdout.
 * A rejected PIN or a failed account step stops the walk with evidence and is
 * never retried (wrong PINs count toward the lockout; the account step has a
 * known dead end after a dropped request).
 *
 * Run with --retries=0 --project=desktop.
 */
const STEPS = ['ga-setup-welcome', 'ga-setup-pin', 'ga-setup-gdpr', 'ga-setup-create-user',
  'ga-setup-info-pages', 'ga-setup-analytics', 'ga-setup-ethernet'] as const;

test.describe('Onboarding wizard — full walk with screenshots', () => {
  test.skip(!process.env.ONBOARDING_WALK, 'Set ONBOARDING_WALK=1: completes the customer onboarding of the device');

  test('walk start to landing', async ({ page, deviceUrl }, testInfo) => {
    test.setTimeout(240_000);
    test.skip(testInfo.project.name !== 'desktop', 'one walk, desktop project');
    const dir = process.env.SCREENSHOT_DIR;
    const release = process.env.RELEASE;
    const pin = process.env.DEVICE_PIN;
    expect(dir && release, 'SCREENSHOT_DIR and RELEASE required').toBeTruthy();
    expect(pin, 'DEVICE_PIN required').toBeTruthy();
    mkdirSync(dir!, { recursive: true });

    const st0 = await getGAOnboardingStatus(deviceUrl);
    expect(st0.completed, 'wizard already completed: not resetting, stopping').toBe(false);

    let n = 0;
    const shot = async (name: string) => {
      n += 1;
      await page.screenshot({ path: `${dir}/${String(n).padStart(2, '0')}-${name}-${release}.png` });
    };
    const settle = async () => { await page.waitForTimeout(2500); };
    const current = async (): Promise<string | null> => {
      for (const s of STEPS) if (await page.locator(s).first().isVisible().catch(() => false)) return s;
      return null;
    };

    const email = `e2e-walk-${Date.now()}@example.invalid`;
    const secret = `Ee2!${randomUUID()}`;
    const visited: string[] = [];

    await page.goto(`${deviceUrl}/greenautarky-setup.html`);
    await page.waitForSelector('ha-panel-greenautarky-setup, ga-setup-welcome', { timeout: 30_000 });

    for (let i = 0; i < 14; i++) {
      await page.waitForTimeout(1500);
      const step = await current();
      if (!step) {
        if (!/greenautarky-setup/.test(page.url())) break; // left the wizard
        await page.waitForTimeout(3000);
        continue;
      }
      if (visited[visited.length - 1] === step && step !== 'ga-setup-create-user') { await page.waitForTimeout(2000); }
      visited.push(step);
      await settle();
      if (step === 'ga-setup-welcome') {
        await shot('welcome');
        await page.getByRole('button', { name: /einrichten|start|begin/i }).first().click();
      } else if (step === 'ga-setup-pin') {
        await shot('pin-empty');
        const input = page.locator('ga-setup-pin input').first();
        await input.fill(pin!);
        // the typed digits are never screenshotted; the step auto-submits at 6 digits
        const hidden = await page.locator('ga-setup-pin').waitFor({ state: 'hidden', timeout: 20_000 }).then(() => true, () => false);
        if (!hidden) {
          await shot('pin-rejected-or-stuck');
          throw new Error('PIN step did not advance — stopping, NOT retrying (lockout counter)');
        }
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
        await page.waitForTimeout(800);
        await shot('account-filled-password-masked');
        mkdirSync(dirname(process.env.WALK_ACCOUNT_FILE || '/dev/null'), { recursive: true });
        if (process.env.WALK_ACCOUNT_FILE) {
          writeFileSync(process.env.WALK_ACCOUNT_FILE, JSON.stringify({ username: email, password: secret }), { mode: 0o600 });
        }
        const resp = page.waitForResponse((r) => r.url().includes('/api/greenautarky_site/create_user'), { timeout: 60_000 });
        await page.locator('ga-setup-create-user ha-button').filter({ hasText: /erstellen|weiter|continue|create/i }).first().click();
        const r = await resp.catch(() => null);
        if (!r || r.status() !== 200) {
          await shot('account-FAILED-evidence');
          throw new Error(`account step failed (status ${r ? r.status() : 'no response'}) — known dead end on retry, STOPPING`);
        }
      } else if (step === 'ga-setup-info-pages') {
        await shot('info-page');
        await page.locator('ga-setup-info-pages ha-button').first().click();
      } else if (step === 'ga-setup-analytics') {
        await shot('telemetry-consent-defaults');
        await page.locator('ga-setup-analytics ha-button').filter({ hasText: /fertig|weiter/i }).first().click();
      } else if (step === 'ga-setup-ethernet') {
        await shot('network-ethernet-page-UNEXPECTED-in-1.6.2');
        await page.locator('ga-setup-ethernet ha-button').first().click();
      }
    }
    await page.waitForTimeout(8000);
    await shot('final-landing');
    const st1 = await getGAOnboardingStatus(deviceUrl).catch(() => null);
    console.log('steps visited:', visited.join(' > '), '| url:', new URL(page.url()).pathname,
      '| status after:', JSON.stringify(st1));
    expect(visited).toContain('ga-setup-create-user');
  });
});
