import Foundation
import Testing
@testable import FMRagCore

@Suite("FileWalker")
final class FileWalkerTests {
    /// A fresh folder per test, removed afterwards.
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "FileWalkerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixtures

    /// Creates the files at the given paths relative to `root`, with any missing folders.
    func create(_ paths: String...) throws {
        for path in paths {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data("content of \(path)".utf8).write(to: url)
        }
    }

    func relativePaths(under folder: URL? = nil) -> [String] {
        FileWalker(root: folder ?? root).files().map(\.relative)
    }

    // MARK: - Basics

    @Test("An empty folder has no files")
    func emptyFolder() {
        #expect(relativePaths().isEmpty)
    }

    @Test("A folder that doesn't exist has no files")
    func missingFolder() {
        #expect(relativePaths(under: root.appending(path: "missing")).isEmpty)
    }

    @Test("Supported files are listed; unsupported ones and source code are skipped")
    func filtersByExtension() throws {
        try create("notes.md", "report.pdf", "letter.docx", "photo.png", "archive.zip", "Makefile", "main.swift", "app.ts")
        #expect(relativePaths() == ["letter.docx", "notes.md", "report.pdf"])
    }

    @Test("fm-rag's own index folder is never listed")
    func skipsIndexFolder() throws {
        try create("notes.md", ".fm-rag/index.txt", "sub/.fm-rag/old.md")
        _ = try Store(for: root)
        #expect(relativePaths() == ["notes.md"])
    }

    @Test("Files in subfolders are listed with their path relative to the root")
    func nestedFolders() throws {
        try create("top.md", "a/one.md", "a/b/c/deep.txt")
        #expect(relativePaths() == ["a/b/c/deep.txt", "a/one.md", "top.md"])
    }

    @Test("Each URL points to the file its relative path names")
    func urlsMatchRelativePaths() throws {
        try create("a/one.md", "two.txt")
        for file in FileWalker(root: root).files() {
            let content = try String(contentsOf: file.url, encoding: .utf8)
            #expect(content == "content of \(file.relative)")
        }
    }

    @Test("Results are sorted by relative path, whatever the creation order")
    func sorted() throws {
        // The default file system is case-insensitive, so "B.md" and "b.md" would be one file.
        try create("z.md", "b/a.md", "a.md", "B.md", "c.md")
        #expect(relativePaths() == ["B.md", "a.md", "b/a.md", "c.md", "z.md"])
    }

    @Test("Names with spaces and non-ASCII characters are kept as is")
    func specialNames() throws {
        try create("Ferien Übersicht.md", "日本/メモ.txt")
        #expect(Set(relativePaths()) == ["Ferien Übersicht.md", "日本/メモ.txt"])
    }

    // MARK: - Skipping

    @Test("Hidden files and everything in hidden folders are skipped")
    func hidden() throws {
        try create("visible.md", ".hidden.md", ".config/settings.json", "a/.secret/notes.md")
        #expect(relativePaths() == ["visible.md"])
    }

    @Test("Build and dependency folders are skipped at any depth", arguments: [
        "node_modules", "build", "DerivedData", "Pods", "venv", "__pycache__",
    ])
    func skippedDirectories(_ name: String) throws {
        try create("keep.md", "\(name)/readme.md", "project/\(name)/nested/readme.md")
        #expect(relativePaths() == ["keep.md"])
    }

    @Test("Only exact folder names are skipped, not similar names or files")
    func skippedNamesAreExact() throws {
        try create("build.md", "builds/notes.md", "my-build/notes.md", "Build/notes.md")
        #expect(relativePaths() == ["Build/notes.md", "build.md", "builds/notes.md", "my-build/notes.md"])
    }

    @Test("Package contents are skipped", arguments: ["Report.pages", "Tool.app", "Notes.rtfd"])
    func packages(_ package: String) throws {
        try create("keep.md", "\(package)/Contents/readme.txt", "\(package)/index.html")
        #expect(relativePaths() == ["keep.md"])
    }

    // MARK: - Root paths

    @Test("A root given with a trailing slash or '..' gives the same relative paths")
    func nonStandardRoot() throws {
        try create("a/one.md", "two.md")
        let expected = ["a/one.md", "two.md"]
        #expect(relativePaths(under: URL(filePath: root.path + "/")) == expected)
        #expect(relativePaths(under: root.appending(path: "a/..")) == expected)
    }

    @Test("A root reached through a symlink gives the same relative paths")
    func symlinkedRoot() throws {
        try create("a/one.md", "two.md")
        let link = FileManager.default.temporaryDirectory.appending(path: "FileWalkerLink-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(relativePaths(under: link) == ["a/one.md", "two.md"])
    }

    @Test("Symlinks inside the folder are not followed")
    func symlinksInside() throws {
        try create("real/notes.md")
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "linked-folder"), withDestinationURL: root.appending(path: "real")
        )
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "linked.md"), withDestinationURL: root.appending(path: "real/notes.md")
        )
        #expect(relativePaths() == ["real/notes.md"])
    }
}
