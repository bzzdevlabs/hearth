// node relay/ui-dev/e2e.test.mjs
// Round trip of public/e2e.js (browser role) against the independently written host role (hostcrypto.mjs),
// plus the fixed vectors for comparison with the Swift implementation.
import assert from 'node:assert/strict';
import * as E from '../public/e2e.js';
import * as H from './hostcrypto.mjs';

const seq = (start, n = 32) => Uint8Array.from({ length: n }, (_, i) => start + i);
const S = seq(0x00);
const dBrowser = new Uint8Array(32).fill(1);
const dHost = new Uint8Array(32).fill(2);
const device = 'AAAAAAAAAAAAAAAAAAAAAA';
const cnBytes = seq(0xa0, 16), snBytes = seq(0xb0, 16);

const browserKP = () => H.keyPairFromScalar(dBrowser);
const hostKP = () => H.keyPairFromScalar(dHost);

let failed = 0;
async function t(name, fn) {
  try { await fn(); console.log('ok   ' + name); } catch (e) { failed++; console.log('FAIL ' + name + ': ' + (e && e.stack || e)); }
}

// ---- fixed run (shared by the vector print and the tests)
const pairS = await E.pairStart(E.b64u(S), 'Test', { ephemeral: await browserKP() });
const hp = await H.hostPair(S, pairS.msg, { ephemeral: await hostKP(), device });
const fin = await E.pairFinish(pairS.state, hp.pair2);
const ch = await E.channelStart(fin.device, fin.key, { ephemeral: await browserKP(), nonce: cnBytes });
const ho = await H.hostOpen(hp.Kd, device, ch.msg, { ephemeral: await hostKP(), nonce: snBytes });
const bch = await E.channelFinish(ch.state, ho.accept);

await t('pair1 message has the expected shape and MAC', async () => {
  assert.equal(pairS.msg.k, 'pair1');
  assert.equal(pairS.msg.pid, H.b64u((await H.sha256(Buffer.concat([Buffer.from('hearth pair id\n'), S]))).slice(0, 16)));
  assert.equal(pairS.msg.name, 'Test');
});
await t('pair2 accepted, device id returned, key is non-extractable', async () => {
  assert.equal(fin.device, device);
  assert.equal(fin.key.extractable, false);
  assert.equal(fin.key.algorithm.name, 'HKDF');
});
await t('wrong pair2 MAC rejected', async () => {
  const bad = { ...hp.pair2, mac: H.b64u(new Uint8Array(32)) };
  await assert.rejects(E.pairFinish(pairS.state, bad));
});
await t('pair2 with altered device rejected', async () => {
  await assert.rejects(E.pairFinish(pairS.state, { ...hp.pair2, device: 'BBBBBBBBBBBBBBBBBBBBBB' }));
});
await t('host rejects a pair1 with a wrong MAC', async () => {
  await assert.rejects(H.hostPair(S, { ...pairS.msg, mac: H.b64u(new Uint8Array(32)) }, {}), /pairing-failed/);
});
await t('wrong cf rejected', async () => {
  await assert.rejects(E.channelFinish(ch.state, { ...ho.accept, cf: H.b64u(new Uint8Array(32)) }));
});
await t('channel with a different Kd is rejected (cf)', async () => {
  const other = await H.hostOpen(new Uint8Array(32).fill(9), device, ch.msg, {});
  await assert.rejects(E.channelFinish(ch.state, other.accept));
});
await t('frames both ways, counters advance', async () => {
  for (let i = 0; i < 3; i++) {
    const f = await bch.seal({ id: i, op: 'hello' });
    assert.equal(f.n, i);
    assert.deepEqual(await ho.channel.open(f), { id: i, op: 'hello' });
  }
  for (let i = 0; i < 3; i++) {
    const f = await ho.channel.seal({ re: i, ok: true, text: 'héllo ✓' });
    assert.deepEqual(await bch.open(f), { re: i, ok: true, text: 'héllo ✓' });
  }
});
await t('tampered frame rejected', async () => {
  const f = await ho.channel.seal({ ev: 'x' });
  const raw = H.unb64u(f.c); raw[0] ^= 1;
  await assert.rejects(bch.open({ ...f, c: H.b64u(raw) }));
  assert.deepEqual(await bch.open(f), { ev: 'x' }); // the genuine frame still fits (counter did not advance)
});
await t('replayed and skipped counters rejected', async () => {
  const f1 = await ho.channel.seal({ ev: 'a' });
  const f2 = await ho.channel.seal({ ev: 'b' });
  await assert.rejects(bch.open(f2)); // skip
  assert.deepEqual(await bch.open(f1), { ev: 'a' });
  await assert.rejects(bch.open(f1)); // replay
  assert.deepEqual(await bch.open(f2), { ev: 'b' });
});
await t('frame sealed with the wrong direction is rejected', async () => {
  const c3 = await E.channelStart(fin.device, fin.key, {});
  const h3 = await H.hostOpen(hp.Kd, device, c3.msg, {});
  const b3 = await E.channelFinish(c3.state, h3.accept);
  const f = await b3.seal({ id: 99, op: 'stop' }); // n=0, c2h key; the browser's own receive side expects h2c at n=0
  await assert.rejects(b3.open(f));
});
await t('b64u round trip', async () => {
  for (const n of [0, 1, 2, 3, 4, 31, 32, 33]) {
    const b = crypto.getRandomValues(new Uint8Array(n));
    assert.deepEqual(E.unb64u(E.b64u(b)), b);
  }
  assert.throws(() => E.unb64u('a+b'));
});
await t('random ephemeral path works end to end', async () => {
  const sec = crypto.getRandomValues(new Uint8Array(32));
  const p = await E.pairStart(E.b64u(sec), 'Random');
  const h = await H.hostPair(sec, p.msg, {});
  const f = await E.pairFinish(p.state, h.pair2);
  const c = await E.channelStart(f.device, f.key);
  const o = await H.hostOpen(h.Kd, f.device, c.msg, {});
  const bc = await E.channelFinish(c.state, o.accept);
  assert.deepEqual(await o.channel.open(await bc.seal({ id: 1, op: 'hello' })), { id: 1, op: 'hello' });
});

// ---- vectors
const frame0 = await (async () => {
  // c of frame n=0 for {"id":1,"op":"hello"} under Kc2h, produced by e2e.js on a fresh channel with the same inputs
  const ch2 = await E.channelStart(fin.device, fin.key, { ephemeral: await browserKP(), nonce: cnBytes });
  const ho2 = await H.hostOpen(hp.Kd, device, ch2.msg, { ephemeral: await hostKP(), nonce: snBytes });
  const c2 = await E.channelFinish(ch2.state, ho2.accept);
  const f = await c2.seal({ id: 1, op: 'hello' });
  const viaHost = await ho2.channel.open(f);
  assert.deepEqual(viaHost, { id: 1, op: 'hello' });
  return f;
})();
const d = { ...hp.derived, ...ho.derived };
console.log('\nVectors (hex unless noted)');
console.log('S               ', H.hex(S));
console.log('device          ', device);
console.log('cn (b64u)       ', ch.msg.cn);
console.log('sn (b64u)       ', ho.accept.sn);
console.log('name            ', 'Test');
console.log('pid (string)    ', d.pid);
console.log('Kp              ', H.hex(d.Kp));
console.log('Kd              ', H.hex(d.Kd));
console.log('browser epub    ', pairS.msg.epub);
console.log('host epub       ', hp.pair2.epub);
console.log('pair1 mac (b64u)', pairS.msg.mac);
console.log('pair2 mac (b64u)', hp.pair2.mac);
console.log('psk             ', H.hex(d.psk));
console.log('th              ', H.hex(d.th));
console.log('Kc2h            ', H.hex(d.kc2h));
console.log('Kh2c            ', H.hex(d.kh2c));
console.log('Kcf             ', H.hex(d.kcf));
console.log('cf              ', H.hex(E.unb64u(ho.accept.cf)));
console.log('c (n=0, hello)  ', H.hex(E.unb64u(frame0.c)), '(b64u: ' + frame0.c + ')');

if (failed) { console.log('\n' + failed + ' test(s) failed'); process.exit(1); }
console.log('\nall tests passed');
