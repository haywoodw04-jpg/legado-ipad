import Foundation
import Security
import ZIPFoundation

public enum WebDAVProviderPreset: String, CaseIterable, Identifiable, Sendable {
    case jianguoyun
    case infinicloud
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .jianguoyun: "坚果云"
        case .infinicloud: "InfiniCLOUD"
        case .custom: "自定义"
        }
    }

    public var defaultURL: String {
        switch self {
        case .jianguoyun: "https://dav.jianguoyun.com/dav/"
        case .infinicloud: "https://teracloud.jp/dav/"
        case .custom: ""
        }
    }

    public var helpText: String {
        switch self {
        case .jianguoyun:
            "请登录坚果云网页端「安全选项 -> 第三方应用管理」生成应用密码，不要填写登录密码。"
        case .infinicloud:
            "请在 InfiniCLOUD (TeraCLOUD) My Page 开启 Apps Connection，并使用专用应用密码。"
        case .custom:
            "支持 Nextcloud、OwnCloud、AList 等标准 WebDAV 服务，强烈建议使用 HTTPS。"
        }
    }

    public static func detect(for serverURL: String) -> Self {
        let lower = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("jianguoyun.com") { return .jianguoyun }
        if lower.contains("teracloud.jp") || lower.contains("infinicloud.com") { return .infinicloud }
        return .custom
    }
}

/// Non-secret WebDAV configuration persisted in UserDefaults.
/// Passwords are NEVER stored here; they live exclusively in iOS Keychain via `WebDAVKeychainStore`.
public struct WebDAVSyncConfig: Codable, Equatable, Sendable {
    public var serverURL: String
    public var username: String
    public var remotePath: String
    public var lastSyncTime: Int64?

    public init(
        serverURL: String = WebDAVProviderPreset.jianguoyun.defaultURL,
        username: String = "",
        remotePath: String = "legado",
        lastSyncTime: Int64? = nil
    ) {
        self.serverURL = serverURL
        self.username = username
        self.remotePath = remotePath
        self.lastSyncTime = lastSyncTime
    }
}

public enum WebDAVKeychainStore {
    public static let defaultService = "com.epiboly.legado.webdav"
    public static let defaultAccount = "webdav.password"

    public static func savePassword(
        _ password: String,
        service: String = defaultService,
        account: String = defaultAccount
    ) throws {
        if password.isEmpty {
            deletePassword(service: service, account: account)
            return
        }
        let encoded = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = encoded
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw WebDAVSyncError.keychainFailure(addStatus)
            }
            return
        }
        throw WebDAVSyncError.keychainFailure(updateStatus)
    }

    public static func loadPassword(
        service: String = defaultService,
        account: String = defaultAccount
    ) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public static func deletePassword(
        service: String = defaultService,
        account: String = defaultAccount
    ) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func hasPassword(
        service: String = defaultService,
        account: String = defaultAccount
    ) -> Bool {
        loadPassword(service: service, account: account)?.isEmpty == false
    }
}

public final class WebDAVSyncConfigStore: @unchecked Sendable {
    public static let shared = WebDAVSyncConfigStore()
    public static let storageKey = "legado.webdav.config.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> WebDAVSyncConfig {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: Self.storageKey),
              let config = try? JSONDecoder().decode(WebDAVSyncConfig.self, from: data) else {
            return WebDAVSyncConfig()
        }
        return config
    }

    public func save(_ config: WebDAVSyncConfig) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

/// Blocks cross-origin redirects so HTTP Basic credentials are never forwarded to another host or downgraded to HTTP.
public final class WebDAVRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public override init() { super.init() }

    public static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lScheme = lhs.scheme?.lowercased(),
              let rScheme = rhs.scheme?.lowercased(),
              lScheme == rScheme,
              let lHost = lhs.host?.lowercased(),
              let rHost = rhs.host?.lowercased(),
              lHost == rHost else {
            return false
        }
        let lPort = lhs.port ?? (lScheme == "https" ? 443 : 80)
        let rPort = rhs.port ?? (rScheme == "https" ? 443 : 80)
        return lPort == rPort
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let originalURL = task.originalRequest?.url,
              let targetURL = request.url,
              Self.isSameOrigin(originalURL, targetURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

public struct WebDAVRemoteBackup: Identifiable, Hashable, Sendable {
    public let fileName: String
    public let size: Int64
    public let lastModified: String?

    public var id: String { fileName }

    public init(fileName: String, size: Int64, lastModified: String? = nil) {
        self.fileName = fileName
        self.size = size
        self.lastModified = lastModified
    }
}

public struct WebDAVBackupSnapshot: Sendable {
    public var books: [Book]
    public var bookSources: [BookSource]
    public var replaceRules: [ReplaceRule]
    public var rssSources: [RssSource]
    public var bookGroups: [BookGroup]
    public var bookmarks: [Bookmark]
    public var includedFiles: [String]

    public init(
        books: [Book] = [],
        bookSources: [BookSource] = [],
        replaceRules: [ReplaceRule] = [],
        rssSources: [RssSource] = [],
        bookGroups: [BookGroup] = [],
        bookmarks: [Bookmark] = [],
        includedFiles: [String] = []
    ) {
        self.books = books
        self.bookSources = bookSources
        self.replaceRules = replaceRules
        self.rssSources = rssSources
        self.bookGroups = bookGroups
        self.bookmarks = bookmarks
        self.includedFiles = includedFiles
    }
}

public struct WebDAVRestoreSummary: Equatable, Sendable {
    public let booksCount: Int
    public let bookSourcesCount: Int
    public let replaceRulesCount: Int
    public let rssSourcesCount: Int
    public let bookGroupsCount: Int
    public let bookmarksCount: Int

    public var formattedSummary: String {
        "已合并恢复：书籍 \(booksCount) 本、书源 \(bookSourcesCount) 个、净化规则 \(replaceRulesCount) 条、RSS 源 \(rssSourcesCount) 个、分组 \(bookGroupsCount) 个、书签 \(bookmarksCount) 条。"
    }
}

public enum WebDAVSyncError: Error, LocalizedError, Equatable {
    case invalidServerURL
    case invalidRemotePath
    case missingCredentials
    case invalidBackupFilename
    case authenticationFailed
    case crossOriginRedirectBlocked
    case httpStatus(Int, String)
    case archiveTooLarge(Int)
    case invalidArchive(String)
    case keychainFailure(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            "WebDAV 服务器地址无效，请填写以 https:// 或 http:// 开头的完整地址。"
        case .invalidRemotePath:
            "远程备份目录格式无效，不能包含上级目录（..）。"
        case .missingCredentials:
            "请填写 WebDAV 用户名与应用密码。"
        case .invalidBackupFilename:
            "备份文件名包含非法路径字符，已拒绝操作。"
        case .authenticationFailed:
            "身份认证失败（401/403），请检查账号和应用密码是否正确。"
        case .crossOriginRedirectBlocked:
            "检测到跨站或降级重定向，出于凭据安全已中止请求。"
        case .httpStatus(let code, let detail):
            detail.isEmpty ? "WebDAV 请求失败（HTTP \(code)）。" : "WebDAV 请求失败（HTTP \(code)）：\(detail)"
        case .archiveTooLarge(let maxMB):
            "备份文件体积超过 \(maxMB) MB 安全上限，已停止读取。"
        case .invalidArchive(let detail):
            "备份压缩包无效：\(detail)"
        case .keychainFailure(let status):
            "系统钥匙串读写失败（状态码 \(status)）。"
        }
    }
}

public actor WebDAVSyncService {
    public static let maxArchiveBytes = 50 * 1_024 * 1_024
    public static let maxEntryBytes = 25 * 1_024 * 1_024

    private let session: URLSession
    private let redirectGuard: WebDAVRedirectGuard

    public init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? {
            let value = URLSessionConfiguration.ephemeral
            value.httpShouldSetCookies = false
            value.urlCache = nil
            value.requestCachePolicy = .reloadIgnoringLocalCacheData
            value.timeoutIntervalForRequest = 30
            value.timeoutIntervalForResource = 120
            return value
        }()
        let guardDelegate = WebDAVRedirectGuard()
        self.redirectGuard = guardDelegate
        self.session = URLSession(configuration: config, delegate: guardDelegate, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    // MARK: - URL & Auth Validation

    public static func normalizedBaseURL(from raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty else {
            throw WebDAVSyncError.invalidServerURL
        }
        var normalized = trimmed
        if !normalized.hasSuffix("/") {
            normalized.append("/")
        }
        guard let url = URL(string: normalized) else {
            throw WebDAVSyncError.invalidServerURL
        }
        return url
    }

    public static func normalizedPathSegments(from raw: String) throws -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return [] }
        let segments = trimmed.split(separator: "/").map(String.init)
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." || segment.contains("\\") {
                throw WebDAVSyncError.invalidRemotePath
            }
        }
        return segments
    }

    public static func backupFolderURL(for config: WebDAVSyncConfig) throws -> URL {
        var url = try normalizedBaseURL(from: config.serverURL)
        let segments = try normalizedPathSegments(from: config.remotePath)
        for segment in segments {
            url.appendPathComponent(segment, isDirectory: true)
        }
        if !url.absoluteString.hasSuffix("/") {
            url = URL(string: url.absoluteString + "/") ?? url
        }
        return url
    }

    public static func defaultBackupFilename(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return "backup\(formatter.string(from: date)).zip"
    }

    private static func authorizationHeader(username: String, password: String) throws -> String {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else {
            throw WebDAVSyncError.missingCredentials
        }
        let token = Data("\(user):\(password)".utf8).base64EncodedString()
        return "Basic \(token)"
    }

    private func authorizedRequest(url: URL, method: String, authHeader: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("Legado-iPad/0.1.16", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVSyncError.httpStatus(0, "服务器未返回有效 HTTP 响应")
        }
        if (300...399).contains(http.statusCode) {
            throw WebDAVSyncError.crossOriginRedirectBlocked
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw WebDAVSyncError.authenticationFailed
        }
        return (data, http)
    }

    // MARK: - Remote Operations

    public func testConnection(config: WebDAVSyncConfig, password: String) async throws -> String {
        let auth = try Self.authorizationHeader(username: config.username, password: password)
        let folderURL = try Self.backupFolderURL(for: config)

        var propfind = authorizedRequest(url: folderURL, method: "PROPFIND", authHeader: auth)
        propfind.setValue("0", forHTTPHeaderField: "Depth")
        propfind.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        propfind.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>
        """.utf8)

        let (_, response) = try await send(propfind)
        if (200...299).contains(response.statusCode) {
            return "连接成功，目录已就绪：\(folderURL.absoluteString)"
        }
        if response.statusCode == 404 {
            try await ensureRemoteDirectory(config: config, authHeader: auth)
            return "连接成功，已自动创建备份目录：\(folderURL.absoluteString)"
        }
        throw WebDAVSyncError.httpStatus(response.statusCode, "无法访问备份目录")
    }

    public func ensureRemoteDirectory(config: WebDAVSyncConfig, authHeader: String) async throws {
        var current = try Self.normalizedBaseURL(from: config.serverURL)
        let segments = try Self.normalizedPathSegments(from: config.remotePath)
        for segment in segments {
            current.appendPathComponent(segment, isDirectory: true)
            let mkcol = authorizedRequest(url: current, method: "MKCOL", authHeader: authHeader)
            let (_, response) = try await send(mkcol)
            guard (200...299).contains(response.statusCode)
                    || response.statusCode == 405
                    || response.statusCode == 301 else {
                throw WebDAVSyncError.httpStatus(response.statusCode, "创建远程目录 \(segment) 失败")
            }
        }
    }

    public func listBackups(config: WebDAVSyncConfig, password: String) async throws -> [WebDAVRemoteBackup] {
        let auth = try Self.authorizationHeader(username: config.username, password: password)
        let folderURL = try Self.backupFolderURL(for: config)

        var propfind = authorizedRequest(url: folderURL, method: "PROPFIND", authHeader: auth)
        propfind.setValue("1", forHTTPHeaderField: "Depth")
        propfind.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        propfind.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:displayname/>
            <d:getcontentlength/>
            <d:getlastmodified/>
          </d:prop>
        </d:propfind>
        """.utf8)

        let (data, response) = try await send(propfind)
        if response.statusCode == 404 {
            return []
        }
        guard (200...299).contains(response.statusCode) else {
            throw WebDAVSyncError.httpStatus(response.statusCode, "获取备份列表失败")
        }
        return Self.parsePropfindXML(data)
    }

    public func uploadBackup(
        config: WebDAVSyncConfig,
        password: String,
        archiveData: Data,
        fileName: String? = nil
    ) async throws -> WebDAVRemoteBackup {
        let auth = try Self.authorizationHeader(username: config.username, password: password)
        let name = try Self.validatedBackupFileName(fileName ?? Self.defaultBackupFilename())
        let folderURL = try Self.backupFolderURL(for: config)
        let targetURL = folderURL.appendingPathComponent(name, isDirectory: false)
        guard WebDAVRedirectGuard.isSameOrigin(folderURL, targetURL) else {
            throw WebDAVSyncError.invalidBackupFilename
        }

        func performPut() async throws -> HTTPURLResponse {
            var put = authorizedRequest(url: targetURL, method: "PUT", authHeader: auth)
            put.setValue("application/zip", forHTTPHeaderField: "Content-Type")
            put.httpBody = archiveData
            let (_, response) = try await send(put)
            return response
        }

        var response = try await performPut()
        if response.statusCode == 404 || response.statusCode == 409 {
            try await ensureRemoteDirectory(config: config, authHeader: auth)
            response = try await performPut()
        }
        guard (200...299).contains(response.statusCode) else {
            throw WebDAVSyncError.httpStatus(response.statusCode, "上传备份失败")
        }
        return WebDAVRemoteBackup(fileName: name, size: Int64(archiveData.count), lastModified: nil)
    }

    public func downloadBackup(
        config: WebDAVSyncConfig,
        password: String,
        fileName: String
    ) async throws -> Data {
        let auth = try Self.authorizationHeader(username: config.username, password: password)
        let validName = try Self.validatedBackupFileName(fileName)
        let folderURL = try Self.backupFolderURL(for: config)
        let targetURL = folderURL.appendingPathComponent(validName, isDirectory: false)
        guard WebDAVRedirectGuard.isSameOrigin(folderURL, targetURL) else {
            throw WebDAVSyncError.invalidBackupFilename
        }

        let get = authorizedRequest(url: targetURL, method: "GET", authHeader: auth)
        let (data, response) = try await send(get)
        guard (200...299).contains(response.statusCode) else {
            throw WebDAVSyncError.httpStatus(response.statusCode, "下载备份失败")
        }
        guard data.count <= Self.maxArchiveBytes else {
            throw WebDAVSyncError.archiveTooLarge(Self.maxArchiveBytes / 1_024 / 1_024)
        }
        return data
    }

    // MARK: - Android-Compatible ZIP Packing & Unpacking

    public static func validatedBackupFileName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              trimmed.lowercased().hasSuffix(".zip") else {
            throw WebDAVSyncError.invalidBackupFilename
        }
        return trimmed
    }

    public static func createBackupArchive(from snapshot: WebDAVBackupSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let archive: Archive
        do {
            archive = try Archive(data: Data(), accessMode: .create)
        } catch {
            throw WebDAVSyncError.invalidArchive(error.localizedDescription)
        }

        let entries: [(String, Data)] = [
            ("bookshelf.json", try encoder.encode(snapshot.books)),
            ("bookSource.json", try encoder.encode(snapshot.bookSources)),
            ("replaceRule.json", try encoder.encode(snapshot.replaceRules)),
            ("rssSources.json", try encoder.encode(snapshot.rssSources)),
            ("bookGroup.json", try encoder.encode(snapshot.bookGroups)),
            ("bookmark.json", try encoder.encode(snapshot.bookmarks))
        ]

        for (fileName, payload) in entries {
            do {
                try archive.addEntry(
                    with: fileName,
                    type: .file,
                    uncompressedSize: Int64(payload.count),
                    compressionMethod: .deflate
                ) { position, size in
                    let start = Int(position)
                    let end = min(start + size, payload.count)
                    guard start < end else { return Data() }
                    return payload.subdata(in: start..<end)
                }
            } catch {
                throw WebDAVSyncError.invalidArchive("写入 \(fileName) 失败：\(error.localizedDescription)")
            }
        }

        guard let output = archive.data, !output.isEmpty else {
            throw WebDAVSyncError.invalidArchive("生成的压缩包为空")
        }
        return output
    }

    public static func parseBackupArchive(_ data: Data) throws -> WebDAVBackupSnapshot {
        guard !data.isEmpty else {
            throw WebDAVSyncError.invalidArchive("压缩包内容为空")
        }
        guard data.count <= maxArchiveBytes else {
            throw WebDAVSyncError.archiveTooLarge(maxArchiveBytes / 1_024 / 1_024)
        }

        let archive: Archive
        do {
            archive = try Archive(data: data, accessMode: .read)
        } catch {
            throw WebDAVSyncError.invalidArchive("无法打开 ZIP 文件：\(error.localizedDescription)")
        }

        var snapshot = WebDAVBackupSnapshot()
        var totalDecodedBytes = 0
        let decoder = JSONDecoder()

        for entry in archive {
            guard entry.type == .file else { continue }
            let rawPath = entry.path.replacingOccurrences(of: "\\", with: "/")
            if rawPath.hasPrefix("/") || rawPath.split(separator: "/").contains("..") {
                throw WebDAVSyncError.invalidArchive("检测到不安全的压缩包路径：\(entry.path)")
            }
            if entry.uncompressedSize > UInt64(maxEntryBytes) {
                throw WebDAVSyncError.archiveTooLarge(maxEntryBytes / 1_024 / 1_024)
            }

            let baseName = (rawPath as NSString).lastPathComponent.lowercased()
            let knownNames: Set<String> = [
                "bookshelf.json", "booksource.json", "replacerule.json",
                "rsssources.json", "rsssource.json", "bookgroup.json", "bookmark.json"
            ]
            guard knownNames.contains(baseName) else { continue }

            var payload = Data()
            do {
                _ = try archive.extract(entry) { chunk in
                    if payload.count + chunk.count > maxEntryBytes
                        || totalDecodedBytes + payload.count + chunk.count > maxArchiveBytes {
                        throw WebDAVSyncError.archiveTooLarge(maxArchiveBytes / 1_024 / 1_024)
                    }
                    payload.append(chunk)
                }
            } catch let error as WebDAVSyncError {
                throw error
            } catch {
                throw WebDAVSyncError.invalidArchive("解压 \(baseName) 失败：\(error.localizedDescription)")
            }

            totalDecodedBytes += payload.count
            let cleaned = stripUTF8BOM(payload)
            snapshot.includedFiles.append(baseName)

            switch baseName {
            case "bookshelf.json":
                snapshot.books = decodeTolerantArray(Book.self, from: cleaned, decoder: decoder)
            case "booksource.json":
                if let decoded = try? BookSourceImporter().decode(cleaned) {
                    snapshot.bookSources = decoded
                } else {
                    snapshot.bookSources = decodeTolerantArray(BookSource.self, from: cleaned, decoder: decoder)
                }
            case "replacerule.json":
                snapshot.replaceRules = decodeTolerantArray(ReplaceRule.self, from: cleaned, decoder: decoder)
            case "rsssources.json", "rsssource.json":
                if let decoded = try? RSSSourceImporter().decode(cleaned).sources {
                    snapshot.rssSources = decoded
                } else {
                    snapshot.rssSources = decodeTolerantArray(RssSource.self, from: cleaned, decoder: decoder)
                }
            case "bookgroup.json":
                snapshot.bookGroups = decodeTolerantArray(BookGroup.self, from: cleaned, decoder: decoder)
            case "bookmark.json":
                snapshot.bookmarks = decodeTolerantArray(Bookmark.self, from: cleaned, decoder: decoder)
            default:
                break
            }
        }

        if snapshot.includedFiles.isEmpty {
            throw WebDAVSyncError.invalidArchive("压缩包内未找到 Legado 备份文件（bookshelf.json / bookSource.json 等）")
        }
        return snapshot
    }

    private static func stripUTF8BOM(_ data: Data) -> Data {
        let bom = Data([0xEF, 0xBB, 0xBF])
        return data.starts(with: bom) ? Data(data.dropFirst(3)) : data
    }

    private static func decodeTolerantArray<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        decoder: JSONDecoder
    ) -> [T] {
        guard !data.isEmpty else { return [] }
        if let full = try? decoder.decode([T].self, from: data) {
            return full
        }
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        var results: [T] = []
        results.reserveCapacity(rawArray.count)
        for item in rawArray {
            guard JSONSerialization.isValidJSONObject(item),
                  let itemData = try? JSONSerialization.data(withJSONObject: item),
                  let decoded = try? decoder.decode(T.self, from: itemData) else {
                continue
            }
            results.append(decoded)
        }
        return results
    }

    // MARK: - PROPFIND XML Parsing

    public static func parsePropfindXML(_ data: Data) -> [WebDAVRemoteBackup] {
        let parserDelegate = WebDAVPropfindParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        parser.parse()
        return parserDelegate.backups.sorted { lhs, rhs in
            if lhs.fileName != rhs.fileName {
                return lhs.fileName > rhs.fileName
            }
            return lhs.size > rhs.size
        }
    }
}

private final class WebDAVPropfindParser: NSObject, XMLParserDelegate {
    private(set) var backups: [WebDAVRemoteBackup] = []

    private var inResponse = false
    private var currentElement = ""
    private var buffer = ""
    private var currentHref = ""
    private var currentDisplayName = ""
    private var currentSize: Int64 = 0
    private var currentLastModified: String?

    private static func localName(of qualifiedName: String) -> String {
        if let colon = qualifiedName.lastIndex(of: ":") {
            return String(qualifiedName[qualifiedName.index(after: colon)...]).lowercased()
        }
        return qualifiedName.lowercased()
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = Self.localName(of: elementName)
        if name == "response" {
            inResponse = true
            currentHref = ""
            currentDisplayName = ""
            currentSize = 0
            currentLastModified = nil
        } else if inResponse {
            currentElement = name
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inResponse, !currentElement.isEmpty else { return }
        buffer.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = Self.localName(of: elementName)
        if name == "response", inResponse {
            defer { inResponse = false }
            let rawName: String
            if !currentDisplayName.isEmpty {
                rawName = currentDisplayName
            } else {
                let decodedHref = currentHref.removingPercentEncoding ?? currentHref
                let trimmed = decodedHref.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                rawName = (trimmed as NSString).lastPathComponent
            }
            let cleanName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanName.lowercased().hasSuffix(".zip"),
               !cleanName.contains("/"),
               !cleanName.contains("\\"),
               !cleanName.contains("..") {
                backups.append(WebDAVRemoteBackup(
                    fileName: cleanName,
                    size: max(currentSize, 0),
                    lastModified: currentLastModified
                ))
            }
            return
        }

        guard inResponse else { return }
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href":
            if currentHref.isEmpty { currentHref = value }
        case "displayname":
            if currentDisplayName.isEmpty { currentDisplayName = value }
        case "getcontentlength":
            if let parsed = Int64(value) { currentSize = parsed }
        case "getlastmodified":
            if !value.isEmpty { currentLastModified = value }
        default:
            break
        }
        currentElement = ""
        buffer = ""
    }
}

public enum WebDAVRestoreEngine {
    public static func defaultReplaceRulesURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
            .appendingPathComponent("replace-rules.json")
    }

    public static func exportSnapshot(
        database: LegadoDatabase,
        replaceRuleRepository: any ReplaceRuleRepository
    ) async throws -> WebDAVBackupSnapshot {
        async let books = database.loadBooks()
        async let sources = database.loadBookSources()
        async let groups = database.loadBookGroups()
        async let bookmarks = database.loadBookmarks()
        async let rssSources = database.loadRssSources()
        async let replaceRules = replaceRuleRepository.load()
        return try await WebDAVBackupSnapshot(
            books: books,
            bookSources: sources,
            replaceRules: replaceRules,
            rssSources: rssSources,
            bookGroups: groups,
            bookmarks: bookmarks,
            includedFiles: [
                "bookshelf.json", "bookSource.json", "replaceRule.json",
                "rssSources.json", "bookGroup.json", "bookmark.json"
            ]
        )
    }

    public static func mergeRestore(
        snapshot: WebDAVBackupSnapshot,
        into database: LegadoDatabase,
        replaceRuleRepository: any ReplaceRuleRepository
    ) async throws -> WebDAVRestoreSummary {
        var restoredBooksCount = 0
        if snapshot.includedFiles.contains("bookshelf.json"), !snapshot.books.isEmpty {
            let existing = try await database.loadBooks()
            var merged = existing
            for incoming in snapshot.books {
                if let index = merged.firstIndex(where: { $0.bookUrl == incoming.bookUrl }) {
                    let current = merged[index]
                    if incoming.durChapterTime >= current.durChapterTime {
                        merged[index] = incoming
                    }
                    restoredBooksCount += 1
                } else if incoming.origin == "local",
                          let localIndex = merged.firstIndex(where: {
                              $0.origin == "local" && $0.name == incoming.name && $0.author == incoming.author
                          }) {
                    // Keep the on-device local file URL while adopting newer reading progress.
                    if incoming.durChapterTime > merged[localIndex].durChapterTime {
                        merged[localIndex].durChapterIndex = incoming.durChapterIndex
                        merged[localIndex].durChapterPos = incoming.durChapterPos
                        merged[localIndex].durChapterTitle = incoming.durChapterTitle
                        merged[localIndex].durChapterTime = incoming.durChapterTime
                        if let epubLocation = incoming.readConfig?.epubLocation {
                            if merged[localIndex].readConfig == nil {
                                merged[localIndex].readConfig = BookReadConfig()
                            }
                            merged[localIndex].readConfig?.epubLocation = epubLocation
                        }
                    }
                    restoredBooksCount += 1
                } else if incoming.origin != "local" {
                    merged.append(incoming)
                    restoredBooksCount += 1
                }
            }
            try await database.replaceBooks(merged)
        }

        var restoredSourcesCount = 0
        if snapshot.includedFiles.contains("booksource.json"), !snapshot.bookSources.isEmpty {
            var merged = try await database.loadBookSources()
            var indexByURL = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($1.bookSourceUrl, $0) })
            for incoming in snapshot.bookSources where !incoming.bookSourceUrl.isEmpty {
                if let index = indexByURL[incoming.bookSourceUrl] {
                    if incoming.lastUpdateTime >= merged[index].lastUpdateTime {
                        merged[index] = incoming
                    }
                } else {
                    indexByURL[incoming.bookSourceUrl] = merged.count
                    merged.append(incoming)
                }
                restoredSourcesCount += 1
            }
            try await database.replaceBookSources(merged)
        }

        var restoredRulesCount = 0
        if snapshot.includedFiles.contains("replacerule.json"), !snapshot.replaceRules.isEmpty {
            let existing = try await replaceRuleRepository.load()
            let merged = ReplaceRuleImporter().merge(snapshot.replaceRules, into: existing)
            try await replaceRuleRepository.save(merged)
            restoredRulesCount = snapshot.replaceRules.count
        }

        var restoredRSSCount = 0
        if (snapshot.includedFiles.contains("rsssources.json") || snapshot.includedFiles.contains("rsssource.json")),
           !snapshot.rssSources.isEmpty {
            var merged = try await database.loadRssSources()
            var indexByURL = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($1.sourceUrl, $0) })
            for incoming in snapshot.rssSources where !incoming.sourceUrl.isEmpty {
                if let index = indexByURL[incoming.sourceUrl] {
                    if incoming.lastUpdateTime >= merged[index].lastUpdateTime {
                        merged[index] = incoming
                    }
                } else {
                    indexByURL[incoming.sourceUrl] = merged.count
                    merged.append(incoming)
                }
                restoredRSSCount += 1
            }
            try await database.replaceRssSources(merged)
        }

        var restoredGroupsCount = 0
        if snapshot.includedFiles.contains("bookgroup.json"), !snapshot.bookGroups.isEmpty {
            var merged = try await database.loadBookGroups()
            var indexByID = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($1.groupId, $0) })
            for incoming in snapshot.bookGroups {
                if let index = indexByID[incoming.groupId] {
                    merged[index] = incoming
                } else {
                    indexByID[incoming.groupId] = merged.count
                    merged.append(incoming)
                }
                restoredGroupsCount += 1
            }
            try await database.replaceBookGroups(merged)
        }

        var restoredBookmarksCount = 0
        if snapshot.includedFiles.contains("bookmark.json"), !snapshot.bookmarks.isEmpty {
            var merged = try await database.loadBookmarks()
            var indexByID = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($1.id, $0) })
            for incoming in snapshot.bookmarks {
                if let index = indexByID[incoming.id] {
                    merged[index] = incoming
                } else {
                    indexByID[incoming.id] = merged.count
                    merged.append(incoming)
                }
                restoredBookmarksCount += 1
            }
            try await database.replaceBookmarks(merged)
        }

        return WebDAVRestoreSummary(
            booksCount: restoredBooksCount,
            bookSourcesCount: restoredSourcesCount,
            replaceRulesCount: restoredRulesCount,
            rssSourcesCount: restoredRSSCount,
            bookGroupsCount: restoredGroupsCount,
            bookmarksCount: restoredBookmarksCount
        )
    }
}
