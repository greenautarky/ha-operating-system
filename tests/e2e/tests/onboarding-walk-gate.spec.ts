/**
 * The judgements of the onboarding walk (tests/onboarding-walk.spec.ts), proven RED and GREEN
 * with no device and no browser. Built from the defects of the 2026-12-20 build-7 run:
 * the walk passed while the wizard looped on the account step, followed a stale step list,
 * asserted telemetry in steps_done, and could not open by a mesh IP.
 */
import { expect, test } from '@playwright/test';
import { readFileSync } from 'fs';
import { join } from 'path';

import {
  WalkTracker, walkProblems, parseTiers, parseExpectedTiers, backupProblems, backupSlug,
  restoreProblems, walkSpecProblems,
} from '../helpers/onboarding-walk';
import type { WalkEvidence } from '../helpers/onboarding-walk';

const EMAIL = 'e2e-walk-1@example.invalid';
const B7 = ['ga-setup-welcome', 'ga-setup-pin', 'ga-setup-gdpr', 'ga-setup-create-user', 'ga-setup-analytics'];
const good = (): WalkEvidence => ({
  visited: [...B7],
  status: { completed: true, gdpr_accepted: true, steps_done: ['pin', 'gdpr', 'account'] }, // no "telemetry": by design
  users: [{ id: '1', name: 'admin', username: 'admin', is_owner: true, group_ids: ['system-admin'] },
          { id: '2', name: EMAIL, username: EMAIL, is_owner: false, group_ids: ['system-users'] }],
  email: EMAIL,
  tiers: { tier1: true, tier2: false },
  residentIsAdmin: false,
});

test.describe('walkProblems - green', () => {
  test('a complete build-7 walk (no info-pages, no ethernet) passes', () => expect(walkProblems(good())).toEqual([]));
  test('the same walk with the optional info-pages and ethernet pages passes', () => {
    const e = good();
    e.visited = ['ga-setup-welcome', 'ga-setup-pin', 'ga-setup-gdpr', 'ga-setup-create-user', 'ga-setup-info-pages', 'ga-setup-analytics', 'ga-setup-ethernet'];
    expect(walkProblems(e)).toEqual([]);
  });
  test('pinned steps / tiers that match pass', () => {
    const e = { ...good(), expectedSteps: B7, expectedTiers: parseExpectedTiers('tier1=true,tier2=false') };
    expect(walkProblems(e)).toEqual([]);
  });
});

test.describe('walkProblems - must flag', () => {
  const cases: Array<[string, (e: WalkEvidence) => void, RegExp]> = [
    ['wizard never completed (the account-step loop)', (e) => { e.status = { completed: false, steps_done: ['pin', 'gdpr'] }; }, /completed=false/],
    ['status unreadable', (e) => { e.status = null; }, /unreadable/],
    ['account is an admin', (e) => { e.users[1].group_ids = ['system-admin']; }, /ADMIN/],
    ['account is the owner', (e) => { e.users[1].is_owner = true; }, /OWNER/],
    ['account is in no resident group', (e) => { e.users[1].group_ids = []; }, /system-users/],
    ['account was never created', (e) => { e.users = [e.users[0]]; }, /0 users/],
    ['account created twice', (e) => { e.users.push({ ...e.users[1], id: '3' }); }, /2 users/],
    ['browser says the resident is admin', (e) => { e.residentIsAdmin = true; }, /is_admin is true/],
    ['browser login never reported the user', (e) => { e.residentIsAdmin = null; }, /did not report/],
    ['a required page was never shown', (e) => { e.visited = e.visited.filter((s) => s !== 'ga-setup-gdpr'); }, /ga-setup-gdpr was never shown/],
    ['an unknown page was visited', (e) => { e.visited = [...e.visited, 'ga-setup-newthing']; }, /unknown step/],
    ['a page was visited twice (loop)', (e) => { e.visited = [...e.visited, 'ga-setup-create-user']; }, /loops/],
    ['the stored consent is missing', (e) => { e.tiers = { tier1: null, tier2: null }; }, /tier1 is missing/],
    ['stored consent differs from the pinned one', (e) => { e.expectedTiers = { tier1: false }; }, /tier1=true, expected false/],
    ['step sequence differs from the pinned one', (e) => { e.expectedSteps = [...B7, 'ga-setup-ethernet']; }, /differ from the pinned/],
  ];
  for (const [name, mutate, re] of cases) {
    test(name, () => {
      const e = good(); mutate(e);
      const p = walkProblems(e);
      expect(p.some((x) => re.test(x)), `got ${JSON.stringify(p)}`).toBe(true);
    });
  }
});

test.describe('WalkTracker', () => {
  test('the build-7 sequence is accepted', () => { const t = new WalkTracker(); for (const s of B7) t.enter(s); expect(t.visited).toEqual(B7); });
  test('an unknown page throws', () => expect(() => new WalkTracker().enter('ga-setup-newthing')).toThrow(/unknown wizard step/));
  test('the account page shown again throws (loop)', () => {
    const t = new WalkTracker(); t.enter('ga-setup-welcome'); t.enter('ga-setup-create-user');
    expect(() => t.enter('ga-setup-create-user')).toThrow(/loops/);
  });
  test('a page out of product order throws', () => {
    const t = new WalkTracker(); t.enter('ga-setup-gdpr');
    expect(() => t.enter('ga-setup-pin')).toThrow(/out of product order/);
  });
});

test.describe('stored consent tiers', () => {
  test('schema v2', () => expect(parseTiers('{"data":{"tiers":{"tier1":{"value":true},"tier2":{"value":false}}}}')).toEqual({ tier1: true, tier2: false }));
  test('schema v1', () => expect(parseTiers('{"data":{"error_logs":true,"metrics":true}}')).toEqual({ tier1: true, tier2: true }));
  test('absent or garbage is null, never a guess', () => {
    expect(parseTiers('')).toEqual({ tier1: null, tier2: null });
    expect(parseTiers('{"data":{"tiers":{"tier1":{"value":"yes"}}}}')).toEqual({ tier1: null, tier2: null });
  });
  test('a bad pin expression is refused', () => expect(() => parseExpectedTiers('tier3=true')).toThrow(/WALK_EXPECT_TIERS/));
});

test.describe('backup and restore judgements', () => {
  const full = JSON.stringify({ data: { type: 'full', homeassistant: '2026.10.4', addons: [{ slug: 'x' }], size: 812.4 } });
  test('a full backup is accepted', () => expect(backupProblems(full)).toEqual([]));
  test('a partial backup is refused', () => expect(backupProblems(full.replace('"full"', '"partial"')).join()).toMatch(/not full/));
  test('an empty backup is refused', () => expect(backupProblems(full.replace('812.4', '0')).join()).toMatch(/size is 0/));
  test('garbage is refused', () => expect(backupProblems('nope').join()).toMatch(/not JSON/));
  test('slug is read from the new-backup answer', () => {
    expect(backupSlug('{"result":"ok","data":{"slug":"a1b2c3d4"}}')).toBe('a1b2c3d4');
    expect(backupSlug('{"result":"error"}')).toBeNull();
  });
  const pre = { completed: false, steps_done: [] as string[] };
  const t = { tier1: true, tier2: false };
  test('restored to the state before the walk passes', () => expect(restoreProblems(pre, { completed: false, steps_done: [] }, [], EMAIL, t, t)).toEqual([]));
  test('still completed after the restore is flagged', () => expect(restoreProblems(pre, { completed: true, steps_done: [] }, [], EMAIL, t, t).join()).toMatch(/completed=true/));
  test('walk account surviving the restore is flagged', () => {
    expect(restoreProblems(pre, { completed: false, steps_done: [] }, [{ username: EMAIL }], EMAIL, t, t).join()).toMatch(/still exists/);
  });
});

test.describe('the live walk spec keeps its gate properties', () => {
  const LIVE = readFileSync(join(__dirname, 'onboarding-walk.spec.ts'), 'utf8');
  test('the live spec is clean', () => {
    expect(LIVE.length).toBeGreaterThan(5000); // coverage: we really read the file
    expect(walkSpecProblems(LIVE)).toEqual([]);
  });
  const mutants: Array<[string, (s: string) => string, RegExp]> = [
    ['walk not judged', (s) => s.replace('walkProblems({', 'noop({'), /never judges/],
    ['problems not asserted', (s) => s.replace(/expect\(problems, 'onboarding walk is not a pass'\)\.toEqual\(\[\]\)/, ''), /not assert/],
    ['steps not tracked', (s) => s.replace('tracker.enter(step)', 'void step'), /does not track/],
    ['browser host option removed', (s) => s.replace('ONBOARDING_BROWSER_HOST || process.env.PINRESET_BROWSER_HOST', "'x'"), /host name option/],
    ['host mapping removed', (s) => s.replace('--host-resolver-rules=MAP', '--x'), /does not map/],
    ['opt-in removed', (s) => s.replace('process.env.ONBOARDING_WALK', 'true'), /not opt-in/],
    ['RESET_ONBOARDING check removed', (s) => s.replace(/if \(!process\.env\.RESET_ONBOARDING\) throw/, 'if (false) throw'), /RESET_ONBOARDING/],
    ['reset fixture bypassed', (s) => s.replace('resetOnboarding();', 'void 0;'), /bypasses/],
    ['backup removed', (s) => s.replace('ha backups new', 'ha info'), /no backup/],
    ['restore removed', (s) => s.replace('ha backups restore', 'ha info'), /never restores/],
    ['restore not verified', (s) => s.replace('restoreProblems(', 'noop('), /does not verify the restore/],
    ['consent tiers not read', (s) => s.replace(/readTiers\(\)/g, 'null'), /consent tiers/],
    ['old consent store left in place before the reset', (s) => s.replace(/rm -f \$\{STORE_DIR\}\/greenautarky_telemetry/, 'true'), /consent store/],
    ['telemetry asserted in steps_done', (s) => s + "\nexpect(status.steps_done).toContain('telemetry');\n", /steps_done/],
  ];
  for (const [name, mutate, re] of mutants) {
    test(`must flag: ${name}`, () => {
      const m = mutate(LIVE);
      expect(m, 'mutation must change the source').not.toBe(LIVE);
      const p = walkSpecProblems(m);
      expect(p.some((x) => re.test(x)), `got ${JSON.stringify(p)}`).toBe(true);
    });
  }
});
