/**
 * Judgements of the customer-onboarding browser walk (tests/onboarding-walk.spec.ts).
 *
 * They live here, free of Playwright pages and of the device, so that
 * tests/onboarding-walk-gate.spec.ts can prove each of them RED and GREEN with no
 * device (rule 6 / 45 / 51): a walk that "passes" while the wizard loops on the
 * account step (found 2026-12-20) must be impossible to write again.
 */

import type { Page } from '@playwright/test';

/** Every wizard step the page can show, in the order the product shows them. */
export const KNOWN_STEPS = [
  'ga-setup-welcome',
  'ga-setup-pin',
  'ga-setup-gdpr',
  'ga-setup-create-user',
  'ga-setup-info-pages', // not on every build (absent on build 7, 2026-12-20): optional
  'ga-setup-analytics',
  'ga-setup-ethernet', // not on every build (absent on build 7, 2026-12-20): optional
] as const;
export type Step = (typeof KNOWN_STEPS)[number];

/** A walk that did not show these has not walked the onboarding. */
export const REQUIRED_STEPS: readonly Step[] = [
  'ga-setup-welcome', 'ga-setup-pin', 'ga-setup-gdpr', 'ga-setup-create-user',
];

export interface OnboardingStatus {
  completed?: boolean;
  gdpr_accepted?: boolean;
  steps_done?: string[];
  consents?: Record<string, unknown>;
}
export interface AuthUser {
  id?: string; name?: string; username?: string | null;
  is_owner?: boolean; group_ids?: string[];
}
export interface Tiers { tier1: boolean | null; tier2: boolean | null }

/**
 * Tracks the steps the page showed. enter() is called once per step the wizard
 * ADVANCED to; seeing a step a second time (after another step, or after we acted
 * on it) is the account-step loop, and stops the walk instead of passing.
 */
export class WalkTracker {
  readonly visited: string[] = [];
  enter(step: string): void {
    if (!(KNOWN_STEPS as readonly string[]).includes(step)) {
      throw new Error(`unknown wizard step '${step}' (known: ${KNOWN_STEPS.join(', ')}) - update the walk deliberately, never skip it`);
    }
    if (this.visited.includes(step)) {
      throw new Error(`wizard step '${step}' shown again after ${this.visited.join(' > ')} - the wizard loops, stopping`);
    }
    const last = this.visited.length ? KNOWN_STEPS.indexOf(this.visited[this.visited.length - 1] as Step) : -1;
    if (KNOWN_STEPS.indexOf(step as Step) < last) {
      throw new Error(`wizard step '${step}' came after '${this.visited[this.visited.length - 1]}' (out of product order)`);
    }
    this.visited.push(step);
  }
}

/** The stored telemetry consent: schema v2 data.tiers.tierN.value, v1 error_logs/metrics. */
export function parseTiers(storeText: string): Tiers {
  let d: any;
  try { d = JSON.parse(storeText); } catch { return { tier1: null, tier2: null }; }
  const data = d?.data ?? d ?? {};
  if (data.tiers && typeof data.tiers === 'object') {
    const v = (t: any) => (typeof t?.value === 'boolean' ? t.value : null);
    return { tier1: v(data.tiers.tier1), tier2: v(data.tiers.tier2) };
  }
  const b = (x: unknown) => (typeof x === 'boolean' ? x : null);
  return { tier1: b(data.error_logs), tier2: b(data.metrics) };
}

/** "tier1=true,tier2=false" -> the pinned expectation, or null when unset. */
export function parseExpectedTiers(spec: string | undefined): Partial<Tiers> | null {
  if (!spec) return null;
  const out: Partial<Tiers> = {};
  for (const part of spec.split(',')) {
    const m = /^(tier1|tier2)=(true|false)$/.exec(part.trim());
    if (!m) throw new Error(`WALK_EXPECT_TIERS: bad item '${part}' (want tier1=true,tier2=false)`);
    out[m[1] as 'tier1' | 'tier2'] = m[2] === 'true';
  }
  return out;
}

export interface WalkEvidence {
  visited: string[];
  status: OnboardingStatus | null;
  users: AuthUser[];
  email: string;
  tiers: Tiers;
  expectedSteps?: string[] | null;
  expectedTiers?: Partial<Tiers> | null;
  residentIsAdmin?: boolean | null; // hass.user.is_admin as the logged-in browser sees it
}

/** Every reason the walk is NOT a pass; [] = pass. */
export function walkProblems(e: WalkEvidence): string[] {
  const p: string[] = [];
  for (const s of REQUIRED_STEPS) if (!e.visited.includes(s)) p.push(`required step ${s} was never shown`);
  for (const s of e.visited) if (!(KNOWN_STEPS as readonly string[]).includes(s)) p.push(`unknown step ${s} visited`);
  if (new Set(e.visited).size !== e.visited.length) p.push(`a step was visited twice (${e.visited.join(' > ')}): the wizard loops`);
  if (e.expectedSteps && e.expectedSteps.join('>') !== e.visited.join('>')) {
    p.push(`steps ${e.visited.join(' > ')} differ from the pinned ${e.expectedSteps.join(' > ')}`);
  }
  if (!e.status) p.push('onboarding status unreadable after the walk');
  else if (e.status.completed !== true) p.push(`onboarding status completed=${String(e.status.completed)} after the walk (want true)`);
  const mine = e.users.filter((u) => (u.username ?? '').toLowerCase() === e.email.toLowerCase());
  if (mine.length !== 1) p.push(`${mine.length} users named like the walk account (want exactly 1)`);
  for (const u of mine) {
    const g = u.group_ids ?? [];
    if (u.is_owner) p.push('the walk account is the OWNER');
    if (g.includes('system-admin')) p.push('the walk account is an ADMIN (group system-admin): the resident must be non-admin');
    if (!g.includes('system-users')) p.push('the walk account is not in group system-users');
  }
  if (e.residentIsAdmin === true) p.push('hass.user.is_admin is true for the resident in the browser');
  if (e.residentIsAdmin == null) p.push('resident browser login did not report hass.user.is_admin');
  for (const k of ['tier1', 'tier2'] as const) {
    if (e.tiers[k] === null) p.push(`stored consent ${k} is missing or not a boolean`);
    const want = e.expectedTiers?.[k];
    if (want !== undefined && e.tiers[k] !== want) p.push(`stored consent ${k}=${String(e.tiers[k])}, expected ${String(want)}`);
  }
  return p;
}

/** The answer of `ha backups info <slug> --raw-json` must describe a usable FULL backup. */
export function backupProblems(infoJson: string): string[] {
  let d: any;
  try { d = JSON.parse(infoJson)?.data; } catch { return ['backup info is not JSON']; }
  const p: string[] = [];
  if (!d || typeof d !== 'object') return ['backup info has no data'];
  if (d.type !== 'full') p.push(`backup type is '${String(d.type)}', not full`);
  if (!d.homeassistant) p.push('backup carries no Home Assistant core');
  if (!Array.isArray(d.addons) || d.addons.length === 0) p.push('backup carries no add-ons');
  if (!(Number(d.size) > 0)) p.push('backup size is 0');
  return p;
}

export function backupSlug(newJson: string): string | null {
  try {
    const s = JSON.parse(newJson)?.data?.slug;
    return typeof s === 'string' && /^[0-9a-f]{8}$/.test(s) ? s : null;
  } catch { return null; }
}

/** After the restore the device must be where it was before the reset, and the walk account gone. */
export function restoreProblems(pre: OnboardingStatus, post: OnboardingStatus | null, users: AuthUser[], email: string, tiersBefore: Tiers, tiersAfter: Tiers): string[] {
  const p: string[] = [];
  if (!post) return ['onboarding status unreadable after the restore'];
  if (post.completed !== pre.completed) p.push(`completed=${String(post.completed)} after the restore, was ${String(pre.completed)} before`);
  if (JSON.stringify(post.steps_done ?? []) !== JSON.stringify(pre.steps_done ?? [])) p.push('steps_done differ from before the walk');
  if (users.some((u) => (u.username ?? '').toLowerCase() === email.toLowerCase())) p.push('the walk account still exists after the restore');
  if (tiersBefore.tier1 !== tiersAfter.tier1 || tiersBefore.tier2 !== tiersAfter.tier2) p.push('stored consent tiers differ from before the walk');
  return p;
}

/**
 * Static check of the LIVE walk spec: the invariants that make it a gate and not a tour.
 * Each rule is the lesson of one defect found on 2026-12-20 (build 7) or a gate rule.
 */
export function walkSpecProblems(source: string): string[] {
  const p: string[] = [];
  // comments never count as code
  const src = source.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');
  const need = (re: RegExp, why: string) => { if (!re.test(src)) p.push(why); };
  need(/walkProblems\(/, 'never judges the walk (walkProblems): the account-step loop would pass');
  need(/expect\(\[\.\.\.problems, \.\.\.dashProblems\][^)]*\)\.toEqual\(\[\]\)/, 'does not assert the problem list is empty');
  need(/tracker\.enter\(step\)/, 'does not track the steps it visits (unknown / repeated step would pass)');
  need(/status\?\.completed|\.completed/, 'never reads completed');
  need(/ONBOARDING_BROWSER_HOST \|\| process\.env\.PINRESET_BROWSER_HOST/, 'has no browser host name option (a mesh IP is refused by Core as client_id)');
  need(/--host-resolver-rules=MAP/, 'does not map the browser host name to DEVICE_IP');
  need(/process\.env\.ONBOARDING_WALK/, 'is not opt-in (ONBOARDING_WALK)');
  need(/!process\.env\.RESET_ONBOARDING\)\s*throw/, 'does not refuse without RESET_ONBOARDING before the backup');
  need(/resetOnboarding\(\)/, 'bypasses the guarded resetOnboarding fixture');
  need(/ha backups new/, 'takes no backup before the reset');
  need(/backupProblems\(/, 'does not verify the backup before the reset');
  need(/ha backups restore/, 'never restores the backup');
  need(/restoreProblems\(/, 'does not verify the restore');
  need(/restore-verified\.json/, 'leaves no restore-verified marker for the runner');
  need(/rm -f \$\{STORE_DIR\}\/greenautarky_telemetry/, 'does not remove the old consent store before the reset: pre-existing tiers would pass the consent check');
  need(/readTiers\(\)/, 'does not read the stored consent tiers');
  if ((src.match(/waitForDashboard\(/g) || []).length < 2) p.push('does not wait for the rendered dashboard after BOTH the wizard landing and the resident login (a screenshot of the loading splash would pass)');
  need(/dashProblems\.push/, 'does not judge the dashboard wait result');
  if (/toContain\(\s*['"]telemetry['"]\s*\)/.test(src)) p.push('asserts "telemetry" in steps_done: the page writes the consent over the websocket, steps_done never has it');
  const before = src.indexOf('ha backups new'), reset = src.indexOf('resetOnboarding();');
  if (before >= 0 && reset >= 0 && before > reset) p.push('the backup is taken after the reset');
  return p;
}


/* ---------------------------------------------------------------------------------------------
 * The VISIBLE outcome: after the wizard and after the resident login the browser must show the
 * rendered dashboard, not the loading splash (2026-12-22: the first bench run counted a screenshot of
 * the splash as PASS). Judgement is pure (dashboardProblems); the reader runs in the page, through
 * every shadow root, and is proven against fixture pages in tests/onboarding-walk-gate.spec.ts.
 * The history curves are NOT asserted: they load late and are not the onboarding's outcome.
 * ------------------------------------------------------------------------------------------- */
export interface DashboardReading {
  splash: boolean;            // the launch splash (#ha-launch-screen) is still visible
  titles: number;             // visible room tabs / headings with text
  heatingCard: boolean;       // the heating-plan card (ga-heating-card) is visible with a real size
  isAdmin: boolean | null;    // hass.user.is_admin as the frontend reports it (null = no hass.user yet)
}

export function dashboardProblems(r: DashboardReading | null): string[] {
  if (!r) return ['the page could not be read (navigation or crash)'];
  const p: string[] = [];
  if (r.splash) p.push('the loading splash is still shown');
  if (r.titles < 1) p.push('no room tab or heading is visible');
  if (!r.heatingCard) p.push('the heating-plan card (ga-heating-card) is not visible');
  if (r.isAdmin === null) p.push('hass.user is not available in the page');
  else if (r.isAdmin) p.push('the dashboard belongs to an ADMIN user, the resident must be non-admin');
  return p;
}

export const DASHBOARD_READER = `(() => {
  const all = [];
  const walk = (root) => { for (const el of Array.from(root.querySelectorAll('*'))) { all.push(el); if (el.shadowRoot) walk(el.shadowRoot); } };
  walk(document);
  const vis = (el) => el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
  const sp = document.getElementById('ha-launch-screen');
  const titles = all.filter((e) => vis(e) && ((/(^|-)tab$/.test(e.localName)) || /^h[1-3]$/.test(e.localName) || e.getAttribute('role') === 'heading') && (e.textContent || '').trim().length > 0).length;
  const card = all.find((e) => e.localName === 'ga-heating-card');
  const r = card ? card.getBoundingClientRect() : null;
  const u = document.querySelector('home-assistant') && document.querySelector('home-assistant').hass && document.querySelector('home-assistant').hass.user;
  return { splash: !!sp && vis(sp), titles, heatingCard: !!card && vis(card) && r.height > 20 && r.width > 20, isAdmin: u ? !!u.is_admin : null };
})()`;

export async function readDashboard(page: Page): Promise<DashboardReading | null> {
  try { return (await page.evaluate(DASHBOARD_READER)) as DashboardReading; } catch { return null; }
}

/** Polls until the dashboard is rendered (no problems) or `ms` elapsed; returns the last reading and its problems. */
export async function waitForDashboard(page: Page, ms: number): Promise<{ reading: DashboardReading | null; problems: string[] }> {
  const end = Date.now() + ms;
  let reading = await readDashboard(page), problems = dashboardProblems(reading);
  while (problems.length && Date.now() < end) {
    await new Promise((r) => setTimeout(r, 2000));
    reading = await readDashboard(page); problems = dashboardProblems(reading);
  }
  return { reading, problems };
}
