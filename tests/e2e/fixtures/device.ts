import { test as base, expect } from '@playwright/test';
import { execSync } from 'child_process';
import { haBaseUrl } from '../helpers/ha-url';

export interface DeviceFixtures {
  /** Base URL of the HA instance, e.g. http://<device-ip> (Core 2026.8+) or http://<device-ip>:8123 (older) */
  deviceUrl: string;

  /**
   * Reset GA onboarding state on the device and restart HA Core.
   *
   * DESTRUCTIVE — deletes /config/.storage/greenautarky_site and restarts core.
   * Requires DEVICE_IP and SSH access. Only use on dedicated test devices.
   */
  resetOnboarding: () => void;
}

/**
 * Run a command on the device over SSH and return its stdout.
 *
 * Exported because a test that asserts on device state — how many users the
 * auth store holds, what the wizard wrote — has to read that state from the
 * device, not infer it from an HTTP response. An API that answers 200 while
 * leaving wreckage behind is the exact failure this exists to catch.
 */
/**
 * `-J <host>` when SSH_JUMP is set, else nothing. The bench laptop lost direct
 * mesh reach on 2026-09-16 and every ssh-backed spec timed out (six of the ten
 * failures of the first resident-account run) while the device was fine over a
 * jump host. One knob, read by every ssh builder in this suite.
 */
export function sshJump(): string {
  const jump = process.env.SSH_JUMP;
  return jump ? `-J ${jump} ` : '';
}

export function sshCmd(cmd: string, timeoutMs = 60_000): string {
  const ip = process.env.DEVICE_IP;
  if (!ip) throw new Error('DEVICE_IP not set');
  // E2E_SSH_ARGS (whitespace-split ssh options + target, no secrets; the same shape as
  // PINRESET_SSH_ARGS) replaces the key/port/target below: a device on short-lived SSH
  // certificates (ADR-0019) is not reachable with a static key.
  const args = (process.env.E2E_SSH_ARGS || '').split(/\s+/).filter(Boolean);
  const sshPrefix = args.length
    ? `ssh -o BatchMode=yes ${args.join(' ')}`
    : `ssh ${sshJump()}-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i ${
        process.env.SSH_KEY || process.env.HOME + '/Nextcloud2/GreenAutarky/security_store/HomeassistantGreen0.pem'
      } -p ${process.env.SSH_PORT || '22222'} root@${ip}`;
  return execSync(`${sshPrefix} '${cmd}'`, { timeout: timeoutMs }).toString().trim();
}

export const test = base.extend<DeviceFixtures>({
  deviceUrl: async ({}, use) => {
    // Core's own port (80 on 2026.8+, 8123 before) — helpers/ha-url.ts.
    await use(haBaseUrl());
  },

  resetOnboarding: async ({ deviceUrl }, use) => {
    await use(() => {
      // The opt-in gate lives HERE, not in the specs.
      //
      // onboarding.spec.ts and telemetry-consent.spec.ts already gated on
      // RESET_ONBOARDING; pin-verification.spec.ts did not, and on 2026-09-14
      // a routine regression run therefore restarted HA Core and wiped the
      // wizard state on a canary someone was actively pairing devices on.
      // A convention a spec can forget is a note, not a control — so the
      // fixture itself refuses, and every caller inherits the gate.
      if (!process.env.RESET_ONBOARDING) {
        throw new Error(
          'resetOnboarding() is DESTRUCTIVE: it overwrites the wizard state ' +
            'file and restarts HA Core on the device at DEVICE_IP. Set ' +
            'RESET_ONBOARDING=1 to allow it, and only on a dedicated test device.',
        );
      }

      // Overwrite state with fresh wizard-ready content, not delete.
      // Deleting the file makes _async_setup_common default to
      // `completed: true` (its "this is an old, pre-GA device, do not drag
      // it into the wizard" branch) and the wizard panel never registers.
      // Schema must match STORAGE_VERSION=2 (custom_components/greenautarky_site/const.py).
      const fresh = JSON.stringify({
        version: 2,
        minor_version: 1,
        key: 'greenautarky_site',
        data: {
          completed: false,
          tenant_mode: true,
          gdpr_accepted: false,
          steps_done: [],
          consents: {},
        },
      });
      sshCmd(`cat > /mnt/data/supervisor/homeassistant/.storage/greenautarky_site <<'EOF'\n${fresh}\nEOF\nchmod 600 /mnt/data/supervisor/homeassistant/.storage/greenautarky_site && docker restart homeassistant`);

      // Wait for HA to come back up (poll status endpoint).
      // iHost cold-start is ~90-120s after `docker restart homeassistant`;
      // 60s was too tight and made every onboarding test fail at this gate
      // (2026-06-03 e2e suite run). Bump well past the worst-case to
      // 240s so the test exits on a real failure, not a timing flake.
      const maxWait = 240_000;
      const start = Date.now();
      let back = false;
      while (Date.now() - start < maxWait) {
        try {
          const res = execSync(
            `curl -sf --connect-timeout 5 ${deviceUrl}/api/greenautarky_site/status`,
            { timeout: 10_000 },
          ).toString();
          if (res.includes('"pin_required"')) { back = true; break; } // HA is back
        } catch {
          // not ready yet
        }
        execSync('sleep 3');
      }
      if (!back) throw new Error('HA Core did not come back after onboarding reset');

      // The status endpoint answers from the integration long before the
      // frontend serves the setup panel again after the restart. Three QR
      // tests waited 10 s for ga-setup-pin and lost the race on K31 rc20
      // (2026-09-03, Odoo #751). Gate on the page that the tests will open.
      const pageStart = Date.now();
      while (Date.now() - pageStart < maxWait) {
        try {
          const code = execSync(
            `curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 ${deviceUrl}/greenautarky-setup.html`,
            { timeout: 10_000 },
          ).toString().trim();
          if (code === '200') break;
        } catch { /* not up yet */ }
        execSync('sleep 3');
      }
    });
  },
});

export { expect };
