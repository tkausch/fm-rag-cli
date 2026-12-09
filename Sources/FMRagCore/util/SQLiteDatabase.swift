import Foundation
import SQLite3

/// A small Swift wrapper around the system SQLite library (`libsqlite3`, part of macOS).
///
/// ## Overview
///
/// `SQLiteDatabase` knows nothing about fm-rag: it opens a database, runs SQL with bound
/// values, reads rows and wraps work in transactions. ``Store`` builds its schema and
/// queries on top of it, so the C API (pointers, result codes, `sqlite3_bind_*`) stays here.
///
/// - ``execute(_:)`` runs one or more statements without parameters (schema, pragmas).
/// - ``run(_:_:)`` runs one statement with parameters and no result rows.
/// - ``query(_:_:row:)`` runs one statement and calls `row` for each result row, so large
///   results can be processed without holding them all in memory.
/// - ``transaction(_:)`` makes a block of changes atomic.
///
/// Prepared statements are cached by their SQL text, so running the same statement many
/// times (one insert per passage) doesn't re-parse it.
///
/// ## Example
///
/// ```swift
/// let db = try SQLiteDatabase(path: ":memory:")
/// try db.execute("CREATE TABLE t(name TEXT, size INTEGER)")
/// try db.run("INSERT INTO t VALUES (?, ?)", .text("a.md"), .integer(42))
/// try db.query("SELECT name, size FROM t WHERE size > ?", [.integer(10)]) { row in
///     print(row.text(0), row.integer(1))
/// }
/// ```
///
/// - Note: A connection must not be used from two threads at once. fm-rag uses it from a
///   single task at a time; the class is marked `@unchecked Sendable` so it can be passed
///   between async functions.
final class SQLiteDatabase: @unchecked Sendable {
    /// A value bound to a `?` placeholder.
    enum Value {
        /// UTF-8 text.
        case text(String)
        /// A 64-bit integer.
        case integer(Int)
        /// An 8-byte float.
        case real(Double)
        /// SQL `NULL`.
        case null
    }

    /// One result row; columns are read by position, from 0.
    struct Row {
        fileprivate let statement: OpaquePointer

        /// The column as text; `""` for `NULL`.
        func text(_ column: Int32) -> String {
            guard let bytes = sqlite3_column_text(statement, column) else { return "" }
            let count = Int(sqlite3_column_bytes(statement, column))
            return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        }
        /// The column as an integer; 0 for `NULL`.
        func integer(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
        /// The column as a float; 0 for `NULL`.
        func real(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        /// Whether the column is `NULL`.
        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    }

    /// An SQLite error with the library's message.
    struct Error: Swift.Error, CustomStringConvertible {
        /// The SQLite result code, such as `SQLITE_CONSTRAINT` (19).
        let code: Int32
        /// SQLite's explanation, from `sqlite3_errmsg`.
        let message: String
        /// `SQLite error <code>: <message>`.
        var description: String { "SQLite error \(code): \(message)" }
    }

    /// The `sqlite3` connection.
    private var handle: OpaquePointer?
    /// Prepared statements by SQL text, finalized in `deinit`.
    private var statements: [String: OpaquePointer] = [:]

    /// Opens (and creates, if needed) the database at `path`.
    ///
    /// - Parameter path: A file path, or `":memory:"` for a private in-memory database,
    ///   which tests use.
    /// - Throws: ``Error`` if the file can't be opened or created.
    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &handle, flags, nil)
        guard result == SQLITE_OK else {
            let error = Error(code: result, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open")
            sqlite3_close_v2(handle)
            throw error
        }
    }

    deinit {
        statements.values.forEach { sqlite3_finalize($0) }
        sqlite3_close_v2(handle)
    }

    /// Runs one or more SQL statements that take no parameters.
    ///
    /// - Throws: ``Error`` from the first statement that fails; earlier ones stay applied.
    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    /// Runs one statement with `values` bound to its `?` placeholders, discarding any rows.
    ///
    /// - Throws: ``Error`` if the statement can't be prepared or fails.
    func run(_ sql: String, _ values: Value...) throws {
        try query(sql, values) { _ in }
    }

    /// Runs one statement with `values` bound to its `?` placeholders and calls `row` for
    /// each result row.
    ///
    /// - Parameters:
    ///   - sql: One SQL statement; its prepared form is cached by this text.
    ///   - values: Bound to the `?` placeholders in order.
    ///   - row: Called once per result row. The ``Row`` is only valid inside the call.
    /// - Throws: ``Error`` if the statement fails, or whatever `row` throws.
    func query(_ sql: String, _ values: [Value] = [], row: (Row) throws -> Void) throws {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            try bind(value, at: Int32(index + 1), in: statement)
        }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { try check(result); return }
            try row(Row(statement: statement))
        }
    }

    /// The first column of the first row, as a `Double`.
    ///
    /// - Returns: The value, or `nil` when there is no row or it is `NULL`.
    /// - Throws: ``Error`` if the statement fails.
    func scalar(_ sql: String, _ values: Value...) throws -> Double? {
        var result: Double?
        try query(sql, values) { row in
            if result == nil, !row.isNull(0) { result = row.real(0) }
        }
        return result
    }

    /// Runs `body` in a transaction: all its changes are committed together, or, if it
    /// throws, none of them are.
    ///
    /// `BEGIN IMMEDIATE` takes the write lock at the start, so the commit can't fail
    /// because another connection wrote in between.
    ///
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws, after rolling back, or ``Error`` if the transaction
    ///   can't begin or commit.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    // MARK: - Private

    /// The prepared statement for `sql`, from the cache or prepared now and cached.
    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil))
        guard let statement else { throw Error(code: SQLITE_MISUSE, message: "empty statement: \(sql)") }
        statements[sql] = statement
        return statement
    }

    /// Binds `value` to the placeholder at `index` (from 1).
    private func bind(_ value: Value, at index: Int32, in statement: OpaquePointer) throws {
        // SQLITE_TRANSIENT: SQLite copies the string, so the Swift buffer may go away.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .text(let text): try check(sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient))
        case .integer(let integer): try check(sqlite3_bind_int64(statement, index, Int64(integer)))
        case .real(let real): try check(sqlite3_bind_double(statement, index, real))
        case .null: try check(sqlite3_bind_null(statement, index))
        }
    }

    /// Throws ``Error`` with SQLite's message unless `result` means success.
    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK || result == SQLITE_DONE || result == SQLITE_ROW else {
            throw Error(code: result, message: String(cString: sqlite3_errmsg(handle)))
        }
    }
}
