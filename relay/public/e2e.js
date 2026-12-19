// End-to-end layer of Hearth remote control (spec sections 2, 6.1, 6.2, 6.3), browser/device role.
// WebCrypto only: no DOM, no window. Runs in browsers and in Node >= 20.

const subtle = globalThis.crypto.subtle;
const enc = new TextEncoder();
const dec = new TextDecoder('utf-8', { fatal: true });

export function b64u(bytes) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let s = '';
  for (let i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode(...u8.subarray(i, i + 0x8000));
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export function unb64u(str) {
  if (typeof str !== 'string' || !/^[A-Za-z0-9_-]*$/.test(str) || str.length % 4 === 1) throw new Error('bad base64url');
  const b = atob(str.replace(/-/g, '+').replace(/_/g, '/'));
  const out = new Uint8Array(b.length);
  for (let i = 0; i < b.length; i++) out[i] = b.charCodeAt(i);
  return out;
}

const utf8 = (s) => enc.encode(s);

function concat(...parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0;
  for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}

async function sha256(bytes) {
  return new Uint8Array(await subtle.digest('SHA-256', bytes));
}

// HKDF-SHA256. `ikm` is Uint8Array or an HKDF CryptoKey.
async function hkdf(ikm, salt, info, length) {
  const key = ikm instanceof Uint8Array ? await subtle.importKey('raw', ikm, 'HKDF', false, ['deriveBits']) : ikm;
  return new Uint8Array(await subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info }, key, length * 8));
}

const hmacKey = (raw, usages) => subtle.importKey('raw', raw, { name: 'HMAC', hash: 'SHA-256' }, false, usages);
async function hmacSign(raw, msg) {
  return new Uint8Array(await subtle.sign('HMAC', await hmacKey(raw, ['sign']), msg));
}
// Constant-time verification (WebCrypto verify).
async function hmacVerify(raw, msg, mac) {
  return subtle.verify('HMAC', await hmacKey(raw, ['verify']), mac, msg);
}

const ECDH = { name: 'ECDH', namedCurve: 'P-256' };

async function ephemeral(opts) {
  const pair = opts && opts.ephemeral ? opts.ephemeral : await subtle.generateKey(ECDH, false, ['deriveBits']);
  const pub = new Uint8Array(await subtle.exportKey('raw', pair.publicKey));
  return { priv: pair.privateKey, epub: b64u(pub) };
}

async function ecdh(priv, peerB64u) {
  const raw = unb64u(peerB64u);
  if (raw.length !== 65 || raw[0] !== 4) throw new Error('bad public key');
  const pub = await subtle.importKey('raw', raw, ECDH, false, []);
  return new Uint8Array(await subtle.deriveBits({ name: 'ECDH', public: pub }, priv, 256));
}

function cleanName(name) {
  const n = String(name ?? '').replace(/[\u0000-\u001f\u007f-\u009f]/g, ' ').trim().slice(0, 64);
  return n || 'Browser';
}

// ---- 6.1 pairing ----

export async function pairStart(secretB64u, deviceName, opts) {
  const S = unb64u(secretB64u);
  if (S.length !== 32) throw new Error('bad pairing secret');
  const pid = b64u((await sha256(concat(utf8('hearth pair id\n'), S))).subarray(0, 16));
  const Kp = await hkdf(S, utf8('hearth-v1'), utf8('pair mac'), 32);
  const eph = await ephemeral(opts);
  const name = cleanName(deviceName);
  const mac = b64u(await hmacSign(Kp, utf8('pair1\n' + pid + '\n' + eph.epub + '\n' + name)));
  return {
    msg: { k: 'pair1', pid, epub: eph.epub, name, mac },
    state: { S, pid, Kp, priv: eph.priv, epub: eph.epub },
  };
}

export async function pairFinish(state, pair2) {
  if (!pair2 || pair2.k !== 'pair2' || pair2.pid !== state.pid) throw new Error('unexpected pairing reply');
  const { device, epub: epubH, mac } = pair2;
  if (typeof device !== 'string' || typeof epubH !== 'string' || typeof mac !== 'string' || device.length > 64) throw new Error('bad pairing reply');
  const expected = utf8('pair2\n' + state.pid + '\n' + state.epub + '\n' + epubH + '\n' + device);
  let ok = false;
  try { ok = await hmacVerify(state.Kp, expected, unb64u(mac)); } catch { ok = false; }
  if (!ok) throw new Error('pairing MAC mismatch');
  const Z = await ecdh(state.priv, epubH);
  const kd = await hkdf(Z, state.S, utf8('device key\n' + device + '\n' + state.epub + '\n' + epubH), 32);
  const key = await subtle.importKey('raw', kd, 'HKDF', false, ['deriveBits']);
  kd.fill(0);
  return { device, key };
}

// ---- 6.2 channel ----

export async function channelStart(device, key, opts) {
  const eph = await ephemeral(opts);
  const cnBytes = opts && opts.nonce ? opts.nonce : globalThis.crypto.getRandomValues(new Uint8Array(16));
  const cn = b64u(cnBytes);
  return {
    msg: { k: 'open', device, epub: eph.epub, cn },
    state: { device, key, priv: eph.priv, epub: eph.epub, cn },
  };
}

function nonceFor(counter) {
  const n = new Uint8Array(12);
  new DataView(n.buffer).setBigUint64(4, BigInt(counter), false);
  return n;
}

export async function channelFinish(state, accept) {
  if (!accept || accept.k !== 'accept') throw new Error('unexpected channel reply');
  const { epub: epubH, sn, cf } = accept;
  if (typeof epubH !== 'string' || typeof sn !== 'string' || typeof cf !== 'string') throw new Error('bad channel reply');
  const Z = await ecdh(state.priv, epubH);
  const psk = await hkdf(state.key, concat(unb64u(state.cn), unb64u(sn)), utf8('channel psk'), 32);
  const th = await sha256(utf8('hearth channel\n' + state.device + '\n' + state.epub + '\n' + epubH + '\n' + state.cn + '\n' + sn));
  const okm = await hkdf(concat(Z, psk), th, utf8('channel keys'), 96);
  const kc2h = okm.slice(0, 32), kh2c = okm.slice(32, 64), kcf = okm.slice(64, 96);
  let ok = false;
  try { ok = await hmacVerify(kcf, utf8('host'), unb64u(cf)); } catch { ok = false; }
  if (!ok) throw new Error('channel confirmation mismatch');
  const sendKey = await subtle.importKey('raw', kc2h, 'AES-GCM', false, ['encrypt']);
  const recvKey = await subtle.importKey('raw', kh2c, 'AES-GCM', false, ['decrypt']);
  for (const b of [Z, psk, okm, kc2h, kh2c, kcf]) b.fill(0);
  return makeChannel(sendKey, recvKey);
}

// ---- 6.3 encrypted frames ----

function makeChannel(sendKey, recvKey) {
  let sendN = 0, recvN = 0;
  let sendQ = Promise.resolve(), recvQ = Promise.resolve();
  const AD_SEND = utf8('c2h'), AD_RECV = utf8('h2c');
  return {
    // Serialised so that counters and completion order always agree.
    seal(obj) {
      const run = async () => {
        const n = sendN;
        const pt = utf8(JSON.stringify(obj));
        if (pt.length > 256 * 1024) throw new Error('message too large');
        const ct = new Uint8Array(await subtle.encrypt({ name: 'AES-GCM', iv: nonceFor(n), additionalData: AD_SEND, tagLength: 128 }, sendKey, pt));
        sendN = n + 1;
        return { k: 'm', n, c: b64u(ct) };
      };
      const p = sendQ.then(run);
      sendQ = p.catch(() => {});
      return p;
    },
    open(frame) {
      const run = async () => {
        if (!frame || frame.k !== 'm' || frame.n !== recvN || typeof frame.c !== 'string') throw new Error('bad frame counter');
        const ct = unb64u(frame.c);
        if (ct.length < 16 || ct.length > 256 * 1024 + 16) throw new Error('bad frame');
        const pt = new Uint8Array(await subtle.decrypt({ name: 'AES-GCM', iv: nonceFor(recvN), additionalData: AD_RECV, tagLength: 128 }, recvKey, ct));
        recvN += 1;
        const obj = JSON.parse(dec.decode(pt));
        if (obj === null || typeof obj !== 'object' || Array.isArray(obj)) throw new Error('bad payload');
        return obj;
      };
      const p = recvQ.then(run);
      recvQ = p.catch(() => {});
      return p;
    },
  };
}
