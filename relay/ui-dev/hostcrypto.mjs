// Host-side (Mac) role of spec section 6, written independently from public/e2e.js, straight from the
// spec: raw byte arithmetic, HKDF built by hand from HMAC (RFC 5869). Works in Node >= 20 and Bun.
// Development / test tool only.

const subtle = globalThis.crypto.subtle;
const te = new TextEncoder();
const td = new TextDecoder();

export const b64u = (u8) => Buffer.from(u8).toString('base64url');
export const unb64u = (s) => new Uint8Array(Buffer.from(s, 'base64url'));
export const hex = (u8) => Buffer.from(u8).toString('hex');
const cat = (...a) => new Uint8Array(Buffer.concat(a.map((x) => Buffer.from(x))));
const str = (s) => te.encode(s);

export async function sha256(m) { return new Uint8Array(await subtle.digest('SHA-256', m)); }
export async function hmac(key, msg) {
  const k = await subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await subtle.sign('HMAC', k, msg));
}
// RFC 5869 by hand
export async function hkdf(ikm, salt, info, len) {
  const prk = await hmac(salt.length ? salt : new Uint8Array(32), ikm);
  let t = new Uint8Array(0);
  const out = [];
  for (let i = 1; out.reduce((n, b) => n + b.length, 0) < len; i++) {
    t = await hmac(prk, cat(t, info, Uint8Array.of(i)));
    out.push(t);
  }
  return cat(...out).slice(0, len);
}
const eq = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

const P256 = { name: 'ECDH', namedCurve: 'P-256' };

// Build a P-256 key pair from a raw private scalar (tests only).
export async function keyPairFromScalar(d) {
  const pkcs8 = cat(
    Uint8Array.from([0x30, 0x41, 0x02, 0x01, 0x00, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
      0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x04, 0x27, 0x30, 0x25, 0x02, 0x01, 0x01, 0x04, 0x20]), d);
  const priv = await subtle.importKey('pkcs8', pkcs8, P256, true, ['deriveBits']);
  const jwk = await subtle.exportKey('jwk', priv);
  const pub = await subtle.importKey('jwk', { kty: 'EC', crv: 'P-256', x: jwk.x, y: jwk.y, ext: true }, P256, true, []);
  return { privateKey: priv, publicKey: pub };
}

async function eph(opts) {
  const pair = opts?.ephemeral ?? await subtle.generateKey(P256, true, ['deriveBits']);
  const pub = new Uint8Array(await subtle.exportKey('raw', pair.publicKey));
  return { priv: pair.privateKey, pub, epub: b64u(pub) };
}
async function ecdhZ(priv, peerB64u) {
  const pub = await subtle.importKey('raw', unb64u(peerB64u), P256, false, []);
  return new Uint8Array(await subtle.deriveBits({ name: 'ECDH', public: pub }, priv, 256));
}

export async function pairId(S) {
  return b64u((await sha256(cat(str('hearth pair id\n'), S))).slice(0, 16));
}

// -> { pair2, Kd (bytes), derived }  or throws
export async function hostPair(S, pair1, opts = {}) {
  const pid = await pairId(S);
  if (pair1.pid !== pid) throw new Error('pairing-unknown');
  const Kp = await hkdf(S, str('hearth-v1'), str('pair mac'), 32);
  const want = await hmac(Kp, str('pair1\n' + pid + '\n' + pair1.epub + '\n' + pair1.name));
  if (!eq(want, unb64u(pair1.mac))) throw new Error('pairing-failed');
  const e = await eph(opts);
  const device = opts.device ?? b64u(crypto.getRandomValues(new Uint8Array(16)));
  const Z = await ecdhZ(e.priv, pair1.epub);
  const Kd = await hkdf(Z, S, str('device key\n' + device + '\n' + pair1.epub + '\n' + e.epub), 32);
  const mac = b64u(await hmac(Kp, str('pair2\n' + pid + '\n' + pair1.epub + '\n' + e.epub + '\n' + device)));
  return { pair2: { k: 'pair2', pid, device, epub: e.epub, mac }, Kd, derived: { pid, Kp, Kd, hostEpub: e.epub } };
}

const nonce = (n) => { const b = new Uint8Array(12); new DataView(b.buffer).setBigUint64(4, BigInt(n)); return b; };

// -> { accept, channel, derived }
export async function hostOpen(Kd, device, open, opts = {}) {
  const e = await eph(opts);
  const snBytes = opts.nonce ?? crypto.getRandomValues(new Uint8Array(16));
  const sn = b64u(snBytes);
  const Z = await ecdhZ(e.priv, open.epub);
  const psk = await hkdf(Kd, cat(unb64u(open.cn), snBytes), str('channel psk'), 32);
  const th = await sha256(str('hearth channel\n' + device + '\n' + open.epub + '\n' + e.epub + '\n' + open.cn + '\n' + sn));
  const okm = await hkdf(cat(Z, psk), th, str('channel keys'), 96);
  const kc2h = okm.slice(0, 32), kh2c = okm.slice(32, 64), kcf = okm.slice(64);
  const cf = b64u(await hmac(kcf, str('host')));
  const kIn = await subtle.importKey('raw', kc2h, 'AES-GCM', false, ['decrypt']);
  const kOut = await subtle.importKey('raw', kh2c, 'AES-GCM', false, ['encrypt']);
  let nIn = 0, nOut = 0;
  const channel = {
    async seal(obj) {
      const ct = new Uint8Array(await subtle.encrypt({ name: 'AES-GCM', iv: nonce(nOut), additionalData: str('h2c') }, kOut, str(JSON.stringify(obj))));
      return { k: 'm', n: nOut++, c: b64u(ct) };
    },
    async open(frame) {
      if (frame.k !== 'm' || frame.n !== nIn) throw new Error('bad-frame');
      const pt = await subtle.decrypt({ name: 'AES-GCM', iv: nonce(nIn), additionalData: str('c2h') }, kIn, unb64u(frame.c));
      nIn++;
      return JSON.parse(td.decode(pt));
    },
  };
  return { accept: { k: 'accept', epub: e.epub, sn, cf }, channel, derived: { psk, th, kc2h, kh2c, kcf, cf, hostEpub: e.epub, sn }, kc2h };
}
