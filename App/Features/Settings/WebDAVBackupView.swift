import SwiftUI

struct WebDAVBackupView: View {
    @EnvironmentObject private var bookLibrary: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRuleLibrary: ReplaceRuleLibraryModel
    @EnvironmentObject private var rssLibrary: RSSLibraryModel
    @EnvironmentObject private var readingActivity: ReadingActivityModel

    @State private var preset: WebDAVProviderPreset = .jianguoyun
    @State private var serverURL = WebDAVProviderPreset.jianguoyun.defaultURL
    @State private var username = ""
    @State private var password = ""
    @State private var remotePath = "legado"
    @State private var lastSyncTime: Int64?
    @State private var hasStoredPassword = false

    @State private var backups: [WebDAVRemoteBackup] = []
    @State private var pendingRestore: WebDAVRemoteBackup?
    @State private var isWorking = false
    @State private var statusText: String?
    @State private var alertTitle = "WebDAV 同步"
    @State private var alertMessage: String?

    private let service = WebDAVSyncService()

    var body: some View {
        Form {
            Section {
                Picker("服务预设", selection: $preset) {
                    ForEach(WebDAVProviderPreset.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: preset) { next in
                    if !next.defaultURL.isEmpty {
                        serverURL = next.defaultURL
                    }
                }

                TextField("服务器地址（https://...）", text: $serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)

                TextField("账号 / 邮箱", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)

                SecureField("应用密码（加密存入系统钥匙串）", text: $password)
                    .textContentType(.password)

                TextField("远程子目录（默认 legado）", text: $remotePath)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
            } header: {
                Text("WebDAV 账户配置")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(preset.helpText)
                    Label("密码仅通过 iOS Keychain 加密保存，绝不明文写入 UserDefaults 或 SQLite；并启用同源重定向拦截保护凭据。", systemImage: "lock.shield")
                        .font(.caption)
                }
            }

            Section {
                Button {
                    Task { await testConnection() }
                } label: {
                    Label("测试连接并保存配置", systemImage: "network.badge.shield.half.filled")
                }

                Button {
                    Task { await backupNow() }
                } label: {
                    Label("立即备份到 WebDAV", systemImage: "icloud.and.arrow.up")
                }

                Button {
                    Task { await refreshBackups() }
                } label: {
                    Label("刷新云端备份列表", systemImage: "arrow.clockwise")
                }

                if hasStoredPassword {
                    Button("清除钥匙串中保存的密码", role: .destructive) {
                        WebDAVKeychainStore.deletePassword()
                        password = ""
                        hasStoredPassword = false
                        statusText = "已从系统钥匙串移除密码。"
                    }
                }
            } header: {
                Text("同步操作")
            } footer: {
                if let lastSyncTime {
                    Text("上次同步：\(formattedDate(milliseconds: lastSyncTime))")
                } else {
                    Text("备份包采用安卓阅读兼容格式（backupYYYY-MM-DD.zip），包含书架、书源、净化规则、RSS 源、分组与书签。")
                }
            }

            if let statusText {
                Section("状态") {
                    Text(statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("云端备份文件") {
                if backups.isEmpty {
                    Text("点击「刷新云端备份列表」获取远程 backup*.zip 文件")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(backups) { backup in
                        Button {
                            pendingRestore = backup
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "doc.zipper")
                                    .foregroundStyle(ReadingTheme.accent)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(backup.fileName)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    HStack(spacing: 8) {
                                        if backup.size > 0 {
                                            Text(ByteCountFormatter.string(fromByteCount: backup.size, countStyle: .file))
                                        }
                                        if let modified = backup.lastModified, !modified.isEmpty {
                                            Text(modified)
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Text("恢复")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(ReadingTheme.accent)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("WebDAV 备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(isWorking)
        .overlay {
            if isWorking {
                ProgressView("正在同步…")
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .onAppear(perform: loadSavedConfiguration)
        .confirmationDialog(
            "确认恢复云端备份？",
            isPresented: Binding(
                get: { pendingRestore != nil },
                set: { if !$0 { pendingRestore = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let backup = pendingRestore {
                Button("合并恢复 \(backup.fileName)") {
                    Task { await restore(backup) }
                }
            }
            Button("取消", role: .cancel) { pendingRestore = nil }
        } message: {
            Text("将安全合并云端书架、书源、净化规则、RSS 源、分组与书签，保留较新的阅读进度和本机已导入的本地书籍。")
        }
        .alert(alertTitle, isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("好") { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func loadSavedConfiguration() {
        let saved = WebDAVSyncConfigStore.shared.load()
        serverURL = saved.serverURL
        username = saved.username
        remotePath = saved.remotePath
        lastSyncTime = saved.lastSyncTime
        preset = WebDAVProviderPreset.detect(for: saved.serverURL)
        if let storedPassword = WebDAVKeychainStore.loadPassword(), !storedPassword.isEmpty {
            password = storedPassword
            hasStoredPassword = true
        } else {
            hasStoredPassword = false
        }
    }

    private func persistConfiguration(updatingSyncTime: Bool = false) throws -> WebDAVSyncConfig {
        let syncTime = updatingSyncTime ? Int64(Date().timeIntervalSince1970 * 1_000) : lastSyncTime
        let config = WebDAVSyncConfig(
            serverURL: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            remotePath: remotePath.trimmingCharacters(in: .whitespacesAndNewlines),
            lastSyncTime: syncTime
        )
        WebDAVSyncConfigStore.shared.save(config)
        try WebDAVKeychainStore.savePassword(password)
        hasStoredPassword = !password.isEmpty
        if updatingSyncTime {
            lastSyncTime = syncTime
        }
        return config
    }

    private func testConnection() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let config = try persistConfiguration()
            let detail = try await service.testConnection(config: config, password: password)
            statusText = detail
            let remote = try? await service.listBackups(config: config, password: password)
            if let remote { backups = remote }
            alertTitle = "连接成功"
            alertMessage = detail
        } catch {
            alertTitle = "连接失败"
            alertMessage = error.localizedDescription
        }
    }

    private func backupNow() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let config = try persistConfiguration()
            let database = try LegadoDatabase(url: LegadoDatabase.defaultURL())
            let replaceRepo = FileReplaceRuleRepository(fileURL: WebDAVRestoreEngine.defaultReplaceRulesURL())
            let snapshot = try await WebDAVRestoreEngine.exportSnapshot(
                database: database,
                replaceRuleRepository: replaceRepo
            )
            let archiveData = try WebDAVSyncService.createBackupArchive(from: snapshot)
            let uploaded = try await service.uploadBackup(
                config: config,
                password: password,
                archiveData: archiveData
            )
            _ = try persistConfiguration(updatingSyncTime: true)
            if let remote = try? await service.listBackups(config: config, password: password) {
                backups = remote
            }
            let sizeText = ByteCountFormatter.string(fromByteCount: uploaded.size, countStyle: .file)
            let summary = "已上传 \(uploaded.fileName)（\(sizeText)）：书籍 \(snapshot.books.count) 本、书源 \(snapshot.bookSources.count) 个、净化规则 \(snapshot.replaceRules.count) 条、RSS 源 \(snapshot.rssSources.count) 个。"
            statusText = summary
            alertTitle = "备份成功"
            alertMessage = summary
        } catch {
            alertTitle = "备份失败"
            alertMessage = error.localizedDescription
        }
    }

    private func refreshBackups() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let config = try persistConfiguration()
            let remote = try await service.listBackups(config: config, password: password)
            backups = remote
            statusText = remote.isEmpty ? "远程目录暂无 .zip 备份文件。" : "已发现 \(remote.count) 个云端备份文件。"
        } catch {
            alertTitle = "刷新失败"
            alertMessage = error.localizedDescription
        }
    }

    private func restore(_ backup: WebDAVRemoteBackup) async {
        pendingRestore = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let config = try persistConfiguration()
            let data = try await service.downloadBackup(
                config: config,
                password: password,
                fileName: backup.fileName
            )
            let snapshot = try WebDAVSyncService.parseBackupArchive(data)
            let database = try LegadoDatabase(url: LegadoDatabase.defaultURL())
            let replaceRepo = FileReplaceRuleRepository(fileURL: WebDAVRestoreEngine.defaultReplaceRulesURL())
            let summary = try await WebDAVRestoreEngine.mergeRestore(
                snapshot: snapshot,
                into: database,
                replaceRuleRepository: replaceRepo
            )
            _ = try persistConfiguration(updatingSyncTime: true)

            await bookLibrary.load()
            await sourceLibrary.reload()
            await replaceRuleLibrary.load()
            await rssLibrary.load()
            await readingActivity.load()

            statusText = summary.formattedSummary
            alertTitle = "恢复完成"
            alertMessage = summary.formattedSummary
        } catch {
            alertTitle = "恢复失败"
            alertMessage = error.localizedDescription
        }
    }

    private func formattedDate(milliseconds: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
