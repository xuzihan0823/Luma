import Foundation
import SQLite3

/// Only normalized search terms live in SQLite. Keep the database, journals and temporary
/// tables in RAM. The encrypted per-image records remain the source of truth on disk.
final class HistoryTextIndex {
    private let db: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init?() {
        var handle: OpaquePointer?
        guard sqlite3_open(":memory:", &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            return nil
        }
        db = handle
        // A regular table gives short queries a direct scan and removals a
        // unique lookup. FTS stores postings only, sharing the same body.
        let sql = """
            PRAGMA page_size=4096;
            PRAGMA max_page_count=2048;
            PRAGMA temp_store=MEMORY;
            CREATE TABLE docs(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, body TEXT NOT NULL);
            CREATE VIRTUAL TABLE terms USING fts5(
                body, content='docs', content_rowid='id', columnsize=0, tokenize='trigram case_sensitive 1'
            );
            CREATE TRIGGER add_terms AFTER INSERT ON docs BEGIN
                INSERT INTO terms(rowid, body) VALUES(new.id, new.body);
            END;
            CREATE TRIGGER drop_terms AFTER DELETE ON docs BEGIN
                INSERT INTO terms(terms, rowid, body) VALUES('delete', old.id, old.body);
            END;
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { return nil }
    }

    deinit { sqlite3_close(db) }

    private func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: .current)
            .precomposedStringWithCanonicalMapping
    }

    private func statement(_ sql: String, _ values: [String]) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                return nil
            }
        }
        return stmt
    }

    func insert(_ text: String, name: String) -> Bool {
        guard text.utf8.count <= 128 * 1024, !text.utf8.contains(0),
              let stmt = statement("INSERT INTO docs(name, body) VALUES(?, ?)", [name, normalized(text)]) else { return false }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func remove(_ name: String) {
        guard let stmt = statement("DELETE FROM docs WHERE name = ?", [name]) else { return }
        defer { sqlite3_finalize(stmt) }
        _ = sqlite3_step(stmt)
    }

    func matches(_ query: String) throws -> Set<String>? {
        let term = normalized(query)
        // FTS5's trigram tokenizer cannot match one- or two-character queries (common in Chinese).
        let useFTS = term.unicodeScalars.prefix(3).count == 3 && term.utf8.count <= 512
        let predicate = useFTS ? "id IN (SELECT rowid FROM terms WHERE body MATCH ?)" : "instr(body, ?) > 0"
        let literal = useFTS ? "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : term
        guard let stmt = statement("SELECT name FROM docs WHERE " + predicate, [literal]) else { return nil }
        defer { sqlite3_finalize(stmt) }
        var names = Set<String>()
        while true {
            try Task.checkCancellation()
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                if let value = sqlite3_column_text(stmt, 0) { names.insert(String(cString: value)) }
            case SQLITE_DONE: return names
            default: return nil
            }
        }
    }
}
