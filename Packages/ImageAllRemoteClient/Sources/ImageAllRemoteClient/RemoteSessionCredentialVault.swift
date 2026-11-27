import Foundation
import ImageAllRemoteProtocol
import Security

public enum RemoteSessionCredentialVaultError: Error, Equatable, Sendable {
    case invalidRefreshToken
    case refreshEntropyUnavailable
}

extension RemoteSessionCredentialVaultError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidRefreshToken:
            "会话刷新凭据无效"
        case .refreshEntropyUnavailable:
            "无法生成安全的会话刷新凭据"
        }
    }
}

protocol RemoteSecureCredentialStoring {
    func load() throws -> Data?
    func save(_ data: Data) throws
    func delete() throws
}

public struct RemoteSessionCredentialLoadResult: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case secureStorage
        case migratedLegacy
    }

    public let refreshToken: String
    public let source: Source

    public init(refreshToken: String, source: Source) {
        self.refreshToken = refreshToken
        self.source = source
    }
}

public struct RemoteSessionCredentialVault {
    private let secureStore: any RemoteSecureCredentialStoring
    private static let pendingPrefix = Data("ImageAll.PendingRefresh.1\n".utf8)

    public init(service: String, account: String) {
        secureStore = RemoteKeychainCredentialStore(
            service: service,
            account: account
        )
    }

    init(secureStore: any RemoteSecureCredentialStoring) {
        self.secureStore = secureStore
    }

    #if DEBUG
    /// Explicit synthetic fixture for UI acceptance in an isolated Simulator.
    /// Production initialization always uses the Keychain initializer above.
    public static func syntheticInMemory() -> Self {
        Self(secureStore: SyntheticRemoteCredentialStore())
    }
    #endif

    public func loadRefreshToken() throws -> String? {
        guard let data = try secureStore.load() else { return nil }
        if let pending = try Self.pendingRequest(in: data) { return pending.refreshToken }
        guard let refreshToken = String(data: data, encoding: .utf8) else {
            throw RemoteSessionCredentialVaultError.invalidRefreshToken
        }
        try Self.validate(refreshToken)
        return refreshToken
    }

    /// Persist the proposed successor before the caller can send this refresh.
    /// A saved request survives timeout, cancellation and process exit.
    public func prepareRefresh(deviceID: UUID, refreshToken: String) throws -> RemoteTokenRefreshRequest {
        try Self.validate(refreshToken)
        if let data = try secureStore.load(), let pending = try Self.pendingRequest(in: data) {
            guard pending.deviceID == deviceID else { throw RemoteSessionCredentialVaultError.invalidRefreshToken }
            if pending.refreshToken == refreshToken || pending.replacementRefreshToken == refreshToken { return pending }
        }
        var bytes = Data(count: 48)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else { throw RemoteSessionCredentialVaultError.refreshEntropyUnavailable }
        let successor = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        let request = RemoteTokenRefreshRequest(deviceID: deviceID, refreshToken: refreshToken,
                                                replacementRefreshToken: successor)
        var encoded = Self.pendingPrefix
        encoded.append(try JSONEncoder().encode(request))
        try secureStore.save(encoded)
        return request
    }

    private static func pendingRequest(in data: Data) throws -> RemoteTokenRefreshRequest? {
        guard data.starts(with: pendingPrefix) else { return nil }
        guard let request = try? JSONDecoder().decode(RemoteTokenRefreshRequest.self, from: data.dropFirst(pendingPrefix.count)),
              let replacement = request.replacementRefreshToken, replacement != request.refreshToken,
              RemoteTokenRefreshRequest.isValidReplacementRefreshToken(replacement) else {
            throw RemoteSessionCredentialVaultError.invalidRefreshToken
        }
        try validate(request.refreshToken)
        return request
    }

    public func loadMigratingLegacy(
        loadLegacy: () -> String?,
        removeLegacy: () -> Void
    ) throws -> RemoteSessionCredentialLoadResult? {
        if let refreshToken = try loadRefreshToken() {
            removeLegacy()
            return RemoteSessionCredentialLoadResult(
                refreshToken: refreshToken,
                source: .secureStorage
            )
        }
        guard let refreshToken = loadLegacy() else { return nil }
        try Self.validate(refreshToken)
        try secureStore.save(Data(refreshToken.utf8))
        removeLegacy()
        return RemoteSessionCredentialLoadResult(
            refreshToken: refreshToken,
            source: .migratedLegacy
        )
    }

    public func saveRefreshToken(_ refreshToken: String) throws {
        try Self.validate(refreshToken)
        try secureStore.save(Data(refreshToken.utf8))
    }

    public func deleteRefreshToken() throws {
        try secureStore.delete()
    }

    private static func validate(_ refreshToken: String) throws {
        guard !refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RemoteSessionCredentialVaultError.invalidRefreshToken
        }
    }
}

#if DEBUG
private final class SyntheticRemoteCredentialStore: RemoteSecureCredentialStoring {
    private var value: Data?
    func load() throws -> Data? { value }
    func save(_ data: Data) throws { value = data }
    func delete() throws { value = nil }
}
#endif

private final class RemoteKeychainCredentialStore: RemoteSecureCredentialStoring {
    private enum Operation: String {
        case load
        case save
        case delete

        var localizedName: String {
            switch self {
            case .load:
                "读取"
            case .save:
                "保存"
            case .delete:
                "删除"
            }
        }
    }

    private let service: String
    private let account: String

    init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    func load() throws -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else {
                throw RemoteSessionCredentialVaultError.invalidRefreshToken
            }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw RemoteKeychainCredentialStoreError(
                operation: .load,
                status: status
            )
        }
    }

    func save(_ data: Data) throws {
        let changes: [String: Any] = [
            kSecValueData as String: data,
        ]
        var status = SecItemUpdate(
            baseQuery as CFDictionary,
            changes as CFDictionary
        )
        if status == errSecItemNotFound {
            var item = baseQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] =
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(
                    baseQuery as CFDictionary,
                    changes as CFDictionary
                )
            }
        }
        guard status == errSecSuccess else {
            throw RemoteKeychainCredentialStoreError(
                operation: .save,
                status: status
            )
        }
    }

    func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RemoteKeychainCredentialStoreError(
                operation: .delete,
                status: status
            )
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private struct RemoteKeychainCredentialStoreError: Error, LocalizedError {
        let operation: Operation
        let status: OSStatus

        var errorDescription: String? {
            let message = SecCopyErrorMessageString(status, nil) as String?
            return "无法\(operation.localizedName)系统 Keychain 会话凭据"
                + (message.map { "：\($0)" } ?? "（错误 \(status)）")
        }
    }
}
