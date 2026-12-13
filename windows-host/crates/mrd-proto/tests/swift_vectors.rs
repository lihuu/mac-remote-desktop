//! 跨语言向量测试：Rust 实现必须与 Swift/CryptoKit 参考实现逐字节一致。
//!
//! 向量由 `docs/protocol/vectors/generate_vectors.swift` 生成。

use mrd_proto::{
    ControlMessage, ControlMessageCodec, PacketHeader, SessionCipher,
    auth::{
        compute_sas_code, compute_shared_secret_from_bytes, derive_session_key,
        ephemeral_public_key_from_bytes, fingerprint, host_challenge_transcript, peer_id,
        signing_key_from_bytes, signing_public_key_bytes, verify,
    },
    crypto::derive_channel_key,
};
use serde_json::Value;

fn load_vectors() -> Value {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../docs/protocol/vectors/auth_vectors.json"
    );
    let text = std::fs::read_to_string(path).expect("读取 Swift 参考向量失败");
    serde_json::from_str(&text).expect("解析向量 JSON 失败")
}

fn hex_text(value: &Value) -> Vec<u8> {
    hex::decode(value.as_str().expect("向量字段应为字符串")).expect("向量不是合法 hex")
}

fn text(value: &Value) -> &str {
    value.as_str().expect("向量字段应为字符串")
}

#[test]
fn identity_transcripts_and_signatures_match_swift() {
    let v = load_vectors();
    let identity = &v["identity"];
    let ephemeral = &v["ephemeral"];

    let host_seed = hex_text(&identity["host_seed"]);
    let client_seed = hex_text(&identity["client_seed"]);
    let host_key = signing_key_from_bytes(&host_seed).unwrap();
    let client_key = signing_key_from_bytes(&client_seed).unwrap();

    assert_eq!(
        hex::encode(signing_public_key_bytes(&host_key)),
        text(&identity["host_pub"])
    );
    assert_eq!(
        hex::encode(signing_public_key_bytes(&client_key)),
        text(&identity["client_pub"])
    );
    assert_eq!(
        fingerprint(&signing_public_key_bytes(&host_key)),
        text(&identity["host_fingerprint"])
    );
    assert_eq!(
        peer_id(&signing_public_key_bytes(&host_key)),
        text(&identity["host_peer_id"])
    );

    let host_pub = hex_text(&identity["host_pub"]);
    let client_pub = hex_text(&identity["client_pub"]);
    let host_ephemeral_pub = hex_text(&ephemeral["host_pub"]);
    let client_ephemeral_pub = hex_text(&ephemeral["client_pub"]);

    assert_eq!(
        hex::encode(ephemeral_public_key_from_bytes(&hex_text(&ephemeral["host_priv"])).unwrap()),
        text(&ephemeral["host_pub"])
    );
    assert_eq!(
        hex::encode(ephemeral_public_key_from_bytes(&hex_text(&ephemeral["client_priv"])).unwrap()),
        text(&ephemeral["client_pub"])
    );

    let nonces = &v["nonces"];
    let client_nonce = hex_text(&nonces["client"]);
    let host_nonce = hex_text(&nonces["host"]);

    let host_transcript = host_challenge_transcript(
        &client_nonce,
        &host_nonce,
        &client_ephemeral_pub,
        &host_ephemeral_pub,
        &client_pub,
    );
    assert_eq!(
        hex::encode(&host_transcript),
        text(&v["transcripts"]["host"])
    );

    let client_transcript = mrd_proto::client_proof_transcript(
        &client_nonce,
        &host_nonce,
        &client_ephemeral_pub,
        &host_ephemeral_pub,
        &host_pub,
    );
    assert_eq!(
        hex::encode(&client_transcript),
        text(&v["transcripts"]["client"])
    );

    let host_signature = hex_text(&v["signatures"]["host"]);
    let client_signature = hex_text(&v["signatures"]["client"]);
    assert!(verify(&host_pub, &host_signature, &host_transcript));
    assert!(verify(&client_pub, &client_signature, &client_transcript));
    assert!(!verify(&client_pub, &host_signature, &host_transcript));
}

#[test]
fn shared_secret_sas_and_session_key_match_swift() {
    let v = load_vectors();
    let ephemeral = &v["ephemeral"];
    let nonces = &v["nonces"];

    let host_shared = compute_shared_secret_from_bytes(
        &hex_text(&ephemeral["host_priv"]),
        &hex_text(&ephemeral["client_pub"]),
    )
    .unwrap();
    let client_shared = compute_shared_secret_from_bytes(
        &hex_text(&ephemeral["client_priv"]),
        &hex_text(&ephemeral["host_pub"]),
    )
    .unwrap();

    assert_eq!(host_shared, client_shared);
    assert_eq!(hex::encode(host_shared), text(&v["shared_secret"]));

    let client_nonce = hex_text(&nonces["client"]);
    let host_nonce = hex_text(&nonces["host"]);
    assert_eq!(
        compute_sas_code(&host_shared, &client_nonce, &host_nonce).unwrap(),
        text(&v["sas"])
    );
    assert_eq!(
        hex::encode(derive_session_key(&host_shared, &client_nonce, &host_nonce)),
        text(&v["session_key"])
    );

    let session_key = hex_text(&v["session_key"]);
    for channel in ["CTRL", "VIDEO", "AUDIO", "FILE"] {
        for direction in ["host", "client"] {
            let expected = &v["channel_keys"][channel][direction];
            let actual = derive_channel_key(
                &session_key,
                &format!("{channel}-{}", direction.to_uppercase()),
            );
            assert_eq!(
                hex::encode(actual),
                text(expected),
                "channel={channel} direction={direction}"
            );
        }
    }
}

#[test]
fn aes_gcm_frames_match_swift() {
    let v = load_vectors();
    let session_key = hex_text(&v["session_key"]);
    let cipher = &v["cipher"];

    let video = SessionCipher::new(&session_key, "VIDEO", true);
    let video_aad = text(&cipher["video_aad_utf8"]).as_bytes();
    let seal0 = video
        .seal(text(&cipher["video_plaintext_utf8"]).as_bytes(), video_aad)
        .unwrap();
    let seal1 = video
        .seal(text(&cipher["video_second_utf8"]).as_bytes(), video_aad)
        .unwrap();
    assert_eq!(hex::encode(seal0), text(&cipher["video_host_seal_0"]));
    assert_eq!(hex::encode(seal1), text(&cipher["video_host_seal_1"]));

    let ctrl = SessionCipher::new(&session_key, "CTRL", true);
    let ctrl_json = text(&cipher["ctrl_plaintext_json"]).as_bytes();
    assert_eq!(
        hex::encode(ctrl.seal(ctrl_json, &[]).unwrap()),
        text(&cipher["ctrl_host_seal_0"])
    );

    let file = SessionCipher::new(&session_key, "FILE", false);
    assert_eq!(
        hex::encode(file.seal(b"abc123", &[3]).unwrap()),
        text(&cipher["file_client_seal_0"])
    );
}

#[test]
fn packet_header_matches_swift() {
    let v = load_vectors();
    let expected = &v["packet_header"];

    let header = PacketHeader {
        packet_type: expected["type"].as_u64().unwrap() as u8,
        flags: expected["flags"].as_u64().unwrap() as u8,
        frag_index: expected["frag_index"].as_u64().unwrap() as u16,
        frag_count: expected["frag_count"].as_u64().unwrap() as u16,
        frame_id: expected["frame_id"].as_u64().unwrap() as u32,
        timestamp: expected["timestamp"].as_u64().unwrap(),
        total_length: expected["total_length"].as_u64().unwrap() as u32,
        encode_micros: expected["encode_micros"].as_u64().unwrap() as u16,
    };

    assert_eq!(hex::encode(header.encode()), text(&expected["hex"]));
    assert_eq!(PacketHeader::decode(&header.encode()), Some(header));
}

#[test]
fn swift_json_fixture_decodes() {
    // 由 Swift JSONEncoder 产生的典型消息；Rust 必须能解出同样的字段。
    let fixture = br#"{"type":"hello","name":"Mac mini","host":"192.168.1.2","udpPort":59101,"controlPort":59100,"filePort":59102,"audioPort":59103,"candidates":[{"kind":"lan","iface":"en0","host":"192.168.1.2"}]}"#;
    let message: ControlMessage = serde_json::from_slice(fixture).unwrap();
    assert_eq!(message.r#type, "hello");
    assert_eq!(message.name.as_deref(), Some("Mac mini"));
    assert_eq!(message.udpPort, Some(59101));
    assert_eq!(message.candidates.as_ref().unwrap()[0].iface, "en0");

    // Rust 编码后应能重新解回同样的值。
    let encoded = ControlMessageCodec::frame(&message).unwrap();
    let mut framer = mrd_proto::MessageFramer::new();
    let frames = framer.append(&encoded);
    assert_eq!(frames.len(), 1);
    let decoded = ControlMessageCodec::decode(&frames[0]).unwrap();
    assert_eq!(decoded, message);
}
