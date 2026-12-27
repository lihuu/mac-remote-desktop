//
//  generate_vectors.swift
//  MacRemoteDesktop / protocol test-vector generator
//
//  用 Swift/CryptoKit 作为参考实现，生成固定输入的协议向量。
//  Rust 端 `mrd-proto` 的集成测试会读取同一份 JSON，确保两边字节级一致。
//
//  运行（仓库根目录）：
//    swift docs/protocol/vectors/generate_vectors.swift > docs/protocol/vectors/auth_vectors.json
//
//  注意：脚本里的 AuthCrypto / SessionAESGCMCipher 是 SecurityAuth.swift 的等价副本，
//  只用于生成向量；应用本身仍以 RemoteDesktop/SecurityAuth.swift 为准。
//

import Foundation
import CryptoKit

// MARK: - 参考实现（与 SecurityAuth.swift 对齐）

enum AuthCrypto {
    static func fingerprint(for publicKeyData: Data) -> String {
        let digest = SHA256.hash(data: publicKeyData)
        let bytes = Array(digest.prefix(6))
        return stride(from: 0, to: bytes.count, by: 2).map { index in
            String(format: "%02X%02X", bytes[index], bytes[index + 1])
        }.joined(separator: "-")
    }

    static func peerID(for publicKeyData: Data) -> String {
        SHA256.hash(data: publicKeyData).map { String(format: "%02x", $0) }.joined()
    }

    static func hostChallengeTranscript(
        clientNonce: Data,
        hostNonce: Data,
        clientEphemeralPubKey: Data,
        hostEphemeralPubKey: Data,
        clientIdentityPubKey: Data
    ) -> Data {
        var data = Data("MRD-AUTH-HOST-V1".utf8)
        data.append(clientNonce)
        data.append(hostNonce)
        data.append(clientEphemeralPubKey)
        data.append(hostEphemeralPubKey)
        data.append(clientIdentityPubKey)
        return data
    }

    static func clientProofTranscript(
        clientNonce: Data,
        hostNonce: Data,
        clientEphemeralPubKey: Data,
        hostEphemeralPubKey: Data,
        hostIdentityPubKey: Data
    ) -> Data {
        var data = Data("MRD-AUTH-CLIENT-V1".utf8)
        data.append(clientNonce)
        data.append(hostNonce)
        data.append(clientEphemeralPubKey)
        data.append(hostEphemeralPubKey)
        data.append(hostIdentityPubKey)
        return data
    }

    static func sign(privateKey: Curve25519.Signing.PrivateKey, message: Data) -> Data? {
        try? privateKey.signature(for: message)
    }

    static func computeSharedSecret(
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        peerEphemeralPublicKeyData: Data
    ) -> SharedSecret? {
        guard let peerPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEphemeralPublicKeyData) else {
            return nil
        }
        return try? privateKey.sharedSecretFromKeyAgreement(with: peerPub)
    }

    static func computeSASCode(
        sharedSecret: SharedSecret,
        clientNonce: Data,
        hostNonce: Data
    ) -> String {
        let salt = clientNonce + hostNonce
        let key = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("MRD-SAS-V1".utf8),
            outputByteCount: 4
        )
        let bytes = key.withUnsafeBytes { Array($0) }
        let value = (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
        return String(format: "%06u", value % 1_000_000)
    }

    static func deriveSessionKey(
        sharedSecret: SharedSecret,
        clientNonce: Data,
        hostNonce: Data
    ) -> Data {
        let salt = clientNonce + hostNonce
        let key = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("MRD-SESSION-KEY-V1".utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    static func deriveChannelKey(sessionKey: Data, label: String) -> SymmetricKey {
        let ikm = SymmetricKey(data: sessionKey)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("MRD-CHANNEL-SALT-V1".utf8),
            info: Data(label.utf8),
            outputByteCount: 32
        )
    }
}

final class SessionAESGCMCipher {
    private static let hostToClientPrefix: [UInt8] = [0x48, 0x32, 0x43, 0x21] // "H2C!"
    private static let clientToHostPrefix: [UInt8] = [0x43, 0x32, 0x48, 0x21] // "C2H!"

    private let sendKey: SymmetricKey
    private let sendPrefix: [UInt8]
    private var sendCounter: UInt64 = 1

    init(sessionKey: Data, channel: String, isHost: Bool) {
        let hostKey = AuthCrypto.deriveChannelKey(sessionKey: sessionKey, label: "\(channel)-HOST")
        let clientKey = AuthCrypto.deriveChannelKey(sessionKey: sessionKey, label: "\(channel)-CLIENT")
        if isHost {
            self.sendKey = hostKey
            self.sendPrefix = Self.hostToClientPrefix
        } else {
            self.sendKey = clientKey
            self.sendPrefix = Self.clientToHostPrefix
        }
    }

    func seal<Plaintext: DataProtocol>(_ plaintext: Plaintext, authenticating aad: Data = Data()) -> Data? {
        let counter = sendCounter
        sendCounter &+= 1
        guard let nonce = Self.makeNonce(prefix: sendPrefix, counter: counter),
              let sealed = try? AES.GCM.seal(plaintext, using: sendKey, nonce: nonce, authenticating: aad) else {
            return nil
        }
        var output = Data(capacity: 8 + sealed.ciphertext.count + sealed.tag.count)
        var counterBE = counter.bigEndian
        Swift.withUnsafeBytes(of: &counterBE) { output.append(contentsOf: $0) }
        output.append(sealed.ciphertext)
        output.append(sealed.tag)
        return output
    }

    private static func makeNonce(prefix: [UInt8], counter: UInt64) -> AES.GCM.Nonce? {
        var bytes = Data(prefix)
        var counterBE = counter.bigEndian
        Swift.withUnsafeBytes(of: &counterBE) { bytes.append(contentsOf: $0) }
        return try? AES.GCM.Nonce(data: bytes)
    }
}

// MARK: - 固定输入

func makeBytes(_ range: ClosedRange<UInt8>) -> Data {
    Data(Array(range))
}

func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func keyHex(_ key: SymmetricKey) -> String {
    key.withUnsafeBytes { hex(Data($0)) }
}

let hostSeed = makeBytes(0x01...0x20)
let clientSeed = makeBytes(0x21...0x40)
let hostEphemeralSeed = makeBytes(0x41...0x60)
let clientEphemeralSeed = makeBytes(0x61...0x80)
let clientNonce = makeBytes(0xA0...0xAF)
let hostNonce = makeBytes(0xB0...0xBF)

let hostIdentity = try! Curve25519.Signing.PrivateKey(rawRepresentation: hostSeed)
let clientIdentity = try! Curve25519.Signing.PrivateKey(rawRepresentation: clientSeed)
let hostEphemeral = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hostEphemeralSeed)
let clientEphemeral = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: clientEphemeralSeed)

let hostPub = hostIdentity.publicKey.rawRepresentation
let clientPub = clientIdentity.publicKey.rawRepresentation
let hostEphemeralPub = hostEphemeral.publicKey.rawRepresentation
let clientEphemeralPub = clientEphemeral.publicKey.rawRepresentation

let hostTranscript = AuthCrypto.hostChallengeTranscript(
    clientNonce: clientNonce,
    hostNonce: hostNonce,
    clientEphemeralPubKey: clientEphemeralPub,
    hostEphemeralPubKey: hostEphemeralPub,
    clientIdentityPubKey: clientPub
)
let clientTranscript = AuthCrypto.clientProofTranscript(
    clientNonce: clientNonce,
    hostNonce: hostNonce,
    clientEphemeralPubKey: clientEphemeralPub,
    hostEphemeralPubKey: hostEphemeralPub,
    hostIdentityPubKey: hostPub
)
let hostSignature = AuthCrypto.sign(privateKey: hostIdentity, message: hostTranscript)!
let clientSignature = AuthCrypto.sign(privateKey: clientIdentity, message: clientTranscript)!

let hostShared = AuthCrypto.computeSharedSecret(
    privateKey: hostEphemeral,
    peerEphemeralPublicKeyData: clientEphemeralPub
)!
let clientShared = AuthCrypto.computeSharedSecret(
    privateKey: clientEphemeral,
    peerEphemeralPublicKeyData: hostEphemeralPub
)!
let sharedBytes = hostShared.withUnsafeBytes { Data($0) }

let sas = AuthCrypto.computeSASCode(sharedSecret: hostShared, clientNonce: clientNonce, hostNonce: hostNonce)
let sessionKey = AuthCrypto.deriveSessionKey(sharedSecret: hostShared, clientNonce: clientNonce, hostNonce: hostNonce)

var channelKeys: [String: Any] = [:]
for channel in ["CTRL", "VIDEO", "AUDIO", "FILE"] {
    channelKeys[channel] = [
        "host": keyHex(AuthCrypto.deriveChannelKey(sessionKey: sessionKey, label: "\(channel)-HOST")),
        "client": keyHex(AuthCrypto.deriveChannelKey(sessionKey: sessionKey, label: "\(channel)-CLIENT")),
    ]
}

let videoCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "VIDEO", isHost: true)
let videoPlaintext = Data("hevc-idr-frame-payload".utf8)
let videoAAD = Data("hdr-28-bytes".utf8)
let videoSeal0 = videoCipher.seal(videoPlaintext, authenticating: videoAAD)!
let videoSeal1 = videoCipher.seal(Data("second-frame".utf8), authenticating: videoAAD)!

let ctrlCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "CTRL", isHost: true)
let ctrlJSON = Data(#"{"type":"hello","host":"192.168.1.2","udpPort":59101}"#.utf8)
let ctrlSeal0 = ctrlCipher.seal(ctrlJSON)!

let fileCipher = SessionAESGCMCipher(sessionKey: sessionKey, channel: "FILE", isHost: false)
let fileSeal0 = fileCipher.seal(Data("abc123".utf8), authenticating: Data([3]))!

// PacketHeader: 28 字节大端
var packet = Data(count: 28)
func storeU32BE(_ value: UInt32, at offset: Int) {
    var be = value.bigEndian
    Swift.withUnsafeBytes(of: &be) { packet.replaceSubrange(offset..<(offset + 4), with: $0) }
}
func storeU16BE(_ value: UInt16, at offset: Int) {
    var be = value.bigEndian
    Swift.withUnsafeBytes(of: &be) { packet.replaceSubrange(offset..<(offset + 2), with: $0) }
}
func storeU64BE(_ value: UInt64, at offset: Int) {
    var be = value.bigEndian
    Swift.withUnsafeBytes(of: &be) { packet.replaceSubrange(offset..<(offset + 8), with: $0) }
}
storeU32BE(0x4D52_4431, at: 0)
packet[4] = 1
packet[5] = 1
storeU16BE(0, at: 6)
storeU16BE(1, at: 8)
storeU32BE(42, at: 10)
storeU64BE(1_234_567_890, at: 14)
storeU32BE(4096, at: 22)
storeU16BE(15_900, at: 26)

// MARK: - 输出 JSON

let root: [String: Any] = [
    "protocol": 2,
    "note": "Generated by docs/protocol/vectors/generate_vectors.swift using CryptoKit; do not edit by hand.",
    "identity": [
        "host_seed": hex(hostSeed),
        "host_pub": hex(hostPub),
        "host_fingerprint": AuthCrypto.fingerprint(for: hostPub),
        "host_peer_id": AuthCrypto.peerID(for: hostPub),
        "client_seed": hex(clientSeed),
        "client_pub": hex(clientPub),
        "client_fingerprint": AuthCrypto.fingerprint(for: clientPub),
        "client_peer_id": AuthCrypto.peerID(for: clientPub),
    ],
    "ephemeral": [
        "host_priv": hex(hostEphemeralSeed),
        "host_pub": hex(hostEphemeralPub),
        "client_priv": hex(clientEphemeralSeed),
        "client_pub": hex(clientEphemeralPub),
    ],
    "nonces": [
        "client": hex(clientNonce),
        "host": hex(hostNonce),
    ],
    "transcripts": [
        "host": hex(hostTranscript),
        "client": hex(clientTranscript),
    ],
    "signatures": [
        "host": hex(hostSignature),
        "client": hex(clientSignature),
    ],
    "shared_secret": hex(sharedBytes),
    "sas": sas,
    "session_key": hex(sessionKey),
    "channel_keys": channelKeys,
    "cipher": [
        "video_plaintext_utf8": String(data: videoPlaintext, encoding: .utf8)!,
        "video_second_utf8": "second-frame",
        "video_aad_utf8": String(data: videoAAD, encoding: .utf8)!,
        "video_host_seal_0": hex(videoSeal0),
        "video_host_seal_1": hex(videoSeal1),
        "ctrl_plaintext_json": String(data: ctrlJSON, encoding: .utf8)!,
        "ctrl_host_seal_0": hex(ctrlSeal0),
        "file_plaintext_utf8": "abc123",
        "file_aad_hex": "03",
        "file_client_seal_0": hex(fileSeal0),
    ],
    "packet_header": [
        "type": 1,
        "flags": 1,
        "frag_index": 0,
        "frag_count": 1,
        "frame_id": 42,
        "timestamp": 1_234_567_890,
        "total_length": 4096,
        "encode_micros": 15_900,
        "hex": hex(packet),
    ],
]

let output = try! JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
FileHandle.standardOutput.write(output)
FileHandle.standardOutput.write(Data("\n".utf8))
