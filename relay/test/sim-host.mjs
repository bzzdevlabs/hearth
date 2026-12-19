#!/usr/bin/env node
// Plays the Mac side of the relay protocol (docs/remote-control.md 5.1 and 5.2).
//
// Library:
//   import { SimHost } from "./sim-host.mjs";
//   const h = await SimHost.create({ relay: "http://127.0.0.1:8799", name: "Test Mac" });
//   await h.connect();                    // challenge → auth → ready; resolves with the ready frame
//   const { code } = await h.linkOpen();  // link-code frame
//   await h.next((f) => f.t === "linked");
//   h.send({ t: "msg", conn, d: {...} });
//   h.close();
//
// CLI:
//   node relay/test/sim-host.mjs --relay http://127.0.0.1:8799 [--name "Sim Mac"] [--key key.json] [--link] [--echo]
//   --key   keeps the host key in a JSON file (created when missing), so the host ID is stable
//   --link  asks for a link code and prints the /link URL to open
//   --echo  answers every msg payload with {"echo": <payload>}

import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

const subtle = globalThis.crypto.subtle;
const b64u = (buf) => Buffer.from(buf instanceof ArrayBuffer ? new Uint8Array(buf) : buf).toString("base64url");

export class SimHost {
  static async create({ relay, name = "Sim Mac", version = "0.0.0-test", keyPair = null, keyFile = null, origin = null } = {}) {
    let kp = keyPair;
    if (!kp && keyFile) {
      try {
        const j = JSON.parse(await readFile(keyFile, "utf8"));
        kp = {
          privateKey: await subtle.importKey("jwk", j.privateKey, { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]),
          publicKey: await subtle.importKey("jwk", j.publicKey, { name: "ECDSA", namedCurve: "P-256" }, true, ["verify"]),
        };
      } catch {
        kp = null;
      }
    }
    if (!kp) {
      kp = await subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
      if (keyFile) {
        const j = { privateKey: await subtle.exportKey("jwk", kp.privateKey), publicKey: await subtle.exportKey("jwk", kp.publicKey) };
        await writeFile(keyFile, JSON.stringify(j), { mode: 0o600 });
      }
    }
    const pub = new Uint8Array(await subtle.exportKey("raw", kp.publicKey));
    const hostID = b64u(new Uint8Array(await subtle.digest("SHA-256", pub)).subarray(0, 16));
    return new SimHost({ relay, name, version, kp, pub, hostID, origin });
  }

  constructor({ relay, name, version, kp, pub, hostID, origin }) {
    this.relay = relay.replace(/\/+$/, "");
    this.origin = origin ?? new URL(this.relay).origin; // the origin put in the signature
    this.name = name;
    this.version = version;
    this.kp = kp;
    this.pub = pub;
    this.hostID = hostID;
    this.ws = null;
    this.frames = [];
    this.waiters = [];
    this.closed = null; // {code, reason} once closed
    this.onFrame = null;
  }

  get pubB64() {
    return b64u(this.pub);
  }

  async sign(text) {
    return b64u(await subtle.sign({ name: "ECDSA", hash: "SHA-256" }, this.kp.privateKey, new TextEncoder().encode(text)));
  }

  /** Opens the socket. Options let tests break the handshake on purpose. */
  open({ hostID = this.hostID } = {}) {
    const wsURL = `${this.relay.replace(/^http/, "ws")}/api/host/connect?host=${encodeURIComponent(hostID)}`;
    this.frames = [];
    this.closed = null;
    const ws = new WebSocket(wsURL);
    this.ws = ws;
    this.opened = new Promise((resolve, reject) => {
      ws.addEventListener("open", () => resolve());
      ws.addEventListener("error", () => reject(new Error("websocket error")));
    });
    ws.addEventListener("message", (ev) => {
      if (ws !== this.ws) return;
      const text = typeof ev.data === "string" ? ev.data : "";
      const f = text === "pong" ? { t: "__pong" } : JSON.parse(text);
      this.frames.push(f);
      this.onFrame?.(f);
      this.flush();
    });
    ws.addEventListener("close", (ev) => {
      if (ws !== this.ws) return;
      this.closed = { code: ev.code, reason: ev.reason };
      this.flush();
    });
    return this.opened;
  }

  flush() {
    for (const w of [...this.waiters]) {
      const i = this.frames.findIndex(w.pred);
      if (i >= 0) {
        const [f] = this.frames.splice(i, 1);
        this.waiters.splice(this.waiters.indexOf(w), 1);
        clearTimeout(w.timer);
        w.resolve(f);
      } else if (this.closed) {
        this.waiters.splice(this.waiters.indexOf(w), 1);
        clearTimeout(w.timer);
        w.reject(Object.assign(new Error(`socket closed ${this.closed.code} ${this.closed.reason}`), { closed: this.closed }));
      }
    }
  }

  /** Resolves with the next frame matching `pred` (already received or future). */
  next(pred = () => true, timeout = 5000) {
    const p = typeof pred === "string" ? (f) => f.t === pred : pred;
    return new Promise((resolve, reject) => {
      const w = { pred: p, resolve, reject };
      w.timer = setTimeout(() => {
        this.waiters.splice(this.waiters.indexOf(w), 1);
        reject(new Error("timeout waiting for frame"));
      }, timeout);
      this.waiters.push(w);
      this.flush();
    });
  }

  /** Resolves with {code, reason} when the socket closes. */
  async waitClosed(timeout = 15000) {
    const t0 = Date.now();
    while (!this.closed) {
      if (Date.now() - t0 > timeout) throw new Error("timeout waiting for close");
      await new Promise((r) => setTimeout(r, 25));
    }
    return this.closed;
  }

  send(frame) {
    this.ws.send(typeof frame === "string" ? frame : JSON.stringify(frame));
  }

  /** Full handshake; `tamper` lets tests sign the wrong thing. */
  async connect({ tamper = null } = {}) {
    await this.open({ hostID: tamper === "hostid" ? (await SimHost.create({ relay: this.relay })).hostID : this.hostID });
    const ch = await this.next("challenge");
    let origin = this.origin;
    if (tamper === "origin") origin = "https://evil.example";
    let text = `hearth host auth\n${origin}\n${this.hostID}\n${ch.nonce}`;
    let sig = await this.sign(text);
    if (tamper === "sig") {
      const b = Buffer.from(sig, "base64url");
      b[5] ^= 1;
      sig = b64u(b);
    }
    if (tamper === "hostid") {
      // We opened a socket for someone else's host ID but sign with our key.
      text = `hearth host auth\n${origin}\n${this.ws.url.split("host=")[1]}\n${ch.nonce}`;
      sig = await this.sign(text);
    }
    this.send({ t: "auth", pub: this.pubB64, sig, name: this.name, version: this.version });
    return this.next("ready");
  }

  async linkOpen() {
    this.send({ t: "link-open" });
    return this.next("link-code");
  }

  close() {
    try {
      this.ws?.close(1000, "bye");
    } catch {}
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const args = process.argv.slice(2);
  const opt = (name, def) => {
    const i = args.indexOf(`--${name}`);
    return i >= 0 ? args[i + 1] : def;
  };
  const relay = opt("relay", "http://127.0.0.1:8799");
  const host = await SimHost.create({ relay, name: opt("name", "Sim Mac"), keyFile: opt("key", null) });
  console.log(`host ID ${host.hostID}`);
  host.onFrame = (f) => {
    if (f.t === "__pong") return;
    console.log(`← ${f.t}${f.conn ? ` conn=${f.conn}` : ""}${f.t === "msg" ? ` (${JSON.stringify(f.d).length} bytes)` : ""}`);
    if (f.t === "msg" && args.includes("--echo")) host.send({ t: "msg", conn: f.conn, d: { echo: f.d } });
  };
  const ready = await host.connect();
  console.log(`ready: ${JSON.stringify(ready)}`);
  if (args.includes("--link")) {
    const lc = await host.linkOpen();
    console.log(`link code ${lc.code}, expires ${new Date(lc.expires).toISOString()}`);
    console.log(`open ${relay}/link#host=${host.hostID}&code=${lc.code}`);
  }
  setInterval(() => host.ws.readyState === WebSocket.OPEN && host.send("ping"), 30_000);
  host.ws.addEventListener("close", (ev) => {
    console.log(`closed ${ev.code} ${ev.reason}`);
    process.exit(0);
  });
}
