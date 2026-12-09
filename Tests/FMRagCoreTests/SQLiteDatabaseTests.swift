import Foundation
import Testing
@testable import FMRagCore

@Suite("SQLiteDatabase")
struct SQLiteDatabaseTests {
    let db: SQLiteDatabase

    init() throws {
        db = try SQLiteDatabase(path: ":memory:")
        try db.execute("CREATE TABLE t (name TEXT, size INTEGER, weight REAL, note TEXT)")
    }

    func names(_ sql: String = "SELECT name FROM t ORDER BY name") throws -> [String] {
        var names: [String] = []
        try db.query(sql) { names.append($0.text(0)) }
        return names
    }

    @Test("Values of every type are bound and read back")
    func bindAndRead() throws {
        try db.run("INSERT INTO t VALUES (?, ?, ?, ?)", .text("a.md"), .integer(42), .real(1.5), .null)
        var read: (String, Int, Double, Bool)?
        try db.query("SELECT name, size, weight, note FROM t") { row in
            read = (row.text(0), row.integer(1), row.real(2), row.isNull(3))
        }
        #expect(read?.0 == "a.md")
        #expect(read?.1 == 42)
        #expect(read?.2 == 1.5)
        #expect(read?.3 == true)
    }

    @Test("Large integers and exact doubles survive")
    func numericLimits() throws {
        try db.run("INSERT INTO t (size, weight) VALUES (?, ?)", .integer(Int.max), .real(786_123_456.987654))
        var values: (Int, Double)?
        try db.query("SELECT size, weight FROM t") { values = ($0.integer(0), $0.real(1)) }
        #expect(values?.0 == Int.max)
        #expect(values?.1 == 786_123_456.987654)
    }

    @Test("Parameters prevent SQL injection")
    func injection() throws {
        let hostile = "x'); DROP TABLE t; --"
        try db.run("INSERT INTO t (name) VALUES (?)", .text(hostile))
        #expect(try names() == [hostile])
    }

    @Test("A cached statement can be run again with new values")
    func reuse() throws {
        for name in ["c", "a", "b"] {
            try db.run("INSERT INTO t (name) VALUES (?)", .text(name))
        }
        #expect(try names() == ["a", "b", "c"])
        var filtered: [String] = []
        for limit in ["a", "b"] {
            try db.query("SELECT name FROM t WHERE name > ? ORDER BY name", [.text(limit)]) { filtered.append($0.text(0)) }
        }
        #expect(filtered == ["b", "c", "c"])
    }

    @Test("A scalar query returns the value, or nil for NULL")
    func scalar() throws {
        #expect(try db.scalar("SELECT COUNT(*) FROM t") == 0)
        #expect(try db.scalar("SELECT AVG(size) FROM t") == nil)
        try db.run("INSERT INTO t (size) VALUES (?), (?)", .integer(2), .integer(5))
        #expect(try db.scalar("SELECT AVG(size) FROM t") == 3.5)
    }

    @Test("A transaction commits all its changes")
    func commit() throws {
        try db.transaction {
            try db.run("INSERT INTO t (name) VALUES (?)", .text("a"))
            try db.run("INSERT INTO t (name) VALUES (?)", .text("b"))
        }
        #expect(try names() == ["a", "b"])
    }

    @Test("A transaction that throws rolls back all its changes")
    func rollback() throws {
        struct Abort: Error {}
        try db.run("INSERT INTO t (name) VALUES (?)", .text("kept"))
        #expect(throws: Abort.self) {
            try db.transaction {
                try db.run("INSERT INTO t (name) VALUES (?)", .text("discarded"))
                throw Abort()
            }
        }
        #expect(try names() == ["kept"])
    }

    @Test("Invalid SQL throws an error with SQLite's message")
    func invalidSQL() {
        #expect {
            try db.execute("SELEKT nothing")
        } throws: { error in
            (error as? SQLiteDatabase.Error)?.message.contains("syntax error") == true
        }
        #expect(throws: SQLiteDatabase.Error.self) { try db.run("SELECT * FROM missing_table") }
    }

    @Test("A database file that can't be created throws")
    func unopenable() {
        #expect(throws: SQLiteDatabase.Error.self) {
            try SQLiteDatabase(path: "/nonexistent-folder/sub/db.sqlite")
        }
    }
}
