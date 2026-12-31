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
 *   RLM-03  Core restarts: the second member is still held
 *   RLM-04  the second device appears after the restart -> placed as well, nothing pending is left over
 *   RLM-05  no other device changed its room
 *
 * Bench device only (ROOMS_LATE_MEMBER=1): restarts Core once. Creates one room and two made-up devices
 * under a random name and removes them again (asserted in afterAll).
 * Env: run-with-device-secrets.sh (admin credential), E2E_SSH_ARGS, GA_FM_URL, GA_FM_STAGING_TOKEN,
 *      GA_DEVICE_ID.
 */
const FM = (process.env.GA_FM_URL || '').replace(/\/$/, '');
const DEV = process.env.GA_DEVICE_ID || '';
const TOK = process.env.GA_FM_STAGING_TOKEN || '';
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const hex = (n: number) => randomBytes(n).toString('hex');

test.describe.serial('RLM - late member placement', () => {
  test.skip(!process.env.ROOMS_LATE_MEMBER, 'Set ROOMS_LATE_MEMBER=1: restarts Core on a BENCH device');
  test.setTimeout(8 * 60_000);

  const run = hex(3);
  const room = { name: `RLM ${run}`, ref: `room_rlm_${run}` };
  const members = [`0xfffe${hex(6)}`, `0xfffe${hex(6)}`];
  let base = '';
  let before: Record<string, string | null> = {};

  const token = () => adminAccessToken(base, clientIdFor(base));
  const cmd = async (...c: object[]) => ws(base.replace(/^http/, 'ws') + '/api/websocket', await token(), c);
  const devices = async (): Promise<any[]> => (await cmd({ type: 'config/device_registry/list' }))[0];
  const areas = async (): Promise<any[]> => (await cmd({ type: 'config/area_registry/list' }))[0];
  const find = (list: any[], ieee: string) => list.find((d) => JSON.stringify(d.identifiers).includes(ieee));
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
    if (!process.env.ROOMS_LATE_MEMBER) return;
    for (const [k, v] of Object.entries({ GA_FM_URL: FM, GA_DEVICE_ID: DEV, GA_FM_STAGING_TOKEN: TOK })) {
      if (!v) throw new Error(`${k} is not set`);
    }
    base = deviceUrl;
    test.setTimeout(6 * 60_000);
    expect(await coreRunning(), 'Core is running before the test').toBe(true);
    before = Object.fromEntries((await devices()).map((d) => [d.id, d.area_id]));
    expect(Object.keys(before).length, 'devices before the test').toBeGreaterThan(0);
  });

  test('RLM-01..05 sent rooms, late devices, Core restart in between', async () => {
    const H = { Authorization: `Bearer ${TOK}`, 'Content-Type': 'application/json' };
    const r = await fetch(`${FM}/api/devices/${DEV}/jobs/rooms-sync`, { method: 'POST', headers: H, body: JSON.stringify({ rooms: [{ ...room, members }] }) });
    expect(r.status, 'rooms-sync accepted by the fleet-manager').toBe(200);
    const op = ((await r.json()) as { op_id: string }).op_id;
    let st = '';
    for (let i = 0; i < 40 && !/^(succeeded|failed|partial|error)/.test(st); i++) {
      await sleep(3000);
      const o = (await (await fetch(`${FM}/api/ops/${op}`, { headers: H })).json()) as { status: string; error: string | null };
      st = o.status; if (o.error) console.log(`fm op error text: ${o.error}`);
    }
    console.log(`RLM-01 fm op status: ${st}`);
    const area = (await areas()).find((a) => a.name === room.name);
    expect(area, 'RLM-01 the room exists').toBeTruthy();
    let p = await pending();
    expect(p.pending.filter((x) => members.includes(x.ieee) && x.area_id === area.area_id).length, 'RLM-01 both members are held').toBe(2);

    await cmd(discovery(members[0], true));
    let d = await placed(members[0]);
    expect(d?.area_id, 'RLM-02 first device is in the room').toBe(area.area_id);
    expect(d?.name_by_user, 'RLM-02 first device has a readable name').toMatch(/^Temperatursensor \d+$/);

    sshCmd('ha core restart --no-progress >/dev/null 2>&1 || true', 240_000);
    expect(await coreRunning(), 'RLM-03 Core is running again').toBe(true);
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
  });

  test.afterAll(async () => {
    if (!process.env.ROOMS_LATE_MEMBER || !base) return;
    await cmd(...members.map((m) => discovery(m, false)));
    await sleep(3000);
    const a = (await areas()).find((x) => x.name === room.name);
    if (a) await cmd({ type: 'config/area_registry/delete', area_id: a.area_id });
    expect((await devices()).filter(isMade).length, 'made-up devices are gone').toBe(0);
    expect((await areas()).filter((x) => x.name === room.name).length, 'the room is gone').toBe(0);
  });
});
