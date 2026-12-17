import XCTest
@testable import ImageAllRemoteClient

final class RemoteSessionCredentialVaultTests: XCTestCase {
    func testMigratesLegacyRefreshTokenBeforeRemovingLegacyValue() throws {
        let secureStore = InMemoryRemoteSecureCredentialStore()
        let vault = RemoteSessionCredentialVault(secureStore: secureStore)
        var legacyRefreshToken: String? = "legacy-refresh"

        let result = try vault.loadMigratingLegacy(
            loadLegacy: { legacyRefreshToken },
            removeLegacy: { legacyRefreshToken = nil }
        )

        XCTAssertEqual(
            result,
            RemoteSessionCredentialLoadResult(
                refreshToken: "legacy-refresh",
                source: .migratedLegacy
            )
        )
        XCTAssertEqual(try vault.loadRefreshToken(), "legacy-refresh")
        XCTAssertNil(legacyRefreshToken)
    }

    func testRejectsBlankLegacyRefreshTokenWithoutRemovingIt() throws {
        let secureStore = InMemoryRemoteSecureCredentialStore()
        let vault = RemoteSessionCredentialVault(secureStore: secureStore)
        var legacyRefreshToken: String? = "   "

        XCTAssertThrowsError(
            try vault.loadMigratingLegacy(
                loadLegacy: { legacyRefreshToken },
                removeLegacy: { legacyRefreshToken = nil }
            )
        ) { error in
            XCTAssertEqual(
                error as? RemoteSessionCredentialVaultError,
                .invalidRefreshToken
            )
        }
        XCTAssertEqual(legacyRefreshToken, "   ")
        XCTAssertNil(secureStore.data)
    }

    func testPreservesLegacyRefreshTokenWhenSecureSaveFails() throws {
        let secureStore = InMemoryRemoteSecureCredentialStore()
        secureStore.saveError = TestStoreError.unavailable
        let vault = RemoteSessionCredentialVault(secureStore: secureStore)
        var legacyRefreshToken: String? = "legacy-refresh"

        XCTAssertThrowsError(
            try vault.loadMigratingLegacy(
                loadLegacy: { legacyRefreshToken },
                removeLegacy: { legacyRefreshToken = nil }
            )
        ) { error in
            XCTAssertEqual(error as? TestStoreError, .unavailable)
        }
        XCTAssertEqual(legacyRefreshToken, "legacy-refresh")
        XCTAssertNil(secureStore.data)
    }

    func testPrefersSecureRefreshTokenAndRemovesStaleLegacyValue() throws {
        let secureStore = InMemoryRemoteSecureCredentialStore()
        secureStore.data = Data("secure-refresh".utf8)
        let vault = RemoteSessionCredentialVault(secureStore: secureStore)
        var legacyRefreshToken: String? = "stale-legacy-refresh"

        let result = try vault.loadMigratingLegacy(
            loadLegacy: { legacyRefreshToken },
            removeLegacy: { legacyRefreshToken = nil }
        )

        XCTAssertEqual(
            result,
            RemoteSessionCredentialLoadResult(
                refreshToken: "secure-refresh",
                source: .secureStorage
            )
        )
        XCTAssertNil(legacyRefreshToken)
    }

    func testDeletesStoredRefreshToken() throws {
        let secureStore = InMemoryRemoteSecureCredentialStore()
        secureStore.data = Data("secure-refresh".utf8)
        let vault = RemoteSessionCredentialVault(secureStore: secureStore)

        try vault.deleteRefreshToken()

        XCTAssertNil(try vault.loadRefreshToken())
    }

    func testPreparedRefreshSurvivesRestartAndFailedCommit() throws {
        let store = InMemoryRemoteSecureCredentialStore()
        let deviceID = UUID()
        let original = RemoteSessionCredentialVault(secureStore: store)
        try original.saveRefreshToken("current-token")
        let request = try original.prepareRefresh(deviceID: deviceID, refreshToken: "current-token")
        let next = try XCTUnwrap(request.replacementRefreshToken)
        XCTAssertNotEqual(next, request.refreshToken)

        let restarted = RemoteSessionCredentialVault(secureStore: store)
        let reloaded = try XCTUnwrap(restarted.loadRefreshToken())
        XCTAssertEqual(reloaded, "current-token")
        XCTAssertEqual(try restarted.prepareRefresh(deviceID: deviceID, refreshToken: reloaded), request)
        store.saveError = TestStoreError.unavailable
        XCTAssertThrowsError(try restarted.saveRefreshToken(next))
        XCTAssertEqual(try restarted.prepareRefresh(deviceID: deviceID, refreshToken: next), request)
        XCTAssertThrowsError(try restarted.prepareRefresh(deviceID: UUID(), refreshToken: reloaded))

        store.saveError = nil
        try restarted.saveRefreshToken(next)
        XCTAssertEqual(try restarted.loadRefreshToken(), next)
        let later = try restarted.prepareRefresh(deviceID: deviceID, refreshToken: next)
        XCTAssertEqual(later.refreshToken, next)
        XCTAssertNotEqual(later.replacementRefreshToken, next)
    }

    func testUnableToStageRefreshPreservesCurrentTokenAndProducesNoRequest() throws {
        let store = InMemoryRemoteSecureCredentialStore()
        let vault = RemoteSessionCredentialVault(secureStore: store)
        try vault.saveRefreshToken("current-token")
        store.saveError = TestStoreError.unavailable
        XCTAssertThrowsError(try vault.prepareRefresh(deviceID: UUID(), refreshToken: "current-token"))
        XCTAssertEqual(try vault.loadRefreshToken(), "current-token")
    }

    func testPreservesStoredRefreshTokenWhenDeleteFails() throws {
        let secureStore = InMemoryRemoteSecureCredentialStore()
        secureStore.data = Data("secure-refresh".utf8)
        secureStore.deleteError = TestStoreError.unavailable
        let vault = RemoteSessionCredentialVault(secureStore: secureStore)

        XCTAssertThrowsError(try vault.deleteRefreshToken()) { error in
            XCTAssertEqual(error as? TestStoreError, .unavailable)
        }
        XCTAssertEqual(try vault.loadRefreshToken(), "secure-refresh")
    }
}

private final class InMemoryRemoteSecureCredentialStore: RemoteSecureCredentialStoring {
    var data: Data?
    var saveError: Error?
    var deleteError: Error?

    func load() throws -> Data? {
        data
    }

    func save(_ data: Data) throws {
        if let saveError {
            throw saveError
        }
        self.data = data
    }

    func delete() throws {
        if let deleteError {
            throw deleteError
        }
        data = nil
    }
}

private enum TestStoreError: Error, Equatable {
    case unavailable
}
