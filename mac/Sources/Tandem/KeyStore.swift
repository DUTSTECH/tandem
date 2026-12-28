import CryptoKit
import Foundation
import Security
import TandemCore

#if TESTHOOKS
/// Test copies keep their throwaway key in a file of their own, so that testing never touches the keychain.
enum KeyStore {
    private static let file = FileManager.default.temporaryDirectory.appending(path: "test-key")
    static func load() throws -> SymmetricKey? { (try? Data(contentsOf: file)).map { SymmetricKey(data: $0) } }
    static func save(_ key: SymmetricKey) throws { try key.bytes.write(to: file, options: .atomic) }
    static func delete() throws { try? FileManager.default.removeItem(at: file) }
}
#else
/// Keeps the link key in the macOS keychain, on this Mac only.
enum KeyStore {
    private static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                              kSecAttrService as String: Bundle.main.bundleIdentifier ?? "app.tandem.mac", kSecAttrAccount as String: "link key"]

    static func load() throws -> SymmetricKey? {
        var out: CFTypeRef?
        let status = SecItemCopyMatching(base.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        if status == errSecSuccess, (out as? Data)?.isEmpty == true { return nil }   // see delete()
        guard status == errSecSuccess, let d = out as? Data, d.count == 32 else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return SymmetricKey(data: d)
    }

    static func save(_ key: SymmetricKey) throws {
        try delete()
        var status = SecItemAdd(base.merging([kSecValueData as String: key.bytes, kSecAttrLabel as String: "Tandem link key",
                                              kSecAttrSynchronizable as String: false]) { $1 } as CFDictionary, nil)
        if status == errSecDuplicateItem { status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: key.bytes] as CFDictionary) }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func delete() throws {
        var status = SecItemDelete(base as CFDictionary)
        // macOS may refuse to let an updated app delete the key that an earlier version saved. Then overwrite it with nothing.
        if status != errSecSuccess && status != errSecItemNotFound { status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: Data()] as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
#endif

/// The keys that connections may use right now. Read from many threads.
final class Secrets: @unchecked Sendable {
    private let lock = NSLock()
    private var link: SymmetricKey?
    private var pairing: (key: SymmetricKey, expires: Date)?

    func setLink(_ k: SymmetricKey?) { lock.withLock { link = k } }
    func startPairing(seconds: Double) -> SymmetricKey {
        let k = SymmetricKey(size: .bits256)
        lock.withLock { pairing = (k, Date().addingTimeInterval(seconds)) }
        return k
    }
    /// Ends the pairing window. Returns false if it was already used or had expired.
    @discardableResult func endPairing() -> Bool {
        lock.withLock { defer { pairing = nil }; return (pairing?.expires ?? .distantPast) > Date() }
    }
    func key(for mode: HandshakeMode) -> SymmetricKey? {
        lock.withLock {
            switch mode {
            case .link: return link
            case .pair: return pairing.flatMap { $0.expires > Date() ? $0.key : nil }
            }
        }
    }
}
