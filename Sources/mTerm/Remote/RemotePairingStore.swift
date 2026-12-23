import Darwin
import Foundation
import Security
import SystemConfiguration

protocol RemoteKeyStorage {
    func load() -> Data?
    @discardableResult
    func save(_ key: Data) -> Bool
}

/// Persists the remote-control pre-shared key in a private file
/// (`~/Library/Application Support/mTerm/remote/pairing-key`: 0600 inside a
/// 0700 directory). Not the login Keychain: mTerm is self-signed without a
/// Team ID, so the Keychain binds an item to one build's cdhash and asked for
/// the login password after every update.
struct RemoteKeyStore: RemoteKeyStorage {
    var fileURL = RemoteKeyStore.defaultFileURL
    /// Where mTerm 1.1.72 and earlier kept the key; read once to migrate it.
    var legacy: RemoteKeyStorage? = LegacyKeychainKeyStore()

    static var defaultFileURL: URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return applicationSupport
            .appendingPathComponent("mTerm", isDirectory: true)
            .appendingPathComponent("remote", isDirectory: true)
            .appendingPathComponent("pairing-key")
    }

    func load() -> Data? {
        if let key = try? Data(contentsOf: fileURL) { return key }
        // No file yet: migrate the Keychain copy (the last password prompt).
        // A denied or missing one returns nil, the caller generates a fresh
        // key and saves it here, so the Keychain is never asked again.
        guard let key = legacy?.load() else { return nil }
        save(key)
        return key
    }

    @discardableResult
    func save(_ key: Data) -> Bool {
        do {
            try Self.makePrivateDirectory(fileURL.deletingLastPathComponent())
            try Self.writePrivateFile(key, to: fileURL)
            return true
        } catch {
            return false
        }
    }

    private static func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // An existing directory keeps whatever mode it had; tighten it.
        guard chmod(url.path, 0o700) == 0 else { throw posixError() }
    }

    /// Writes to a 0600 temporary file and renames it into place, so the key
    /// is never world-readable (the umask would leave `.atomic` writes 0644)
    /// and a failed write keeps the previous file.
    private static func writePrivateFile(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        var renamed = false
        defer {
            if !renamed { unlink(temporary.path) }
        }
        do {
            try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(descriptor, base + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw posixError()
                    }
                    offset += written
                }
            }
            guard fchmod(descriptor, 0o600) == 0 else { throw posixError() }
        } catch {
            close(descriptor)
            throw error
        }
        close(descriptor)
        guard rename(temporary.path, url.path) == 0 else { throw posixError() }
        renamed = true
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// The login-Keychain item mTerm 1.1.72 and earlier stored the key in. Only
/// read, to migrate it into `RemoteKeyStore`'s file.
struct LegacyKeychainKeyStore: RemoteKeyStorage {
    var service = "com.mterm.remote"
    var account = "pairing-key"

    func load() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    func save(_ key: Data) -> Bool { false }
}

/// Addresses a client may use to reach this Mac, most stable first: the
/// Bonjour host name, LAN IPv4 addresses, then Tailscale (100.64.0.0/10).
enum RemoteHostAddresses {
    static func current() -> [String] {
        var hosts: [String] = []
        if let localName = SCDynamicStoreCopyLocalHostName(nil) as String? {
            hosts.append("\(localName).local")
        }
        let addresses = interfaceIPv4Addresses()
        hosts += addresses.filter { !isTailscale($0.address) }.map(\.address)
        hosts += addresses.filter { isTailscale($0.address) }.map(\.address)
        return hosts
    }

    static func isTailscale(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { UInt8($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    private static func interfaceIPv4Addresses() -> [(interface: String, address: String)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [(String, String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard let address = entry.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                              socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            guard !text.hasPrefix("169.254.") else { continue }
            result.append((String(cString: entry.ifa_name), text))
        }
        return result
    }
}
