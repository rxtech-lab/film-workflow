import Foundation
import SwiftData
import FilmCoreProtocol

/// Explicit fields avoid serializing PersistentIdentifier, inverse relationships,
/// caches, and undo targets. Reconcile models in place to preserve UI identity.
@MainActor
struct FilmColumn<Model> {
    let name: String
    let read: (Model) throws -> JSONValue
    let write: (Model, JSONValue) throws -> Void

    init<Value: Codable>(_ name: String, _ key: ReferenceWritableKeyPath<Model, Value>) {
        self.name = name
        read = { try JSONValue.encode($0[keyPath: key]) }
        write = { model, value in model[keyPath: key] = try value.decode(Value.self) }
    }
}

@MainActor
struct FilmTable {
    let kind: String
    let fetch: (ModelContext, inout FilmRecords) throws -> Void
    let apply: (ModelContext, RecordChanges) throws -> Void

    init<Model: PersistentModel>(
        _ kind: String, _ id: ReferenceWritableKeyPath<Model, UUID>,
        make: @escaping (ModelContext, String?) throws -> Model,
        parent: @escaping (Model) -> UUID? = { _ in nil },
        fields: [FilmColumn<Model>]
    ) {
        self.kind = kind
        fetch = { context, result in
            for model in try context.fetch(FetchDescriptor<Model>()) {
                let key = model[keyPath: id].uuidString
                guard result[key] == nil else { throw RPCError(-32005, "Duplicate film identity \(key)") }
                var row = [String: JSONValue]()
                for column in fields { row[column.name] = try column.read(model) }
                result[key] = FilmRecord(kind: kind, fields: row, parentID: parent(model)?.uuidString)
            }
        }
        apply = { context, changes in
            let rows = changes.updated.filter { $0.value.kind == kind }
            guard !rows.isEmpty || !changes.deleted.isEmpty else { return }
            let existing = try context.fetch(FetchDescriptor<Model>())
            for object in existing where changes.deleted.contains(object[keyPath: id].uuidString) {
                context.delete(object)
            }
            for (key, row) in rows {
                guard let uuid = UUID(uuidString: key), key == uuid.uuidString else {
                    throw RPCError.invalidParams("Invalid entity ID")
                }
                let old = existing.first { $0[keyPath: id] == uuid }
                let model = try old ?? make(context, row.parentID)
                if old == nil { model[keyPath: id] = uuid }
                for field in fields {
                    guard let value = row.fields[field.name] else {
                        throw RPCError.invalidParams("Missing \(kind).\(field.name)")
                    }
                    if old != nil, try field.read(model) == value { continue }
                    try field.write(model, value)
                }
                if old == nil { context.insert(model) }
            }
        }
    }

    static func parent<Model: PersistentModel>(_ context: ModelContext, _ key: String?,
                                               _ id: KeyPath<Model, UUID>) throws -> Model {
        guard let key, let model = try context.fetch(FetchDescriptor<Model>()).first(where: {
            $0[keyPath: id].uuidString == key
        }) else { throw RPCError.invalidParams("Missing parent record") }
        return model
    }

    static func records(_ context: ModelContext) throws -> FilmRecords {
        var result = FilmRecords()
        for table in all { try table.fetch(context, &result) }
        return result
    }

    static func reconcile(_ changes: RecordChanges, in context: ModelContext) throws {
        guard changes.updated.values.allSatisfy({ row in all.contains { $0.kind == row.kind } }) else {
            throw RPCError.invalidParams("Unknown film record")
        }
        do {
            for table in all { try table.apply(context, changes) }
        } catch {
            context.rollback()
            throw error
        }
    }
}
