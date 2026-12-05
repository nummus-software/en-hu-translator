import { SELF } from "cloudflare:test";
import { expect, it } from "vite-plus/test";

const origin = "https://family.test";
function descriptor() {
  return { id: crypto.randomUUID(), name: "Test conversation", host: { id: crypto.randomUUID(), name: "Test host" } };
}
async function create() {
  const room = descriptor();
  const response = await SELF.fetch(`${origin}/api/rooms`, { method: "POST", headers: { "Content-Type": "application/json", "CF-Connecting-IP": crypto.randomUUID() }, body: JSON.stringify({ room }) });
  expect(response.status).toBe(201);
  return { room, ...await response.json<{ id: string; hostToken: string; token: string }>() };
}
class Mailbox {
  queue: unknown[] = [];
  pending?: (value: unknown) => void;
  constructor(readonly socket: WebSocket) {
    socket.addEventListener("message", event => { const value = JSON.parse(String(event.data)); if (this.pending) { const p = this.pending; this.pending = undefined; p(value); } else this.queue.push(value); });
    socket.accept();
  }
  next<T = Record<string, unknown>>(): Promise<T> {
    if (this.queue.length) return Promise.resolve(this.queue.shift() as T);
    return new Promise(resolve => { this.pending = value => resolve(value as T); });
  }
  send(value: unknown) { this.socket.send(JSON.stringify(value)); }
}
async function connect(id: string, headers: Record<string, string>) {
  const response = await SELF.fetch(`${origin}/api/rooms/${id}/socket`, { headers: { Upgrade: "websocket", ...headers } });
  expect(response.status).toBe(101);
  return new Mailbox(response.webSocket!);
}
const hostHeaders = (token: string) => ({ Authorization: `Bearer ${token}` });
const guestHeaders = (token: string) => ({ "Sec-WebSocket-Protocol": `family-translator-v1, invite.${token}` });

it("associates only invitation paths with the signed iOS and Mac apps", async () => {
  const response = await SELF.fetch(`${origin}/.well-known/apple-app-site-association`);
  expect(response.status).toBe(200);
  expect(response.headers.get("Content-Type")).toBe("application/json");
  expect(response.headers.get("Location")).toBeNull();
  expect(await response.json()).toEqual({ applinks: { details: [{
    appIDs: ["SUR6QUSSV6.uk.co.familytranslator.ios", "SUR6QUSSV6.uk.co.familytranslator.mac"],
    components: [{ "/": "/r/*", comment: "Open conversation invitations in Family Translator." }],
  }] } });
});

it("serves the viewer without an API key and keeps invite fragments out of server URLs", async () => {
  const response = await SELF.fetch(origin);
  expect(response.status).toBe(200);
  expect(await response.text()).toContain("No download, account or API key needed");
  expect(response.headers.get("Referrer-Policy")).toBe("no-referrer");
  expect(response.headers.get("Content-Security-Policy")).toContain("frame-ancestors 'none'");
  expect(response.headers.get("Content-Security-Policy")).toContain("manifest-src 'self'");
  const invalid = await SELF.fetch(`${origin}/api/rooms`, { method: "POST", body: "x".repeat(5000), headers: { "CF-Connecting-IP": crypto.randomUUID() } });
  expect(invalid.status).toBe(400);
});

it("opens a separate big-screen page outside the native app invitation path", async () => {
  const roomID = crypto.randomUUID();
  const response = await SELF.fetch(`${origin}/screen/${roomID}`);
  expect(response.status).toBe(200);
  expect(response.headers.get("Cache-Control")).toBe("no-store");
  expect(await response.text()).toContain("join-title");
  expect((await (await SELF.fetch(`${origin}/.well-known/apple-app-site-association`)).text())).not.toContain('"/screen/*"');
});

it("serves installable Android and Windows assets without caching invitations", async () => {
  const manifestResponse = await SELF.fetch(`${origin}/manifest.webmanifest`);
  expect(manifestResponse.status).toBe(200);
  expect(manifestResponse.headers.get("Cache-Control")).toBe("no-store");
  expect(manifestResponse.headers.get("Content-Type")).toContain("application/manifest+json");
  const manifest = await manifestResponse.json<{ display: string; start_url: string; icons: { src: string; sizes: string }[] }>();
  expect(manifest.display).toBe("standalone");
  expect(manifest.start_url).toBe("/");
  expect(manifest.icons.map(icon => icon.sizes)).toEqual(["192x192", "512x512"]);
  for (const icon of manifest.icons) {
    const response = await SELF.fetch(`${origin}${icon.src}`);
    expect(response.status).toBe(200);
    expect(response.headers.get("Content-Type")).toBe("image/png");
    const bytes = new Uint8Array(await response.arrayBuffer());
    expect(Array.from(bytes.slice(0, 8))).toEqual([137, 80, 78, 71, 13, 10, 26, 10]);
  }
  const script = await SELF.fetch(`${origin}/invite-link.js`);
  expect(script.status).toBe(200);
  expect(await script.text()).toContain("invitationPath");
});

it("rejects absent, incorrect, cross-room and cross-origin credentials", async () => {
  const a = await create(); const b = await create();
  for (const auth of [{}, guestHeaders("x".repeat(43)), guestHeaders(b.token)]) {
    const response = await SELF.fetch(`${origin}/api/rooms/${a.id}/socket`, { headers: { Upgrade: "websocket", ...auth } });
    expect(response.status).toBe(401);
  }
  const cross = await SELF.fetch(`${origin}/api/rooms/${a.id}/socket`, { headers: { Upgrade: "websocket", Origin: "https://unrelated.test", ...hostHeaders(a.hostToken) } });
  expect(cross.status).toBe(403);
});

it("routes two independent microphones and transcript packets only to their host", async () => {
  const invitation = await create();
  const host = await connect(invitation.id, hostHeaders(invitation.hostToken));
  expect(await host.next()).toEqual({ type: "ready" });
  const peers: Mailbox[] = [];
  const guestIDs: string[] = [];
  for (let i = 0; i < 2; i++) {
    const guest = await connect(invitation.id, guestHeaders(invitation.token)); peers.push(guest);
    const open = await host.next<{ type: string; peerID: string }>(); expect(open.type).toBe("peerOpened");
    const connected = await guest.next<{ peerID: string; room: unknown }>(); expect(connected.room).toEqual(invitation.room);
    guestIDs.push(connected.peerID);
    const hello = { hello: { version: 1, roomID: invitation.room.id, identity: { id: connected.peerID, name: `Guest ${i}` } } };
    guest.send({ type: "packet", packet: hello });
    expect(await host.next()).toEqual({ type: "packet", peerID: connected.peerID, packet: hello });
    const ready = { microphoneReady: { _0: crypto.randomUUID() } };
    host.send({ type: "packet", peerID: connected.peerID, packet: ready });
    expect(await guest.next()).toEqual({ type: "packet", packet: ready });
    const audio = { audio: { id: crypto.randomUUID(), streamID: ready.microphoneReady._0, samples: "AAECAw==" } };
    guest.send({ type: "packet", packet: audio });
    expect(await host.next()).toEqual({ type: "packet", peerID: connected.peerID, packet: audio });
  }
  const take = { microphoneTake: {} };
  peers[1].send({ type: "packet", packet: take });
  expect(await host.next()).toEqual({ type: "packet", peerID: guestIDs[1], packet: take });
  for (const peer of peers) peer.socket.close(); host.socket.close();
});

it("cannot promote a guest to host and invalidates invitations when the host leaves", async () => {
  const invitation = await create(); const host = await connect(invitation.id, hostHeaders(invitation.hostToken)); await host.next();
  const guest = await connect(invitation.id, guestHeaders(invitation.token)); await host.next(); await guest.next();
  const rejected = new Promise<void>(resolve => guest.socket.addEventListener("close", () => resolve()));
  guest.send({ type: "packet", packet: { participants: { _0: [] } } });
  await rejected;
  host.socket.close();
  // Wait for the host-close event to finish before asking to use the invitation.
  await new Promise(resolve => setTimeout(resolve, 20));
  const response = await SELF.fetch(`${origin}/api/rooms/${invitation.id}/socket`, { headers: { Upgrade: "websocket", ...guestHeaders(invitation.token) } });
  expect(response.status).toBe(410);
});
