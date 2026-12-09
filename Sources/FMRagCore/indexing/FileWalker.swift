import Foundation

/// Lists the documents in a folder that fm-rag can read.
///
/// ## Overview
///
/// ``files()`` returns every regular file under ``root`` that ``Extractor`` can read, with
/// its path relative to ``root``. It skips hidden files and folders, package contents
/// (`.app`, `.pages`, `.rtfd`, …) and the build and dependency folders in `skippedDirectories`.
/// Results are sorted by relative path, so runs are deterministic.
///
/// ``root`` may itself be a symlink; it is resolved first. Symlinks inside the folder are
/// not followed, so a linked file or folder is not indexed twice (or in a loop).
///
/// - SeeAlso: ``Indexer``, which indexes the files it returns.
struct FileWalker {
    /// The folder to list; may be a symlink.
    let root: URL

    /// Folder names that are never entered: fm-rag's own index, build output, dependencies and
    /// version control. They hold generated or third-party files, not the user's documents.
    /// `.fm-rag` is hidden and skipped anyway; it is listed so the rule doesn't depend on that.
    private static let skippedDirectories: Set<String> = [
        Store.directoryName,
        "node_modules", ".build", "build", "DerivedData", "Pods", ".git", ".svn", "venv", ".venv", "__pycache__",
    ]

    /// Whether ``Extractor`` can read `url`, judged by its extension.
    private func canExtractText(_ url: URL) -> Bool {
        return Extractor.canExtract(url)
    }
    
    /// Every supported, non-hidden file under `root`, skipping packages and `skippedDirectories`,
    /// sorted by relative path so runs are deterministic.
    ///
    /// - Returns: Each file's URL and its path relative to ``root``; empty when the folder
    ///   can't be read.
    func files() -> [(url: URL, relative: String)] {
        // The enumerator doesn't descend into a root that is itself a symlink, so resolve it.
        let base = root.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        let rootPath = base.standardizedFileURL.path
        var result: [(URL, String)] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if Self.skippedDirectories.contains(url.lastPathComponent) { enumerator.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true, canExtractText(url) else { continue }
            let path = url.standardizedFileURL.path
            let relative = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : url.lastPathComponent
            result.append((url, relative))
        }
        return result.sorted { $0.1 < $1.1 }
    }
}
