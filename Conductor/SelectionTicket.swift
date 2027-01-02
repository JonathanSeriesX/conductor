import SwiftUI

struct SelectionTicket: Identifiable {
    let id: IssueTarget
    let account: String
    let color: Color
    let summary: String
    let done: Bool
}

@MainActor
struct SelectedIssues {
    let tickets: [SelectionTicket]
    let links: [URL]

    /// Use the rows already in memory. An issue may still be selected while a restored list is loading.
    init?(store: IssueListStore, selection: Set<IssueTarget>, accounts: [AccountState]) {
        var rows: [IssueTarget: ListRow] = [:]
        for row in store.rows where selection.contains(row.target) { rows[row.target] = row }
        let sites = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var tickets: [SelectionTicket] = []
        var links: [URL] = []
        for id in store.orderedSelection(selection) {
            guard let state = sites[id.accountID] ?? rows[id]?.state else { return nil }
            let issue = rows[id]?.issue ?? state.peek[id.key]
            tickets.append(
                SelectionTicket(
                    id: id, account: state.title, color: state.color, summary: issue?.fields.summary ?? "",
                    done: issue?.isDone ?? false))
            links.append(state.client.browseURL(id.key))
        }
        self.tickets = tickets
        self.links = links
    }
}

struct SelectedIssuesView: View {
    @Binding var selection: Set<IssueTarget>
    let store: IssueListStore
    @Environment(Session.self) private var session

    var body: some View {
        if let picked = SelectedIssues(store: store, selection: selection, accounts: session.states) {
            SelectionPreview(
                tickets: picked.tickets,
                deselect: { selection.remove($0) },
                copyLinks: { copyToPasteboard(picked.links.map(\.absoluteString).joined(separator: " ")) }
            )
            .focusedSceneValue(\.selectedLinks, picked.links)
        } else {
            // While an account is unavailable, never offer to copy a partial set of links.
            ContentUnavailableView("\(selection.count) Issues Selected", systemImage: "doc.text")
        }
    }
}
