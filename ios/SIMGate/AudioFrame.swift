import Foundation
import CryptoKit

/// SIMGate audio v2 frame crypto — must match Go `internal/audioframe` and
/// web `audio_v2.js`.
///
/// Frame (big endian):
///   type:u8(1) seq:u32 ts:u32 len:u16 prefix:u32 ciphertext:lenB tag:16B
/// AES-256-GCM, AAD = first 15 header bytes, nonce = prefix(4) || 0 || seq(4).
enum AudioFrame {
    static let version = "v2"
    static let typePCM: UInt8 = 1
    static let headerLen = 15
    static let tagLen = 16
    static let maxPayload = 1280

    static func nonce(prefix: UInt32, seq: UInt32) -> AES.GCM.Nonce {
        var b = [UInt8](repeating: 0, count: 12)
        b[0] = UInt8((prefix >> 24) & 0xff)
        b[1] = UInt8((prefix >> 16) & 0xff)
        b[2] = UInt8((prefix >> 8) & 0xff)
        b[3] = UInt8(prefix & 0xff)
        b[8] = UInt8((seq >> 24) & 0xff)
        b[9] = UInt8((seq >> 16) & 0xff)
        b[10] = UInt8((seq >> 8) & 0xff)
        b[11] = UInt8(seq & 0xff)
        // 12 zero bytes is a valid AES-GCM nonce length, so this cannot fail.
        return try! AES.GCM.Nonce(data: Data(b))
    }

    /// Seal one PCM payload (even length, 2...maxPayload) into a complete frame.
    static func seal(key: SymmetricKey, seq: UInt32, ts: UInt32, prefix: UInt32, payload: Data) throws -> Data {
        var pcm = payload
        if pcm.count % 2 != 0 { pcm = pcm.dropLast() }
        guard pcm.count >= 2, pcm.count <= maxPayload else {
            throw NSError(domain: "AudioFrame", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad payload length \(pcm.count)"])
        }
        var hdr = [UInt8](repeating: 0, count: headerLen)
        hdr[0] = typePCM
        putU32(&hdr, 1, seq)
        putU32(&hdr, 5, ts)
        let n = UInt16(pcm.count)
        hdr[9] = UInt8((n >> 8) & 0xff)
        hdr[10] = UInt8(n & 0xff)
        putU32(&hdr, 11, prefix)
        let aad = Data(hdr)
        let box = try AES.GCM.seal(pcm, using: key, nonce: nonce(prefix: prefix, seq: seq), authenticating: aad)
        var out = Data(capacity: headerLen + pcm.count + tagLen)
        out.append(aad)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    /// Verify and decrypt one complete frame. Returns nil on any error.
    static func open(key: SymmetricKey, frame: Data) -> (seq: UInt32, ts: UInt32, payload: Data)? {
        let all = [UInt8](frame)
        guard all.count >= headerLen + 2 + tagLen, all[0] == typePCM else { return nil }
        let seq = getU32(all, 1)
        let ts = getU32(all, 5)
        let len = Int(all[9]) << 8 | Int(all[10])
        guard len >= 2, len <= maxPayload, len % 2 == 0, all.count == headerLen + len + tagLen else { return nil }
        let prefix = getU32(all, 11)
        let aad = Data(all[0..<headerLen])
        let ct = Data(all[headerLen..<(headerLen + len)])
        let tag = Data(all[(headerLen + len)...])
        guard let box = try? AES.GCM.SealedBox(nonce: nonce(prefix: prefix, seq: seq), ciphertext: ct, tag: tag),
              let pt = try? AES.GCM.open(box, using: key, authenticating: aad) else { return nil }
        return (seq, ts, pt)
    }

    /// RFC 5869 HKDF with HMAC-SHA256 (matches Go crypto/hkdf.Key and WebCrypto HKDF).
    static func hkdfSHA256(ikm: Data, salt: Data, info: Data, length: Int) -> Data {
        // Extract: PRK = HMAC-SHA256(salt, ikm). Empty salt means 32 zero bytes,
        // which is what HMAC with an empty key does in practice for our inputs.
        let prkKey = SymmetricKey(data: salt)
        let prk = Data(HMAC<SHA256>.authenticationCode(for: ikm, using: prkKey))
        var okm = Data()
        var t = Data()
        var counter: UInt8 = 1
        let prkSym = SymmetricKey(data: prk)
        while okm.count < length {
            var msg = Data(capacity: t.count + info.count + 1)
            msg.append(t)
            msg.append(info)
            msg.append(counter)
            t = Data(HMAC<SHA256>.authenticationCode(for: msg, using: prkSym))
            okm.append(t)
            counter &+= 1
        }
        return Data(okm.prefix(length))
    }

    private static func putU32(_ b: inout [UInt8], _ off: Int, _ v: UInt32) {
        b[off] = UInt8((v >> 24) & 0xff)
        b[off + 1] = UInt8((v >> 16) & 0xff)
        b[off + 2] = UInt8((v >> 8) & 0xff)
        b[off + 3] = UInt8(v & 0xff)
    }

    private static func getU32(_ b: [UInt8], _ off: Int) -> UInt32 {
        (UInt32(b[off]) << 24) | (UInt32(b[off + 1]) << 16) | (UInt32(b[off + 2]) << 8) | UInt32(b[off + 3])
    }
}
