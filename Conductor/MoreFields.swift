import SwiftUI

/// A custom field with a value on this issue that the page has no place of its own for.
struct MoreField: Codable, Hashable, Sendable, Identifiable {
    enum Value: Codable, Hashable, Sendable {
        /// Options, versions, groups, labels, short text: what Jira calls each.
        case text([String])
        case number(Double)
        case day(String)  // "2026-10-31", as an issue's due date
        case time(Date)
        case people([JiraUser])
        case link(URL)
        case rich(ADFNode)
    }
    let id: String
    let name: String
    let value: Value
}

/// An issue asked for with `expand=names,schema`: its filled custom fields, by name.
struct MoreFieldsPage: Decodable, Sendable {
    var fields: [MoreField]

    private enum CodingKeys: String, CodingKey { case fields, names, schema }

    /// Jira's own bookkeeping, or shown elsewhere on the page: sprint, epic, rank and card colour (all Jira Software's),
    /// the development panel's summary, the time in each status.
    private static let skipped = [
        "com.pyxis.greenhopper.jira:", "com.atlassian.jira.plugins.jira-development-integration-plugin:",
        "com.atlassian.jira.ext.charting:timeinstatus",
    ]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let names = try c.decode([String: String].self, forKey: .names)
        let schemas = try c.decode([String: FieldSchema].self, forKey: .schema)
        let values = try c.nestedContainer(keyedBy: AnyKey.self, forKey: .fields)
        fields = values.allKeys.compactMap { key in
            let id = key.stringValue
            guard let schema = schemas[id], let custom = schema.custom, !Self.skipped.contains(where: custom.hasPrefix),
                let value = MoreField.Value(values, key, schema)
            else { return nil }
            return MoreField(id: id, name: names[id] ?? id, value: value)
        }
        .sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

extension MoreField.Value {
    /// Nil for a field with nothing to show. By the value's shape more than its declared type, which an app's field
    /// gives as "any".
    fileprivate init?(_ c: KeyedDecodingContainer<AnyKey>, _ key: AnyKey, _ schema: FieldSchema) {
        guard let json = try? c.decode(JSONValue.self, forKey: key), json != .null else { return nil }
        // Server sends rich text as wiki markup, which `ADFNode` reads too.
        if json.object?["type"] == .string("doc")
            || (json.string != nil && schema.custom?.hasSuffix(":textarea") == true)
        {
            guard let doc = try? c.decode(ADFNode.self, forKey: key),
                !(doc.content ?? []).allSatisfy({ $0.type == "paragraph" && ($0.content ?? []).isEmpty })
            else { return nil }
            self = .rich(doc)
        } else if case .number(let n) = json {
            self = .number(n)
        } else if schema.type == "datetime", let date = try? c.decode(Date.self, forKey: key) {
            self = .time(date)
        } else if schema.type == "date", let day = json.string, DueDate.parse(day) != nil {
            self = .day(day)
        } else if let s = json.string, s.hasPrefix("http://") || s.hasPrefix("https://"),
            !s.contains(where: \.isWhitespace),
            let url = URL(string: s)
        {
            self = .link(url)
        } else if let user = try? c.decode(JiraUser.self, forKey: key) {
            self = .people([user])
        } else if let users = try? c.decode([JiraUser].self, forKey: key), !users.isEmpty {
            self = .people(users)
        } else {
            let texts = Self.texts(json)
            guard !texts.isEmpty else { return nil }
            self = .text(texts)
        }
    }

    /// A value in words, whatever its shape: an option's value, a cascading one's "Parent > Child", a version's name.
    static func texts(_ json: JSONValue) -> [String] {
        switch json {
        case .null: return []
        case .bool(let b): return [String(b)]
        case .number(let n): return [n.formatted()]
        case .array(let a): return a.flatMap(texts)
        case .string(let raw):
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Some apps keep JSON in a text field.
            if s.hasPrefix("{") || s.hasPrefix("["),
                let inner = try? JSONDecoder().decode(JSONValue.self, from: Data(s.utf8))
            {
                return texts(inner)
            }
            return s.isEmpty ? [] : [s]
        case .object(let o):
            if o["errorMessage"] != nil { return [] }  // an SLA Jira could not work out
            if case .array(let done)? = o["completedCycles"] {  // an SLA: the time left, now or as it ended
                let cycle = o["ongoingCycle"]?.object ?? done.last?.object
                return cycle?["remainingTime"]?.object?["friendly"].map(texts) ?? []
            }
            for key in ["value", "displayName", "name", "title", "label", "key"] {
                guard let name = o[key].map(texts), !name.isEmpty else { continue }
                let child = o["child"].map(texts) ?? []
                return child.isEmpty ? name : [(name + child).joined(separator: " > ")]
            }
            return o.filter { !$0.key.hasPrefix("_") && !["self", "id", "iconUrl", "avatarUrls"].contains($0.key) }
                .sorted { $0.key < $1.key }.flatMap { texts($0.value) }
        }
    }
}

/// The issue's other filled fields, read-only, in the look of the sidebar above it. The preview, which has the
/// sidebar's fields in two columns, has these so too.
struct MoreFieldsCard<Rich: View>: View {
    let fields: [MoreField]
    let columns: Int
    /// The page's own view of a document: it knows the issue's files.
    @ViewBuilder let rich: (ADFNode) -> Rich

    var body: some View {
        GlassCard(title: "More Fields") {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: columns),
                alignment: .leading, spacing: 14
            ) {
                ForEach(fields) { f in field(Text(verbatim: f.name)) { value(f.value) } }
            }
            .font(.callout)
        }
    }

    @ViewBuilder private func value(_ value: MoreField.Value) -> some View {
        switch value {
        case .text(let all): Text(verbatim: all.formatted(.list(type: .and, width: .narrow)))
        case .number(let n): Text(verbatim: n.formatted())
        case .day(let day):
            Text(verbatim: DueDate.parse(day)?.formatted(date: .abbreviated, time: .omitted) ?? day)
        case .time(let date): Text(verbatim: date.formatted(date: .abbreviated, time: .shortened))
        case .people(let users):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(users) { u in
                    HStack(spacing: 6) {
                        Avatar(user: u, size: 20).accessibilityHidden(true)  // the text beside it says the same
                        Text(verbatim: u.displayName)
                    }
                }
            }
            .accessibilityElement(children: .combine)  // one stop that the field's name goes before, not one a person
        case .link(let url):
            Link(destination: url) {
                Text(verbatim: url.absoluteString).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
            }
            .help(Text(verbatim: url.absoluteString))
        case .rich(let doc): rich(doc)
        }
    }
}
