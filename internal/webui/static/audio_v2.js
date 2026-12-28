/* SIMGate audio v2 — end-to-end encrypted, framed voice PCM (see internal/audioframe).
 *
 * Frame layout (big endian):
 *   type:u8(1) seq:u32 ts:u32 len:u16 prefix:4B ciphertext:lenB tag:16B
 *   AES-256-GCM, AAD = first 15 header bytes,
 *   nonce = prefix(4) || 0x00000000(4) || seq(4).
 * Key = HKDF-SHA256(ikm = hex(sha256(token)), salt = "simgate-audio/v2/"+deviceID, info = "out"|"in").
 *
 * Works in browsers (WebCrypto) and in Node >= 18 for tests.
 */
(function (root) {
  'use strict';
  const VERSION = 'v2';
  const TYPE_PCM = 1;
  const HEADER_LEN = 15;
  const TAG_LEN = 16;
  const MAX_PAYLOAD = 1280;
  const te = new TextEncoder();

  function subtle() {
    if (!root.crypto || !root.crypto.subtle) throw new Error('WebCrypto 不可用');
    return root.crypto.subtle;
  }

  async function deriveKey(token, deviceID, dir) {
    if (dir !== 'in' && dir !== 'out') throw new Error('bad direction ' + dir);
    const s = subtle();
    const th = await s.digest('SHA-256', te.encode(token));
    const hex = Array.from(new Uint8Array(th)).map(b => b.toString(16).padStart(2, '0')).join('');
    const base = await s.importKey('raw', te.encode(hex), 'HKDF', false, ['deriveKey']);
    return s.deriveKey(
      { name: 'HKDF', hash: 'SHA-256', salt: te.encode('simgate-audio/v2/' + deviceID), info: te.encode(dir) },
      base, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
  }

  function nonceFor(prefix, seq) {
    const n = new Uint8Array(12);
    n.set(prefix, 0);
    new DataView(n.buffer).setUint32(8, seq >>> 0);
    return n;
  }

  function header(seq, ts, len, prefix) {
    const h = new Uint8Array(HEADER_LEN);
    h[0] = TYPE_PCM;
    const dv = new DataView(h.buffer);
    dv.setUint32(1, seq >>> 0);
    dv.setUint32(5, ts >>> 0);
    dv.setUint16(9, len);
    h.set(prefix, 11);
    return h;
  }

  function randomPrefix() {
    const p = new Uint8Array(4);
    root.crypto.getRandomValues(p);
    return p;
  }

  // seal(key, seq, ts, prefix, payload) -> complete frame Uint8Array.
  // payload must be Uint8Array with even length, 2..MAX_PAYLOAD.
  async function seal(key, seq, ts, prefix, payload) {
    const len = payload.length;
    if (len < 2 || len > MAX_PAYLOAD || (len & 1)) throw new Error('bad payload length ' + len);
    const hdr = header(seq, ts, len, prefix);
    const ct = await subtle().encrypt(
      { name: 'AES-GCM', iv: nonceFor(prefix, seq), additionalData: hdr, tagLength: 128 }, key, payload);
    const body = new Uint8Array(ct);
    const out = new Uint8Array(HEADER_LEN + body.length);
    out.set(hdr, 0);
    out.set(body, HEADER_LEN);
    return out;
  }

  // openFrame(key, frame) -> {seq, ts, payload: Uint8Array}
  async function openFrame(key, frame) {
    const buf = frame instanceof Uint8Array ? frame : new Uint8Array(frame);
    if (buf.length < HEADER_LEN + 2 + TAG_LEN) throw new Error('frame too short');
    if (buf[0] !== TYPE_PCM) throw new Error('unknown frame type ' + buf[0]);
    const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
    const seq = dv.getUint32(1);
    const ts = dv.getUint32(5);
    const len = dv.getUint16(9);
    if (len < 2 || len > MAX_PAYLOAD || (len & 1)) throw new Error('bad frame length ' + len);
    if (buf.length !== HEADER_LEN + len + TAG_LEN) throw new Error('frame size mismatch');
    const prefix = buf.subarray(11, 15);
    const hdr = buf.subarray(0, HEADER_LEN);
    const body = buf.subarray(HEADER_LEN);
    const pt = await subtle().decrypt(
      { name: 'AES-GCM', iv: nonceFor(prefix, seq), additionalData: hdr, tagLength: 128 }, key, body);
    return { seq: seq, ts: ts, payload: new Uint8Array(pt) };
  }

  root.SIMGateAudioV2 = {
    VERSION: VERSION,
    TYPE_PCM: TYPE_PCM,
    HEADER_LEN: HEADER_LEN,
    TAG_LEN: TAG_LEN,
    MAX_PAYLOAD: MAX_PAYLOAD,
    deriveKey: deriveKey,
    seal: seal,
    openFrame: openFrame,
    randomPrefix: randomPrefix,
    nonceFor: nonceFor,
    header: header,
  };
})(typeof globalThis !== 'undefined' ? globalThis : this);
