import AppKit
import CoreSpotlight
import CryptoKit
import ImageIO

/// Last-known copies of what the UI shows, so launch and navigation are instant and the network only refreshes.
/// One folder per account; lists are keyed by a hash of their JQL. ponytail: JSON files, no eviction; add an age sweep if it ever matters.
enum DiskCache {
    private static let root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let root = base.appending(path: "Conductor/cache", directoryHint: .isDirectory)
        // A quit can interrupt the background deletion. Only retry folders retired by this app.
        queue.async {
            let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for url in files where url.lastPathComponent.hasPrefix(".removed-") {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return root
    }()

    static func folder(_ account: Account, in directory: URL = root) -> URL {
        directory.appending(path: account.id.uuidString, directoryHint: .isDirectory)
    }

    /// The old host|login names replaced punctuation with underscores. Even a lone remaining login
    /// cannot safely claim one of those folders. Rebuild ambiguous copies from Jira.
    static func migrateLegacyFolders(for accounts: [Account], in directory: URL = root) {
        queue.sync {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            else { return }
            let owners = Dictionary(grouping: accounts) { safe("\($0.site.host() ?? "site")|\($0.email)") }
            for file in files {
                let name = file.lastPathComponent
                guard name.contains("|") || (name.count == 20 && name.allSatisfy(\.isHexDigit)),
                    (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                else { continue }
                if !name.contains("_"), let matches = owners[name], matches.count == 1 {
                    let destination = folder(matches[0], in: directory)
                    if !fm.fileExists(atPath: destination.path) {
                        try? fm.moveItem(at: file, to: destination)
                        continue
                    }
                }
                discard(file, in: directory)
            }
        }
    }

    private static func file(_ account: Account, _ name: String) -> URL {
        folder(account).appending(path: safe(name) + ".json")
    }

    private static func writableFile(_ account: Account, _ name: String) -> URL? {
        guard !account.cacheAccess.isRemoved else { return nil }
        let url = file(account, name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }

    /// Retire the folder in write order before another sign-in can read it. Delete the files off the main thread.
    static func remove(_ account: Account) {
        account.cacheAccess.removed.withLock { $0 = true }
        account.images.invalidate()
        account.cacheAccess.mentions.withLock { $0.names.removeAll() }
        let dir = folder(account)
        queue.sync {
            discard(dir)
            discard(imageFolder(account))
            discard(previewFolder(account))
        }
    }

    private static func discard(_ dir: URL, in directory: URL = root) {
        let fm = FileManager.default
        let retired = directory.appending(path: ".removed-\(UUID().uuidString)")
        do {
            try fm.moveItem(at: dir, to: retired)
            queue.async { try? FileManager.default.removeItem(at: retired) }
        } catch {
            if fm.fileExists(atPath: dir.path) { try? fm.removeItem(at: dir) }
        }
    }

    private static func safe(_ s: String) -> String {
        s.count > 80
            ? hash(s) : s.map { $0.isLetter || $0.isNumber || "-_.@|".contains($0) ? String($0) : "_" }.joined()
    }

    /// Hex from a table: `String(format:)` for each byte was most of what an image lookup cost.
    static func hash(_ s: String) -> String {
        String(
            decoding: SHA256.hash(data: Data(s.utf8)).prefix(10).flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] },
            as: UTF8.self)
    }
    private static let hex = Array("0123456789abcdef".utf8)

    static func load<T: Decodable>(_ type: T.Type = T.self, account: Account, name: String) -> T? {
        guard !account.cacheAccess.isRemoved, let data = try? Data(contentsOf: file(account, name)),
            !account.cacheAccess.isRemoved
        else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// The first pages of the lists saved most recently, by file name: the sidebar's lists (refreshed every launch)
    /// and whatever was open last, so the window can draw them in its first frame.
    static func recentLists(account: Account, limit: Int = 12) -> [String: [Issue]] {
        guard !account.cacheAccess.isRemoved else { return [:] }
        let folder = folder(account)
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let recent = files.filter { $0.lastPathComponent.hasPrefix("list-") }
            .map {
                (
                    $0,
                    (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                        ?? .distantPast
                )
            }
            .sorted { $0.1 > $1.1 }.prefix(limit)
        var out: [String: [Issue]] = [:]
        for (url, _) in recent {
            if let data = try? Data(contentsOf: url), let issues = try? JSONDecoder().decode([Issue].self, from: data) {
                out[url.deletingPathExtension().lastPathComponent] = issues
            }
        }
        return account.cacheAccess.isRemoved ? [:] : out
    }

    /// Same as `load`, but the read and decode happen off the main thread.
    static func loadAsync<T: Decodable & Sendable>(_ type: T.Type = T.self, account: Account, name: String) async -> T?
    {
        await Task.detached(priority: .userInitiated) { load(T.self, account: account, name: name) }.value
    }

    static func save(_ value: some Encodable, account: Account, name: String) {
        guard let url = writableFile(account, name), let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// When `name` was written, or the date it was saved as of.
    static func modified(account: Account, name: String) -> Date? {
        guard !account.cacheAccess.isRemoved else { return nil }
        return try? file(account, name).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Encodes and writes in the background; a cache never needs to wait for the disk.
    static func saveAsync(_ value: some Encodable & Sendable, account: Account, name: String) {
        queue.async { save(value, account: account, name: name) }
    }

    /// In line with the writes, so a copy saved a moment earlier goes too.
    static func removeAsync(account: Account, name: String) {
        queue.async { try? FileManager.default.removeItem(at: file(account, name)) }
    }

    /// The last whole list queued by one page. ListRow is immutable, so an unchanged row
    /// usually costs only a pointer comparison, even in a list of thousands.
    struct ListSnapshot: Sendable {
        let rows: [ListRow]
        let date: Date

        /// On the cache queue, including the copy out of the list rows. Only advance the
        /// date of our own last save: another window can replace the file, or Clear Cache remove it.
        @discardableResult
        func save(to url: URL, replacing previous: Self?) throws -> Bool {
            let attributes: [FileAttributeKey: Any] = [.modificationDate: date]
            if let previous, rows.count == previous.rows.count,
                // URL.resourceValues can return the timestamp cached before the previous touch.
                let stamp = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date,
                stamp == previous.date,
                zip(rows, previous.rows).allSatisfy({ $0 === $1 || $0.issue == $1.issue })
            {
                try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
                return false
            }
            try JSONEncoder().encode(rows.map(\.issue)).write(to: url, options: .atomic)
            try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
            return true
        }

        func saveAsync(account: Account, name: String, replacing previous: Self?) {
            queue.async {
                guard let url = writableFile(account, name) else { return }
                _ = try? save(to: url, replacing: previous)
            }
        }
    }

    /// Every background write in order, so a quick second save of a file never lands before the first.
    private static let queue = DispatchQueue(label: "org.evgenii.conductor.cache", qos: .utility)

    /// Returns once every write queued so far has landed: a test that reads a file back waits for it here.
    static func drained() async { await withCheckedContinuation { done in queue.async { done.resume() } } }

    /// Call `Session.clearCache`, which also forgets what these files were. On the main actor, so that the deletion is
    /// queued before anything else there can save.
    @MainActor static func clear(_ folders: [URL], for id: UUID?, defaults: UserDefaults) async {
        let paths = scoped(folders, for: id)
        // Order both deletions before a later refresh can write new copies.
        let deletion = Spotlight.clear(for: id, defaults: defaults)
        await withCheckedContinuation { done in
            queue.async {
                for folder in paths { try? FileManager.default.removeItem(at: folder) }
                done.resume()
            }
        }
        await deletion?.value
    }

    // MARK: Images

    private static let imageRoot = URL.cachesDirectory.appending(path: "Conductor/images", directoryHint: .isDirectory)
    private static let previewRoot = FileManager.default.temporaryDirectory.appending(
        path: "attachments", directoryHint: .isDirectory)
    static let folders = [root, imageRoot, previewRoot]

    private static func scoped(_ folders: [URL], for id: UUID?) -> [URL] {
        guard let id else { return folders }
        return folders.map { $0.appending(path: id.uuidString, directoryHint: .isDirectory) }
    }

    /// Old URL hashes and numeric attachment folders have no owner. Keep the offline copies of signed-in users.
    static func removeLegacyMedia(keeping accounts: Set<UUID>, images: URL = imageRoot, previews: URL = previewRoot) {
        queue.async {
            let fm = FileManager.default
            for root in [images, previews] {
                guard let files = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
                    continue
                }
                for file in files {
                    let name = file.lastPathComponent
                    if let id = UUID(uuidString: name) {
                        if accounts.contains(id) { continue }
                    } else if root == images {
                        guard name.count == 20, name.allSatisfy(\.isHexDigit) else { continue }
                    } else {
                        guard name.allSatisfy(\.isNumber) else { continue }
                    }
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    private static func imageFolder(_ account: Account) -> URL {
        imageRoot.appending(path: account.id.uuidString, directoryHint: .isDirectory)
    }

    static func previewFolder(_ account: Account) -> URL {
        previewRoot.appending(path: account.id.uuidString, directoryHint: .isDirectory)
    }

    /// A preview has to exist before Quick Look or a drag can use it. Serialize its write with sign-out.
    static func storePreview(_ data: Data, at file: URL, account: Account) -> Bool {
        queue.sync { writeMedia(data, at: file, account: account) }
    }

    private static func writeMedia(_ data: Data, at file: URL, account: Account) -> Bool {
        guard !account.cacheAccess.isRemoved else { return false }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return true
        } catch { return false }
    }

    private static func imageFile(_ url: URL, account: Account) -> URL {
        imageFolder(account).appending(path: hash(url.absoluteString))
    }

    static func imageData(for url: URL, account: Account) async -> Data? {
        await Task.detached(priority: .userInitiated) { imageDataNow(for: url, account: account) }.value
    }

    /// Reads on the calling thread: a few kilobytes for an icon, so a view can draw it in its first frame.
    static func imageDataNow(for url: URL, account: Account) -> Data? {
        guard !account.cacheAccess.isRemoved else { return nil }
        let data = try? Data(contentsOf: imageFile(url, account: account))
        return account.cacheAccess.isRemoved ? nil : data
    }
    static func hasImage(for url: URL, account: Account) -> Bool {
        !account.cacheAccess.isRemoved && FileManager.default.fileExists(atPath: imageFile(url, account: account).path)
    }

    /// Bytes on disk for issues, lists and images together.
    static func size(in folders: [URL] = DiskCache.folders, for id: UUID? = nil) async -> Int64 {
        await Task.detached(priority: .utility) { () -> Int64 in
            var total: Int64 = 0
            for dir in scoped(folders, for: id) {
                guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
                    continue
                }
                for f in e.allObjects.compactMap({ $0 as? URL }) {
                    total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
            return total
        }.value
    }

    static func saveImage(_ data: Data, for url: URL, account: Account) {
        queue.async {
            guard writeMedia(data, at: imageFile(url, account: account), account: account) else { return }
            // After the write: a view drawn before it found nothing on disk and marked the image missing again.
            account.images.didSave(url)
        }
    }

    /// Decodes off the main thread; big attachments are shrunk so scrolling a description stays smooth.
    static func decodeImage(_ data: Data, maxPixels: Int = 1600) async -> NSImage? {
        await Task.detached(priority: .userInitiated) { () -> NSImage? in
            // An SVG (Jira's icons) is no ImageIO source: asking it for a thumbnail logs an error pair and fails.
            guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0
            else { return NSImage(data: data) }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return NSImage(data: data)
            }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
    }
}

/// Spotlight knows every issue the app has seen: search "ES-123" or a summary from anywhere and land in Conductor.
@MainActor enum Spotlight {
    /// Keep a slow index write ahead of the deletion on sign-out, and that deletion ahead of a fresh sign-in.
    private static var pending: Task<Void, Never>?
    private static func submit(_ operation: @escaping @Sendable () async throws -> Void) {
        guard !ConductorApp.hostingTests else { return }
        pending = Task.detached(priority: .utility) { [pending] in
            await pending?.value
            do { try await operation() } catch { NSLog("Spotlight update failed: %@", error.localizedDescription) }
        }
    }

    static func clear(for id: UUID?, defaults: UserDefaults) -> Task<Void, Never>? {
        if let domain = id?.uuidString {
            defaults.removeObject(forKey: wholeKey(domain))
            submit { try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain]) }
        } else {
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(wholeKey("")) {
                defaults.removeObject(forKey: key)
            }
            submit { try await CSSearchableIndex.default().deleteAllSearchableItems() }
        }
        return pending
    }

    nonisolated static func identifier(_ key: String, account: Account) -> String {
        "\(account.id.uuidString)|\(key)"
    }

    /// Builds and submits the items on a background thread: a list fetch or the warm pass hands over hundreds.
    static func index(_ issues: [Issue], account: Account) {
        guard !issues.isEmpty else { return }
        submit {
            guard !account.cacheAccess.isRemoved else { return }
            let items = issues.map { issue -> CSSearchableItem in
                let a = CSSearchableItemAttributeSet(contentType: .text)
                a.title = "\(issue.key)  \(issue.fields.summary)"
                a.contentDescription = [
                    issue.fields.status.name, issue.fields.assignee?.displayName, issue.fields.project?.name,
                ].compactMap { $0 }.joined(separator: " · ")
                a.keywords = [issue.key, issue.fields.project?.key ?? "", issue.fields.issuetype.name]
                a.identifier = issue.key
                let item = CSSearchableItem(
                    uniqueIdentifier: identifier(issue.key, account: account), domainIdentifier: account.id.uuidString,
                    attributeSet: a)
                item.expirationDate = .distantFuture
                return item
            }
            try await CSSearchableIndex.default().indexSearchableItems(items)
        }
    }

    /// The last full pass, separately for each login. Old host-only stamps cannot skip the first per-login pass.
    nonisolated static func wholeKey(_ domain: String) -> String { "spotlightWhole|\(domain)" }

    /// An issue Jira no longer has (a 404 on opening it): Spotlight went on offering it (CON-346).
    static func remove(_ key: String, account: Account) {
        guard !account.cacheAccess.isRemoved else { return }
        let items = [identifier(key, account: account), "\(account.site.host() ?? "")|\(key)"]
        submit { try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: items) }
    }

    static func forget(host: String, account: UUID? = nil, defaults: UserDefaults = .conductor) {
        // Legacy results belonged to the whole site. A second account there may not see the same issues.
        let domains = [host, account?.uuidString].compactMap { $0 }
        for domain in domains { defaults.removeObject(forKey: wholeKey(domain)) }
        submit { try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: domains) }
        if let pending { _ = OutgoingWrites.shared.track([]) { await pending.value } }
    }
}
