import Foundation
import Testing
@testable import LegadoCore

struct WebDAVSyncServiceTests {
    @Test func configPersistenceNeverIncludesPassword() throws {
        let suite = "legado.webdav.config.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WebDAVSyncConfigStore(defaults: defaults)
        let config = WebDAVSyncConfig(
            serverURL: "https://dav.jianguoyun.com/dav/",
            username: "reader@example.com",
            remotePath: "legado",
            lastSyncTime: 1_700_000_000_000
        )
        store.save(config)

        #expect(store.load() == config)
        let rawData = try #require(defaults.data(forKey: WebDAVSyncConfigStore.storageKey))
        let jsonText = String(decoding: rawData, as: UTF8.self)
        #expect(!jsonText.lowercased().contains("password"))
    }

    @Test func redirectGuardBlocksCrossOriginAndSchemeDowngrade() {
        let origin = URL(string: "https://dav.jianguoyun.com/dav/legado/")!
        let sameHost = URL(string: "https://dav.jianguoyun.com:443/dav/legado/backup2026-11-27.zip")!
        let differentHost = URL(string: "https://evil.example.com/dav/legado/")!
        let downgradedScheme = URL(string: "http://dav.jianguoyun.com/dav/legado/")!
        let differentPort = URL(string: "https://dav.jianguoyun.com:8443/dav/legado/")!

        #expect(WebDAVRedirectGuard.isSameOrigin(origin, sameHost))
        #expect(!WebDAVRedirectGuard.isSameOrigin(origin, differentHost))
        #expect(!WebDAVRedirectGuard.isSameOrigin(origin, downgradedScheme))
        #expect(!WebDAVRedirectGuard.isSameOrigin(origin, differentPort))
    }

    @Test func validatesServerURLRemotePathAndBackupFileName() throws {
        let folder = try WebDAVSyncService.backupFolderURL(for: WebDAVSyncConfig(
            serverURL: "https://dav.jianguoyun.com/dav",
            username: "u",
            remotePath: "/legado/ipad/"
        ))
        #expect(folder.absoluteString == "https://dav.jianguoyun.com/dav/legado/ipad/")

        #expect(throws: WebDAVSyncError.invalidServerURL) {
            _ = try WebDAVSyncService.normalizedBaseURL(from: "file:///etc/passwd")
        }
        #expect(throws: WebDAVSyncError.invalidRemotePath) {
            _ = try WebDAVSyncService.normalizedPathSegments(from: "legado/../secret")
        }
        #expect(throws: WebDAVSyncError.invalidBackupFilename) {
            _ = try WebDAVSyncService.validatedBackupFileName("../backup.zip")
        }
        #expect(try WebDAVSyncService.validatedBackupFileName("backup2026-11-27.zip") == "backup2026-11-27.zip")
    }

    @Test func roundTripsAndroidCompatibleBackupArchiveAndMergesIntoDatabase() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("webdav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var book = Book(bookUrl: "https://books.example/1", name: "雪中悍刀行", author: "烽火戏诸侯", origin: "https://source.example")
        book.durChapterIndex = 12
        book.durChapterPos = 340
        book.durChapterTime = 200_000

        let source = BookSource(bookSourceUrl: "https://source.example", bookSourceName: "示例书源")
        let rule = ReplaceRule(id: 1001, name: "去广告", pattern: "广告文本", replacement: "")
        let rss = RssSource(sourceUrl: "https://rss.example/feed", sourceName: "示例订阅")
        let group = BookGroup(groupId: 1, groupName: "玄幻", order: 1)
        let bookmark = Bookmark(time: 123_456, bookName: "雪中悍刀行", bookAuthor: "烽火戏诸侯")

        let snapshot = WebDAVBackupSnapshot(
            books: [book],
            bookSources: [source],
            replaceRules: [rule],
            rssSources: [rss],
            bookGroups: [group],
            bookmarks: [bookmark]
        )

        let zipData = try WebDAVSyncService.createBackupArchive(from: snapshot)
        let parsed = try WebDAVSyncService.parseBackupArchive(zipData)

        #expect(parsed.books.count == 1)
        #expect(parsed.books.first?.name == "雪中悍刀行")
        #expect(parsed.bookSources.count == 1)
        #expect(parsed.replaceRules.count == 1)
        #expect(parsed.rssSources.count == 1)
        #expect(parsed.bookGroups.count == 1)
        #expect(parsed.bookmarks.count == 1)

        let database = try LegadoDatabase(url: directory.appendingPathComponent("legado.sqlite3"))
        let replaceRepo = FileReplaceRuleRepository(fileURL: directory.appendingPathComponent("replace-rules.json"))

        // Pre-seed a newer local copy of the same online book to verify newer progress is preserved.
        var newerLocal = book
        newerLocal.durChapterIndex = 15
        newerLocal.durChapterTime = 300_000
        try await database.replaceBooks([newerLocal])

        let summary = try await WebDAVRestoreEngine.mergeRestore(
            snapshot: parsed,
            into: database,
            replaceRuleRepository: replaceRepo
        )
        #expect(summary.booksCount == 1)
        #expect(summary.bookSourcesCount == 1)
        #expect(summary.replaceRulesCount == 1)
        #expect(summary.rssSourcesCount == 1)

        let loadedBooks = try await database.loadBooks()
        #expect(loadedBooks.first?.durChapterIndex == 15)
        #expect(try await database.loadBookSources().count == 1)
        #expect(try await replaceRepo.load().count == 1)
        #expect(try await database.loadRssSources().count == 1)
    }

    @Test func parsesPropfindMultistatusXML() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/legado/</D:href>
            <D:propstat><D:prop><D:displayname>legado</D:displayname></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/legado/backup2026-11-26.zip</D:href>
            <D:propstat>
              <D:prop>
                <D:displayname>backup2026-11-26.zip</D:displayname>
                <D:getcontentlength>4096</D:getcontentlength>
                <D:getlastmodified>Thu, 26 Nov 2026 10:00:00 GMT</D:getlastmodified>
              </D:prop>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/legado/backup2026-11-27.zip</D:href>
            <D:propstat>
              <D:prop>
                <D:getcontentlength>8192</D:getcontentlength>
                <D:getlastmodified>Fri, 27 Nov 2026 08:00:00 GMT</D:getlastmodified>
              </D:prop>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """
        let backups = WebDAVSyncService.parsePropfindXML(Data(xml.utf8))
        #expect(backups.count == 2)
        #expect(backups[0].fileName == "backup2026-11-27.zip")
        #expect(backups[0].size == 8192)
        #expect(backups[1].fileName == "backup2026-11-26.zip")
        #expect(backups[1].size == 4096)
    }
}
