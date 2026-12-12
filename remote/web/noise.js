// Шифрование удаленного доступа agentmeister на телефоне (remote/PROTOCOL.md): Noise IK и IKpsk1 на P-256,
// AES-GCM и SHA-256 через WebCrypto. Без зависимостей, работает в Safari, Chrome и node.
// Обязана совпадать с remote/vectors/noise.json байт в байт (remote/web/noise.test.mjs).

const subtle = globalThis.crypto.subtle;
const enc = new TextEncoder();

export const PROTOCOL = "agentmeister-remote/1";
export const PUBLEN = 65;
const HASHLEN = 32;
const TAGLEN = 16;
export const MAX_MESSAGE = 65535;
const PATTERNS = {
  IK: [["e", "es", "s", "ss"], ["e", "ee", "se"]],
  IKpsk1: [["e", "es", "s", "ss", "psk"], ["e", "ee", "se"]],
};
const EC = { name: "ECDH", namedCurve: "P-256" };

export class NoiseError extends Error {}

export function concat(...parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}

export function equalBytes(a, b) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a[i] ^ b[i];
  return d === 0;
}

async function sha256(data) {
  return new Uint8Array(await subtle.digest("SHA-256", data));
}

async function hmac(key, data) {
  const k = await subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await subtle.sign("HMAC", k, data));
}

async function hkdf(ck, ikm, n) {
  const temp = await hmac(ck, ikm);
  const out = [];
  let prev = new Uint8Array(0);
  for (let i = 1; i <= n; i++) {
    prev = await hmac(temp, concat(prev, Uint8Array.of(i)));
    out.push(prev);
  }
  return out;
}

function nonce(n) {
  const iv = new Uint8Array(12);
  new DataView(iv.buffer).setBigUint64(4, n);
  return iv;
}

export class CipherState {
  constructor(k = null) { this.k = k; this.n = 0n; this.key = null; }

  async aes() {
    this.key ??= await subtle.importKey("raw", this.k, "AES-GCM", false, ["encrypt", "decrypt"]);
    return this.key;
  }

  async encrypt(ad, plaintext) {
    if (!this.k) return plaintext;
    if (this.n >= 0xffffffffffffffffn) throw new NoiseError("nonce exhausted");
    const c = await subtle.encrypt({ name: "AES-GCM", iv: nonce(this.n), additionalData: ad, tagLength: 128 },
      await this.aes(), plaintext);
    this.n += 1n;
    return new Uint8Array(c);
  }

  async decrypt(ad, ciphertext) {
    if (!this.k) return ciphertext;
    if (this.n >= 0xffffffffffffffffn) throw new NoiseError("nonce exhausted");
    let p;
    try {
      p = await subtle.decrypt({ name: "AES-GCM", iv: nonce(this.n), additionalData: ad, tagLength: 128 },
        await this.aes(), ciphertext);
    } catch {
      throw new NoiseError("decrypt failed");
    }
    this.n += 1n;
    return new Uint8Array(p);
  }
}

class SymmetricState {
  static async create(name) {
    const s = new SymmetricState();
    const bytes = enc.encode(name);
    s.h = bytes.length <= HASHLEN ? concat(bytes, new Uint8Array(HASHLEN - bytes.length)) : await sha256(bytes);
    s.ck = s.h;
    s.cs = new CipherState();
    return s;
  }

  async mixHash(data) { this.h = await sha256(concat(this.h, data)); }

  async mixKey(ikm) {
    const [ck, k] = await hkdf(this.ck, ikm, 2);
    this.ck = ck;
    this.cs = new CipherState(k);
  }

  async mixKeyAndHash(ikm) {
    const [ck, th, k] = await hkdf(this.ck, ikm, 3);
    this.ck = ck;
    await this.mixHash(th);
    this.cs = new CipherState(k);
  }

  async encryptAndHash(p) {
    const c = await this.cs.encrypt(this.h, p);
    await this.mixHash(c);
    return c;
  }

  async decryptAndHash(c) {
    const p = await this.cs.decrypt(this.h, c);
    await this.mixHash(c);
    return p;
  }

  async split() {
    const [k1, k2] = await hkdf(this.ck, new Uint8Array(0), 2);
    return [new CipherState(k1), new CipherState(k2)];
  }
}

/** Ключ P-256: {privateKey, publicKey, pub} где pub это 65 байт несжатой точки. */
export async function generateKeyPair({ extractable = false } = {}) {
  const kp = await subtle.generateKey(EC, extractable, ["deriveBits"]);
  return { privateKey: kp.privateKey, pub: new Uint8Array(await subtle.exportKey("raw", kp.publicKey)) };
}

/** Ключ из JWK-полей d, x, y (base64url), для векторов. */
export async function importKeyPair({ d, x, y }) {
  const privateKey = await subtle.importKey("jwk", { kty: "EC", crv: "P-256", d, x, y, ext: true }, EC, true,
    ["deriveBits"]);
  const pub = concat(Uint8Array.of(4), fromB64u(x), fromB64u(y));
  return { privateKey, pub };
}

async function dh(key, pub) {
  if (pub.length !== PUBLEN || pub[0] !== 4) throw new NoiseError("bad public key");
  let peer;
  try {
    peer = await subtle.importKey("raw", pub, EC, false, []);
  } catch {
    throw new NoiseError("bad public key");
  }
  return new Uint8Array(await subtle.deriveBits({ name: "ECDH", public: peer }, key.privateKey, 256));
}

export function prologue(mailbox) {
  return concat(enc.encode(PROTOCOL), Uint8Array.of(0), enc.encode(mailbox));
}

/** Рукопожатие. initiator это телефон, ему нужен rs (ключ Mac). e передают только тесты. */
export class Handshake {
  static async create({ pattern, initiator, mailbox, s, rs = null, psk = null, e = null }) {
    if (!PATTERNS[pattern]) throw new NoiseError("unknown pattern");
    if (pattern.includes("psk") !== (psk !== null) || (psk && psk.length !== 32)) {
      throw new NoiseError("psk required for psk patterns, 32 bytes");
    }
    if (initiator && !rs) throw new NoiseError("initiator needs the responder static key");
    const hs = new Handshake();
    Object.assign(hs, { pattern, initiator, s, rs, psk, e, re: null, step: 0 });
    hs.ss = await SymmetricState.create(`Noise_${pattern}_P256_AESGCM_SHA256`);
    await hs.ss.mixHash(prologue(mailbox));
    await hs.ss.mixHash(initiator ? rs : s.pub);
    return hs;
  }

  dhPair(token) {
    const pairs = { ee: ["e", "e"], ss: ["s", "s"],
      es: this.initiator ? ["e", "s"] : ["s", "e"], se: this.initiator ? ["s", "e"] : ["e", "s"] };
    const [mine, theirs] = pairs[token];
    return dh(mine === "e" ? this.e : this.s, theirs === "e" ? this.re : this.rs);
  }

  tokens() {
    if (this.step >= 2) throw new NoiseError("handshake finished");
    return PATTERNS[this.pattern][this.step];
  }

  async write(payload = new Uint8Array(0)) {
    if ((this.step === 0) !== this.initiator) throw new NoiseError("not our turn");
    const out = [];
    for (const t of this.tokens()) {
      if (t === "e") {
        this.e ??= await generateKeyPair();
        out.push(this.e.pub);
        await this.ss.mixHash(this.e.pub);
        if (this.psk) await this.ss.mixKey(this.e.pub);
      } else if (t === "s") {
        out.push(await this.ss.encryptAndHash(this.s.pub));
      } else if (t === "psk") {
        await this.ss.mixKeyAndHash(this.psk);
      } else {
        await this.ss.mixKey(await this.dhPair(t));
      }
    }
    out.push(await this.ss.encryptAndHash(payload));
    const msg = concat(...out);
    if (msg.length > MAX_MESSAGE) throw new NoiseError("message too long");
    this.step++;
    return msg;
  }

  async read(msg) {
    if ((this.step === 0) === this.initiator) throw new NoiseError("not their turn");
    if (msg.length > MAX_MESSAGE) throw new NoiseError("message too long");
    for (const t of this.tokens()) {
      if (t === "e") {
        if (msg.length < PUBLEN) throw new NoiseError("short message");
        this.re = msg.slice(0, PUBLEN);
        msg = msg.slice(PUBLEN);
        await this.ss.mixHash(this.re);
        if (this.psk) await this.ss.mixKey(this.re);
      } else if (t === "s") {
        const n = PUBLEN + (this.ss.cs.k ? TAGLEN : 0);
        if (msg.length < n) throw new NoiseError("short message");
        this.rs = await this.ss.decryptAndHash(msg.slice(0, n));
        msg = msg.slice(n);
      } else if (t === "psk") {
        await this.ss.mixKeyAndHash(this.psk);
      } else {
        await this.ss.mixKey(await this.dhPair(t));
      }
    }
    const payload = await this.ss.decryptAndHash(msg);
    this.step++;
    return payload;
  }

  get finished() { return this.step === 2; }
  get hash() { return this.ss.h; }

  /** [send, recv] для этой стороны. */
  async split() {
    if (!this.finished) throw new NoiseError("handshake not finished");
    const [c1, c2] = await this.ss.split();
    return this.initiator ? [c1, c2] : [c2, c1];
  }
}

/** Код сверки при сопряжении: шесть цифр, одинаковые на Mac и телефоне. */
export async function sas(handshakeHash) {
  const d = await sha256(concat(enc.encode(PROTOCOL + " sas"), handshakeHash));
  const n = new DataView(d.buffer).getUint32(0) % 1000000;
  return String(n).padStart(6, "0");
}

/** JSON дополняется пробелами до кратного 256: по размеру не отличить короткие сообщения. */
export function pad(plaintext) {
  const extra = (256 - (plaintext.length % 256)) % 256;
  return concat(plaintext, new Uint8Array(extra).fill(0x20));
}

export function fromB64u(s) {
  const b = atob(s.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (s.length % 4)) % 4));
  return Uint8Array.from(b, (c) => c.charCodeAt(0));
}

export function toB64u(bytes) {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function fromHex(h) {
  return Uint8Array.from(h.match(/../g) ?? [], (x) => parseInt(x, 16));
}

export function toHex(b) {
  return Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
}
