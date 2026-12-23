/**
 * One websocket session with an admin token: sends the commands in order and returns
 * one result per command ({error} for a refused one). Node 22 global WebSocket.
 */
export async function ws(wsUrl: string, token: string, cmds: object[]): Promise<any[]> {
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

/** Core's login flow answers 400 to a client_id that is a bare IP without a port (a mesh IP is no
 *  private address), and Chromium drops :80: name the port explicitly. */
export const clientIdFor = (u: string): string => {
  const x = new URL(u);
  return `${x.protocol}//${x.hostname}:${x.port || (x.protocol === 'https:' ? '443' : '80')}/`;
};
