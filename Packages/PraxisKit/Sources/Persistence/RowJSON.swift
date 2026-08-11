import Foundation
import GRDB
import LearningCore

/// Converts between database rows and `JSONValue`, so the undo journal can snapshot any row
/// without knowing its shape.
///
/// This is what makes `change_log` generic: a new table becomes undoable the moment it
/// exists, with no per-table inverse-operation code to write and forget.
enum RowJSON {

    static func encode(_ row: Row) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for (column, dbValue) in row {
            result[column] = value(from: dbValue)
        }
        return result
    }

    static func value(from dbValue: DatabaseValue) -> JSONValue {
        switch dbValue.storage {
        case .null:            return .null
        case .int64(let v):    return .int(v)
        case .double(let v):   return .double(v)
        case .string(let v):   return .string(v)
        case .blob(let data):  return .string(data.base64EncodedString())
        }
    }

    static func databaseValue(from json: JSONValue) -> DatabaseValue {
        switch json {
        case .null:           return .null
        case .bool(let v):    return (v ? 1 : 0).databaseValue
        case .int(let v):     return v.databaseValue
        case .double(let v):  return v.databaseValue
        case .string(let v):  return v.databaseValue
        case .array, .object:
            // Nested structures only reach here from a JSON text column, which round-trips
            // as its serialised form.
            return (try? encodeToString(json))?.databaseValue ?? DatabaseValue.null
        }
    }

    static func encodeToString(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]   // stable hashes, reviewable diffs
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decode(_ string: String) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: Data(string.utf8))
    }

    /// Reads a single row as JSON, or nil if it no longer exists.
    static func snapshot(_ db: GRDB.Database, table: String, id: Int64) throws -> [String: JSONValue]? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM \(quoted(table)) WHERE rowid = ?",
                                         arguments: [id])
        else { return nil }
        return encode(row)
    }

    /// Table names come from call sites in this module, never from user input — but quoting
    /// them costs nothing and means a future table called `order` or `group` doesn't produce
    /// a baffling syntax error.
    static func quoted(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

/// Encodes a plain value as the JSON text stored in `setting.value_json`.
///
/// Public because `AppShell` writes settings directly during launch, before any repository
/// exists to do it properly. Repositories replace this in M1.
public enum RowJSONBridge {
    public static func encode(_ value: String) throws -> String {
        try RowJSON.encodeToString(JSONValue.string(value))
    }
}
