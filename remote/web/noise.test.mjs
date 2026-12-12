// node --test remote/web/noise.test.mjs: noise.js воспроизводит remote/vectors/noise.json и отвергает подделки.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import {
  Handshake, NoiseError, generateKeyPair, importKeyPair, sas, pad, seal, open, fromHex, toHex, MAX_PLAINTEXT,
} from "./noise.js";

const vectors = JSON.parse(readFileSync(fileURLToPath(new URL("../vectors/noise.json", import.meta.url)), "utf8"));

for (const c of vectors.cases) {
  test(`vector ${c.name}`, async () => {
    const mac = await importKeyPair(c.mac_static);
    const phone = await importKeyPair(c.phone_static);
    assert.equal(toHex(mac.pub), c.mac_static.pub);
    const psk = c.psk ? fromHex(c.psk) : null;
    const ini = await Handshake.create({ pattern: c.pattern, initiator: true, mailbox: c.mailbox, s: phone,
      rs: mac.pub, psk, e: await importKeyPair(c.phone_ephemeral) });
    const res = await Handshake.create({ pattern: c.pattern, initiator: false, mailbox: c.mailbox, s: mac, psk,
      e: await importKeyPair(c.mac_ephemeral) });
    const m1 = await ini.write(fromHex(c.msg1_payload));
    assert.equal(toHex(m1), c.msg1);
    assert.equal(toHex(await res.read(m1)), c.msg1_payload);
    assert.equal(toHex(res.rs), c.phone_static.pub);
    const m2 = await res.write(fromHex(c.msg2_payload));
    assert.equal(toHex(m2), c.msg2);
    assert.equal(toHex(await ini.read(m2)), c.msg2_payload);
    assert.equal(toHex(ini.hash), c.handshake_hash);
    assert.equal(toHex(res.hash), c.handshake_hash);
    assert.equal(await sas(ini.hash), c.sas);
    const [iSend, iRecv] = await ini.split();
    const [rSend, rRecv] = await res.split();
    for (const t of c.transport) {
      const [send, recv] = t.from === "phone" ? [iSend, rRecv] : [rSend, iRecv];
      const ct = await send.encrypt(new Uint8Array(0), fromHex(t.plaintext));
      assert.equal(toHex(ct), t.ciphertext);
      assert.equal(toHex(await recv.decrypt(new Uint8Array(0), ct)), t.plaintext);
    }
  });
}

async function pair(pattern, { phonePsk, macPsk, rs, phoneMbx = "m", macMbx = "m" } = {}) {
  const mac = await generateKeyPair();
  const phone = await generateKeyPair();
  const psk = pattern === "IKpsk1" ? crypto.getRandomValues(new Uint8Array(32)) : null;
  const ini = await Handshake.create({ pattern, initiator: true, mailbox: phoneMbx, s: phone, rs: rs ?? mac.pub,
    psk: psk && (phonePsk ?? psk) });
  const res = await Handshake.create({ pattern, initiator: false, mailbox: macMbx, s: mac, psk: psk && (macPsk ?? psk) });
  return { ini, res, phone };
}

test("fresh keys round trip, non-extractable phone key", async () => {
  const { ini, res, phone } = await pair("IKpsk1");
  assert.equal(phone.privateKey.extractable, false);
  await res.read(await ini.write(new TextEncoder().encode("hi")));
  await ini.read(await res.write());
  assert.equal(toHex(res.rs), toHex(phone.pub));
  assert.equal(await sas(ini.hash), await sas(res.hash));
});

test("wrong pairing secret", async () => {
  const { ini, res } = await pair("IKpsk1", { phonePsk: crypto.getRandomValues(new Uint8Array(32)) });
  await assert.rejects(res.read(await ini.write()), NoiseError);
});

test("wrong Mac key", async () => {
  for (const pattern of ["IK", "IKpsk1"]) {
    const { ini, res } = await pair(pattern, { rs: (await generateKeyPair()).pub });
    await assert.rejects(res.read(await ini.write()), NoiseError);
  }
});

test("other mailbox", async () => {
  const { ini, res } = await pair("IK", { phoneMbx: "a", macMbx: "b" });
  await assert.rejects(res.read(await ini.write()), NoiseError);
});

test("tampered handshake", async () => {
  for (const idx of [0, 70, 150]) {
    const { ini, res } = await pair("IKpsk1");
    const m1 = await ini.write(new TextEncoder().encode("hello"));
    m1[idx] ^= 1;
    await assert.rejects(res.read(m1), NoiseError);
  }
  const { ini, res } = await pair("IKpsk1");
  await res.read(await ini.write());
  const m2 = await res.write();
  m2[m2.length - 1] ^= 1;
  await assert.rejects(ini.read(m2), NoiseError);
});

test("not a curve point", async () => {
  const { ini, res } = await pair("IK");
  const m1 = await ini.write();
  m1.fill(0xff, 1, 33);
  await assert.rejects(res.read(m1), NoiseError);
});

test("transport replay and reorder", async () => {
  const { ini, res } = await pair("IK");
  await res.read(await ini.write());
  await ini.read(await res.write());
  const [send] = await ini.split();
  const [, recv] = await res.split();
  const empty = new Uint8Array(0);
  const a = await send.encrypt(empty, Uint8Array.of(1));
  const b = await send.encrypt(empty, Uint8Array.of(2));
  await assert.rejects(recv.decrypt(empty, b), NoiseError);
  assert.equal(toHex(await recv.decrypt(empty, a)), "01");
  await assert.rejects(recv.decrypt(empty, a), NoiseError);
});

test("turns and psk rules", async () => {
  const { res } = await pair("IK");
  await assert.rejects(res.write(), NoiseError);
  const k = await generateKeyPair();
  await assert.rejects(Handshake.create({ pattern: "IKpsk1", initiator: false, mailbox: "m", s: k }), NoiseError);
  await assert.rejects(Handshake.create({ pattern: "IK", initiator: true, mailbox: "m", s: k }), NoiseError);
});

test("pad", () => {
  assert.equal(pad(new TextEncoder().encode("{}")).length, 256);
  assert.deepEqual(JSON.parse(new TextDecoder().decode(pad(new TextEncoder().encode('{"t":"x"}')))), { t: "x" });
  assert.equal(pad(new Uint8Array(256)).length, 256);
});

async function channel() {
  const { ini, res } = await pair("IK");
  await res.read(await ini.write());
  await ini.read(await res.write());
  const [send] = await ini.split();
  const [, recv] = await res.split();
  return { send, recv };
}

test("concurrent encrypts never share a nonce", async () => {
  // повтор nonce: XOR двух шифротекстов равен XOR открытых текстов
  const { send, recv } = await channel();
  const empty = new Uint8Array(0);
  const [a, b] = await Promise.all([send.encrypt(empty, new Uint8Array(32)),
    send.encrypt(empty, new Uint8Array(32).fill(0xff))]);
  const xor = a.slice(0, 32).map((x, i) => x ^ b[i]);
  assert.notEqual(toHex(xor), "ff".repeat(32));
  assert.equal(send.n, 2n);
  const [pa, pb] = await Promise.all([recv.decrypt(empty, a), recv.decrypt(empty, b)]);
  assert.equal(toHex(pa), "00".repeat(32));
  assert.equal(toHex(pb), "ff".repeat(32));
});

test("off-curve static in message one", async () => {
  const mac = await generateKeyPair();
  const phone = await generateKeyPair();
  const bad = phone.pub.slice();
  bad[64] ^= 1; // та же x, другой y: такой точки на кривой нет
  const ini = await Handshake.create({ pattern: "IK", initiator: true, mailbox: "m", s: { ...phone, pub: bad },
    rs: mac.pub });
  const res = await Handshake.create({ pattern: "IK", initiator: false, mailbox: "m", s: mac });
  await assert.rejects(res.read(await ini.write()), /bad public key/);
  assert.equal(res.rs, null);
});

test("failed read leaves no peer key and blocks reuse", async () => {
  const { ini, res } = await pair("IK");
  const m1 = await ini.write(new TextEncoder().encode("payload"));
  m1[m1.length - 1] ^= 1;
  await assert.rejects(res.read(m1), NoiseError);
  assert.equal(res.rs, null);
  assert.equal(res.re, null);
  assert.equal(res.finished, false);
  await assert.rejects(res.read(m1), /handshake failed/);
  await assert.rejects(res.write(), /handshake failed/);
  assert.throws(() => res.hash, /not finished/);
});

test("forged transport does not advance the nonce", async () => {
  const { send, recv } = await channel();
  const empty = new Uint8Array(0);
  const good = await send.encrypt(empty, Uint8Array.of(1));
  const forged = good.slice();
  forged[0] ^= 1;
  await assert.rejects(recv.decrypt(empty, forged), NoiseError);
  assert.equal(toHex(await recv.decrypt(empty, good)), "01");
});

test("seal and open", async () => {
  let { send, recv } = await channel();
  const c = await seal(send, new TextEncoder().encode('{"t":"x"}'));
  assert.equal(c.length, 256 + 16);
  assert.deepEqual(JSON.parse(new TextDecoder().decode(await open(recv, c))), { t: "x" });
  assert.equal((await seal(send, new Uint8Array(MAX_PLAINTEXT))).length, MAX_PLAINTEXT + 16);
  await assert.rejects(seal(send, new Uint8Array(MAX_PLAINTEXT + 1)), /too long/);
  await assert.rejects(seal(send, new Uint8Array(0)), /empty/);
  ({ send, recv } = await channel());
  await assert.rejects(open(recv, await send.encrypt(new Uint8Array(0), new TextEncoder().encode("{}"))), /bad padding/);
});

test("ArrayBuffer is refused instead of skipping length checks", async () => {
  const { res } = await pair("IK");
  await assert.rejects(res.read(new ArrayBuffer(10)), NoiseError);
  const { send } = await channel();
  await assert.rejects(send.encrypt(new Uint8Array(0), new ArrayBuffer(4)), NoiseError);
});
