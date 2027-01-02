import { randomBytes } from 'crypto';
import { test, expect, sshCmd } from '../fixtures/device';
import { adminAccessToken } from '../helpers/auth';
import { ws, clientIdFor } from '../helpers/ha-ws';

/**
 * RLM - a Zigbee device that joins AFTER the rooms were sent still lands in its room (site >= 2.18.3).
 *
 *   RLM-01  rooms-sync through the fleet-manager: the room exists, both unknown members are held (pending)
 *   RLM-02  the first device appears (MQTT discovery, the way zigbee2mqtt announces it) -> placed in the
 *           room by itself and given a readable name
 *   RLM-03  Core really restarts (its start time changes): the second member is still held
 *   RLM-04  the second device appears after the restart -> placed as well, nothing pending is left over
 *   RLM-05  no other device changed its room, no other room came or went
 *
 * Bench device only (ROOMS_LATE_MEMBER=1): restarts Core once. Creates one room and two made-up devices
 * under a random name and removes them again (asserted in afterAll). Refuses a device that never had a
 * rooms-sync: the first one may remove untouched default rooms. Not undone: a rooms-sync also gives rooms
 * without a heating plan the default plan.
 * Env: run-with-device-secrets.sh (admin credential), E2E_SSH_ARGS, GA_FM_URL, GA_FM_STAGING_TOKEN,
 *      GA_DEVICE_ID.
 */
const FM = (process.env.GA_FM_URL || '').replace(/\/$/, '');
const DEV = process.env.GA_DEVICE_ID || '';
const TOK = process.env.GA_FM_STAGING_TOKEN || '';
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const hex = (n: number) => randomBytes(n).toString('hex');

test.describe.serial('RLM - late member placement', () => {
  const ON = process.env.ROOMS_LATE_MEMBER === '1';
  test.skip(!ON, 'Set ROOMS_LATE_MEMBER=1: restarts Core on a BENCH device');
  test.describe.configure({ retries: 0, timeout: 8 * 60_000 }); // a second try would restart Core again and hide the first

  const run = hex(3);
  const room = { name: `RLM ${run}`, ref: `room_rlm_${run}` };
  const members = [`0xfffe${hex(6)}`, `0xfffe${hex(6)}`];
  let base = '';
  let before: Record<string, string | null> = {};
  let roomsBefore: string[] = [];
  let sent = false; // from here on there is something to clean up
  let tok = '';

  // One login for the whole run: every login leaves a refresh token behind (removed in afterAll).
  const token = async () => (tok ||= await adminAccessToken(base, clientIdFor(base)));
  const cmd = async (...c: object[]) => ws(base.replace(/^http/, 'ws') + '/api/websocket', await token(), c);
  const devices = async (): Promise<any[]> => (await cmd({ type: 'config/device_registry/list' }))[0];
  const areas = async (): Promise<any[]> => (await cmd({ type: 'config/area_registry/list' }))[0];
  const find = (list: any[], ieee: string) => list.find((d) => JSON.stringify(d.identifiers).includes(ieee));
  const otherRooms = async () => (await areas()).filter((a) => a.name !== room.name).map((a) => `${a.area_id}=${a.name}`).sort();
  const coreStart = () => sshCmd('docker inspect -f "{{.State.StartedAt}}" homeassistant');
  const isMade = (d: any) => members.some((m) => JSON.stringify(d.identifiers).includes(m));
  const pending = async () => {
    const r = await fetch(`${base}/api/greenautarky_site/rooms/pending`, { headers: { Authorization: `Bearer ${await token()}` } });
    expect(r.status, 'GET rooms/pending').toBe(200);
    return (await r.json()) as { count: number; pending: { ieee: string; area_id: string }[] };
  };
  const discovery = (ieee: string, on: boolean) => ({
    type: 'call_service', domain: 'mqtt', service: 'publish',
    service_data: {
      topic: `homeassistant/sensor/${ieee}/temperature/config`, retain: true,
      payload: on ? JSON.stringify({
        unique_id: `${ieee}_temperature_zigbee2mqtt`, name: 'Temperature', device_class: 'temperature',
        unit_of_measurement: '°C', state_topic: `rlm/${ieee}`,
        device: { identifiers: [`zigbee2mqtt_${ieee}`], name: ieee, manufacturer: 'RLM', model: 'made up' },
      }) : '',
    },
  });
  /** Core answers and says RUNNING, twice in a row 15 s apart (a restart may be on its way). */
  const coreRunning = async () => {
    let good = 0;
    for (let i = 0; i < 80 && good < 2; i++) {
      let ok = false;
      try { ok = (await cmd({ type: 'get_config' }))[0]?.state === 'RUNNING'; } catch { /* starting */ }
      good = ok ? good + 1 : 0;
      if (good < 2) await sleep(ok ? 15_000 : 3000);
    }
    return good >= 2;
  };
  const placed = async (ieee: string) => {
    let d: any;
    for (let i = 0; i < 20; i++) {
      d = find(await devices(), ieee);
      if (d?.area_id && d?.name_by_user) break;
      await sleep(2000);
    }
    return d;
  };

  test.beforeAll(async ({ deviceUrl }) => {
    if (!ON) return;
    test.skip(test.info().project.name !== 'desktop', 'no browser involved: one project is enough');
    for (const [k, v] of Object.entries({ GA_FM_URL: FM, GA_DEVICE_ID: DEV, GA_FM_STAGING_TOKEN: TOK })) {
      if (!v) throw new Error(`${k} is not set`);
    }
    base = deviceUrl;
    test.setTimeout(6 * 60_000);
    // The rooms go to GA_DEVICE_ID, every check and the cleanup go to DEVICE_IP: they must be one device.
    const fleet = (await (await fetch(`${FM}/api/fleet`, { headers: { Authorization: `Bearer ${TOK}` } })).json()) as { devices: { id: string; ip: string }[] };
    expect(fleet.devices.find((d) => d.id === DEV)?.ip, 'GA_DEVICE_ID and DEVICE_IP are the same device').toBe(new URL(base).hostname);
    const store = JSON.parse(sshCmd('cat /mnt/data/supervisor/homeassistant/.storage/greenautarky_site'));
    expect(Object.keys(store.data.rooms_sync_installed_names ?? {}).length, 'the device had a rooms-sync before').toBeGreaterThan(0);
    expect(await coreRunning(), 'Core is running before the test').toBe(true);
    before = Object.fromEntries((await devices()).map((d) => [d.id, d.area_id]));
    expect(Object.keys(before).length, 'devices before the test').toBeGreaterThan(0);
    roomsBefore = await otherRooms();
  });

  test('RLM-01..05 sent rooms, late devices, Core restart in between', async () => {
    const H = { Authorization: `Bearer ${TOK}`, 'Content-Type': 'application/json' };
    sent = true;
    const r = await fetch(`${FM}/api/devices/${DEV}/jobs/rooms-sync`, { method: 'POST', headers: H, body: JSON.stringify({ rooms: [{ ...room, members }] }) });
    expect(r.status, 'rooms-sync accepted by the fleet-manager').toBe(200);
    const op = ((await r.json()) as { op_id: string }).op_id;
    let st = '';
    for (let i = 0; i < 40 && !/^(succeeded|failed|partial|error)/.test(st); i++) {
      await sleep(3000);
      const o = (await (await fetch(`${FM}/api/ops/${op}`, { headers: H })).json()) as { status: string; error: string | null };
      st = o.status; if (o.error) console.log(`fm op error text: ${o.error}`);
    }
    expect(st, 'RLM-01 the job finished').toMatch(/^(succeeded|partial)/);
    const area = (await areas()).find((a) => a.name === room.name);
    expect(area, 'RLM-01 the room exists').toBeTruthy();
    let p = await pending();
    expect(p.pending.filter((x) => members.includes(x.ieee) && x.area_id === area.area_id).length, 'RLM-01 both members are held').toBe(2);

    await cmd(discovery(members[0], true));
    let d = await placed(members[0]);
    expect(d?.area_id, 'RLM-02 first device is in the room').toBe(area.area_id);
    expect(d?.name_by_user, 'RLM-02 first device has a readable name').toMatch(/^Temperatursensor \d+$/);

    const t0 = coreStart();
    sshCmd('ha core restart --no-progress >/dev/null 2>&1 || true', 240_000); // the CLI may time out first
    expect(await coreRunning(), 'RLM-03 Core is running again').toBe(true);
    expect(coreStart(), 'RLM-03 Core was really restarted').not.toBe(t0);
    p = await pending();
    expect(p.pending.map((x) => x.ieee).filter((x) => members.includes(x)), 'RLM-03 only the second member is held').toEqual([members[1]]);

    await cmd(discovery(members[1], true));
    d = await placed(members[1]);
    expect(d?.area_id, 'RLM-04 second device is in the room').toBe(area.area_id);
    expect(d?.name_by_user, 'RLM-04 second device has its own name').toMatch(/^Temperatursensor \d+$/);
    p = await pending();
    expect(p.pending.filter((x) => members.includes(x.ieee)).length, 'RLM-04 nothing left over').toBe(0);

    const after = Object.fromEntries((await devices()).filter((x) => !isMade(x)).map((x) => [x.id, x.area_id]));
    expect(after, 'RLM-05 no other device moved').toEqual(before);
    expect(await otherRooms(), 'RLM-05 no other room came or went').toEqual(roomsBefore);
  });

  test.afterAll(async () => {
    if (!tok) return;
    test.setTimeout(6 * 60_000);
    try {
      if (sent) {
        if (!(await coreRunning())) throw new Error(`Core is down. Left behind: room "${room.name}", devices ${members.join(', ')}`);
        // A member that never appeared stays pending for 30 days: let both appear once, then remove them.
        await cmd(...members.map((m) => discovery(m, true)));
        for (let i = 0; i < 15 && (await pending()).pending.some((x) => members.includes(x.ieee)); i++) await sleep(2000);
        await cmd(...members.map((m) => discovery(m, false)));
        await sleep(3000);
        const a = (await areas()).find((x) => x.name === room.name);
        if (a) await cmd({ type: 'config/area_registry/delete', area_id: a.area_id });
        expect((await devices()).filter(isMade).length, 'made-up devices are gone').toBe(0);
        expect((await areas()).filter((x) => x.name === room.name).length, 'the room is gone').toBe(0);
        expect((await pending()).pending.filter((x) => members.includes(x.ieee)).length, 'nothing is pending').toBe(0);
      }
    } finally {
      // Remove the login of this run, never a token the operator passed in (HA_TOKEN). Core may close the
      // connection instead of answering: the login it belongs to is gone then.
      if (!process.env.HA_TOKEN) {
        const list = await cmd({ type: 'auth/refresh_tokens' }).catch(() => [[]]);
        const own = (list[0] as any[]).find((x) => x.is_current);
        const r = own && (await cmd({ type: 'auth/delete_refresh_token', refresh_token_id: own.id }).catch(() => undefined));
        expect.soft(r?.[0]?.error, 'the login of this run is removed').toBeUndefined();
      }
    }
  });
});
