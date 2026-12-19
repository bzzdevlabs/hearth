// Small helpers shared by the Worker and the Durable Objects. No dependencies.

export const enc = new TextEncoder();
export const dec = new TextDecoder("utf-8", { fatal: true });

const B64U_RE = /^[A-Za-z0-9_-]*$/;

export function b64u(bytes: ArrayBuffer | Uint8Array): string {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let s = "";
  for (let i = 0; i < u8.length; i += 0x8000) {
    s += String.fromCharCode(...u8.subarray(i, i + 0x8000));
  }
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/** Strict base64url decoding (no padding, alphabet checked). Returns null on any error. */
export function unb64u(s: string): Uint8Array | null {
  if (typeof s !== "string" || !B64U_RE.test(s) || s.length % 4 === 1) return null;
  try {
    const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/"));
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    // Reject non-canonical encodings (stray low bits in the last character).
    if (b64u(out) !== s) return null;
    return out;
  } catch {
    return null;
  }
}

export function randomBytes(n: number): Uint8Array {
  const b = new Uint8Array(n);
  crypto.getRandomValues(b);
  return b;
}

export function randomB64u(n: number): string {
  return b64u(randomBytes(n));
}

/** Constant-time equality of two strings (length is not secret). */
export function safeEqual(a: string, b: string): boolean {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const ab = enc.encode(a);
  const bb = enc.encode(b);
  if (ab.byteLength !== bb.byteLength) return false;
  return crypto.subtle.timingSafeEqual(ab, bb);
}

export async function sha256(data: Uint8Array | string): Promise<Uint8Array> {
  const d = typeof data === "string" ? enc.encode(data) : data;
  return new Uint8Array(await crypto.subtle.digest("SHA-256", d));
}

/** A host ID: b64u of 16 bytes, i.e. exactly 22 characters of the base64url alphabet. */
const HOST_ID_RE = /^[A-Za-z0-9_-]{22}$/;
export function isHostID(v: unknown): v is string {
  return typeof v === "string" && HOST_ID_RE.test(v) && unb64u(v)?.length === 16;
}

export async function hostIDFromPub(pub: Uint8Array): Promise<string> {
  return b64u((await sha256(pub)).subarray(0, 16));
}

/** Removes control characters and trims; caps the length (in UTF-16 code units, never splitting a pair). */
export function cleanText(v: unknown, max: number): string {
  if (typeof v !== "string") return "";
  // eslint-disable-next-line no-control-regex
  let s = v.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/g, "").trim();
  if (s.length > max) {
    s = s.slice(0, max);
    const last = s.charCodeAt(s.length - 1);
    if (last >= 0xd800 && last <= 0xdbff) s = s.slice(0, -1);
  }
  return s;
}

export interface Account {
  sub: string;
  name: string;
  email: string;
}

export function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

/** Maximum size of one WebSocket frame, in bytes (spec 5.3). */
export const MAX_FRAME = 512 * 1024;

/** UTF-8 byte length of a string without allocating when the answer is obvious. */
export function utf8Length(s: string): number {
  if (s.length * 3 <= MAX_FRAME) return s.length; // cannot exceed; exact length not needed
  return enc.encode(s).byteLength;
}

export function frameTooBig(message: string | ArrayBuffer): boolean {
  if (typeof message !== "string") return message.byteLength > MAX_FRAME;
  if (message.length > MAX_FRAME) return true;
  return utf8Length(message) > MAX_FRAME;
}

/** Parses a JSON text frame into an object, or null when it is not one. */
export function parseFrame(message: string | ArrayBuffer): Record<string, unknown> | null {
  if (typeof message !== "string") return null;
  try {
    const v: unknown = JSON.parse(message);
    return isPlainObject(v) && typeof v.t === "string" ? v : null;
  } catch {
    return null;
  }
}

// WebSocket close codes used by the relay.
export const CLOSE_NORMAL = 1000; // replaced by a newer host socket, dropped by the host, unlinked
export const CLOSE_POLICY = 1008; // authentication failed, malformed frame, timeout
export const CLOSE_TOO_BIG = 1009; // frame over 512 KiB
