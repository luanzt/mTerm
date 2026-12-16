import XCTest
@testable import mTerm

final class RemoteKeyStoreTests: XCTestCase {
    private final class CountingLegacyStore: RemoteKeyStorage {
        var key: Data?
        private(set) var loads = 0
        init(key: Data?) { self.key = key }
        func load() -> Data? {
            loads += 1
            return key
        }
        func save(_ key: Data) -> Bool { false }
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteKeyStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var fileURL: URL { root.appendingPathComponent("remote/pairing-key") }

    private func mode(_ url: URL) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
            .intValue ?? -1
    }

    func testSavedKeyIsPrivateAndLoadsBack() throws {
        let store = RemoteKeyStore(fileURL: fileURL, legacy: nil)
        let key = Data((0..<32).map { UInt8($0) })

        XCTAssertTrue(store.save(key))

        XCTAssertEqual(store.load(), key)
        XCTAssertEqual(try mode(fileURL), 0o600)
        XCTAssertEqual(try mode(fileURL.deletingLastPathComponent()), 0o700)
    }

    func testKeychainKeyIsMigratedOnceThenReadFromTheFile() {
        let key = Data(repeating: 7, count: 32)
        let legacy = CountingLegacyStore(key: key)
        let store = RemoteKeyStore(fileURL: fileURL, legacy: legacy)

        XCTAssertEqual(store.load(), key)
        XCTAssertEqual(store.load(), key)

        XCTAssertEqual(legacy.loads, 1, "the Keychain prompts on every read; read it only once")
        XCTAssertEqual(try? Data(contentsOf: fileURL), key)
    }

    func testNoKeychainKeyLeavesNothingAndAFreshKeyEndsKeychainReads() {
        let legacy = CountingLegacyStore(key: nil)
        let store = RemoteKeyStore(fileURL: fileURL, legacy: legacy)

        XCTAssertNil(store.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let fresh = Data(repeating: 9, count: 32)
        XCTAssertTrue(store.save(fresh))
        XCTAssertEqual(store.load(), fresh)
        XCTAssertEqual(legacy.loads, 1)
    }
}
