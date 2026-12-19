// A mock of Mistral's API (https://docs.mistral.ai/api) for testing Hearth without a key or the network.
//
//   node scripts/mistral-mock/server.mjs [port] [log.jsonl]
//   MISTRAL_API_KEY=test Hearth --mistral-url http://127.0.0.1:<port> --model mistral://mistral-large-4-0 --prompt PLAIN ...
//
// The accepted key is "test"; any other gets HTTP 401 like the real API. The scenario is chosen by a word in the last
// user message:
//   PLAIN        a streamed answer in several pieces
//   THINK        reasoning chunks ({"type":"thinking"}), then the answer (model must have the reasoning capability)
//   TOOL         two read_file calls whose arguments are split across chunks; the next request must carry the results
//                (with THINK too, on a reasoning model: reasoning first, which the next request must send back)
//   IMAGE        answers with the number of images received (vision models only)
//   RATE         HTTP 429 with Retry-After: 1 twice, then a normal answer
//   RATE_ALWAYS  HTTP 429 every time
//   LONG         HTTP 400 for a prompt too long for the model
// Requests are checked like the real API: unknown fields get 422, a reasoning_effort a model does not accept gets 400,
// tool-call ids must be nine letters or digits. Every request is appended to the log file (Authorization redacted).
import http from 'node:http';
import fs from 'node:fs';

const port = Number(process.argv[2] || 8851);
const logPath = process.argv[3] || '';
const KEY = 'test';

const card = (id, ctx, caps, extra = {}) => ({
  id, object: 'model', created: 1760000000, owned_by: 'mistralai', type: 'base',
  name: extra.name ?? id, description: extra.description ?? '', max_context_length: ctx,
  aliases: extra.aliases ?? [], deprecation: extra.deprecation ?? null, deprecation_replacement_model: null,
  default_model_temperature: 0.3, released_at: null, billing_model_name: null, internal: false,
  capabilities: {
    audio: false, audio_speech: false, audio_transcription: false, audio_transcription_realtime: false,
    classification: false, completion_chat: false, completion_fim: false, embedding: false, fine_tuning: false,
    function_calling: false, moderation: false, ocr: false, reasoning: false, unified_resources: false, vision: false,
    ...caps,
  },
  audio_speech_capabilities: null, audio_transcription_capabilities: null,
});

// The real list repeats a model once per alias, each card naming the model and listing the others.
const MODELS = [
  card('mistral-large-4-0', 262144, { completion_chat: true, function_calling: true, vision: true, reasoning: true },
       { aliases: ['mistral-large-latest'], description: 'Most capable model' }),
  card('mistral-large-latest', 262144, { completion_chat: true, function_calling: true, vision: true, reasoning: true },
       { name: 'mistral-large-4-0', aliases: ['mistral-large-4-0'] }),
  card('mistral-small-2603', 131072, { completion_chat: true, function_calling: true, vision: true, reasoning: true },
       { aliases: ['mistral-small-latest'] }),
  card('ministral-8b-2512', 131072, { completion_chat: true, function_calling: true, vision: false }),
  card('codestral-2508', 256000, { completion_chat: true, completion_fim: true, function_calling: true },
       { aliases: ['codestral-latest'], deprecation: '2026-11-30T00:00:00Z' }),
  card('mistral-embed', 8192, { embedding: true }),
];
const EFFORTS = {
  'mistral-large-4-0': ['low', 'medium', 'high'],
  'mistral-large-latest': ['low', 'medium', 'high'],
  'mistral-small-2603': ['none', 'high'],
  'mistral-small-latest': ['none', 'high'],
};
const FIELDS = new Set(['model', 'messages', 'temperature', 'top_p', 'max_tokens', 'stream', 'stop', 'random_seed',
  'response_format', 'tools', 'tool_choice', 'presence_penalty', 'frequency_penalty', 'n', 'prediction',
  'parallel_tool_calls', 'prompt_mode', 'reasoning_effort', 'safe_prompt', 'metadata', 'guardrails']);
const ID9 = /^[A-Za-z0-9]{9}$/;

let rateCount = 0;
let callCount = 0;

function log(entry) {
  if (logPath) fs.appendFileSync(logPath, JSON.stringify({ t: new Date().toISOString(), ...entry }) + '\n');
}

function sendJSON(res, status, body, headers = {}) {
  res.writeHead(status, { 'content-type': 'application/json', ...headers });
  res.end(JSON.stringify(body));
}

// Error bodies as the API sends them.
const apiError = (message, type = 'invalid_request_error', code = null) =>
  ({ object: 'error', message, type, param: null, code });

function lastUserText(messages) {
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i];
    if (m.role !== 'user') continue;
    if (typeof m.content === 'string') return m.content;
    if (Array.isArray(m.content)) return m.content.filter(c => c.type === 'text').map(c => c.text).join(' ');
  }
  return '';
}

function validate(body) {
  const extra = Object.keys(body).filter(k => !FIELDS.has(k));
  if (extra.length) {
    return [422, { object: 'error', message: { detail: extra.map(k => ({ type: 'extra_forbidden', loc: ['body', k], msg: 'Extra inputs are not permitted', input: body[k] })) }, type: 'invalid_request_message_error', param: null, code: '3051' }];
  }
  const model = MODELS.find(m => m.id === body.model);
  if (!model || !model.capabilities.completion_chat) {
    return [400, apiError(`Invalid model: ${body.model}`, 'invalid_model', '1500')];
  }
  if (body.reasoning_effort !== undefined) {
    const allowed = EFFORTS[body.model];
    if (!allowed || !allowed.includes(body.reasoning_effort)) {
      return [400, apiError(`reasoning_effort '${body.reasoning_effort}' is not supported for model ${body.model}`, 'invalid_request_error', '3001')];
    }
  }
  const callIDs = new Set();
  for (const m of body.messages || []) {
    if (!['system', 'user', 'assistant', 'tool'].includes(m.role)) return [422, apiError(`Unexpected role ${m.role}`)];
    if (m.role === 'assistant') {
      for (const c of m.tool_calls || []) {
        if (!ID9.test(c.id)) return [400, apiError(`Tool call id was ${c.id} but must be a-z, A-Z, 0-9, with a length of 9.`)];
        if (typeof c.function?.arguments !== 'string' && typeof c.function?.arguments !== 'object') return [422, apiError('arguments missing')];
        callIDs.add(c.id);
      }
      if (Array.isArray(m.content)) {
        for (const c of m.content) {
          if (c.type === 'thinking' && !Array.isArray(c.thinking)) return [422, apiError('thinking must be a list of chunks')];
        }
      }
    }
    if (m.role === 'tool') {
      if (!ID9.test(m.tool_call_id || '')) return [400, apiError(`Tool call id was ${m.tool_call_id} but must be a-z, A-Z, 0-9, with a length of 9.`)];
      if (!callIDs.has(m.tool_call_id)) return [400, apiError(`Unexpected tool call id ${m.tool_call_id} in tool results`)];
    }
    if (m.role === 'user' && Array.isArray(m.content)) {
      for (const c of m.content) {
        if (c.type === 'image_url') {
          if (!model.capabilities.vision) return [400, apiError(`Model ${body.model} does not support images`)];
          const url = typeof c.image_url === 'string' ? c.image_url : c.image_url?.url;
          if (!/^data:image\/(jpeg|png|webp|gif);base64,/.test(url || '') && !/^https:/.test(url || '')) return [422, apiError('image_url must be a URL or a data URL')];
        }
      }
    }
  }
  const last = (body.messages || []).at(-1);
  if (!last || !['user', 'tool'].includes(last.role)) return [400, apiError('Expected last role User or Tool (or Assistant with prefix True) for serving but got ' + last?.role)];
  return null;
}

let seq = 0;
function streamChunks(res, model, chunks, finish, usage) {
  res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' });
  const id = 'cmpl-' + (++seq).toString(16).padStart(8, '0');
  const base = { id, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model };
  const all = [{ role: 'assistant', content: '' }, ...chunks];
  let i = 0;
  const tick = () => {
    if (res.destroyed) return;
    if (i < all.length) {
      const delta = all[i++];
      res.write('data: ' + JSON.stringify({ ...base, choices: [{ index: 0, delta, finish_reason: null, logprobs: null }] }) + '\n\n');
      setTimeout(tick, 15);
      return;
    }
    res.write('data: ' + JSON.stringify({ ...base, choices: [{ index: 0, delta: { content: '' }, finish_reason: finish, logprobs: null }], usage }) + '\n\n');
    res.write('data: [DONE]\n\n');
    res.end();
  };
  tick();
}

function usageFor(body, outChars) {
  const promptTokens = Math.ceil(JSON.stringify(body.messages).length / 4);
  const completion = Math.max(1, Math.ceil(outChars / 4));
  return { prompt_tokens: promptTokens, completion_tokens: completion, total_tokens: promptTokens + completion, prompt_tokens_details: { cached_tokens: 0 } };
}

function pieces(text, n = 4) {
  const out = [];
  const size = Math.max(1, Math.ceil(text.length / n));
  for (let i = 0; i < text.length; i += size) out.push(text.slice(i, i + size));
  return out;
}

function chat(req, res, body) {
  const invalid = validate(body);
  if (invalid) { log({ path: req.url, status: invalid[0], body }); return sendJSON(res, invalid[0], invalid[1]); }
  const text = lastUserText(body.messages);
  const lastRole = body.messages.at(-1).role;
  const model = body.model;
  const reasoning = MODELS.find(m => m.id === model).capabilities.reasoning;

  if (/RATE_ALWAYS/.test(text)) {
    log({ path: req.url, status: 429, body });
    return sendJSON(res, 429, { message: 'Requests rate limit exceeded' }, { 'retry-after': '1' });
  }
  if (/RATE/.test(text) && rateCount < 2) {
    rateCount++;
    log({ path: req.url, status: 429, body });
    return sendJSON(res, 429, { message: 'Requests rate limit exceeded' }, { 'retry-after': '1' });
  }
  if (/LONG/.test(text)) {
    log({ path: req.url, status: 400, body });
    return sendJSON(res, 400, apiError(`Prompt contains 300000 tokens and 0 draft tokens, too large for model with ${MODELS.find(m => m.id === model).max_context_length} maximum context length`, 'invalid_request_error', '3051'));
  }
  log({ path: req.url, status: 200, body });

  if (/TOOL/.test(text) && lastRole === 'user') {
    // Two calls in one turn, each one's arguments split over several chunks; the second call's first piece shares a
    // delta with the end of the first, as the API may do.
    const a = 'cAll' + String(++callCount).padStart(5, '0');
    const b = 'cAll' + String(++callCount).padStart(5, '0');
    const argsA = JSON.stringify({ path: 'alpha.txt' });
    const argsB = JSON.stringify({ path: 'beta.txt' });
    const pa = pieces(argsA, 3), pb = pieces(argsB, 3);
    const chunks = [
      ...(reasoning && /THINK/.test(text) ? [{ content: [{ type: 'thinking', thinking: [{ type: 'text', text: 'I should read both files.' }], closed: true }] }] : []),
      { content: [{ type: 'text', text: 'Reading both files.' }] },
      { tool_calls: [{ id: a, type: 'function', index: 0, function: { name: 'read_file', arguments: pa[0] } }] },
      { tool_calls: [{ index: 0, function: { arguments: pa[1] } }] },
      { tool_calls: [{ index: 0, function: { arguments: pa[2] } },
                     { id: b, type: 'function', index: 1, function: { name: 'read_file', arguments: pb[0] } }] },
      ...pb.slice(1).map(p => ({ tool_calls: [{ index: 1, function: { arguments: p } }] })),
    ];
    return streamChunks(res, model, chunks, 'tool_calls', usageFor(body, argsA.length + argsB.length));
  }
  if (/TOOL/.test(text) && lastRole === 'tool') {
    const results = body.messages.filter(m => m.role === 'tool');
    const named = results.every(m => m.name === 'read_file');
    const summary = results.map(m => String(m.content).replace(/\s+/g, ' ').trim()).join(' | ');
    const answer = `Tool results received (${results.length}, named=${named}): ${summary}`;
    return streamChunks(res, model, pieces(answer, 5).map(p => ({ content: p })), 'stop', usageFor(body, answer.length));
  }
  if (/IMAGE/.test(text)) {
    const images = body.messages.flatMap(m => Array.isArray(m.content) ? m.content.filter(c => c.type === 'image_url') : []);
    const answer = `I received ${images.length} image(s).`;
    return streamChunks(res, model, [{ content: answer }], 'stop', usageFor(body, answer.length));
  }
  if (/THINK/.test(text)) {
    if (!reasoning) {
      const answer = 'This model does not reason; here is the answer: 42.';
      return streamChunks(res, model, [{ content: answer }], 'stop', usageFor(body, answer.length));
    }
    const thought = 'The user wants the answer. Six times seven is forty-two.';
    const tp = pieces(thought, 3);
    const chunks = [
      { content: [{ type: 'thinking', thinking: [{ type: 'text', text: tp[0] }], closed: false }] },
      { content: [{ type: 'thinking', thinking: [{ type: 'text', text: tp[1] }], closed: false }] },
      { content: [{ type: 'thinking', thinking: [{ type: 'text', text: tp[2] }], closed: true }, { type: 'text', text: 'The answer ' }] },
      { content: 'is 42.' },
    ];
    return streamChunks(res, model, chunks, 'stop', usageFor(body, thought.length + 20));
  }
  const answer = 'Hello from the Mistral mock. The plain answer is complete.';
  return streamChunks(res, model, pieces(answer, 5).map(p => ({ content: p })), 'stop', usageFor(body, answer.length));
}

const server = http.createServer((req, res) => {
  let raw = '';
  req.on('data', d => { raw += d; });
  req.on('end', () => {
    const auth = req.headers['authorization'] || '';
    if (auth !== `Bearer ${KEY}`) {
      log({ path: req.url, status: 401, auth: auth ? 'Bearer <redacted>' : 'none' });
      return sendJSON(res, 401, { message: 'Unauthorized', request_id: 'mock' });
    }
    if (req.method === 'GET' && req.url === '/v1/models') {
      log({ path: req.url, status: 200 });
      return sendJSON(res, 200, { object: 'list', data: MODELS });
    }
    if (req.method === 'POST' && req.url === '/v1/chat/completions') {
      let body;
      try { body = JSON.parse(raw); } catch { return sendJSON(res, 400, apiError('Invalid JSON')); }
      if (body.stream !== true) return sendJSON(res, 400, apiError('This mock only streams'));
      return chat(req, res, body);
    }
    sendJSON(res, 404, { detail: 'Not Found' });
  });
});
server.listen(port, '127.0.0.1', () => console.log(`Mistral mock on http://127.0.0.1:${port}`));
