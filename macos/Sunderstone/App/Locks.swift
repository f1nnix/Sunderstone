// The keys of private notes (docs/tz-v1.md). A note closed with a finger is
// encrypted for the folder's key. The half that closes notes lies in the
// folder; the half that opens them is only on the user's devices, sealed
// with a key of the Secure Enclave that a finger lets out. Written down, that
// half is the recovery code.

import CryptoKit
import LocalAuthentication
import Security
import SunderstoneBlocks
import SunderstoneRust
import UIKit

/// How a note is closed.
enum LockWay: String, CaseIterable { case finger, password }

@MainActor final class Locks {
    /// What the device knows its user by.
    enum Reader {
        case touch, face
        var name: String { self == .touch ? "Touch ID" : "Face ID" }
        var icon: String { self == .touch ? "touchid" : "faceid" }
    }

    enum Fault: Error {
        /// The user changed their mind, or it was another finger.
        case cancelled
        /// Too many wrong fingers: the system wants its password first.
        case lockedOut
        /// The key is gone: another finger was added in the system's settings,
        /// or the files came from another device.
        case changed
        case other(String)

        @MainActor var text: String? {
            switch self {
            case .cancelled: nil
            case .lockedOut: tr("Система просит пароль, прежде чем снова узнавать вас. Заблокируйте экран и войдите с паролем.")
            case .changed: tr("Отпечатки или лицо в системе изменились, и ключ стёрся. Введите код восстановления.")
            case .other(let s): s
            }
        }
    }

    /// The checks have no finger to give: what they have instead.
    struct Stand {
        var reader: Reader? = .touch
        var fault: Fault?
        var asked = 0
    }
    var stand = Stand()

    private unowned let store: Store
    /// The enclave's key didn't open what it had sealed.
    private var isBroken = false

    init(_ store: Store) { self.store = store }

    /// nil: the device has none, or none that works now.
    var reader: Reader? {
        if Keeps.isTest { return stand.reader }
        let c = LAContext()
        var e: NSError?
        guard c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &e) || e?.code == LAError.biometryLockout.rawValue else { return nil }
        switch c.biometryType {
        case .touchID: return .touch
        case .faceID: return .face
        default: return nil
        }
    }

    // MARK: The folder's half

    /// `.sunderstone/lock.json`
    private struct File: Codable { var key: String }
    private var url: URL? { store.root.map { URL(filePath: $0).appending(path: ".sunderstone/lock.json") } }

    /// `age1…`; nil: nothing was closed with a finger in this folder yet.
    var folderKey: String? {
        get { url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(File.self, from: $0) }?.key }
        set {
            guard let url, let newValue, let data = try? JSONEncoder().encode(File(key: newValue)) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: The device's half

    private struct Kept: Codable {
        /// By this the enclave knows its key; to anyone else it says nothing.
        var enclave: Data
        /// The codes, sealed, by the key each belongs to.
        var codes: [String: Sealed] = [:]
    }
    private struct Sealed: Codable { var key, text: Data }
    private nonisolated static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    private nonisolated static let info = Data("com.sunderstone.lock".utf8)
    private var file: URL { Keeps.support.appending(path: "keys.json") }
    private var kept: Kept? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } }

    /// Whether a finger here opens what is encrypted for `key`.
    func has(_ key: String) -> Bool { !isBroken && kept?.codes[key] != nil }
    var hasAny: Bool { !isBroken && kept?.codes.isEmpty == false }

    /// Keeps a code on this device. What was sealed with a key that is gone
    /// goes with it.
    func keep(_ keys: LockKeys) throws {
        var all = try (isBroken ? nil : kept) ?? Kept(enclave: Self.make())
        let open: P256.KeyAgreement.PublicKey
        do { open = try Self.half(all.enclave) } catch {
            all = try Kept(enclave: Self.make())
            open = try Self.half(all.enclave)
        }
        var sender = try HPKE.Sender(recipientKey: open, ciphersuite: Self.suite, info: Self.info)
        let text = try sender.seal(Data(keys.code.utf8), authenticating: Data(keys.publicKey.utf8))
        all.codes[keys.publicKey] = Sealed(key: sender.encapsulatedKey, text: text)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(all).write(to: file, options: .atomic)
        isBroken = false
    }

    /// The codes, by their keys, for a finger. `reason` ends the system's own
    /// sentence: "Sunderstone is trying to …".
    func codes(_ reason: String) async throws(Fault) -> [String: String] {
        guard let kept, !kept.codes.isEmpty else { throw .changed }
        let context = LAContext()
        // No way round the finger: there is a code for that.
        context.localizedFallbackTitle = ""
        if Keeps.isTest {
            stand.asked += 1
            if let f = stand.fault { throw f }
        } else {
            do { try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) } catch {
                switch (error as? LAError)?.code {
                case .userCancel, .appCancel, .systemCancel, .authenticationFailed, .userFallback: throw .cancelled
                case .biometryLockout: throw .lockedOut
                default: throw .other(error.localizedDescription)
                }
            }
        }
        let test = Keeps.isTest
        nonisolated(unsafe) let shared = context
        // The enclave takes its time.
        let found = await Task.detached(priority: .userInitiated) { () -> [String: String]? in
            try? kept.codes.reduce(into: [:]) { out, c in
                var r = test
                    ? try HPKE.Recipient(privateKey: P256.KeyAgreement.PrivateKey(rawRepresentation: kept.enclave), ciphersuite: Self.suite, info: Self.info, encapsulatedKey: c.value.key)
                    : try HPKE.Recipient(privateKey: SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: kept.enclave, authenticationContext: shared), ciphersuite: Self.suite, info: Self.info, encapsulatedKey: c.value.key)
                out[c.key] = String(decoding: try r.open(c.value.text, authenticating: Data(c.key.utf8)), as: UTF8.self)
            }
        }.value
        context.invalidate()
        guard let found else {
            // Nothing is thrown away before the code is here.
            isBroken = true
            throw .changed
        }
        return found
    }

    /// A key only a finger of today's set lets out, and only on this device.
    private static func make() throws -> Data {
        if Keeps.isTest { return P256.KeyAgreement.PrivateKey().rawRepresentation }
        var e: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &e) else { throw Fault.other(e?.takeRetainedValue().localizedDescription ?? "") }
        return try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access).dataRepresentation
    }

    private static func half(_ enclave: Data) throws -> P256.KeyAgreement.PublicKey {
        Keeps.isTest ? try P256.KeyAgreement.PrivateKey(rawRepresentation: enclave).publicKey : try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: enclave).publicKey
    }

    // MARK: What is done with them

    /// A new key for the folder, once its code is written down. The finger is
    /// asked for now: a note isn't closed with what might not open it.
    func begin(_ keys: LockKeys) async throws(Fault) {
        do { try keep(keys) } catch { throw .other(error.localizedDescription) }
        let codes = try await codes(tr("проверить ключ приватных заметок"))
        guard codes[keys.publicKey] == keys.code else { throw .changed }
        folderKey = keys.publicKey
    }

    /// Copied for a password manager: not to other devices, and not for long.
    static func copy(_ code: String) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [.localOnly: true, .expirationDate: Date(timeIntervalSinceNow: 300)])
    }
}

extension Store {
    /// The state of the note at `path`: nil for an ordinary one, else whether
    /// it is open.
    func isOpen(_ path: String) -> Bool? { note.flatMap { $0.path == path ? .some($0.private?.open) : nil } ?? core.notePrivate(path: path) }

    /// The text of the editor first, then what is done with the note's lock.
    func lock(_ input: LockInput) {
        flush()
        send(.lock(input: input))
    }

    /// Notes don't stay open on a screen that was locked.
    func watchTheScreen() {
        #if targetEnvironment(macCatalyst)
            // The notice is AppKit's, and Catalyst doesn't name the class.
            guard let kind = NSClassFromString("NSDistributedNotificationCenter") as? NSObject.Type, let center = kind.value(forKey: "defaultCenter") as? NotificationCenter else { return }
            let name = Notification.Name("com.apple.screenIsLocked")
        #else
            let center = NotificationCenter.default, name = UIApplication.protectedDataWillBecomeUnavailableNotification
        #endif
        _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.lock(.closeAll) } }
    }
}
