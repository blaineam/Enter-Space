#!/usr/bin/env node
// stub-openai-server.mjs — the deterministic "model" behind the Soren ari-assist suite.
//
//   node stub-openai-server.mjs [port=18765]
//
// A zero-dependency OpenAI-compatible server on loopback that Ari's "OpenAI-compatible server"
// provider is pointed at inside the QA VM. It never thinks: it finds the selection Enter Space put in
// the prompt ("Selection to rewrite:\n<<<\n…\n>>>", EditorAssistService.prompt) and answers with that
// text UPPERCASED, so the suite can assert the exact rewritten buffer without a real model, a key or a
// network. An instruction containing "fenced" wraps the answer in ```swift fences, which exercises
// EditorAssistService.cleanReply on the way back.
//
// Routes (what Ari's CustomOpenAIEndpoint client uses):
//   GET  /v1/models            → one model, "upper"
//   POST /v1/chat/completions  → SSE chunks when "stream": true (Ari's default), else one JSON object
// Everything else is 404. Each request is logged to stdout (method, path, model, selection length).

import { createServer } from 'node:http';

const PORT = Number(process.argv[2] || 18765);
const MODEL = 'upper';
const log = (...a) => console.log(new Date().toISOString(), ...a);

export function selectionFrom(messages) {
  const text = messages.map((m) => (typeof m.content === 'string' ? m.content
    : Array.isArray(m.content) ? m.content.map((p) => p.text || '').join('\n') : '')).join('\n');
  const sel = /Selection to rewrite:\r?\n<<<\r?\n([\s\S]*?)\r?\n>>>/.exec(text);
  const instruction = /Instruction: (.*)/.exec(text)?.[1] || '';
  // No Enter Space prompt shape (a plain chat from a curl smoke test): shout the last user turn.
  const fallback = [...messages].reverse().find((m) => m.role === 'user');
  return { selection: sel ? sel[1] : String(fallback?.content || ''), instruction, shaped: !!sel };
}

export function replyFor(messages) {
  const { selection, instruction, shaped } = selectionFrom(messages);
  const upper = selection.toUpperCase();
  const fenced = /fenced/i.test(instruction);
  return { content: fenced ? '```swift\n' + upper + '\n```' : upper, selection, shaped, fenced };
}

const json = (res, status, obj) => {
  const body = JSON.stringify(obj);
  res.writeHead(status, { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
};

const server = createServer((req, res) => {
  const path = (req.url || '').split('?')[0];
  if (req.method === 'GET' && path === '/v1/models') {
    log('GET /v1/models');
    return json(res, 200, { object: 'list', data: [{ id: MODEL, object: 'model', owned_by: 'enter-space-qa' }] });
  }
  if (req.method === 'POST' && path === '/v1/chat/completions') {
    let raw = '';
    req.on('data', (d) => { raw += d; if (raw.length > 8_000_000) req.destroy(); });
    req.on('end', () => {
      let body;
      try { body = JSON.parse(raw); } catch { return json(res, 400, { error: { message: 'bad JSON', type: 'invalid_request_error' } }); }
      const messages = Array.isArray(body.messages) ? body.messages : [];
      const r = replyFor(messages);
      const id = 'chatcmpl-esqa-' + Date.now();
      const usage = { prompt_tokens: Math.ceil(raw.length / 4), completion_tokens: Math.ceil(r.content.length / 4), total_tokens: 0 };
      usage.total_tokens = usage.prompt_tokens + usage.completion_tokens;
      log(`POST /v1/chat/completions model=${body.model} stream=${!!body.stream} shaped=${r.shaped} fenced=${r.fenced} selection=${r.selection.length}ch`);
      if (body.stream) {
        res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', Connection: 'close' });
        const chunk = (delta, finish) => `data: ${JSON.stringify({ id, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model: MODEL,
          choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
        res.write(chunk({ role: 'assistant', content: '' }, null));
        res.write(chunk({ content: r.content }, null));
        res.write(chunk({}, 'stop'));
        res.write(`data: ${JSON.stringify({ id, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model: MODEL, choices: [], usage })}\n\n`);
        res.write('data: [DONE]\n\n');
        return res.end();
      }
      return json(res, 200, { id, object: 'chat.completion', created: Math.floor(Date.now() / 1000), model: MODEL,
        choices: [{ index: 0, message: { role: 'assistant', content: r.content }, logprobs: null, finish_reason: 'stop' }], usage });
    });
    return;
  }
  log(`${req.method} ${path} → 404`);
  json(res, 404, { error: { message: `no route ${req.method} ${path}`, type: 'invalid_request_error' } });
});

if (process.argv[1] && import.meta.url.endsWith(process.argv[1].split('/').pop())) {
  server.listen(PORT, '127.0.0.1', () => log(`stub OpenAI-compatible server on http://127.0.0.1:${PORT}/v1 (model "${MODEL}")`));
  for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { server.close(); process.exit(0); });
}
