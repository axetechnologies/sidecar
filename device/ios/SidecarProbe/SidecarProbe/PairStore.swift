import Foundation
import Security

/// One paired computer: the name it shows and the 32-byte HMAC secret from its QR.
struct PairedHost: Codable, Equatable {
    let name: String
    let key: Data
}

/// Paired-host secrets, kept in the Keychain as one generic-password item holding
/// a small JSON list. This-device-only, available while unlocked — the app only
/// runs foreground with the screen awake, so the strictest class costs nothing.
///
/// The link queue reads via snapshot() once per connection; the UI observes hosts.
final class PairStore: ObservableObject {
    static let shared = PairStore()

    @Published private(set) var hosts: [PairedHost] = []

    private var backing: [PairedHost] = []
    private let lock = NSLock()

    private static let service = "ca.axetechnologies.sidecarprobe.pair"
    private static let account = "hosts"

    private init() {
        backing = Self.readKeychain()
        hosts = backing
    }

    /// Thread-safe copy for the link queue. Read at connection accept, so a fresh
    /// scan arms the gate for the next connection without restarting the server.
    func snapshot() -> [PairedHost] {
        lock.lock(); defer { lock.unlock() }
        return backing
    }

    /// Scanning a code whose host name already exists replaces that entry:
    /// re-pairing and key rotation are the same gesture.
    func add(name: String, key: Data) {
        mutate { list in
            list.removeAll { $0.name == name }
            list.append(PairedHost(name: name, key: key))
        }
    }

    func forget(_ name: String) {
        mutate { $0.removeAll { $0.name == name } }
    }

    private func mutate(_ f: (inout [PairedHost]) -> Void) {
        lock.lock()
        f(&backing)
        let copy = backing
        lock.unlock()
        Self.writeKeychain(copy)
        DispatchQueue.main.async { self.hosts = copy }
    }

    // MARK: QR payload — "sidecar1:<base64url 32-byte key>:<host name>"

    static func parse(_ s: String) -> (name: String, key: Data)? {
        let parts = s.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "sidecar1",
              let key = dataFromBase64URL(String(parts[1])), key.count == 32,
              !parts[2].isEmpty
        else { return nil }
        return (String(parts[2]), key)
    }

    private static func dataFromBase64URL(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+")
                 .replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }

    // MARK: keychain

    private static func readKeychain() -> [PairedHost] {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data,
              let list = try? JSONDecoder().decode([PairedHost].self, from: d)
        else { return [] }
        return list
    }

    private static func writeKeychain(_ list: [PairedHost]) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if list.isEmpty {
            SecItemDelete(base as CFDictionary)
            return
        }
        guard let data = try? JSONEncoder().encode(list) else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        if SecItemAdd(add as CFDictionary, nil) == errSecDuplicateItem {
            SecItemUpdate(base as CFDictionary,
                          [kSecValueData as String: data] as CFDictionary)
        }
    }
}
