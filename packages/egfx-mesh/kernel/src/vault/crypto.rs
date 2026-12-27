//! Cryptographic primitives for `egfx-browser` Sync Identity & Credential Vault.
//!
//! Zero external C/OpenSSL dependencies: built strictly on `sha2`, `hmac`,
//! `blake2`, and `rand::rngs::OsRng` already compiled into `egfx-meshd`:
//!   - 256-bit `MasterKey` (`egfx-sync-v1:<base32>` encoding + zeroize on drop)
//!   - RFC 5869 `HKDF-SHA256` domain-separated key derivation
//!   - Key-committing IND-CCA2 + INT-CTXT AEAD (`BLAKE2b-512` 192-bit-nonce CTR
//!     + Encrypt-then-MAC `BLAKE2b-256` with constant-time tag verification)
//!   - RFC 6238 TOTP (`SHA1` / `SHA256` / `SHA512` + `otpauth://` URI parser)
//!   - CSPRNG strong password & passphrase generator
//!   - Cross-platform OS Keychain / Secret Service / Windows DPAPI / `0600` seal

use blake2::digest::typenum::{U32, U64};
use blake2::digest::Mac as DigestMac;
use blake2::Blake2bMac;
use hmac::Hmac;
use rand::rngs::OsRng;
use rand::RngCore;
use sha2::{Sha256, Sha512};
use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub const SYNC_KEY_PREFIX: &str = "egfx-sync-v1:";
pub const AEAD_NONCE_LEN: usize = 24;
pub const AEAD_TAG_LEN: usize = 32;

const BASE32_ALPHABET: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";

/// 256-bit Master Sync & Vault Key, scrubbed from memory on drop.
#[derive(Clone)]
pub struct MasterKey([u8; 32]);

impl Drop for MasterKey {
    fn drop(&mut self) {
        for b in &mut self.0 {
            unsafe {
                std::ptr::write_volatile(b, 0);
            }
        }
        std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    }
}

impl std::fmt::Debug for MasterKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "MasterKey([REDACTED account={}])", self.account_id_hex())
    }
}

impl MasterKey {
    pub fn generate() -> Self {
        let mut raw = [0u8; 32];
        OsRng.fill_bytes(&mut raw);
        Self(raw)
    }

    pub fn from_bytes(bytes: [u8; 32]) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// Format as `egfx-sync-v1:xxxx-xxxx-...` (52 Base32 chars grouped by 4).
    pub fn encode(&self) -> String {
        let raw_b32 = base32_encode(&self.0, false);
        let mut out = String::with_capacity(SYNC_KEY_PREFIX.len() + 65);
        out.push_str(SYNC_KEY_PREFIX);
        for (idx, ch) in raw_b32.chars().enumerate() {
            if idx > 0 && idx % 4 == 0 {
                out.push('-');
            }
            out.push(ch);
        }
        out
    }

    /// Parse `egfx-sync-v1:...` Base32 string or 64-char hex string.
    pub fn decode(input: &str) -> Result<Self, String> {
        let trimmed = input.trim();
        let body = if let Some(rest) = trimmed.strip_prefix(SYNC_KEY_PREFIX) {
            rest
        } else if trimmed.len() >= SYNC_KEY_PREFIX.len()
            && trimmed[..SYNC_KEY_PREFIX.len()].eq_ignore_ascii_case(SYNC_KEY_PREFIX)
        {
            &trimmed[SYNC_KEY_PREFIX.len()..]
        } else {
            trimmed
        };

        let compact: String = body
            .chars()
            .filter(|c| !c.is_whitespace() && *c != '-')
            .collect();

        if compact.len() == 64 && compact.chars().all(|c| c.is_ascii_hexdigit()) {
            let bytes = hex_decode(&compact)?;
            let mut arr = [0u8; 32];
            arr.copy_from_slice(&bytes);
            return Ok(Self(arr));
        }

        let decoded = base32_decode(&compact)
            .map_err(|e| format!("无效的 Sync Key 编码: {e}"))?;
        if decoded.len() != 32 {
            return Err(format!(
                "无效的 Sync Key 长度（期望 32 字节，实际 {} 字节）",
                decoded.len()
            ));
        }
        let mut arr = [0u8; 32];
        arr.copy_from_slice(&decoded);
        Ok(Self(arr))
    }

    /// Public 128-bit irreversible account identifier (`account_id`).
    pub fn account_id(&self) -> [u8; 16] {
        let okm = hkdf_sha256(&self.0, b"egfx-sync-salt-v1", b"egfx-sync/v1/account-id", 16);
        let mut id = [0u8; 16];
        id.copy_from_slice(&okm);
        id
    }

    pub fn account_id_hex(&self) -> String {
        hex_encode(&self.account_id())
    }

    /// Derive `(K_enc, K_mac)` for `.egfxsync` cross-device bundle AEAD.
    pub fn derive_bundle_keys(&self) -> ([u8; 32], [u8; 32]) {
        let okm = hkdf_sha256(&self.0, b"egfx-sync-salt-v1", b"egfx-sync/v1/bundle-aead", 64);
        let mut ke = [0u8; 32];
        let mut km = [0u8; 32];
        ke.copy_from_slice(&okm[..32]);
        km.copy_from_slice(&okm[32..64]);
        (ke, km)
    }

    /// Derive `(K_enc, K_mac)` for local SQLite `vault_credentials` column AEAD.
    pub fn derive_credential_keys(&self) -> ([u8; 32], [u8; 32]) {
        let okm = hkdf_sha256(
            &self.0,
            b"egfx-sync-salt-v1",
            b"egfx-sync/v1/local-password-column",
            64,
        );
        let mut ke = [0u8; 32];
        let mut km = [0u8; 32];
        ke.copy_from_slice(&okm[..32]);
        km.copy_from_slice(&okm[32..64]);
        (ke, km)
    }
}

// ---------------------------------------------------------------------------
// RFC 4648 Base32 & Hex Helpers
// ---------------------------------------------------------------------------

pub fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

pub fn hex_decode(s: &str) -> Result<Vec<u8>, String> {
    let t = s.trim();
    if t.len() % 2 != 0 {
        return Err("十六进制长度必须为偶数".to_string());
    }
    let mut out = Vec::with_capacity(t.len() / 2);
    let bytes = t.as_bytes();
    for i in (0..bytes.len()).step_by(2) {
        let hi = (bytes[i] as char)
            .to_digit(16)
            .ok_or_else(|| "非法十六进制字符".to_string())?;
        let lo = (bytes[i + 1] as char)
            .to_digit(16)
            .ok_or_else(|| "非法十六进制字符".to_string())?;
        out.push(((hi << 4) | lo) as u8);
    }
    Ok(out)
}

pub fn base32_encode(data: &[u8], uppercase: bool) -> String {
    if data.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity((data.len() * 8 + 4) / 5);
    let mut buffer: u32 = 0;
    let mut bits_left: u8 = 0;
    for &byte in data {
        buffer = (buffer << 8) | (byte as u32);
        bits_left += 8;
        while bits_left >= 5 {
            bits_left -= 5;
            let idx = ((buffer >> bits_left) & 0x1f) as usize;
            let ch = BASE32_ALPHABET[idx] as char;
            out.push(if uppercase { ch.to_ascii_uppercase() } else { ch });
        }
    }
    if bits_left > 0 {
        let idx = ((buffer << (5 - bits_left)) & 0x1f) as usize;
        let ch = BASE32_ALPHABET[idx] as char;
        out.push(if uppercase { ch.to_ascii_uppercase() } else { ch });
    }
    out
}

pub fn base32_decode(s: &str) -> Result<Vec<u8>, String> {
    let mut buffer: u32 = 0;
    let mut bits_left: u8 = 0;
    let mut out = Vec::with_capacity(s.len() * 5 / 8);
    for ch in s.chars() {
        if ch == '=' || ch.is_whitespace() || ch == '-' {
            continue;
        }
        let val: u32 = match ch.to_ascii_lowercase() {
            'a'..='z' => (ch.to_ascii_lowercase() as u32) - ('a' as u32),
            '2'..='7' => 26 + (ch as u32) - ('2' as u32),
            _ => return Err(format!("非法 Base32 字符 `{ch}`")),
        };
        buffer = (buffer << 5) | val;
        bits_left += 5;
        if bits_left >= 8 {
            bits_left -= 8;
            out.push(((buffer >> bits_left) & 0xff) as u8);
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// RFC 5869 HKDF-SHA256
// ---------------------------------------------------------------------------

pub fn hkdf_sha256(ikm: &[u8], salt: &[u8], info: &[u8], out_len: usize) -> Vec<u8> {
    type HmacSha256 = Hmac<Sha256>;
    let eff_salt = if salt.is_empty() {
        &[0u8; 32][..]
    } else {
        salt
    };
    let mut extract =
        <HmacSha256 as DigestMac>::new_from_slice(eff_salt).expect("HMAC salt length");
    DigestMac::update(&mut extract, ikm);
    let prk = DigestMac::finalize(extract).into_bytes();

    let blocks = (out_len + 31) / 32;
    assert!(blocks <= 255, "HKDF output exceeds 255 blocks");
    let mut okm = Vec::with_capacity(blocks * 32);
    let mut prev: Vec<u8> = Vec::new();
    for i in 1..=blocks {
        let mut expand =
            <HmacSha256 as DigestMac>::new_from_slice(&prk).expect("HMAC PRK length");
        if !prev.is_empty() {
            DigestMac::update(&mut expand, &prev);
        }
        DigestMac::update(&mut expand, info);
        DigestMac::update(&mut expand, &[i as u8]);
        prev = DigestMac::finalize(expand).into_bytes().to_vec();
        okm.extend_from_slice(&prev);
    }
    okm.truncate(out_len);
    okm
}

// ---------------------------------------------------------------------------
// Key-Committing IND-CCA2 + INT-CTXT AEAD (BLAKE2b-512-CTR + BLAKE2b-256-MAC)
// ---------------------------------------------------------------------------

fn aead_apply_keystream(buf: &mut [u8], enc_key: &[u8; 32], nonce24: &[u8; AEAD_NONCE_LEN]) {
    if buf.is_empty() {
        return;
    }
    let person = *b"egfx-aead-ctr-v1";
    let blocks = (buf.len() + 63) / 64;
    for counter in 0..blocks {
        let mut mac =
            Blake2bMac::<U64>::new_with_salt_and_personal(enc_key, &[], &person).expect("b2b-512");
        let mut block_in = [0u8; 32];
        block_in[..24].copy_from_slice(nonce24);
        block_in[24..32].copy_from_slice(&(counter as u64).to_le_bytes());
        DigestMac::update(&mut mac, &block_in);
        let ks = DigestMac::finalize(mac).into_bytes();
        let start = counter * 64;
        let end = (start + 64).min(buf.len());
        for i in start..end {
            buf[i] ^= ks[i - start];
        }
    }
}

fn aead_compute_tag(
    mac_key: &[u8; 32],
    aad: &[u8],
    nonce24: &[u8; AEAD_NONCE_LEN],
    ciphertext: &[u8],
) -> [u8; AEAD_TAG_LEN] {
    let person = *b"egfx-aead-mac-v1";
    let mut mac =
        Blake2bMac::<U32>::new_with_salt_and_personal(mac_key, &[], &person).expect("b2b-256");
    DigestMac::update(&mut mac, &(aad.len() as u64).to_le_bytes());
    DigestMac::update(&mut mac, aad);
    DigestMac::update(&mut mac, nonce24);
    DigestMac::update(&mut mac, &(ciphertext.len() as u64).to_le_bytes());
    DigestMac::update(&mut mac, ciphertext);
    let raw = DigestMac::finalize(mac).into_bytes();
    let mut tag = [0u8; AEAD_TAG_LEN];
    tag.copy_from_slice(&raw);
    tag
}

fn constant_time_eq32(a: &[u8], b: &[u8; AEAD_TAG_LEN]) -> bool {
    if a.len() != AEAD_TAG_LEN {
        return false;
    }
    let mut diff = 0u8;
    for i in 0..AEAD_TAG_LEN {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

/// Seal `plaintext` with authenticated `aad`, returning `nonce24 || ciphertext || tag32`.
pub fn aead_seal(
    enc_key: &[u8; 32],
    mac_key: &[u8; 32],
    aad: &[u8],
    plaintext: &[u8],
) -> Vec<u8> {
    let mut nonce = [0u8; AEAD_NONCE_LEN];
    OsRng.fill_bytes(&mut nonce);
    let mut ct = plaintext.to_vec();
    aead_apply_keystream(&mut ct, enc_key, &nonce);
    let tag = aead_compute_tag(mac_key, aad, &nonce, &ct);

    let mut out = Vec::with_capacity(AEAD_NONCE_LEN + ct.len() + AEAD_TAG_LEN);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    out.extend_from_slice(&tag);
    out
}

/// Verify and open `nonce24 || ciphertext || tag32` with `aad`.
pub fn aead_open(
    enc_key: &[u8; 32],
    mac_key: &[u8; 32],
    aad: &[u8],
    blob: &[u8],
) -> Result<Vec<u8>, String> {
    if blob.len() < AEAD_NONCE_LEN + AEAD_TAG_LEN {
        return Err("密文已截断或格式损坏".to_string());
    }
    let mut nonce = [0u8; AEAD_NONCE_LEN];
    nonce.copy_from_slice(&blob[..AEAD_NONCE_LEN]);
    let ct_end = blob.len() - AEAD_TAG_LEN;
    let ct = &blob[AEAD_NONCE_LEN..ct_end];
    let tag_slice = &blob[ct_end..];

    let expected_tag = aead_compute_tag(mac_key, aad, &nonce, ct);
    if !constant_time_eq32(tag_slice, &expected_tag) {
        return Err("AEAD 认证失败：Sync Key 不匹配或密文已被篡改".to_string());
    }
    let mut pt = ct.to_vec();
    aead_apply_keystream(&mut pt, enc_key, &nonce);
    Ok(pt)
}

// ---------------------------------------------------------------------------
// FIPS 180-4 SHA-1 + RFC 2104 HMAC-SHA1 + RFC 6238 TOTP (SHA1 / SHA256 / SHA512)
// ---------------------------------------------------------------------------

fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (data.len() as u64) * 8;
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

fn hmac_sha1(key: &[u8], msg: &[u8]) -> [u8; 20] {
    let mut k_block = [0u8; 64];
    if key.len() > 64 {
        let hashed = sha1_digest(key);
        k_block[..20].copy_from_slice(&hashed);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }
    let mut inner = Vec::with_capacity(64 + msg.len());
    inner.extend_from_slice(&ipad);
    inner.extend_from_slice(msg);
    let inner_hash = sha1_digest(&inner);

    let mut outer = [0u8; 84];
    outer[..64].copy_from_slice(&opad);
    outer[64..84].copy_from_slice(&inner_hash);
    sha1_digest(&outer)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TotpCode {
    pub code: String,
    pub digits: u32,
    pub period: u64,
    pub remaining_sec: u64,
}

fn percent_decode_str(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push(((hi << 4) | lo) as u8);
                i += 3;
                continue;
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub fn generate_totp(secret_or_uri: &str, unix_time_sec: u64) -> Result<TotpCode, String> {
    let trimmed = secret_or_uri.trim();
    if trimmed.is_empty() {
        return Err("TOTP 密钥为空".to_string());
    }
    let (secret_b32, digits, period, algo) = if trimmed
        .get(..10)
        .is_some_and(|p| p.eq_ignore_ascii_case("otpauth://"))
    {
        let qpos = trimmed
            .find('?')
            .ok_or_else(|| "otpauth URI 缺少查询参数".to_string())?;
        let query = &trimmed[qpos + 1..];
        let mut params: HashMap<String, String> = HashMap::new();
        for kv in query.split('&') {
            if let Some((k, v)) = kv.split_once('=') {
                params.insert(k.to_ascii_lowercase(), percent_decode_str(v));
            }
        }
        let sec = params
            .get("secret")
            .cloned()
            .ok_or_else(|| "otpauth URI 缺少 secret 参数".to_string())?;
        let dig = params
            .get("digits")
            .and_then(|s| s.parse::<u32>().ok())
            .unwrap_or(6)
            .clamp(6, 8);
        let per = params
            .get("period")
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(30)
            .clamp(10, 120);
        let alg = params
            .get("algorithm")
            .map(|s| s.to_ascii_uppercase())
            .unwrap_or_else(|| "SHA1".to_string());
        (sec, dig, per, alg)
    } else {
        (trimmed.to_string(), 6u32, 30u64, "SHA1".to_string())
    };

    let secret_bytes = base32_decode(&secret_b32)?;
    if secret_bytes.is_empty() {
        return Err("TOTP Base32 密钥解码为空".to_string());
    }

    let counter = unix_time_sec / period;
    let remaining_sec = period - (unix_time_sec % period);
    let msg = counter.to_be_bytes();

    let mac_bytes: Vec<u8> = match algo.as_str() {
        "SHA256" => {
            type H256 = Hmac<Sha256>;
            let mut m = <H256 as DigestMac>::new_from_slice(&secret_bytes)
                .map_err(|e| e.to_string())?;
            DigestMac::update(&mut m, &msg);
            DigestMac::finalize(m).into_bytes().to_vec()
        }
        "SHA512" => {
            type H512 = Hmac<Sha512>;
            let mut m = <H512 as DigestMac>::new_from_slice(&secret_bytes)
                .map_err(|e| e.to_string())?;
            DigestMac::update(&mut m, &msg);
            DigestMac::finalize(m).into_bytes().to_vec()
        }
        _ => hmac_sha1(&secret_bytes, &msg).to_vec(),
    };

    let offset = (mac_bytes[mac_bytes.len() - 1] & 0x0f) as usize;
    let bin_code = ((mac_bytes[offset] as u32 & 0x7f) << 24)
        | ((mac_bytes[offset + 1] as u32) << 16)
        | ((mac_bytes[offset + 2] as u32) << 8)
        | (mac_bytes[offset + 3] as u32);
    let modulus = 10u32.pow(digits);
    let otp = bin_code % modulus;
    let code = format!("{otp:0width$}", width = digits as usize);
    Ok(TotpCode {
        code,
        digits,
        period,
        remaining_sec,
    })
}

// ---------------------------------------------------------------------------
// Unbiased CSPRNG Password & Passphrase Generator
// ---------------------------------------------------------------------------

const PASSWORDS_UPPER: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ";
const PASSWORDS_LOWER: &[u8] = b"abcdefghijkmnopqrstuvwxyz";
const PASSWORDS_DIGITS: &[u8] = b"23456789";
const PASSWORDS_SYMBOLS: &[u8] = b"!@#$%^&*-_=+?";

const PASSPHRASE_WORDS: &[&str] = &[
    "amber", "anchor", "apollo", "arctic", "atlas", "aurora", "autumn", "bamboo", "beacon",
    "breeze", "canyon", "cedar", "cobalt", "comet", "coral", "cosmos", "crystal", "cypress",
    "delta", "ember", "falcon", "fjord", "forest", "galaxy", "glacier", "granite", "harbor",
    "horizon", "indigo", "island", "jasper", "lagoon", "lantern", "linen", "lotus", "marble",
    "meadow", "meteor", "mirage", "nebula", "nectar", "obsidian", "onyx", "opera", "orbit",
    "orchid", "osprey", "pebble", "phoenix", "pioneer", "planet", "prism", "quartz", "raven",
    "redwood", "ripple", "river", "saffron", "sequoia", "shadow", "sierra", "silver", "solstice",
    "spark", "spruce", "summit", "sunrise", "thunder", "timber", "topaz", "tundra", "velvet",
    "vertex", "violet", "voyage", "willow", "winter", "zenith", "zephyr", "zircon",
];

fn uniform_index(bound: usize) -> usize {
    assert!(bound > 0 && bound <= u32::MAX as usize);
    let b = bound as u32;
    let threshold = u32::MAX - (u32::MAX % b);
    loop {
        let r = OsRng.next_u32();
        if r < threshold {
            return (r % b) as usize;
        }
    }
}

pub fn generate_strong_password(length: usize, include_symbols: bool, passphrase: bool) -> String {
    if passphrase {
        let word_count = length.clamp(4, 8);
        let mut parts = Vec::with_capacity(word_count);
        for _ in 0..word_count {
            parts.push(PASSPHRASE_WORDS[uniform_index(PASSPHRASE_WORDS.len())].to_string());
        }
        let num = uniform_index(90) + 10;
        return format!("{}-{num}", parts.join("-"));
    }

    let len = length.clamp(12, 64);
    let mut pool = Vec::with_capacity(80);
    pool.extend_from_slice(PASSWORDS_UPPER);
    pool.extend_from_slice(PASSWORDS_LOWER);
    pool.extend_from_slice(PASSWORDS_DIGITS);
    if include_symbols {
        pool.extend_from_slice(PASSWORDS_SYMBOLS);
    }

    let mut chars = Vec::with_capacity(len);
    chars.push(PASSWORDS_UPPER[uniform_index(PASSWORDS_UPPER.len())]);
    chars.push(PASSWORDS_LOWER[uniform_index(PASSWORDS_LOWER.len())]);
    chars.push(PASSWORDS_DIGITS[uniform_index(PASSWORDS_DIGITS.len())]);
    if include_symbols {
        chars.push(PASSWORDS_SYMBOLS[uniform_index(PASSWORDS_SYMBOLS.len())]);
    }
    while chars.len() < len {
        chars.push(pool[uniform_index(pool.len())]);
    }
    for i in (1..chars.len()).rev() {
        let j = uniform_index(i + 1);
        chars.swap(i, j);
    }
    String::from_utf8(chars).expect("ASCII password pool")
}

// ---------------------------------------------------------------------------
// Cross-Platform Master Key Persistence (OS Keychain / Secret Service / 0600)
// ---------------------------------------------------------------------------

fn store_service_label(store_dir: &Path) -> String {
    let canon = fs::canonicalize(store_dir).unwrap_or_else(|_| store_dir.to_path_buf());
    let h = hkdf_sha256(
        canon.to_string_lossy().as_bytes(),
        b"egfx-keyring-svc",
        b"svc",
        6,
    );
    format!("egfx-browser-sync-{}", hex_encode(&h))
}

fn is_standard_user_profile_dir(store_dir: &Path) -> bool {
    let home = std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .unwrap_or_default();
    if home.is_empty() {
        return false;
    }
    let std_dir = PathBuf::from(home)
        .join(".emacs.d")
        .join("egfx-browser")
        .join("profile");
    let a = fs::canonicalize(store_dir).unwrap_or_else(|_| store_dir.to_path_buf());
    let b = fs::canonicalize(&std_dir).unwrap_or(std_dir);
    a == b
}

fn should_use_os_keyring(store_dir: &Path) -> bool {
    match std::env::var("EGFX_BROWSER_KEYRING_BACKEND")
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase()
        .as_str()
    {
        "file" | "memory" | "none" => false,
        "os" | "keychain" => true,
        _ => is_standard_user_profile_dir(store_dir),
    }
}

fn keyfile_path(store_dir: &Path) -> PathBuf {
    store_dir.join(".vault-master.key")
}

fn write_0600_keyfile(path: &Path, encoded: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension("key.tmp");
    {
        let mut f = fs::File::create(&tmp).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        }
        f.write_all(encoded.as_bytes()).map_err(|e| e.to_string())?;
        f.write_all(b"\n").map_err(|e| e.to_string())?;
        f.sync_all().map_err(|e| e.to_string())?;
    }
    fs::rename(&tmp, path).map_err(|e| e.to_string())
}

fn os_keyring_read(service: &str) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        let out = Command::new("/usr/bin/security")
            .args([
                "find-generic-password",
                "-w",
                "-s",
                service,
                "-a",
                "egfx-browser",
            ])
            .output()
            .ok()?;
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !s.is_empty() {
                return Some(s);
            }
        }
        None
    }
    #[cfg(target_os = "linux")]
    {
        let out = Command::new("secret-tool")
            .args(["lookup", "service", service, "account", "egfx-browser"])
            .output()
            .ok()?;
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !s.is_empty() {
                return Some(s);
            }
        }
        None
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = service;
        None
    }
}

fn os_keyring_write(service: &str, encoded: &str) -> bool {
    #[cfg(target_os = "macos")]
    {
        Command::new("/usr/bin/security")
            .args([
                "add-generic-password",
                "-U",
                "-s",
                service,
                "-a",
                "egfx-browser",
                "-w",
                encoded,
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    }
    #[cfg(target_os = "linux")]
    {
        if let Ok(mut child) = Command::new("secret-tool")
            .args([
                "store",
                "--label=egfx-browser Sync Key",
                "service",
                service,
                "account",
                "egfx-browser",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(encoded.as_bytes());
            }
            return child.wait().map(|s| s.success()).unwrap_or(false);
        }
        false
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (service, encoded);
        false
    }
}

/// Read existing persisted MasterKey for `store_dir`, if already initialized.
pub fn load_persisted_master_key(store_dir: &Path) -> Result<Option<(MasterKey, &'static str)>, String> {
    if let Ok(env_k) = std::env::var("EGFX_BROWSER_SYNC_KEY") {
        if !env_k.trim().is_empty() {
            return Ok(Some((MasterKey::decode(&env_k)?, "env")));
        }
    }
    if should_use_os_keyring(store_dir) {
        let svc = store_service_label(store_dir);
        if let Some(raw) = os_keyring_read(&svc) {
            if let Ok(k) = MasterKey::decode(&raw) {
                return Ok(Some((k, "os-keyring")));
            }
        }
    }
    let kf = keyfile_path(store_dir);
    if kf.is_file() {
        let raw = fs::read_to_string(&kf).map_err(|e| e.to_string())?;
        if !raw.trim().is_empty() {
            return Ok(Some((MasterKey::decode(&raw)?, "keyfile-0600")));
        }
    }
    Ok(None)
}

/// Persist `MasterKey` into OS keyring (when applicable) with `0600` local fallback.
pub fn persist_master_key(store_dir: &Path, key: &MasterKey) -> Result<&'static str, String> {
    if std::env::var("EGFX_BROWSER_KEYRING_BACKEND")
        .unwrap_or_default()
        .eq_ignore_ascii_case("memory")
    {
        return Ok("memory");
    }
    let encoded = key.encode();
    if should_use_os_keyring(store_dir) {
        let svc = store_service_label(store_dir);
        if os_keyring_write(&svc, &encoded) {
            // Remove any fallback keyfile once OS keyring succeeds.
            let _ = fs::remove_file(keyfile_path(store_dir));
            return Ok("os-keyring");
        }
    }
    write_0600_keyfile(&keyfile_path(store_dir), &encoded)?;
    Ok("keyfile-0600")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_master_key_base32_roundtrip_and_domain_separation() {
        let k = MasterKey::generate();
        let enc = k.encode();
        assert!(enc.starts_with("egfx-sync-v1:"));
        let dec = MasterKey::decode(&enc.to_uppercase()).expect("case-insensitive decode");
        assert_eq!(k.as_bytes(), dec.as_bytes());
        assert_eq!(k.account_id(), dec.account_id());

        let (b_enc, b_mac) = k.derive_bundle_keys();
        let (c_enc, c_mac) = k.derive_credential_keys();
        assert_ne!(b_enc, b_mac);
        assert_ne!(b_enc, c_enc);
        assert_ne!(b_mac, c_mac);
    }

    #[test]
    fn test_rfc5869_hkdf_sha256_vector_1() {
        let ikm = [0x0bu8; 22];
        let salt: Vec<u8> = (0x00u8..=0x0cu8).collect();
        let info: Vec<u8> = (0xf0u8..=0xf9u8).collect();
        let okm = hkdf_sha256(&ikm, &salt, &info, 42);
        assert_eq!(
            hex_encode(&okm),
            "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
        );
    }

    #[test]
    fn test_aead_seal_open_and_tamper_rejection() {
        let k = MasterKey::generate();
        let (ke, km) = k.derive_bundle_keys();
        let aad = b"EGSY-v1-header";
        let pt = b"secret browser password & bookmarks payload";
        let ct = aead_seal(&ke, &km, aad, pt);
        assert_eq!(aead_open(&ke, &km, aad, &ct).unwrap(), pt);

        // AAD tamper must fail
        assert!(aead_open(&ke, &km, b"EGSY-v1-headeX", &ct).is_err());

        // Ciphertext bit flip must fail
        let mut bad = ct.clone();
        bad[AEAD_NONCE_LEN + 3] ^= 0x01;
        assert!(aead_open(&ke, &km, aad, &bad).is_err());

        // Tag bit flip must fail
        let mut bad_tag = ct.clone();
        let last = bad_tag.len() - 1;
        bad_tag[last] ^= 0x80;
        assert!(aead_open(&ke, &km, aad, &bad_tag).is_err());

        // Wrong key must fail
        let k2 = MasterKey::generate();
        let (ke2, km2) = k2.derive_bundle_keys();
        assert!(aead_open(&ke2, &km2, aad, &ct).is_err());
    }

    #[test]
    fn test_rfc6238_totp_official_vectors() {
        // RFC 6238 Appendix B: ASCII seed "12345678901234567890" (20 bytes)
        let seed_b32 = base32_encode(b"12345678901234567890", true);
        let uri_sha1 = format!(
            "otpauth://totp/Test:alice?secret={seed_b32}&digits=8&period=30&algorithm=SHA1"
        );
        assert_eq!(generate_totp(&uri_sha1, 59).unwrap().code, "94287082");
        assert_eq!(
            generate_totp(&uri_sha1, 1_111_111_109).unwrap().code,
            "07081804"
        );
        assert_eq!(
            generate_totp(&uri_sha1, 2_000_000_000).unwrap().code,
            "69279037"
        );

        // SHA256 32-byte RFC 6238 seed
        let seed256 = base32_encode(b"12345678901234567890123456789012", true);
        let uri_sha256 = format!(
            "otpauth://totp/Test:alice?secret={seed256}&digits=8&period=30&algorithm=SHA256"
        );
        assert_eq!(generate_totp(&uri_sha256, 59).unwrap().code, "46119246");
    }
}
