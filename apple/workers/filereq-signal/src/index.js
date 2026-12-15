// Enter Space file-request P2P signaling relay.
//
// One Durable Object room per file request. The Enter Space app connects as
// role=host; each sender's browser connects as role=sender. The room relays
// small JSON messages (WebRTC SDP offers/answers + ICE candidates) between
// them — file bytes flow directly peer-to-peer over the WebRTC DataChannel
// and NEVER pass through this worker.
//
//   wss://<worker-host>/r/<requestId>?role=host
//   wss://<worker-host>/r/<requestId>?role=sender&session=<uuid>
//
// Sender→host messages get a `from` field stamped with the sender's session.
// Host→sender messages must carry `to: <session>`. Room ids are unguessable
// (UUIDs minted by the app); rooms hold no persistent state and evaporate
// when their sockets close.

const MAX_MSG_BYTES = 256 * 1024; // SDP + candidates are a few KB; hard cap.

export class SignalRoom {
  constructor(state) {
    this.state = state;
  }

  async fetch(request) {
    if (request.headers.get("Upgrade") !== "websocket") {
      return new Response("expected websocket", { status: 426 });
    }
    const url = new URL(request.url);
    const role = url.searchParams.get("role");
    if (role !== "host" && role !== "sender") {
      return new Response("bad role", { status: 400 });
    }
    const session = role === "sender"
      ? (url.searchParams.get("session") || crypto.randomUUID())
      : "host";
    // Sockets are tagged with their session and the host is found by the
    // "host" tag, so a sender claiming session=host would receive every
    // other sender's offers and candidates. Refuse it.
    if (role === "sender" && session === "host") {
      return new Response("bad session", { status: 400 });
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    server.serializeAttachment({ role, session });
    // Hibernation API: the DO can be evicted while sockets stay connected.
    this.state.acceptWebSocket(server, [role, session]);

    if (role === "host") {
      // A reconnecting app replaces any stale host socket.
      for (const ws of this.state.getWebSockets("host")) {
        if (ws !== server) {
          try { ws.close(1000, "replaced"); } catch {}
        }
      }
    } else {
      // Tell the host someone is waiting (it may have missed the offer).
      this.broadcastToHost({ type: "peer-joined", from: session });
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  webSocketMessage(ws, message) {
    if (typeof message !== "string" || message.length > MAX_MSG_BYTES) return;
    let msg;
    try { msg = JSON.parse(message); } catch { return; }
    if (typeof msg !== "object" || msg === null) return;
    const att = ws.deserializeAttachment() || {};

    if (att.role === "sender") {
      msg.from = att.session;
      this.broadcastToHost(msg);
    } else if (att.role === "host") {
      const to = msg.to;
      if (typeof to !== "string" || to === "host") return;
      delete msg.to;
      for (const peer of this.state.getWebSockets(to)) {
        try { peer.send(JSON.stringify(msg)); } catch {}
      }
    }
  }

  webSocketClose(ws) {
    let att = {};
    try { att = ws.deserializeAttachment() || {}; } catch {}
    if (att.role === "sender") {
      this.broadcastToHost({ type: "peer-gone", from: att.session });
    }
  }

  webSocketError(ws) {
    this.webSocketClose(ws);
  }

  broadcastToHost(msg) {
    const text = JSON.stringify(msg);
    for (const host of this.state.getWebSockets("host")) {
      try { host.send(text); } catch {}
    }
  }
}

const CORS = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "GET, OPTIONS",
  "access-control-allow-headers": "content-type",
};

// STUN is free and handles hole-punching for most NATs. TURN relays the
// bytes when hole-punching can't work (symmetric NAT / CGNAT) — it costs
// money, so it's only included when the operator has configured a TURN key.
const STUN_SERVERS = [
  { urls: "stun:stun.cloudflare.com:3478" },
  { urls: "stun:stun.l.google.com:19302" },
];

async function iceServers(env) {
  const servers = [...STUN_SERVERS];
  // Cloudflare Realtime TURN: mint short-lived credentials per request.
  // Set with: wrangler secret put TURN_KEY_ID / TURN_API_TOKEN
  if (env.TURN_KEY_ID && env.TURN_API_TOKEN) {
    try {
      const resp = await fetch(
        `https://rtc.live.cloudflare.com/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate-ice-servers`,
        {
          method: "POST",
          headers: {
            authorization: `Bearer ${env.TURN_API_TOKEN}`,
            "content-type": "application/json",
          },
          body: JSON.stringify({ ttl: 86400 }),
        }
      );
      if (resp.ok) {
        const data = await resp.json();
        if (Array.isArray(data.iceServers)) servers.push(...data.iceServers);
        else if (data.iceServers) servers.push(data.iceServers);
      }
    } catch (e) {
      // Fall through to STUN-only — a relay outage shouldn't break same-LAN
      // and simple-NAT transfers.
    }
  }
  return servers;
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/") {
      return new Response("Enter Space file-request signaling relay\n", {
        status: 200,
        headers: { "content-type": "text/plain" },
      });
    }
    if (url.pathname === "/ice") {
      if (request.method === "OPTIONS") return new Response(null, { headers: CORS });
      const servers = await iceServers(env);
      return new Response(JSON.stringify({ iceServers: servers }), {
        headers: { "content-type": "application/json", ...CORS },
      });
    }
    const m = url.pathname.match(/^\/r\/([A-Za-z0-9_-]{8,64})$/);
    if (!m) return new Response("not found", { status: 404 });
    const id = env.ROOMS.idFromName(m[1]);
    return env.ROOMS.get(id).fetch(request);
  },
};
