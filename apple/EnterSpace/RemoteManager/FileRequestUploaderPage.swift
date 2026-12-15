//
//  FileRequestUploaderPage.swift
//  Enter Space
//
//  Single source of truth for the file-request uploader page. Two variants
//  come from the SAME template so they can never drift:
//    • hosted  — payload arrives in location.hash (deployed to
//      https://wemiller.com/apps/enter-space/send/); regenerated into
//      docs/file-request-uploader/index.html by Scripts/export-uploader-page.swift
//    • inline  — payload baked in (the "Save Upload Page" export)
//
//  Security posture: requester-provided text (title/from/message) is
//  sanitized app-side (FileRequestService.sanitizeDisplayText) AND rendered
//  exclusively via textContent here — no innerHTML path exists for payload
//  data, so markup in a tampered fragment renders as inert text. A small
//  client-side profanity mask backstops hand-edited fragments.
//

import Foundation

enum FileRequestUploaderPage {

    /// Build the page. Pass "null" to read the payload from location.hash
    /// (hosted variant); pass a JSON object literal to inline it.
    static func html(inlinePayloadJSON: String) -> String {
        template.replacingOccurrences(of: "__INLINE_PAYLOAD__", with: inlinePayloadJSON)
    }

    private static let template = #"""
<!doctype html>
<!--
  Enter Space — File Request uploader.
  Hosted variant lives at https://wemiller.com/apps/enter-space/send/
  (see docs/file-request-uploader/ in the Enter Space repo). The upload
  permission (an expiring, upload-only, folder-locked S3 presigned POST
  policy) travels in the link's #fragment — fragments never reach the web
  server, so the host learns nothing about the grant.
-->
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Send files</title>
<style>
  :root {
    color-scheme: light dark;
    --accent: #4a9eff; --ok: #34c759; --err: #ff3b30;
    --card: color-mix(in srgb, CanvasText 5%, Canvas);
    --line: color-mix(in srgb, CanvasText 12%, transparent);
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif;
  }
  * { box-sizing: border-box; }
  body { margin: 0; min-height: 100vh; display: grid; place-items: center;
         background: Canvas; color: CanvasText;
         background-image: radial-gradient(1200px 600px at 20% -10%, color-mix(in srgb, var(--accent) 14%, transparent), transparent),
                           radial-gradient(900px 500px at 110% 110%, color-mix(in srgb, var(--accent) 9%, transparent), transparent); }
  main { width: min(560px, 94vw); padding: 24px 0 48px; }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: 20px;
          padding: 28px; box-shadow: 0 12px 40px color-mix(in srgb, CanvasText 8%, transparent); }
  .who { display: flex; align-items: center; gap: 12px; margin-bottom: 14px; }
  .avatar { width: 44px; height: 44px; border-radius: 50%; display: grid; place-items: center;
            background: linear-gradient(135deg, var(--accent), #7a5fff); color: white;
            font-weight: 700; font-size: 1.1rem; flex: none; }
  .who small { display: block; opacity: .6; font-size: .78rem; }
  .who strong { font-size: 1.05rem; }
  h1 { font-size: 1.4rem; margin: 6px 0 2px; }
  #message { margin: 10px 0 0; padding: 12px 14px; border-left: 3px solid var(--accent);
             background: color-mix(in srgb, var(--accent) 7%, transparent);
             border-radius: 0 10px 10px 0; font-size: .95rem; white-space: pre-wrap; overflow-wrap: anywhere; }
  #drop { margin-top: 20px; border: 2px dashed color-mix(in srgb, CanvasText 28%, transparent);
          border-radius: 16px; padding: 46px 20px; text-align: center; cursor: pointer;
          transition: border-color .15s, background .15s; }
  #drop.over { border-color: var(--accent); background: color-mix(in srgb, var(--accent) 6%, transparent); }
  #drop .big { font-size: 2rem; }
  #drop p { margin: 8px 0 0; opacity: .65; font-size: .9rem; }
  #overall { margin-top: 18px; display: none; }
  #overall .track, li .track { height: 6px; border-radius: 3px; background: var(--line); overflow: hidden; }
  #overall .fill, li .fill { height: 100%; width: 0%; background: var(--accent); border-radius: 3px; transition: width .2s; }
  #overall .label { display: flex; justify-content: space-between; font-size: .8rem; opacity: .7; margin-bottom: 6px; }
  ul { list-style: none; padding: 0; margin: 14px 0 0; }
  li { padding: 10px 2px; border-bottom: 1px solid var(--line); font-size: .9rem; }
  li .row { display: flex; justify-content: space-between; gap: 12px; margin-bottom: 6px; }
  li .name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  li .st { flex: none; opacity: .75; }
  li.done .fill { background: var(--ok); }
  li.fail .fill { background: var(--err); }
  li.done .st { color: var(--ok); } li.fail .st { color: var(--err); }
  #alldone { display: none; margin-top: 18px; text-align: center; padding: 16px;
             border-radius: 12px; background: color-mix(in srgb, var(--ok) 10%, transparent);
             color: var(--ok); font-weight: 600; }
  .exp { text-align: center; opacity: .5; font-size: .78rem; margin-top: 18px; }
  .powered { text-align: center; opacity: .4; font-size: .72rem; margin-top: 14px; }
  .powered a { color: inherit; }
  #invalid { text-align: center; padding: 40px 20px; }
</style>
<main>
  <div class="card">
    <div id="invalid" hidden>
      <h1>Invalid link</h1>
      <p>This file-request link is malformed, incomplete, or from an old version.</p>
    </div>
    <div id="app" hidden>
      <div class="who">
        <div class="avatar" id="avatar">?</div>
        <div>
          <small>File request from</small>
          <strong id="from">Someone</strong>
        </div>
      </div>
      <h1 id="title">Send files</h1>
      <div id="message" hidden></div>
      <div id="drop">
        <div class="big">&#128228;</div>
        <p><b>Drop files or folders here</b><br>or click to choose files</p>
      </div>
      <input id="pick" type="file" multiple hidden>
      <div id="overall">
        <div class="label"><span id="ocount"></span><span id="opct"></span></div>
        <div class="track"><div class="fill" id="ofill"></div></div>
      </div>
      <ul id="list"></ul>
      <div id="alldone">All files received &#10003; You can close this page.</div>
      <p class="exp">Files go directly to the requester's private storage — nothing is shared back to you.<br>
        Link expires <span id="expires"></span> &middot; Max file size <span id="max"></span></p>
    </div>
  </div>
  <p class="powered">Powered by <a href="https://wemiller.com/apps/enter-space/" rel="noopener">Enter Space</a></p>
</main>
<script>
"use strict";
const INLINE = __INLINE_PAYLOAD__;

function decodePayload() {
  if (INLINE) return INLINE;
  try {
    const raw = location.hash.slice(1).replaceAll("-", "+").replaceAll("_", "/");
    // atob yields a Latin-1 byte string — decode as UTF-8 explicitly or any
    // non-ASCII in names/messages arrives mojibake'd.
    const bytes = Uint8Array.from(atob(raw), c => c.charCodeAt(0));
    return JSON.parse(new TextDecoder("utf-8").decode(bytes));
  } catch (e) { return null; }
}

// Courtesy profanity mask — backstops the app-side filter for hand-edited
// fragments. Rendering is textContent-only, so this is cosmetic, not security.
const VULGAR = ["fuck","shit","bitch","cunt","asshole","dick","pussy","bastard","slut","whore","fag","faggot","nigger","nigga","cock","twat","wanker","prick"];
function maskText(s) {
  return String(s || "").split(/\s+/).map(w => {
    const n = w.toLowerCase().replace(/0/g,"o").replace(/1/g,"i").replace(/3/g,"e").replace(/4/g,"a").replace(/[5$]/g,"s").replace(/@/g,"a").replace(/[^a-z]/g,"");
    return VULGAR.includes(n) ? "•".repeat(Math.max(3, w.length)) : w;
  }).join(" ");
}

// --- Minimal STORE-method (no compression) ZIP writer ---
// Used for "put-zip" mode: each batch is bundled into ONE zip and uploaded
// via a presigned PUT (universally supported by S3 backends, unlike POST
// Object). The requester's app unzips it into place on receipt.
const CRC_TABLE = (() => { const t = new Uint32Array(256); for (let n=0;n<256;n++){let c=n;for(let k=0;k<8;k++)c=(c&1)?(0xEDB88320^(c>>>1)):(c>>>1);t[n]=c>>>0;} return t; })();
function crc32(u8){let c=0xFFFFFFFF;for(let i=0;i<u8.length;i++)c=CRC_TABLE[(c^u8[i])&0xFF]^(c>>>8);return (c^0xFFFFFFFF)>>>0;}
function dosDateTime(d){const t=((d.getHours()&31)<<11)|((d.getMinutes()&63)<<5)|((d.getSeconds()>>1)&31);const dt=(((d.getFullYear()-1980)&127)<<9)|(((d.getMonth()+1)&15)<<5)|(d.getDate()&31);return {t,dt};}
async function buildStoreZip(items, onProgress){
  const enc=new TextEncoder(), parts=[], central=[]; let offset=0, done=0;
  const {t:mt,dt:md}=dosDateTime(new Date());
  for(const {file,rel} of items){
    const nameBytes=enc.encode(rel.replace(/\\/g,"/"));
    const data=new Uint8Array(await file.arrayBuffer());
    const crc=crc32(data);
    const lh=new DataView(new ArrayBuffer(30));
    lh.setUint32(0,0x04034b50,true); lh.setUint16(4,20,true); lh.setUint16(6,0x0800,true); lh.setUint16(8,0,true);
    lh.setUint16(10,mt,true); lh.setUint16(12,md,true); lh.setUint32(14,crc,true);
    lh.setUint32(18,data.length,true); lh.setUint32(22,data.length,true);
    lh.setUint16(26,nameBytes.length,true); lh.setUint16(28,0,true);
    parts.push(new Uint8Array(lh.buffer), nameBytes, data);
    central.push({nameBytes,crc,size:data.length,off:offset,mt,md});
    offset += 30 + nameBytes.length + data.length;
    done++; if(onProgress) onProgress(done/items.length*0.5);
  }
  const cdParts=[]; let cdSize=0;
  for(const c of central){
    const ch=new DataView(new ArrayBuffer(46));
    ch.setUint32(0,0x02014b50,true); ch.setUint16(4,20,true); ch.setUint16(6,20,true); ch.setUint16(8,0x0800,true);
    ch.setUint16(10,0,true); ch.setUint16(12,c.mt,true); ch.setUint16(14,c.md,true);
    ch.setUint32(16,c.crc,true); ch.setUint32(20,c.size,true); ch.setUint32(24,c.size,true);
    ch.setUint16(28,c.nameBytes.length,true); ch.setUint32(42,c.off,true);
    cdParts.push(new Uint8Array(ch.buffer), c.nameBytes); cdSize += 46 + c.nameBytes.length;
  }
  const eocd=new DataView(new ArrayBuffer(22));
  eocd.setUint32(0,0x06054b50,true); eocd.setUint16(8,central.length,true); eocd.setUint16(10,central.length,true);
  eocd.setUint32(12,cdSize,true); eocd.setUint32(16,offset,true);
  return new Blob([...parts, ...cdParts, new Uint8Array(eocd.buffer)], {type:"application/zip"});
}

const REQ = decodePayload();
const isPutZip = REQ && REQ.v === 1 && REQ.mode === "put-zip" && Array.isArray(REQ.uploadURLs);
const isP2P = REQ && REQ.v === 1 && REQ.mode === "p2p" && typeof REQ.signal === "string" && REQ.signal.startsWith("wss://");
const isPost = REQ && REQ.v === 1 && REQ.url && Array.isArray(REQ.fields);
if (!isPutZip && !isP2P && !isPost) {
  document.getElementById("invalid").hidden = false;
} else {
  document.getElementById("app").hidden = false;
  const fromName = maskText(REQ.from) || "Someone";
  document.getElementById("from").textContent = fromName;           // textContent: injection-inert
  document.getElementById("avatar").textContent = fromName.trim().charAt(0).toUpperCase() || "?";
  document.getElementById("title").textContent = maskText(REQ.title) || "Send files";
  const msg = maskText(REQ.message);
  if (msg) { const el = document.getElementById("message"); el.hidden = false; el.textContent = msg; }
  document.getElementById("expires").textContent = new Date(REQ.expires * 1000).toLocaleString();
  document.getElementById("max").textContent = (REQ.maxBytes / 1073741824).toFixed(1) + " GB";

  const drop = document.getElementById("drop"), pick = document.getElementById("pick"), list = document.getElementById("list");
  const overall = document.getElementById("overall"), ofill = document.getElementById("ofill");
  const ocount = document.getElementById("ocount"), opct = document.getElementById("opct");
  const alldone = document.getElementById("alldone");

  drop.onclick = () => pick.click();
  drop.ondragover = e => { e.preventDefault(); drop.classList.add("over"); };
  drop.ondragleave = () => drop.classList.remove("over");
  drop.ondrop = e => {
    e.preventDefault(); drop.classList.remove("over");
    collectDropped(e.dataTransfer).then(startBatch);
  };
  pick.onchange = () => startBatch([...pick.files].map(f => ({ file: f, rel: f.name })));

  // Folder support: traverse directory entries recursively, preserving
  // relative paths so folder structure survives into the request folder.
  async function collectDropped(dt) {
    const out = [];
    const entries = [...dt.items].map(i => i.webkitGetAsEntry && i.webkitGetAsEntry()).filter(Boolean);
    if (!entries.length) return [...dt.files].map(f => ({ file: f, rel: f.name }));
    async function walk(entry, prefix) {
      if (entry.isFile) {
        const file = await new Promise((res, rej) => entry.file(res, rej));
        out.push({ file, rel: prefix + file.name });
      } else if (entry.isDirectory) {
        const reader = entry.createReader();
        for (;;) {
          const batch = await new Promise((res, rej) => reader.readEntries(res, rej));
          if (!batch.length) break;
          for (const child of batch) await walk(child, prefix + entry.name + "/");
        }
      }
    }
    for (const entry of entries) await walk(entry, "");
    return out;
  }

  const batch = { total: 0, sent: 0, failed: 0, bytesTotal: 0, bytesSent: new Map(), names: [] };
  let putURLs = isPutZip ? REQ.uploadURLs.slice() : [];

  function startBatch(items) {
    if (Date.now() / 1000 > REQ.expires) { alert("This request link has expired."); return; }
    if (!items.length) return;
    alldone.style.display = "none";
    if (isP2P) { uploadP2PBatch(items); }
    else if (isPutZip) { uploadZipBatch(items); }
    else { for (const item of items) upload(item); }
  }

  // put-zip: bundle the whole drop into one store-zip and PUT it. Each drop
  // consumes one presigned URL; the app recognizes the zip and unpacks it.
  async function uploadZipBatch(items) {
    const totalBytes = items.reduce((s, i) => s + i.file.size, 0);
    if (totalBytes > REQ.maxBytes) { alert("This batch is larger than the " + (REQ.maxBytes/1073741824).toFixed(1) + " GB limit. Send fewer files at a time."); return; }
    if (!putURLs.length) { alert("This request has reached its upload limit. Ask for a new link."); return; }
    const putURL = putURLs.shift();

    const li = document.createElement("li");
    li.innerHTML = '<div class="row"><span class="name"></span><span class="st">packaging…</span></div><div class="track"><div class="fill"></div></div>';
    li.querySelector(".name").textContent = items.length + " file" + (items.length === 1 ? "" : "s");
    list.appendChild(li);
    const st = li.querySelector(".st"), fill = li.querySelector(".fill");
    overall.style.display = "block"; ocount.textContent = "Preparing…"; opct.textContent = "";

    let zipBlob;
    try {
      zipBlob = await buildStoreZip(items, p => { fill.style.width = (p*100) + "%"; });
    } catch (e) { st.textContent = "couldn't package"; li.className = "fail"; return; }

    st.textContent = "0%";
    const xhr = new XMLHttpRequest();
    xhr.open("PUT", putURL);
    xhr.setRequestHeader("Content-Type", "application/zip");
    xhr.upload.onprogress = e => {
      if (!e.lengthComputable) return;
      const pct = Math.round(e.loaded / e.total * 100);
      st.textContent = pct + "%"; fill.style.width = pct + "%";
      opct.textContent = pct + "%"; ocount.textContent = "Uploading " + items.length + " file" + (items.length === 1 ? "" : "s");
    };
    xhr.onload = () => {
      const ok = xhr.status >= 200 && xhr.status < 300;
      fill.style.width = "100%";
      if (ok) { st.textContent = "sent ✓"; li.className = "done"; alldone.style.display = "block"; opct.textContent = "100%"; }
      else { st.textContent = "failed (" + xhr.status + ")"; li.className = "fail"; putURLs.unshift(putURL); }
    };
    xhr.onerror = () => { st.textContent = "failed — network/CORS"; li.className = "fail"; putURLs.unshift(putURL); };
    xhr.send(zipBlob);
  }

  // p2p: stream the batch straight to the requester's Enter Space app over a
  // WebRTC DataChannel. Signaling rides a tiny relay (REQ.signal); file bytes
  // go peer-to-peer (DTLS-encrypted) and never touch any server. Requires the
  // requester's app to be open.
  const P2P_CHUNK = 65536;          // 64 KiB per DataChannel message
  const P2P_HIGH_WATER = 4194304;   // pause sending above 4 MiB buffered
  const P2P_LOW_WATER = 1048576;    // resume below 1 MiB
  async function uploadP2PBatch(items) {
    const totalBytes = items.reduce((s, i) => s + i.file.size, 0);
    if (totalBytes > REQ.maxBytes) { alert("This batch is larger than the " + (REQ.maxBytes/1073741824).toFixed(1) + " GB limit. Send fewer files at a time."); return; }

    const li = document.createElement("li");
    li.innerHTML = '<div class="row"><span class="name"></span><span class="st">connecting…</span></div><div class="track"><div class="fill"></div></div>';
    li.querySelector(".name").textContent = items.length + " file" + (items.length === 1 ? "" : "s");
    list.appendChild(li);
    const st = li.querySelector(".st"), fill = li.querySelector(".fill");
    overall.style.display = "block"; ocount.textContent = "Connecting…"; opct.textContent = "";

    const session = crypto.randomUUID();
    // Fetch ICE servers (STUN + TURN when the relay has TURN configured) so
    // senders behind CGNAT / symmetric NAT can still connect via relay.
    let iceServers = [
      { urls: "stun:stun.cloudflare.com:3478" },
      { urls: "stun:stun.l.google.com:19302" }
    ];
    try {
      const iceURL = REQ.signal.replace(/^wss:/, "https:").replace(/\/r\/.*$/, "/ice");
      const resp = await fetch(iceURL);
      if (resp.ok) { const j = await resp.json(); if (Array.isArray(j.iceServers) && j.iceServers.length) iceServers = j.iceServers; }
    } catch (e) {}
    const ws = new WebSocket(REQ.signal + "?role=sender&session=" + session);
    const pc = new RTCPeerConnection({ iceServers });
    const dc = pc.createDataChannel("files", { ordered: true });
    dc.binaryType = "arraybuffer";
    dc.bufferedAmountLowThreshold = P2P_LOW_WATER;

    let finished = false;
    const fail = (why) => {
      if (finished) return; finished = true;
      st.textContent = why; li.className = "fail"; ocount.textContent = "";
      try { ws.close(); } catch (e) {}
      try { pc.close(); } catch (e) {}
    };

    pc.onicecandidate = e => {
      if (e.candidate && ws.readyState === 1) ws.send(JSON.stringify({ type: "ice", candidate: e.candidate }));
    };

    // The requester's app may not be listening yet — repeat the offer until
    // an answer arrives so a late-joining host still picks it up.
    let offerTimer = null, answered = false;
    ws.onopen = async () => {
      const offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      const sendOffer = () => {
        if (!answered && ws.readyState === 1) ws.send(JSON.stringify({ type: "offer", sdp: pc.localDescription.sdp }));
      };
      sendOffer();
      offerTimer = setInterval(sendOffer, 4000);
      setTimeout(() => { if (!answered) fail("requester's app isn't reachable — ask them to open Enter Space, then retry"); }, 45000);
    };
    ws.onmessage = async e => {
      let msg; try { msg = JSON.parse(e.data); } catch (err) { return; }
      if (msg.type === "answer" && !answered) {
        answered = true;
        if (offerTimer) clearInterval(offerTimer);
        await pc.setRemoteDescription({ type: "answer", sdp: msg.sdp });
      } else if (msg.type === "ice" && msg.candidate) {
        try { await pc.addIceCandidate(msg.candidate); } catch (err) {}
      }
    };
    ws.onerror = () => { if (!answered) fail("couldn't reach the connection relay"); };

    const waitForDrain = () => new Promise(resolve => {
      if (dc.bufferedAmount <= P2P_HIGH_WATER) return resolve();
      const h = () => { dc.removeEventListener("bufferedamountlow", h); resolve(); };
      dc.addEventListener("bufferedamountlow", h);
    });

    dc.onerror = () => fail("connection lost");
    dc.onclose = () => { if (!finished) fail("connection closed"); };
    dc.onopen = async () => {
      try {
        dc.send(JSON.stringify({ t: "hello", totalBytes: totalBytes,
          files: items.map(i => ({ path: i.rel, size: i.file.size })) }));
        const go = await new Promise((resolve, reject) => {
          dc.onmessage = m => { try { resolve(JSON.parse(m.data)); } catch (err) { reject(err); } };
          setTimeout(() => reject(new Error("timeout")), 20000);
        });
        if (!go || go.t !== "go") { fail(go && go.reason ? maskText(go.reason) : "request refused"); return; }

        // From here the app replies only at the very end.
        const doneReply = new Promise((resolve) => {
          dc.onmessage = m => { try { const r = JSON.parse(m.data); if (r.t === "received") resolve(r); } catch (err) {} };
        });

        let sentBytes = 0;
        for (const item of items) {
          dc.send(JSON.stringify({ t: "f", path: item.rel, size: item.file.size }));
          const reader = item.file.stream().getReader();
          for (;;) {
            const { done, value } = await reader.read();
            if (done) break;
            for (let o = 0; o < value.length; o += P2P_CHUNK) {
              await waitForDrain();
              if (finished) return;
              dc.send(value.subarray(o, Math.min(o + P2P_CHUNK, value.length)));
              sentBytes += Math.min(P2P_CHUNK, value.length - o);
              const pct = Math.round(sentBytes / Math.max(1, totalBytes) * 100);
              st.textContent = pct + "%"; fill.style.width = pct + "%";
              opct.textContent = pct + "%";
              ocount.textContent = "Sending " + items.length + " file" + (items.length === 1 ? "" : "s") + " directly";
            }
          }
          dc.send(JSON.stringify({ t: "fe" }));
        }
        dc.send(JSON.stringify({ t: "done" }));
        st.textContent = "finishing…";
        const reply = await Promise.race([doneReply, new Promise(r => setTimeout(() => r(null), 120000))]);
        if (reply) {
          finished = true;
          st.textContent = "sent ✓"; li.className = "done"; fill.style.width = "100%";
          alldone.style.display = "block"; opct.textContent = "100%";
        } else {
          fail("the requester's app didn't confirm receipt");
        }
        try { dc.close(); pc.close(); ws.close(); } catch (err) {}
      } catch (err) { fail("transfer failed"); }
    };
  }

  function refreshOverall() {
    overall.style.display = "block";
    let sentBytes = 0;
    for (const v of batch.bytesSent.values()) sentBytes += v;
    const pct = batch.bytesTotal ? Math.min(100, Math.round(sentBytes / batch.bytesTotal * 100)) : 0;
    ofill.style.width = pct + "%";
    opct.textContent = pct + "%";
    ocount.textContent = (batch.sent + batch.failed) + " of " + batch.total + " files";
    if (batch.total > 0 && batch.sent + batch.failed === batch.total) {
      if (batch.failed === 0) { alldone.style.display = "block"; }
      sendCompletionMarker();
    }
  }

  // After the whole batch lands, upload a tiny marker file the requester's
  // Enter Space app watches for — that's what triggers their "files
  // received" notification. Uses the same upload-only grant.
  let markerSent = false;
  function sendCompletionMarker() {
    if (markerSent || !REQ.marker || batch.sent === 0) return;
    markerSent = true;
    const body = JSON.stringify({ from: fromName, files: batch.names, failed: batch.failed, at: Math.floor(Date.now() / 1000) });
    const form = new FormData();
    const markerName = REQ.marker + Math.floor(Date.now() / 1000) + ".json";
    for (const f of REQ.fields) form.append(f.n, f.n === "key" ? f.v.replace("${filename}", markerName) : f.v);
    form.append("file", new Blob([body], { type: "application/json" }), markerName);
    fetch(REQ.url, { method: "POST", body: form }).catch(() => {});
  }

  function upload(item) {
    const { file, rel } = item;
    batch.total++; batch.bytesTotal += file.size;
    const li = document.createElement("li");
    li.innerHTML = '<div class="row"><span class="name"></span><span class="st">0%</span></div><div class="track"><div class="fill"></div></div>';
    li.querySelector(".name").textContent = rel;
    list.appendChild(li);
    const st = li.querySelector(".st"), fill = li.querySelector(".fill");

    if (file.size > REQ.maxBytes) {
      st.textContent = "too large"; li.className = "fail"; fill.style.width = "100%";
      batch.failed++; refreshOverall(); return;
    }

    const form = new FormData();
    for (const f of REQ.fields) form.append(f.n, f.n === "key" ? f.v.replace("${filename}", rel) : f.v);
    form.append("file", file);

    const xhr = new XMLHttpRequest();
    xhr.open("POST", REQ.url);
    xhr.upload.onprogress = e => {
      if (!e.lengthComputable) return;
      batch.bytesSent.set(rel, e.loaded);
      st.textContent = Math.round(e.loaded / e.total * 100) + "%";
      fill.style.width = (e.loaded / e.total * 100) + "%";
      refreshOverall();
    };
    xhr.onload = () => {
      const ok = xhr.status >= 200 && xhr.status < 300;
      batch.bytesSent.set(rel, file.size);
      if (ok) { batch.sent++; batch.names.push(rel); st.textContent = "sent ✓"; li.className = "done"; }
      else { batch.failed++; st.textContent = "failed (" + xhr.status + ")"; li.className = "fail"; }
      fill.style.width = "100%";
      refreshOverall();
    };
    xhr.onerror = () => {
      batch.failed++; st.textContent = "failed — network/CORS"; li.className = "fail";
      refreshOverall();
    };
    xhr.send(form);
  }
}
</script>
</html>
"""#
}
