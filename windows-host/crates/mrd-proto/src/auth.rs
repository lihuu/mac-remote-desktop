//! 设备认证与会话密钥协商。
//!
//! 与 Swift 端 `SecurityAuth.swift` 的 `AuthCrypto` 对齐：
//! - 长期身份：Ed25519（32 字节公钥 / 64 字节签名）
//! - 临时密钥：X25519
//! - 会话密钥：HKDF-SHA256(sharedSecret, salt=clientNonce||hostNonce, info="MRD-SESSION-KEY-V1")
//! - SAS 核对码：HKDF 4 字节 → u32 BE % 1_000_000 → 6 位十进制

pub use ed25519_dalek::SigningKey;
use ed25519_dalek::{Signature, Signer, Verifier, VerifyingKey};
use hkdf::Hkdf;
use rand_core::{OsRng, RngCore};
use sha2::{Digest, Sha256};
use x25519_dalek::{PublicKey, StaticSecret};

pub const HOST_CHALLENGE_PREFIX: &[u8] = b"MRD-AUTH-HOST-V1";
pub const CLIENT_PROOF_PREFIX: &[u8] = b"MRD-AUTH-CLIENT-V1";
pub const SAS_INFO: &[u8] = b"MRD-SAS-V1";
pub const SESSION_KEY_INFO: &[u8] = b"MRD-SESSION-KEY-V1";

/// 6 字节 SHA-256 → `XXXX-XXXX-XXXX`，全大写。
pub fn fingerprint(public_key: &[u8]) -> String {
    let digest = Sha256::digest(public_key);
    let mut out = String::with_capacity(14);
    for index in (0..6).step_by(2) {
        if index > 0 {
            out.push('-');
        }
        out.push_str(&format!("{:02X}{:02X}", digest[index], digest[index + 1]));
    }
    out
}

/// 完整 SHA-256 小写十六进制。
pub fn peer_id(public_key: &[u8]) -> String {
    Sha256::digest(public_key)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    OsRng.fill_bytes(&mut out);
    out
}

pub fn random_bytes_vec(length: usize) -> Vec<u8> {
    let mut out = vec![0u8; length];
    OsRng.fill_bytes(&mut out);
    out
}

pub fn generate_signing_key() -> SigningKey {
    SigningKey::generate(&mut OsRng)
}

pub fn signing_key_from_bytes(bytes: &[u8]) -> Option<SigningKey> {
    let seed: [u8; 32] = bytes.try_into().ok()?;
    Some(SigningKey::from_bytes(&seed))
}

pub fn signing_public_key_bytes(key: &SigningKey) -> [u8; 32] {
    key.verifying_key().to_bytes()
}

pub fn generate_ephemeral_secret() -> StaticSecret {
    StaticSecret::random_from_rng(OsRng)
}

pub fn ephemeral_public_key_bytes(secret: &StaticSecret) -> [u8; 32] {
    PublicKey::from(secret).to_bytes()
}

/// 从 32 字节原始私钥导出 X25519 公钥；方便跨语言向量测试使用。
pub fn ephemeral_public_key_from_bytes(private_key: &[u8]) -> Option<[u8; 32]> {
    let bytes: [u8; 32] = private_key.try_into().ok()?;
    Some(ephemeral_public_key_bytes(&StaticSecret::from(bytes)))
}

pub fn host_challenge_transcript(
    client_nonce: &[u8],
    host_nonce: &[u8],
    client_ephemeral_pub_key: &[u8],
    host_ephemeral_pub_key: &[u8],
    client_identity_pub_key: &[u8],
) -> Vec<u8> {
    let mut data = Vec::with_capacity(
        HOST_CHALLENGE_PREFIX.len()
            + client_nonce.len()
            + host_nonce.len()
            + client_ephemeral_pub_key.len()
            + host_ephemeral_pub_key.len()
            + client_identity_pub_key.len(),
    );
    data.extend_from_slice(HOST_CHALLENGE_PREFIX);
    data.extend_from_slice(client_nonce);
    data.extend_from_slice(host_nonce);
    data.extend_from_slice(client_ephemeral_pub_key);
    data.extend_from_slice(host_ephemeral_pub_key);
    data.extend_from_slice(client_identity_pub_key);
    data
}

pub fn client_proof_transcript(
    client_nonce: &[u8],
    host_nonce: &[u8],
    client_ephemeral_pub_key: &[u8],
    host_ephemeral_pub_key: &[u8],
    host_identity_pub_key: &[u8],
) -> Vec<u8> {
    let mut data = Vec::with_capacity(
        CLIENT_PROOF_PREFIX.len()
            + client_nonce.len()
            + host_nonce.len()
            + client_ephemeral_pub_key.len()
            + host_ephemeral_pub_key.len()
            + host_identity_pub_key.len(),
    );
    data.extend_from_slice(CLIENT_PROOF_PREFIX);
    data.extend_from_slice(client_nonce);
    data.extend_from_slice(host_nonce);
    data.extend_from_slice(client_ephemeral_pub_key);
    data.extend_from_slice(host_ephemeral_pub_key);
    data.extend_from_slice(host_identity_pub_key);
    data
}

pub fn sign(private_key: &SigningKey, message: &[u8]) -> [u8; 64] {
    private_key.sign(message).to_bytes()
}

pub fn verify(public_key: &[u8], signature: &[u8], message: &[u8]) -> bool {
    let Ok(public_bytes) = <[u8; 32]>::try_from(public_key) else {
        return false;
    };
    let Ok(verifying_key) = VerifyingKey::from_bytes(&public_bytes) else {
        return false;
    };
    let Ok(signature_bytes) = <[u8; 64]>::try_from(signature) else {
        return false;
    };
    verifying_key
        .verify(message, &Signature::from_bytes(&signature_bytes))
        .is_ok()
}

pub fn compute_shared_secret(
    private_key: &StaticSecret,
    peer_ephemeral_public_key: &[u8],
) -> Option<[u8; 32]> {
    let peer_bytes: [u8; 32] = peer_ephemeral_public_key.try_into().ok()?;
    let peer = PublicKey::from(peer_bytes);
    Some(private_key.diffie_hellman(&peer).to_bytes())
}

/// 从 32 字节原始私钥计算共享密钥；方便跨语言向量测试使用。
pub fn compute_shared_secret_from_bytes(
    private_key: &[u8],
    peer_ephemeral_public_key: &[u8],
) -> Option<[u8; 32]> {
    let private_bytes: [u8; 32] = private_key.try_into().ok()?;
    let secret = StaticSecret::from(private_bytes);
    compute_shared_secret(&secret, peer_ephemeral_public_key)
}

pub fn compute_sas_code(
    shared_secret: &[u8],
    client_nonce: &[u8],
    host_nonce: &[u8],
) -> Option<String> {
    let mut salt = Vec::with_capacity(client_nonce.len() + host_nonce.len());
    salt.extend_from_slice(client_nonce);
    salt.extend_from_slice(host_nonce);

    let hkdf = Hkdf::<Sha256>::new(Some(salt.as_slice()), shared_secret);
    let mut okm = [0u8; 4];
    hkdf.expand(SAS_INFO, &mut okm).ok()?;
    let value = u32::from_be_bytes(okm) % 1_000_000;
    Some(format!("{value:06}"))
}

pub fn derive_session_key(
    shared_secret: &[u8],
    client_nonce: &[u8],
    host_nonce: &[u8],
) -> [u8; 32] {
    let mut salt = Vec::with_capacity(client_nonce.len() + host_nonce.len());
    salt.extend_from_slice(client_nonce);
    salt.extend_from_slice(host_nonce);

    let hkdf = Hkdf::<Sha256>::new(Some(salt.as_slice()), shared_secret);
    let mut okm = [0u8; 32];
    hkdf.expand(SESSION_KEY_INFO, &mut okm)
        .expect("32 bytes is a valid HKDF output length");
    okm
}

pub fn formatted_sas_code(raw: &str) -> String {
    if raw.len() == 6 {
        format!("{} {}", &raw[..3], &raw[3..])
    } else {
        raw.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ed25519_rfc8032_vector() {
        let seed = hex::decode("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
            .unwrap();
        let key = signing_key_from_bytes(&seed).unwrap();
        assert_eq!(
            hex::encode(signing_public_key_bytes(&key)),
            "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
        );
        let signature = sign(&key, b"");
        assert_eq!(
            hex::encode(signature),
            "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
        );
        assert!(verify(&signing_public_key_bytes(&key), &signature, b""));
        assert!(!verify(
            &signing_public_key_bytes(&key),
            &signature,
            b"tampered"
        ));
    }

    #[test]
    fn x25519_rfc7748_vector() {
        let alice_private =
            hex::decode("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
                .unwrap();
        let bob_private =
            hex::decode("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
                .unwrap();

        let alice = StaticSecret::from(<[u8; 32]>::try_from(alice_private).unwrap());
        let bob = StaticSecret::from(<[u8; 32]>::try_from(bob_private).unwrap());

        assert_eq!(
            hex::encode(ephemeral_public_key_bytes(&alice)),
            "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"
        );
        assert_eq!(
            hex::encode(ephemeral_public_key_bytes(&bob)),
            "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"
        );

        let shared_ab = compute_shared_secret(&alice, &ephemeral_public_key_bytes(&bob)).unwrap();
        let shared_ba = compute_shared_secret(&bob, &ephemeral_public_key_bytes(&alice)).unwrap();
        assert_eq!(shared_ab, shared_ba);
        assert_eq!(
            hex::encode(shared_ab),
            "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"
        );
    }

    #[test]
    fn sas_and_session_key_are_symmetric() {
        let alice = generate_ephemeral_secret();
        let bob = generate_ephemeral_secret();
        let client_nonce = [1u8; 16];
        let host_nonce = [2u8; 16];

        let shared_a = compute_shared_secret(&alice, &ephemeral_public_key_bytes(&bob)).unwrap();
        let shared_b = compute_shared_secret(&bob, &ephemeral_public_key_bytes(&alice)).unwrap();
        assert_eq!(shared_a, shared_b);

        let sas_a = compute_sas_code(&shared_a, &client_nonce, &host_nonce).unwrap();
        let sas_b = compute_sas_code(&shared_b, &client_nonce, &host_nonce).unwrap();
        assert_eq!(sas_a, sas_b);
        assert_eq!(sas_a.len(), 6);
        assert!(sas_a.chars().all(|c| c.is_ascii_digit()));

        assert_eq!(
            derive_session_key(&shared_a, &client_nonce, &host_nonce),
            derive_session_key(&shared_b, &client_nonce, &host_nonce)
        );
    }

    #[test]
    fn transcript_layout_and_fingerprint() {
        let transcript = host_challenge_transcript(b"cn", b"hn", b"ce", b"he", b"cp");
        assert!(transcript.starts_with(HOST_CHALLENGE_PREFIX));
        assert_eq!(&transcript[HOST_CHALLENGE_PREFIX.len()..], b"cnhncehecp");

        let fingerprint = fingerprint(&[0u8; 32]);
        assert_eq!(fingerprint.len(), 14);
        assert_eq!(fingerprint.chars().filter(|c| *c == '-').count(), 2);
        assert!(
            fingerprint
                .chars()
                .all(|c| c.is_ascii_hexdigit() || c == '-')
        );

        assert_eq!(formatted_sas_code("482915"), "482 915");
        assert_eq!(formatted_sas_code("abc"), "abc");
    }
}
