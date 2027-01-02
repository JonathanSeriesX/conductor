import SwiftUI

struct SelectionPreview: View {
    let tickets: [SelectionTicket]
    let deselect: (IssueTarget) -> Void
    let copyLinks: () -> Void
    @State private var copied: UUID?

    var body: some View {
        GeometryReader { space in
            let compact = space.size.width < 448
            let rowHeight: CGFloat = compact ? 54 : 35
            let capacity = min(5, max(2, Int((space.size.height - 320) / rowHeight)))
            ScrollView {
                VStack(spacing: 0) {
                    FallingTickets(tickets: tickets)
                        .frame(height: 164)
                    Text("\(tickets.count) Issues Selected")
                        .font(.system(size: 21, weight: .bold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    accountLabel.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.top, 5)
                    SelectionRows(
                        tickets: tickets, capacity: capacity, compact: compact, rowHeight: rowHeight, deselect: deselect
                    )
                    .padding(.vertical, 16)
                    copyButton
                }
                .frame(maxWidth: 484)
                .padding(.horizontal, 14)
                .padding(.top, max(0, (space.size.height - 320 - rowHeight * CGFloat(capacity)) / 3))
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var accountLabel: Text {
        let accounts = Set(tickets.map(\.id.accountID))
        if accounts.count == 1, let first = tickets.first { return Text(verbatim: first.account) }
        return Text("\(accounts.count) accounts")
    }

    private var copyButton: some View {
        let count = tickets.count
        let success = String(localized: "Copied \(count) Links")
        return Button {
            copyLinks()
            copied = UUID()
            Speech.post(success)
        } label: {
            ZStack {
                Label("Copy \(count) Links", systemImage: "link").opacity(copied == nil ? 1 : 0)
                Label(success, systemImage: "checkmark").opacity(copied == nil ? 0 : 1)
            }
            .transaction { $0.animation = nil }
            .font(.body.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(minWidth: 160, minHeight: 32)
            .background(copied == nil ? Color.accentColor : Color.green.mix(with: .black, by: 0.4), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied == nil ? Text("Copy \(count) Links") : Text(verbatim: success))
        .animation(Motion.animation(.easeOut(duration: 0.15)), value: copied != nil)
        .onChange(of: tickets.map(\.id)) { copied = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
            copied = nil
        }
    }
}

private struct SelectionRows: View {
    let tickets: [SelectionTicket]
    let capacity: Int
    let compact: Bool
    let rowHeight: CGFloat
    let deselect: (IssueTarget) -> Void
    @State private var first = 0

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(tickets) { ticket in
                        SelectionRow(ticket: ticket, compact: compact) { deselect(ticket.id) }
                            .frame(height: rowHeight)
                            .overlay(alignment: .bottom) {
                                if ticket.id != tickets.last?.id { Divider().padding(.horizontal, 10) }
                            }
                    }
                }
            }
            .frame(height: CGFloat(min(capacity, tickets.count)) * rowHeight)
            .onScrollGeometryChange(for: Int.self) { scroll in
                Int((scroll.visibleRect.minY / rowHeight).rounded())
            } action: { _, index in
                first = index
            }
            if tickets.count > capacity {
                footer.font(.callout).foregroundStyle(.secondary).frame(minHeight: 26)
            }
        }
        .padding(6)
        .frosted(cornerRadius: 13, opacity: 1)
        .animation(Motion.animation(.snappy(duration: 0.25)), value: tickets.count)
    }

    private var footer: Text {
        let remaining = tickets.count - capacity
        if first > 0 {
            let start = min(remaining, first)
            return Text(
                verbatim: "\((start + 1).formatted())–\((start + capacity).formatted()) / \(tickets.count.formatted())")
        }
        return remaining == 1 ? Text("1 more issue") : Text("\(remaining) more issues")
    }
}

private struct SelectionRow: View {
    let ticket: SelectionTicket
    let compact: Bool
    let deselect: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool
    private var highlighted: Bool { hovering || focused }

    var body: some View {
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 2) {
                    identity
                    HStack(spacing: 4) {
                        title
                        Spacer(minLength: 0)
                        deselectButton
                    }
                }
            } else {
                HStack(spacing: 8) {
                    identity
                    title
                    Spacer(minLength: 0)
                    deselectButton
                }
            }
        }
        .accessibilityElement(children: .contain)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.accentColor.opacity(highlighted ? 0.06 : 0), in: .rect(cornerRadius: 8))
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .animation(Motion.animation(.easeOut(duration: 0.1)), value: highlighted)
    }

    private var deselectButton: some View {
        Button(action: deselect) {
            Text("Deselect")
                .font(.callout.weight(.medium))
                .foregroundStyle(highlighted ? Color.accentColor : .clear)
                .padding(.horizontal, 10)
                .frame(minHeight: 22)
                .background(Color.accentColor.opacity(highlighted ? 0.11 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .accessibilityLabel("Deselect")
        .accessibilityValue(Text(verbatim: "\(ticket.id.key), \(ticket.account)"))
        .layoutPriority(1)
    }

    private var identity: some View {
        HStack(spacing: 8) {
            Text(verbatim: ticket.id.key).font(.callout.monospaced()).foregroundStyle(.secondary)
                .truncationMode(.middle).help(Text(verbatim: ticket.id.key))
                .frame(width: compact ? nil : 60, alignment: .leading)
            SiteBadge(name: ticket.account, color: ticket.color)
                .frame(width: compact ? nil : 102, alignment: .leading)
        }
    }

    private var title: some View {
        Text(verbatim: ticket.summary).font(.body.weight(.medium))
            .strikethrough(ticket.done).foregroundStyle(ticket.done ? .secondary : .primary)
            .help(Text(verbatim: ticket.summary))
    }
}
