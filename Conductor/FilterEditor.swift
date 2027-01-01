import SFGiant
import SwiftUI

enum FilterIcon {
    static let choices = [
        "bookmark", "star", "flag", "pin", "tag", "heart", "bell", "bolt",
        "tray", "calendar", "clock", "hourglass", "checklist", "target", "person.2", "folder.on.folder",
        "ladybug", "hammer", "wrench.and.screwdriver", "terminal", "curlybraces", "barrier", "exclamationmark.triangle",
        "flame",
        "spaceship.and.lines.vertical", "rubberduck", "dumpster.flame", "squirrel", "quill", "telescope", "lighthouse",
        "paperplane",
    ]

    // The sidebar and the Bin store names. Typed references tell the build plug-in which artwork to include.
    @MainActor private static let artwork: [String: (image: Image, title: String)] = [
        "folder.on.folder": (Image(sfGiant: .folder.on.folder), String(localized: "Folders")),
        "barrier": (Image(sfGiant: .barrier), String(localized: "Roadblock")),
        "spaceship.and.lines.vertical": (Image(sfGiant: .spaceship.and.lines.vertical), String(localized: "Rocket")),
        "rubberduck": (Image(sfGiant: .rubberduck), String(localized: "Rubber duck")),
        "dumpster.flame": (Image(sfGiant: .dumpster.flame), String(localized: "Dumpster fire")),
        "squirrel": (Image(sfGiant: .squirrel), String(localized: "Squirrel")),
        "quill": (Image(sfGiant: .quill), String(localized: "Quill")),
        "telescope": (Image(sfGiant: .telescope), String(localized: "Telescope")),
        "lighthouse": (Image(sfGiant: .lighthouse), String(localized: "Lighthouse")),
    ]

    @MainActor static func image(_ name: String) -> Image {
        artwork[name]?.image ?? Image(systemName: name)
    }

    @MainActor static func title(_ name: String) -> String {
        artwork[name]?.title ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)?.accessibilityDescription
            ?? name
    }
}

/// Edit the sidebar entry without replacing its query with the chips currently on screen.
struct FilterEditor: View {
    let filters: ListFilters
    let editing: Preset?
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var layout
    @State private var name: String
    @State private var icon: String
    @State private var hovered: String?
    @FocusState private var naming: Bool
    private let columns = 8
    /// Read as Save runs: Return can press the button as an earlier pass made it, with the name of that pass (CON-506).
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(filters: ListFilters, editing: Preset? = nil) {
        self.filters = filters
        self.editing = editing
        _name = State(initialValue: editing?.name ?? "")
        _icon = State(initialValue: editing?.symbol ?? "bookmark")
    }

    var body: some View {
        let account = filters.account.flatMap(session.state)
        let tint = account?.color ?? .accentColor
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(editing == nil ? "Save Filter" : "Edit Filter").font(.headline)
                if editing == nil {
                    Text(
                        "Save the current filters, search and sort order under \(account?.title ?? String(localized: "All Accounts")) in the sidebar."
                    )
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                FilterIcon.image(icon).font(.title2).foregroundStyle(tint).frame(width: 30).accessibilityHidden(true)
                namedField("Filter name", text: $name)
                    .textFieldStyle(.roundedBorder).controlSize(.large).focused($naming)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
                ForEach(FilterIcon.choices, id: \.self) { symbol in
                    let selected = icon == symbol
                    let title = FilterIcon.title(symbol)
                    Button {
                        icon = symbol
                    } label: {
                        FilterIcon.image(symbol)
                            .font(.system(size: 17))
                            .foregroundStyle(selected ? tint : .primary)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(
                                tint.opacity(selected ? 0.15 : hovered == symbol ? 0.08 : 0), in: .rect(cornerRadius: 8)
                            )
                            .overlay {
                                if selected { RoundedRectangle(cornerRadius: 8).strokeBorder(tint, lineWidth: 1.5) }
                            }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { inside in
                        if inside { hovered = symbol } else if hovered == symbol { hovered = nil }
                    }
                    .accessibilityLabel(Text(title))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(Text(title))
                }
            }
            // One Tab stop for the grid. The buttons remain separate choices for VoiceOver.
            .focusable(true, interactions: .edit)
            .onMoveCommand { direction in
                guard let index = FilterIcon.choices.firstIndex(of: icon) else { return }
                let offset =
                    switch direction {
                    case .up: -columns
                    case .down: columns
                    case .left: layout == .rightToLeft ? 1 : -1
                    case .right: layout == .rightToLeft ? -1 : 1
                    @unknown default: 0
                    }
                if FilterIcon.choices.indices.contains(index + offset) {
                    icon = FilterIcon.choices[index + offset]
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).glassButton()
                Button("Save") {
                    if let editing {
                        session.editPreset(editing.id, name: trimmed, icon: icon)
                    } else {
                        session.addPreset(name: trimmed, filters: filters, icon: icon)
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).glassButton(prominent: true).disabled(trimmed.isEmpty)
            }
        }
        .padding(22).frame(width: 376)
        .onAppear { naming = true }
    }
}
