import Foundation

/// Remembers the last opened folder in `UserDefaults`, so it can be reopened at launch.
///
/// ## Overview
///
/// The Mac app saves the folder's path. On iOS a path isn't enough: the app may only read a
/// folder outside its container through a URL the user picked, or one resolved from a bookmark
/// of it. The iPhone app therefore saves a bookmark, which also follows the folder when it is
/// renamed or moved.
enum LastFolder {
    private static let key = "lastFolder"

    /// Saves `url` as the last folder.
    ///
    /// On iOS, access to `url` must already have been started. If no bookmark can be made, the
    /// folder is forgotten, and the user picks it again after the next launch.
    static func save(_ url: URL) {
        #if os(macOS)
        UserDefaults.standard.set(url.standardizedFileURL.path, forKey: key)
        #else
        let bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: key)
        #endif
    }

    /// The last folder, or `nil` if there is none or it no longer exists.
    ///
    /// A stale bookmark still gives the folder's URL; opening the folder saves a new one.
    static func load() -> URL? {
        #if os(macOS)
        guard let path = UserDefaults.standard.string(forKey: key) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(filePath: path)
        #else
        guard let bookmark = UserDefaults.standard.data(forKey: key) else { return nil }
        var isStale = false
        return try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
        #endif
    }
}
