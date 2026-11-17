import Foundation

/// Persisted folder grants never invoke UI during restoration.
struct PreviewFolderBookmarkStore {
    static let key = "preview.authorizedFolderBookmarks"
    struct Resolution { var url: URL; var isStale: Bool }
    /// `missing` is the only outcome that deletes a grant. An unplugged USB drive or an
    /// unreachable SMB share is `unavailable`: the bookmark stays and comes back later.
    enum Outcome { case resolved(Resolution), missing, unavailable }
    var defaults: UserDefaults
    var resolve: (Data) -> Outcome = { data in
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [.withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            return .resolved(Resolution(url: url, isStale: stale))
        } catch {
            return PreviewFolderBookmarkStore.outcome(for: error, bookmark: data)
        }
    }
    /// A URL from a resolved bookmark is only readable while its security scope is open; without it renewing a
    /// stale bookmark fails and the stale one is kept. Starting access is balanced and harmless when already open.
    var create: (URL) -> Data? = { url in
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func folders(containing file: URL) -> [URL] {
        authorizedFolders().filter { MediaFileIdentity.folder($0, contains: file) }
    }

    func authorizedFolders() -> [URL] { reconciled().compactMap { $0.1 } }

    @discardableResult
    func remember(_ folder: URL) -> Bool {
        remember([folder])
    }

    /// Persist the whole selection together and retain every previously saved grant.
    @discardableResult
    func remember(_ folders: [URL]) -> Bool {
        guard !folders.isEmpty else { return true }
        var paths: Set<URL> = []
        var bookmarks: [Data] = []
        for folder in folders {
            guard folder.isFileURL else { return false }
            guard paths.insert(MediaFileIdentity.canonicalURL(folder)).inserted else { continue }
            guard let bookmark = create(folder) else { return false }
            bookmarks.append(bookmark)
        }
        let other = reconciled().filter { entry in
            entry.1.map { !paths.contains(MediaFileIdentity.canonicalURL($0)) } ?? true
        }.map { $0.0 }
        defaults.set(bookmarks + other, forKey: Self.key)
        return true
    }

    /// Only a definitive "no such file" on a volume that is itself reachable deletes a grant.
    static func outcome(for error: Error, bookmark: Data) -> Outcome {
        let nsError = error as NSError
        // Bytes that are not a bookmark at all can never resolve, wherever the volume is.
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadCorruptFileError {
            return .missing
        }
        let missingCodes = [NSFileNoSuchFileError, NSFileReadNoSuchFileError]
        guard nsError.domain == NSCocoaErrorDomain, missingCodes.contains(nsError.code) else {
            return .unavailable
        }
        let values = URL.resourceValues(forKeys: [.volumeURLKey], fromBookmarkData: bookmark)
        guard let volume = values?.volume else { return .missing }
        let volumeReachable = (try? volume.checkResourceIsReachable()) ?? false
        return volumeReachable ? .missing : .unavailable
    }

    /// Unavailable grants keep their original data and resolve to no URL.
    private func reconciled() -> [(Data, URL?)] {
        let stored = defaults.array(forKey: Self.key) as? [Data] ?? []
        var seen: Set<URL> = []
        var keptUnavailable: Set<Data> = []
        let entries = stored.compactMap { data -> (Data, URL?)? in
            switch resolve(data) {
            case .missing:
                return nil
            case .unavailable:
                return keptUnavailable.insert(data).inserted ? (data, nil) : nil
            case let .resolved(result):
                guard result.url.isFileURL,
                      seen.insert(MediaFileIdentity.canonicalURL(result.url)).inserted else { return nil }
                let renewed = result.isStale ? create(result.url) ?? data : data
                return (renewed, result.url)
            }
        }
        let updated = entries.map { $0.0 }
        if updated != stored { defaults.set(updated, forKey: Self.key) }
        return entries
    }
}
