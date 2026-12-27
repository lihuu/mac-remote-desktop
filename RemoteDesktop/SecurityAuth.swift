//
//  SecurityAuth.swift
//  MacRemoteDesktop
//
//  设备身份密钥对（App 专属 Ed25519）、信任白名单、一次性临时配对码、
//  双向认证密码学原语（SAS 核对码 / X25519 密钥协商 / AES-GCM 通道加密）
//  以及防爆破限流。
//

import Foundation
import CryptoKit
import Security

// MARK: - 密码学原语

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

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        if status != errSecSuccess {
            for idx in 0..<count {
                data[idx] = UInt8.random(in: 0...255)
            }
        }
        return data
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

    static func verify(publicKeyData: Data, signature: Data, message: Data) -> Bool {
        guard let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData) else {
            return false
        }
        return pubKey.isValidSignature(signature, for: message)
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

    static func formattedSASCode(_ raw: String) -> String {
        guard raw.count == 6 else { return raw }
        let mid = raw.index(raw.startIndex, offsetBy: 3)
        return "\(raw[..<mid]) \(raw[mid...])"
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

// MARK: - 通道 AES-GCM 对称加解密（控制/视频/文件统一使用，单调递增 nonce 防重放）

final class SessionAESGCMCipher: @unchecked Sendable {
    private typealias NoncePrefix = (UInt8, UInt8, UInt8, UInt8)

    private static let hostToClientPrefix: NoncePrefix = (0x48, 0x32, 0x43, 0x21) // "H2C!"
    private static let clientToHostPrefix: NoncePrefix = (0x43, 0x32, 0x48, 0x21) // "C2H!"

    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private let sendPrefix: NoncePrefix
    private let recvPrefix: NoncePrefix
    private let lock = NSLock()
    private var sendCounter: UInt64 = 1
    private var expectedRecvCounter: UInt64 = 1

    init(
        sessionKey: Data,
        channel: String,
        isHost: Bool
    ) {
        let hostKey = AuthCrypto.deriveChannelKey(sessionKey: sessionKey, label: "\(channel)-HOST")
        let clientKey = AuthCrypto.deriveChannelKey(sessionKey: sessionKey, label: "\(channel)-CLIENT")
        if isHost {
            self.sendKey = hostKey
            self.recvKey = clientKey
            self.sendPrefix = Self.hostToClientPrefix
            self.recvPrefix = Self.clientToHostPrefix
        } else {
            self.sendKey = clientKey
            self.recvKey = hostKey
            self.sendPrefix = Self.clientToHostPrefix
            self.recvPrefix = Self.hostToClientPrefix
        }
    }

    /// 封装格式：[8B counter BE][ciphertext + 16B tag]
    func seal<Plaintext: DataProtocol>(_ plaintext: Plaintext, authenticating aad: Data = Data()) -> Data? {
        lock.lock()
        let counter = sendCounter
        sendCounter &+= 1
        lock.unlock()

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

    func open(_ sealedData: Data, authenticating aad: Data = Data()) -> Data? {
        guard sealedData.count >= 8 + 16 else { return nil }
        let counter = sealedData.readU64BE(0)

        let payloadStart = sealedData.index(sealedData.startIndex, offsetBy: 8)
        let tagStart = sealedData.index(sealedData.endIndex, offsetBy: -16)
        let ciphertext = sealedData[payloadStart..<tagStart]
        let tag = sealedData[tagStart..<sealedData.endIndex]

        guard let nonce = Self.makeNonce(prefix: recvPrefix, counter: counter),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag) else {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }
        guard counter >= expectedRecvCounter else {
            return nil
        }
        guard let plaintext = try? AES.GCM.open(box, using: recvKey, authenticating: aad) else {
            return nil
        }
        expectedRecvCounter = counter &+ 1
        return plaintext
    }

    private static func makeNonce(prefix: NoncePrefix, counter: UInt64) -> AES.GCM.Nonce? {
        var bytes = (
            prefix.0, prefix.1, prefix.2, prefix.3,
            UInt8((counter >> 56) & 0xFF),
            UInt8((counter >> 48) & 0xFF),
            UInt8((counter >> 40) & 0xFF),
            UInt8((counter >> 32) & 0xFF),
            UInt8((counter >> 24) & 0xFF),
            UInt8((counter >> 16) & 0xFF),
            UInt8((counter >> 8) & 0xFF),
            UInt8(counter & 0xFF)
        )
        return Swift.withUnsafeBytes(of: &bytes) { raw in
            try? AES.GCM.Nonce(data: raw)
        }
    }
}

// MARK: - 设备长期身份（Ed25519 私钥）

protocol DeviceIdentityStoring: Sendable {
    func loadOrCreatePrivateKey() -> Curve25519.Signing.PrivateKey
}

extension DeviceIdentityStoring {
    func publicKeyData() -> Data {
        loadOrCreatePrivateKey().publicKey.rawRepresentation
    }

    func fingerprint() -> String {
        AuthCrypto.fingerprint(for: publicKeyData())
    }
}

final class InMemoryDeviceIdentityStore: DeviceIdentityStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Curve25519.Signing.PrivateKey // gitleaks:allow

    init(privateKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey()) { // gitleaks:allow
        self.key = privateKey
    }

    func loadOrCreatePrivateKey() -> Curve25519.Signing.PrivateKey {
        lock.lock()
        defer { lock.unlock() }
        return key
    }
}

final class FileDeviceIdentityStore: DeviceIdentityStoring, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private var cached: Curve25519.Signing.PrivateKey?

    static var defaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("MacRemoteDesktop", isDirectory: true)
            .appendingPathComponent("device_identity.key")
    }

    init(fileURL: URL = FileDeviceIdentityStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    func loadOrCreatePrivateKey() -> Curve25519.Signing.PrivateKey {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }

        if let data = try? Data(contentsOf: fileURL),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) {
            cached = key
            return key
        }

        let created = Curve25519.Signing.PrivateKey()
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? created.rawRepresentation.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        cached = created
        return created
    }
}

// MARK: - 已信任设备白名单

enum PeerRole: String, Codable, Equatable, Sendable {
    case client
    case host
}

enum TrustSource: String, Codable, Equatable, Sendable {
    case bridge
    case approval
    case pairingCode

    var title: String {
        switch self {
        case .bridge: return "雷雳网桥"
        case .approval: return "弹窗确认"
        case .pairingCode: return "配对码"
        }
    }
}

struct TrustedPeerRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(role.rawValue):\(peerID)" }
    let peerID: String
    let publicKeyBase64: String
    let fingerprint: String
    var deviceName: String
    let role: PeerRole
    var trustSource: TrustSource
    let addedAt: Date
    var lastSeenAt: Date
}

enum HostTrustEvaluation: Equatable {
    case trusted(TrustedPeerRecord)
    case unknown
    case keyMismatch(expected: TrustedPeerRecord, actualFingerprint: String)
}

protocol TrustedPeerStoring: Sendable {
    func allPeers() -> [TrustedPeerRecord]
    func isTrusted(publicKeyData: Data, role: PeerRole) -> Bool
    func evaluateHost(publicKeyData: Data, hostName: String) -> HostTrustEvaluation
    func upsertPeer(publicKeyData: Data, deviceName: String, role: PeerRole, source: TrustSource, now: Date)
    func removePeer(id: String)
    func touchPeer(publicKeyData: Data, role: PeerRole, deviceName: String?, now: Date)
}

extension TrustedPeerStoring {
    func upsertPeer(publicKeyData: Data, deviceName: String, role: PeerRole, source: TrustSource) {
        upsertPeer(publicKeyData: publicKeyData, deviceName: deviceName, role: role, source: source, now: Date())
    }

    func touchPeer(publicKeyData: Data, role: PeerRole, deviceName: String?) {
        touchPeer(publicKeyData: publicKeyData, role: role, deviceName: deviceName, now: Date())
    }
}

final class InMemoryTrustedPeerStore: TrustedPeerStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [TrustedPeerRecord]

    init(records: [TrustedPeerRecord] = []) {
        self.records = records
    }

    func allPeers() -> [TrustedPeerRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records.sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    func isTrusted(publicKeyData: Data, role: PeerRole) -> Bool {
        let id = AuthCrypto.peerID(for: publicKeyData)
        lock.lock()
        defer { lock.unlock() }
        return records.contains { $0.peerID == id && $0.role == role }
    }

    func evaluateHost(publicKeyData: Data, hostName: String) -> HostTrustEvaluation {
        let id = AuthCrypto.peerID(for: publicKeyData)
        let actualFP = AuthCrypto.fingerprint(for: publicKeyData)
        lock.lock()
        defer { lock.unlock() }
        if let exact = records.first(where: { $0.peerID == id && $0.role == .host }) {
            return .trusted(exact)
        }
        let normalizedName = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedName.isEmpty,
           let sameName = records.first(where: { $0.role == .host && $0.deviceName == normalizedName }) {
            return .keyMismatch(expected: sameName, actualFingerprint: actualFP)
        }
        return .unknown
    }

    func upsertPeer(publicKeyData: Data, deviceName: String, role: PeerRole, source: TrustSource, now: Date) {
        let id = AuthCrypto.peerID(for: publicKeyData)
        let fp = AuthCrypto.fingerprint(for: publicKeyData)
        let b64 = publicKeyData.base64EncodedString()
        lock.lock()
        defer { lock.unlock() }
        if let idx = records.firstIndex(where: { $0.peerID == id && $0.role == role }) {
            records[idx].deviceName = deviceName.isEmpty ? records[idx].deviceName : deviceName
            records[idx].trustSource = source
            records[idx].lastSeenAt = now
        } else {
            records.append(TrustedPeerRecord(
                peerID: id,
                publicKeyBase64: b64,
                fingerprint: fp,
                deviceName: deviceName.isEmpty ? fp : deviceName,
                role: role,
                trustSource: source,
                addedAt: now,
                lastSeenAt: now
            ))
        }
    }

    func removePeer(id: String) {
        lock.lock()
        records.removeAll { $0.id == id }
        lock.unlock()
    }

    func touchPeer(publicKeyData: Data, role: PeerRole, deviceName: String?, now: Date) {
        let id = AuthCrypto.peerID(for: publicKeyData)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = records.firstIndex(where: { $0.peerID == id && $0.role == role }) else { return }
        records[idx].lastSeenAt = now
        if let deviceName, !deviceName.isEmpty {
            records[idx].deviceName = deviceName
        }
    }
}

final class FileTrustedPeerStore: TrustedPeerStoring, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private let memory = InMemoryTrustedPeerStore()

    static var defaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("MacRemoteDesktop", isDirectory: true)
            .appendingPathComponent("trusted_peers.json")
    }

    init(fileURL: URL = FileTrustedPeerStore.defaultFileURL) {
        self.fileURL = fileURL
        loadFromDisk()
    }

    func allPeers() -> [TrustedPeerRecord] {
        memory.allPeers()
    }

    func isTrusted(publicKeyData: Data, role: PeerRole) -> Bool {
        memory.isTrusted(publicKeyData: publicKeyData, role: role)
    }

    func evaluateHost(publicKeyData: Data, hostName: String) -> HostTrustEvaluation {
        memory.evaluateHost(publicKeyData: publicKeyData, hostName: hostName)
    }

    func upsertPeer(publicKeyData: Data, deviceName: String, role: PeerRole, source: TrustSource, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        memory.upsertPeer(publicKeyData: publicKeyData, deviceName: deviceName, role: role, source: source, now: now)
        persistLocked()
    }

    func removePeer(id: String) {
        lock.lock()
        defer { lock.unlock() }
        memory.removePeer(id: id)
        persistLocked()
    }

    func touchPeer(publicKeyData: Data, role: PeerRole, deviceName: String?, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        memory.touchPeer(publicKeyData: publicKeyData, role: role, deviceName: deviceName, now: now)
        persistLocked()
    }

    private func loadFromDisk() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([TrustedPeerRecord].self, from: data) else {
            return
        }
        for record in decoded {
            if let keyData = Data(base64Encoded: record.publicKeyBase64) {
                memory.upsertPeer(
                    publicKeyData: keyData,
                    deviceName: record.deviceName,
                    role: record.role,
                    source: record.trustSource,
                    now: record.lastSeenAt
                )
            }
        }
    }

    private func persistLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(memory.allPeers()) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

// MARK: - 临时 6 位配对码（支持 GUI 与 `--pairing-code` CLI 跨进程共享）

struct PendingPairingRecord: Codable, Equatable, Sendable {
    let saltHex: String
    let hashHex: String
    let createdAt: Date
    let expiresAt: Date

    func matches(code: String, now: Date = Date()) -> Bool {
        guard now <= expiresAt else { return false }
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count == 6, normalized.allSatisfy(\.isNumber) else { return false }
        return Self.hash(code: normalized, saltHex: saltHex) == hashHex
    }

    static func hash(code: String, saltHex: String) -> String {
        let input = Data((saltHex + ":" + code).utf8)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }
}

protocol PairingCodeStoring: Sendable {
    @discardableResult
    func generateCode(ttlSeconds: TimeInterval, now: Date) -> (code: String, expiresAt: Date)
    func hasActiveCode(now: Date) -> Bool
    func consumeIfValid(code: String, now: Date) -> Bool
    func clear()
}

extension PairingCodeStoring {
    @discardableResult
    func generateCode(ttlSeconds: TimeInterval = 120) -> (code: String, expiresAt: Date) {
        generateCode(ttlSeconds: ttlSeconds, now: Date())
    }

    func hasActiveCode() -> Bool {
        hasActiveCode(now: Date())
    }

    func consumeIfValid(code: String) -> Bool {
        consumeIfValid(code: code, now: Date())
    }
}

final class InMemoryPairingCodeStore: PairingCodeStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PendingPairingRecord?

    func generateCode(ttlSeconds: TimeInterval, now: Date) -> (code: String, expiresAt: Date) {
        let code = Self.randomSixDigits()
        let saltHex = AuthCrypto.randomBytes(16).map { String(format: "%02x", $0) }.joined()
        let expires = now.addingTimeInterval(ttlSeconds)
        let record = PendingPairingRecord(
            saltHex: saltHex,
            hashHex: PendingPairingRecord.hash(code: code, saltHex: saltHex),
            createdAt: now,
            expiresAt: expires
        )
        lock.lock()
        current = record
        lock.unlock()
        return (code, expires)
    }

    func hasActiveCode(now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current else { return false }
        if now > current.expiresAt {
            self.current = nil
            return false
        }
        return true
    }

    func consumeIfValid(code: String, now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current else { return false }
        if now > current.expiresAt {
            self.current = nil
            return false
        }
        guard current.matches(code: code, now: now) else { return false }
        self.current = nil
        return true
    }

    func clear() {
        lock.lock()
        current = nil
        lock.unlock()
    }

    fileprivate static func randomSixDigits() -> String {
        let bytes = AuthCrypto.randomBytes(4)
        let value = bytes.readU32BE(0) % 1_000_000
        return String(format: "%06u", value)
    }
}

final class FilePairingCodeStore: PairingCodeStoring, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    static var defaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("MacRemoteDesktop", isDirectory: true)
            .appendingPathComponent("pending_pairing.json")
    }

    init(fileURL: URL = FilePairingCodeStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    func generateCode(ttlSeconds: TimeInterval, now: Date) -> (code: String, expiresAt: Date) {
        let code = InMemoryPairingCodeStore.randomSixDigits()
        let saltHex = AuthCrypto.randomBytes(16).map { String(format: "%02x", $0) }.joined()
        let expires = now.addingTimeInterval(ttlSeconds)
        let record = PendingPairingRecord(
            saltHex: saltHex,
            hashHex: PendingPairingRecord.hash(code: code, saltHex: saltHex),
            createdAt: now,
            expiresAt: expires
        )

        lock.lock()
        defer { lock.unlock() }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
        return (code, expires)
    }

    func hasActiveCode(now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let record = readRecordLocked() else { return false }
        if now > record.expiresAt {
            try? FileManager.default.removeItem(at: fileURL)
            return false
        }
        return true
    }

    func consumeIfValid(code: String, now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let record = readRecordLocked() else { return false }
        if now > record.expiresAt {
            try? FileManager.default.removeItem(at: fileURL)
            return false
        }
        guard record.matches(code: code, now: now) else { return false }
        try? FileManager.default.removeItem(at: fileURL)
        return true
    }

    func clear() {
        lock.lock()
        try? FileManager.default.removeItem(at: fileURL)
        lock.unlock()
    }

    private func readRecordLocked() -> PendingPairingRecord? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(PendingPairingRecord.self, from: data)
    }
}

// MARK: - 防爆破限流器

struct PairingRateLimiter: Sendable {
    struct Entry: Sendable {
        var failures: Int = 0
        var lockedUntil: Date?
    }

    private let maxFailures: Int
    private let lockoutSeconds: TimeInterval
    private var entries: [String: Entry] = [:]

    init(maxFailures: Int = 5, lockoutSeconds: TimeInterval = 60) {
        self.maxFailures = maxFailures
        self.lockoutSeconds = lockoutSeconds
    }

    mutating func remainingLockoutSeconds(for sourceKey: String, now: Date = Date()) -> TimeInterval? {
        guard let entry = entries[sourceKey], let until = entry.lockedUntil else { return nil }
        if now >= until {
            entries.removeValue(forKey: sourceKey)
            return nil
        }
        return until.timeIntervalSince(now)
    }

    mutating func recordFailure(for sourceKey: String, now: Date = Date()) -> Bool {
        var entry = entries[sourceKey] ?? Entry()
        if let until = entry.lockedUntil, now >= until {
            entry = Entry()
        }
        entry.failures += 1
        var lockedNow = false
        if entry.failures >= maxFailures {
            entry.lockedUntil = now.addingTimeInterval(lockoutSeconds)
            lockedNow = true
        }
        entries[sourceKey] = entry
        return lockedNow
    }

    mutating func recordSuccess(for sourceKey: String) {
        entries.removeValue(forKey: sourceKey)
    }
}

// MARK: - 安全配置存储（加密传输开关默认关闭）

struct SecurityPreferencesStore {
    private enum Keys {
        static let encryptTransport = "MRDSecurity.encryptTransport"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var encryptTransport: Bool {
        get {
            if defaults.object(forKey: Keys.encryptTransport) == nil {
                return false
            }
            return defaults.bool(forKey: Keys.encryptTransport)
        }
        set {
            defaults.set(newValue, forKey: Keys.encryptTransport)
        }
    }
}

// MARK: - 配对与会话 DTO

struct PairingApprovalRequest: Identifiable, Sendable {
    let id: UUID
    let peerID: String
    let deviceName: String
    let fingerprint: String
    let sasCode: String
    let remoteAddress: String
    let respond: @Sendable (Bool) -> Void
}

struct ClientPairingPrompt: Equatable, Sendable {
    let hostName: String
    let hostFingerprint: String
    let sasCode: String
    let pinAvailable: Bool
}

struct AuthorizedStreamSession: Sendable {
    let token: Data
    let sessionKey: Data
    let useEncryption: Bool
    let controlID: UUID
    let peerID: String
    let deviceName: String
}

// MARK: - Windows 远程登录凭据保存（macOS 钥匙串）

struct SavedWindowsCredential: Codable, Equatable, Sendable {
    var user: String
    var password: String
    var domain: String
    var autoLogin: Bool
}

protocol WindowsCredentialStoring: Sendable {
    func load(for peerKey: String) -> SavedWindowsCredential?
    func save(_ credential: SavedWindowsCredential, for peerKey: String)
    func delete(for peerKey: String)
}

final class InMemoryWindowsCredentialStore: WindowsCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: SavedWindowsCredential] = [:]

    func load(for peerKey: String) -> SavedWindowsCredential? {
        lock.lock()
        defer { lock.unlock() }
        return items[peerKey]
    }

    func save(_ credential: SavedWindowsCredential, for peerKey: String) {
        lock.lock()
        defer { lock.unlock() }
        items[peerKey] = credential
    }

    func delete(for peerKey: String) {
        lock.lock()
        defer { lock.unlock() }
        items.removeValue(forKey: peerKey)
    }
}

final class KeychainWindowsCredentialStore: WindowsCredentialStoring, @unchecked Sendable {
    private let service: String

    init(service: String = "com.macrd.remotedesktop.winlogin") {
        self.service = service
    }

    func load(for peerKey: String) -> SavedWindowsCredential? {
        guard !peerKey.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: peerKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(SavedWindowsCredential.self, from: data)
    }

    func save(_ credential: SavedWindowsCredential, for peerKey: String) {
        guard !peerKey.isEmpty,
              let data = try? JSONEncoder().encode(credential) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: peerKey,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    func delete(for peerKey: String) {
        guard !peerKey.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: peerKey,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}
