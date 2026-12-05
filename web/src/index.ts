import { DurableObject } from "cloudflare:workers";
import page from "./page.html?raw";
import styles from "./styles.css?raw";
import client from "./client.js?raw";
import audio from "./audio-worklet.js?raw";
import audioQueue from "./audio-send-queue.js?raw";
import invitation from "./invite-link.js?raw";
import icon192 from "./icon-192.png?inline";
import icon512 from "./icon-512.png?inline";

type Identity = { id: string; name: string };
type Descriptor = { id: string; name: string; host: Identity; translationProviderRequired?: boolean; startedAt?: number };
type RoomMeta = { room: Descriptor; hostHash: number[]; guestHash: number[]; expires: number };
type Member = { role: "host" | "guest"; id: string; window: number; messages: number; bytes: number };
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TOKEN = /^[A-Za-z0-9_-]{43}$/;
const headers = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "Permissions-Policy": "microphone=(self), camera=(), geolocation=()",
  "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; worker-src 'self'; manifest-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
};
const manifest = {
  id: "/",
  name: "Family Translator",
  short_name: "Translator",
  description: "Live Hungarian and English captions for a shared family conversation.",
  lang: "en-GB",
  start_url: "/",
  scope: "/",
  display: "standalone",
  background_color: "#102024",
  theme_color: "#102024",
  icons: [
    { src: "/icons/192.png", sizes: "192x192", type: "image/png" },
    { src: "/icons/512.png", sizes: "512x512", type: "image/png" },
  ],
};
function iconBytes(source: string): Uint8Array {
  const encoded = source.slice(source.indexOf(",") + 1);
  return Uint8Array.from(atob(encoded), char => char.charCodeAt(0));
}
const association = { applinks: { details: [{
  appIDs: ["SUR6QUSSV6.uk.co.familytranslator.ios", "SUR6QUSSV6.uk.co.familytranslator.mac"],
  components: [{ "/": "/r/*", comment: "Open conversation invitations in Family Translator." }],
}] } };
const json = (value: unknown, status = 200) => Response.json(value, { status, headers });
const validName = (s: unknown): s is string => typeof s === "string" && s.trim().length > 0 && s.length <= 32 && !/[\x00-\x1f\x7f]/.test(s);
const record = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
function validRoom(value: unknown): value is Descriptor {
  if (!record(value) || !record(value.host)) return false;
  return typeof value.id === "string" && UUID.test(value.id) && validName(value.name)
    && typeof value.host.id === "string" && UUID.test(value.host.id) && validName(value.host.name);
}
function token() {
  return btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32)))).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}
async function digest(value: string) { return Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)))); }
async function matches(value: string, expected: number[]) {
  if (!TOKEN.test(value)) return false;
  return crypto.subtle.timingSafeEqual(new Uint8Array(await digest(value)), new Uint8Array(expected));
}
async function bodyJSON(request: Request): Promise<unknown> {
  if (!request.body) throw new Error("Missing body");
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = []; let length = 0;
  while (true) {
    const { done, value } = await reader.read(); if (done) break;
    length += value.byteLength;
    if (length > 4096) { await reader.cancel(); throw new Error("Body too large"); }
    chunks.push(value);
  }
  const buffer = new Uint8Array(length); let offset = 0;
  for (const part of chunks) { buffer.set(part, offset); offset += part.length; }
  return JSON.parse(new TextDecoder().decode(buffer));
}

export default {
  async fetch(request, env, ctx): Promise<Response> {
    const url = new URL(request.url);
    const origin = request.headers.get("Origin");
    if (origin && origin !== url.origin) return json({ error: "Use the room invitation to join." }, 403);
    if (url.pathname === "/.well-known/apple-app-site-association" && ["GET", "HEAD"].includes(request.method)) {
      return new Response(request.method === "HEAD" ? null : JSON.stringify(association), {
        headers: { "Content-Type": "application/json", "Cache-Control": "public, max-age=300" },
      });
    }
    if (url.pathname === "/health") return json({ ok: true, version: 8 });
    if (url.pathname === "/api/rooms" && request.method === "POST") {
      const allowed = await env.CREATE_LIMIT.limit({ key: request.headers.get("CF-Connecting-IP") ?? "local" });
      if (!allowed.success) return json({ error: "Please wait a minute before creating another invitation." }, 429);
      let data: unknown;
      try { data = await bodyJSON(request); } catch { return json({ error: "Invalid room." }, 400); }
      if (!record(data) || !validRoom(data.room)) return json({ error: "Invalid room." }, 400);
      const id = crypto.randomUUID(); const hostToken = token(); const guestToken = token();
      const expires = Date.now() + 6 * 60 * 60 * 1000;
      await ctx.exports.ConversationRoom.getByName(id).create({ room: data.room, hostHash: await digest(hostToken), guestHash: await digest(guestToken), expires });
      return json({ id, token: guestToken, hostToken, expires }, 201);
    }
    const match = /^\/api\/rooms\/([0-9a-f-]{36})\/socket$/i.exec(url.pathname);
    if (match && UUID.test(match[1])) {
      if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json({ error: "WebSocket required." }, 426);
      return ctx.exports.ConversationRoom.getByName(match[1].toLowerCase()).fetch(request);
    }
    if (request.method !== "GET" && request.method !== "HEAD") return json({ error: "Method not allowed." }, 405);
    if (url.pathname === "/manifest.webmanifest") {
      return new Response(request.method === "HEAD" ? null : JSON.stringify(manifest), {
        headers: { ...headers, "Content-Type": "application/manifest+json; charset=utf-8" },
      });
    }
    const icon = url.pathname === "/icons/192.png" ? icon192 : url.pathname === "/icons/512.png" ? icon512 : null;
    if (icon) return new Response(request.method === "HEAD" ? null : iconBytes(icon), {
      headers: { ...headers, "Content-Type": "image/png" },
    });
    const assets: Record<string, [string, string]> = {
      "/app.js": [client, "text/javascript; charset=utf-8"],
      "/invite-link.js": [invitation, "text/javascript; charset=utf-8"],
      "/styles.css": [styles, "text/css; charset=utf-8"],
      "/audio-worklet.js": [audio, "text/javascript; charset=utf-8"],
      "/audio-send-queue.js": [audioQueue, "text/javascript; charset=utf-8"],
    };
    const asset = assets[url.pathname];
    if (asset) return new Response(request.method === "HEAD" ? null : asset[0], { headers: { ...headers, "Content-Type": asset[1] } });
    if (url.pathname === "/" || /^\/(?:r|screen)\/[0-9a-f-]{36}$/i.test(url.pathname)) {
      return new Response(request.method === "HEAD" ? null : page, { headers: { ...headers, "Content-Type": "text/html; charset=utf-8" } });
    }
    return json({ error: "Not found." }, 404);
  },
} satisfies ExportedHandler<Cloudflare.Env>;

export class ConversationRoom extends DurableObject<Cloudflare.Env> {
  private meta?: RoomMeta;

  constructor(ctx: DurableObjectState, env: Cloudflare.Env) {
    super(ctx, env);
    ctx.blockConcurrencyWhile(async () => { this.meta = await ctx.storage.get<RoomMeta>("room"); });
  }

  async create(meta: RoomMeta) {
    if (this.meta) throw new Error("Room already exists");
    await this.ctx.storage.put("room", meta);
    await this.ctx.storage.setAlarm(meta.expires);
    this.meta = meta;
  }

  async fetch(request: Request): Promise<Response> {
    const meta = this.meta;
    if (!meta || meta.expires <= Date.now()) return json({ error: "This invitation has ended. Ask the host for a new one." }, 410);
    const bearer = request.headers.get("Authorization")?.replace(/^Bearer /, "") ?? "";
    const protocols = (request.headers.get("Sec-WebSocket-Protocol") ?? "").split(",").map(s => s.trim());
    const guestToken = protocols.find(s => s.startsWith("invite."))?.slice(7) ?? "";
    const isHost = await matches(bearer, meta.hostHash);
    if (!isHost && !(await matches(guestToken, meta.guestHash))) return json({ error: "Invalid invitation." }, 401);
    if (this.meta !== meta || meta.expires <= Date.now()) return json({ error: "This invitation has ended." }, 410);
    if (isHost && this.ctx.getWebSockets("host").length) return json({ error: "The host is already connected." }, 409);
    if (!isHost && !this.ctx.getWebSockets("host").length) return json({ error: "The host is not connected." }, 409);
    if (!isHost && this.ctx.getWebSockets("guest").length >= 7) return json({ error: "This room is full." }, 409);
    const pair = new WebSocketPair(); const [clientSocket, server] = Object.values(pair);
    const id = crypto.randomUUID(); const role = isHost ? "host" : "guest";
    this.ctx.acceptWebSocket(server, [role, id]);
    server.serializeAttachment({ role, id, window: Date.now(), messages: 0, bytes: 0 } satisfies Member);
    if (isHost) server.send(JSON.stringify({ type: "ready" }));
    else {
      this.sendHost({ type: "peerOpened", peerID: id });
      server.send(JSON.stringify({ type: "connected", peerID: id, room: meta.room }));
    }
    const responseHeaders = protocols.includes("family-translator-v1") ? { "Sec-WebSocket-Protocol": "family-translator-v1" } : undefined;
    return new Response(null, { status: 101, webSocket: clientSocket, headers: responseHeaders });
  }

  webSocketMessage(ws: WebSocket, message: string | ArrayBuffer) {
    const member: Member | null = ws.deserializeAttachment();
    if (!member || !this.meta || this.meta.expires <= Date.now() || typeof message !== "string") { ws.close(1008, "Room unavailable"); return; }
    const maximum = member.role === "host" ? 2_097_152 : 100_000;
    const bytes = new TextEncoder().encode(message).byteLength;
    if (bytes > maximum) { ws.close(1009, "Message too large"); return; }
    if (Date.now() - member.window > 1000) { member.window = Date.now(); member.messages = 0; member.bytes = 0; }
    member.messages++; member.bytes += bytes;
    // A host can fan out a recent-history snapshot to seven readers at once.
    if (member.messages > (member.role === "host" ? 2000 : 50) || member.bytes > (member.role === "host" ? 33_554_432 : 262_144)) {
      ws.close(1008, "Connection too busy"); return;
    }
    ws.serializeAttachment(member);
    let data: unknown;
    try { data = JSON.parse(message); } catch { ws.close(1008, "Invalid message"); return; }
    if (!record(data)) { ws.close(1008, "Invalid message"); return; }
    if (member.role === "host") {
      if (typeof data.peerID !== "string" || !UUID.test(data.peerID)) { ws.close(1008, "Invalid peer"); return; }
      const peer = this.ctx.getWebSockets(data.peerID.toLowerCase()).find(s => s !== ws);
      if (data.type === "disconnect") peer?.close(1000, "The host closed this connection.");
      else if (data.type === "packet" && record(data.packet)) peer?.send(JSON.stringify({ type: "packet", packet: data.packet }));
      else ws.close(1008, "Invalid message");
      return;
    }
    if (data.type !== "packet" || !record(data.packet)) { ws.close(1008, "Invalid message"); return; }
    const packet = data.packet; const keys = Object.keys(packet);
    if (keys.length !== 1 || !["hello", "audio", "microphoneRequest", "microphoneTake", "translationOffer", "translationMicrophoneState", "translationCaption", "translationAudioAcknowledged"].includes(keys[0])) { ws.close(1008, "Invalid message"); return; }
    if (keys[0] === "hello") {
      const hello = packet.hello;
      if (!record(hello) || !record(hello.identity) || hello.version !== 1
        || String(hello.roomID).toLowerCase() !== this.meta.room.id.toLowerCase()
        || String(hello.identity.id).toLowerCase() !== member.id || !validName(hello.identity.name)) { ws.close(1008, "Invalid identity"); return; }
    }
    this.sendHost({ type: "packet", peerID: member.id, packet });
  }

  async webSocketClose(ws: WebSocket, code: number) {
    const member: Member | null = ws.deserializeAttachment();
    try { ws.close([1004, 1005, 1006, 1015].includes(code) ? 1000 : code); } catch { /* already closed */ }
    if (member?.role === "host") await this.end();
    else if (member) this.sendHost({ type: "peerClosed", peerID: member.id });
  }

  async webSocketError(ws: WebSocket) { await this.webSocketClose(ws, 1011); }
  async alarm() { await this.end(); }

  private sendHost(value: unknown) {
    for (const host of this.ctx.getWebSockets("host")) {
      try { host.send(JSON.stringify(value)); } catch { /* closing socket */ }
    }
  }

  private async end() {
    // Transcripts and audio are never written to storage. Delete even the room's
    // token hashes and title as soon as the host leaves or the invitation expires.
    this.meta = undefined;
    await this.ctx.storage.deleteAll();
    for (const socket of this.ctx.getWebSockets()) {
      try { socket.close(1000, "The host ended this invitation."); } catch { /* already closed */ }
    }
  }
}
