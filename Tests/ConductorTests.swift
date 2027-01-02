import AppKit
import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

final class TestHostTests: XCTestCase {
    /// Loose icon PNGs were present in the app but a lookup by asset name drew a blank welcome.
    @MainActor func testWelcomeTicketsRenderAndLoseTheirStubs() throws {
        @MainActor func coverage(_ elapsed: Double) throws -> Int {
            let renderer = ImageRenderer(content: WelcomeTickets(elapsed: elapsed).frame(width: 388, height: 190))
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            var count = 0
            for y in stride(from: 0, to: image.pixelsHigh, by: 6) {
                for x in stride(from: 0, to: image.pixelsWide, by: 6) {
                    if (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { count += 1 }
                }
            }
            return count
        }
        let before = try coverage(0)
        let after = try coverage(WelcomeTickets.duration)
        XCTAssertGreaterThan(after, 200)
        XCTAssertLessThan(after, before)
    }

    @MainActor func testFilterIconsRenderInTheAppBundle() {
        XCTAssertEqual(Set(FilterIcon.choices).count, FilterIcon.choices.count)
        for name in FilterIcon.choices {
            let renderer = ImageRenderer(content: FilterIcon.image(name).font(.system(size: 16)))
            XCTAssertGreaterThan(renderer.cgImage?.width ?? 0, 0, name)
            XCTAssertFalse(FilterIcon.title(name).isEmpty, name)
        }
    }

    @MainActor func testHostDoesNotReopenUserWindows() {
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "ApplePersistenceIgnoreState"))
        XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0.identifier?.rawValue.hasPrefix("login-") == true })
    }
}

final class JQLTests: XCTestCase {
    let account = UUID()
    /// Chips all off, whatever the Hide Done setting says.
    var blank: ListFilters {
        var f = ListFilters()
        f.status = .any
        return f
    }

    func testProjectKeysAreQuoted() {
        // IN is a JQL reserved word; unquoted it fails server-side.
        var f = blank
        f.account = account
        f.project = "IN"
        XCTAssertEqual(f.jql, "project = \"IN\" ORDER BY updated DESC")
    }

    func testFreeTextBecomesTextSearch() {
        var f = Smart.assigned.filters(account: account)
        f.status = .notDone
        f.text = "billing \"engine\""
        XCTAssertEqual(
            f.jql,
            "statusCategory != Done AND assignee = currentUser() AND text ~ \"billing \\\"engine\\\"\" ORDER BY updated DESC"
        )
    }

    /// Jira matches whole words: the last plain word is a prefix too, beside the words as typed, which keep their
    /// stemming ("filling" finds "fill", "filling*" does not). Anything that is not a plain word stays as typed.
    func testTheLastPlainWordAlsoMatchesAsAPrefix() {
        var f = blank
        f.text = "fil"
        XCTAssertEqual(f.jql, "(text ~ \"fil\" OR text ~ \"fil*\") ORDER BY updated DESC")
        f.text = "  login fail "
        XCTAssertEqual(f.jql, "(text ~ \"login fail\" OR text ~ \"login fail*\") ORDER BY updated DESC")
        f.status = .notDone
        f.text = "Ошибка"
        XCTAssertEqual(
            f.jql, "statusCategory != Done AND (text ~ \"Ошибка\" OR text ~ \"Ошибка*\") ORDER BY updated DESC")
        f.status = .any
        for q in ["f", "fil*", "fi?", "login a", "fail-fast", "v1.2", "login AND", "\"sign in\"", "\"sign in\" fai"] {
            f.text = q
            XCTAssertFalse(f.jql.contains("OR text ~"), q)
        }
    }

    /// CON-495: a "+" in typed text separates words, as in Jira's index; Server reads one as an operator and refuses
    /// "foo +".
    func testAPlusInFreeTextIsASpace() {
        var f = blank
        f.text = "foo +"
        XCTAssertEqual(f.jql, "text ~ \"foo  \" ORDER BY updated DESC")
        f.text = "labels = \"c++\""
        XCTAssertEqual(f.jql, f.text, "JQL goes as typed")
    }

    func testIssueKeyIsLookedUpDirectly() {
        var f = blank
        f.text = "es-2284"
        XCTAssertEqual(f.jql, "key = \"ES-2284\"")
    }

    func testRawJQLPassesThrough() {
        var f = blank
        f.text = "status = Done order by created"
        XCTAssertEqual(f.jql, "status = Done order by created")
    }

    func testPresetsCarryTheirOwnOrderAndRoundTripThroughJSON() throws {
        let recent = Smart.recent.filters(account: account)
        XCTAssertEqual(recent.jql, "issuekey IN issueHistory() ORDER BY lastViewed DESC")
        XCTAssertEqual(Smart.reported.filters(account: nil).sort.field, .created)
        var f = Smart.watching.filters(account: account)
        f.status = .any
        f.jiraFilter = Filter(id: "7", name: "x", jql: "")
        f.type = "Bug"
        f.sort = .init(field: .priority, descending: false)
        XCTAssertEqual(try JSONDecoder().decode(ListFilters.self, from: JSONEncoder().encode(f)), f)
        XCTAssertEqual(
            f.jql, "filter = 7 AND watcher = currentUser() AND issuetype = \"Bug\" ORDER BY priority ASC, key DESC")
    }

    /// One of the project's people: their id goes into the JQL and the preset keeps them; another project or
    /// account drops them, since ids belong to one site. A preset saved before people could be picked still loads.
    func testAPersonFilterNarrowsToThemAndStaysWithItsProject() throws {
        var f = blank
        f.account = account
        f.project = "QA"
        f.assignedTo = .init(id: "5b10ac8d82e05b22cc7d4ef5", name: "Ada Lovelace")
        XCTAssertEqual(f.jql, "project = \"QA\" AND assignee = \"5b10ac8d82e05b22cc7d4ef5\" ORDER BY updated DESC")
        XCTAssertEqual(try JSONDecoder().decode(ListFilters.self, from: JSONEncoder().encode(f)), f)
        f.project = "QA"
        XCTAssertNotNil(f.assignedTo, "the same project again keeps them")
        f.project = "ES"
        XCTAssertNil(f.assignedTo)
        f.assignedTo = .init(id: "jdoe", name: "Jane Doe")
        f.account = UUID()
        XCTAssertNil(f.assignedTo)
        let old = """
            {"project":"QA","scope":"Everything","status":"Open","assignee":"Assigned to me","reporter":"Any reporter",\
            "updated":"Any time","sort":{"field":"Updated","descending":true},"text":""}
            """
        let saved = try JSONDecoder().decode(ListFilters.self, from: Data(old.utf8))
        XCTAssertNil(saved.assignedTo)
        XCTAssertEqual(
            saved.jql, "project = \"QA\" AND statusCategory != Done AND assignee = currentUser() ORDER BY updated DESC")
    }

    /// A few accounts of several: the list takes only those, and one account set on its own wins.
    func testAFewAccountsNarrowTheUnifiedList() throws {
        let other = UUID()
        var f = Smart.reported.filters(account: nil)
        XCTAssertTrue(f.includes(account) && f.includes(other))
        f.accounts = [account]
        XCTAssertTrue(f.includes(account))
        XCTAssertFalse(f.includes(other))
        XCTAssertEqual(try JSONDecoder().decode(ListFilters.self, from: JSONEncoder().encode(f)), f)
        f.accounts = nil
        f.account = other
        XCTAssertFalse(f.includes(account))
    }

    func testMergeOrderMatchesTheClause() throws {
        let decoder = JiraClient(
            account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t")
        ).decoder
        func issue(_ key: String, priority: String, updated: String, type: String = "Task", level: Int = 0) throws
            -> Issue
        {
            try decoder.decode(
                Issue.self,
                from: Data(
                    #"{"id":"1","key":"\#(key)","fields":{"summary":"s","updated":"\#(updated)","priority":{"id":"\#(priority)","name":"p"},"status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"\#(type)","hierarchyLevel":\#(level)}}}"#
                        .utf8))
        }
        let a = try issue("ES-9", priority: "3", updated: "2026-10-05T09:00:00.000Z")
        let b = try issue("ES-10", priority: "1", updated: "2026-10-06T09:00:00.000Z")
        XCTAssertTrue(ListFilters.Sort(field: .updated, descending: true).areInOrder(b, a))
        XCTAssertTrue(ListFilters.Sort(field: .updated, descending: false).areInOrder(a, b))
        // A tie on the field stays a tie for the merge, which must not split it; the list order breaks it by key.
        let c = try issue("ES-11", priority: "3", updated: "2026-10-05T09:00:00.000Z")
        XCTAssertEqual(ListFilters.Sort(field: .updated, descending: true).compare(a, c), .orderedSame)
        XCTAssertTrue(ListFilters.Sort(field: .updated, descending: true).areInOrder(c, a))
        let d = try issue("ES-88", priority: "3", updated: "2026-10-05T09:00:00.000Z")
        for descending in [false, true] {
            XCTAssertTrue(ListFilters.Sort(field: .priority, descending: descending).areInOrder(d, c))
        }
        XCTAssertTrue(
            ListFilters.Sort(field: .priority, descending: true).areInOrder(b, a),
            "DESC is the highest priority (lowest id) first, as in JQL")
        XCTAssertTrue(ListFilters.Sort(field: .key, descending: false).areInOrder(a, b), "keys compare numerically")
        let t = "2026-10-05T09:00:00.000Z"
        let types = [
            try issue("ES-1", priority: "3", updated: t, type: "Sub-task", level: -1),
            try issue("ES-2", priority: "3", updated: t, type: "Bug"),
            try issue("ES-3", priority: "3", updated: t, type: "Epic", level: 1),
            try issue("ES-4", priority: "3", updated: t),
        ]
        // Jira, Cloud and Data Center alike: ORDER BY issuetype ASC gave Bug, Epic, Story, Sub-task, Task.
        XCTAssertEqual(
            types.sorted(by: ListFilters.Sort(field: .type, descending: false).areInOrder).map(\.key),
            ["ES-2", "ES-3", "ES-1", "ES-4"], "A to Z by name")
        XCTAssertEqual(
            types.sorted(by: ListFilters.Sort(field: .type, descending: true).areInOrder).map(\.key),
            ["ES-4", "ES-1", "ES-3", "ES-2"])
    }

    /// Statuses sort as a board reads on Cloud; Data Center refuses "ORDER BY statusCategory", so it gets status alone.
    func testStatusSortAsksForTheCategoryWhereJiraCanSortByIt() {
        var f = ListFilters()
        f.sort = .init(field: .status, descending: false)
        XCTAssertTrue(f.jql.hasSuffix("ORDER BY statusCategory ASC, status ASC, key DESC"), f.jql)
        XCTAssertEqual(JiraClient.serverJQL(f.jql), f.jql.replacingOccurrences(of: "statusCategory ASC, ", with: ""))
        XCTAssertEqual(JiraClient.serverJQL("a ORDER BY statusCategory DESC, status DESC"), "a ORDER BY status DESC")
        XCTAssertTrue(JiraClient.serverJQL(f.jql).hasSuffix("ORDER BY status ASC, key DESC"))
        XCTAssertEqual(JiraClient.serverJQL("a ORDER BY updated DESC"), "a ORDER BY updated DESC")
    }

    /// A merged list waits only for the others' rows that tie with the slowest account's last one: that account's
    /// own tied rows show at once, in Jira's order. A reload keeps the rows below its fresh page until one reaches them.
    @MainActor func testMergeShowsTheWaitingAccountsTiesAndAReloadNeverShortensTheList() throws {
        let site = { (h: String) in
            AccountState(account: Account(site: URL(string: "https://\(h).atlassian.net")!, email: "e", token: "t"))
        }
        let (a, b) = (site("a"), site("b"))
        let decoder = a.client.decoder
        func row(_ key: String, _ second: Int, _ st: AccountState) throws -> ListRow {
            let issue = try decoder.decode(
                Issue.self,
                from: Data(
                    issueJSON(key, more: #","updated":"2026-10-05T09:00:\#(String(format: "%02d", second)).000Z""#).utf8
                ))
            return ListRow(issue: issue, state: st)
        }
        // A's page ends in a tie that runs on into its next page; its keys sort against Jira's order on purpose.
        let rowsA = [try row("A-1", 10, a), try row("A-9", 5, a), try row("A-10", 5, a), try row("A-2", 5, a)]
        let rowsB = [try row("B-1", 7, b), try row("B-2", 5, b), try row("B-3", 3, b)]
        let sort = ListFilters.Sort(field: .updated, descending: true)
        XCTAssertEqual(
            IssueListStore.merge([rowsA, rowsB], bound: rowsA.last, sort: sort).map(\.issue.key),
            ["A-1", "B-1", "A-9", "A-10", "A-2"])
        XCTAssertEqual(
            IssueListStore.merge([rowsA, rowsB], bound: nil, sort: sort).map(\.issue.key),
            ["A-1", "B-1", "A-9", "A-10", "A-2", "B-2", "B-3"], "everything is in: ties go in account order")

        // B-0 is new, B-2 moved further down: the rows below the fresh page stay, less what it already holds.
        let old = [try row("B-1", 7, b), try row("B-2", 5, b), try row("B-3", 3, b), try row("B-4", 2, b)]
        let fresh = [try row("B-0", 9, b), try row("B-1", 7, b), try row("B-3", 3, b)]
        XCTAssertEqual(
            IssueListStore.refreshed(old, fetched: fresh, more: true).map(\.issue.key), ["B-0", "B-1", "B-3", "B-4"])
        XCTAssertEqual(
            IssueListStore.refreshed(old, fetched: fresh, more: false).map(\.issue.key), ["B-0", "B-1", "B-3"],
            "the list ends with the fresh rows")
        // B-4, edited, went to the top: B-3, pushed past the fresh page, stays below it.
        let edited = [try row("B-4", 9, b), try row("B-1", 7, b), try row("B-2", 5, b)]
        XCTAssertEqual(
            IssueListStore.refreshed(old, fetched: edited, more: true).map(\.issue.key), ["B-4", "B-1", "B-2", "B-3"])
        // The whole list from disk goes under the first page on screen, which is as new or newer: B-0 came since,
        // and the rest runs on from where that page ends, once each.
        let whole = old + [try row("B-5", 1, b), try row("B-6", 0, b)]
        XCTAssertEqual(
            IssueListStore.refreshed(whole, fetched: fresh, more: true).map(\.issue.key),
            ["B-0", "B-1", "B-3", "B-4", "B-5", "B-6"])
        // Every account whole: the merge waits on none and is one plain sort.
        XCTAssertEqual(
            IssueListStore.merge([rowsA, whole], bound: nil, sort: sort).map(\.issue.key),
            ["A-1", "B-1", "A-9", "A-10", "A-2", "B-2", "B-3", "B-4", "B-5", "B-6"])
    }

    /// A selected row a reload drops stays where it was, after the row above it; one that only moved is not kept.
    @MainActor func testASelectedRowTheReloadDropsKeepsItsPlace() throws {
        let st = AccountState(account: Account(site: URL(string: "https://a.atlassian.net")!, email: "e", token: "t"))
        func rows(_ keys: String...) throws -> [ListRow] {
            try keys.map { key in
                let issue = try st.client.decoder.decode(Issue.self, from: Data(issueJSON(key).utf8))
                return ListRow(issue: issue, state: st)
            }
        }
        func kept(_ keys: String...) -> Set<IssueTarget> { Set(keys.map { IssueTarget(accountID: st.id, key: $0) }) }
        let old = try rows("A-1", "A-2", "A-3", "A-4")
        func keys(_ r: ([ListRow], Set<String>)) -> [String] { r.0.map(\.issue.key) }
        XCTAssertEqual(
            keys(IssueListStore.keeping(kept("A-3"), of: old, in: try rows("A-1", "A-2", "A-4"))),
            ["A-1", "A-2", "A-3", "A-4"])
        XCTAssertEqual(
            keys(IssueListStore.keeping(kept("A-2", "A-3"), of: old, in: try rows("A-1", "A-4"))),
            ["A-1", "A-2", "A-3", "A-4"], "two in a row keep their order")
        XCTAssertEqual(
            keys(IssueListStore.keeping(kept("A-1"), of: old, in: try rows("A-2", "A-3"))),
            ["A-1", "A-2", "A-3"])
        let moved = IssueListStore.keeping(kept("A-3"), of: old, in: try rows("A-3", "A-1", "A-2", "A-4"))
        XCTAssertEqual(keys(moved), ["A-3", "A-1", "A-2", "A-4"])
        XCTAssertTrue(moved.1.isEmpty, "a row that only moved is not greyed")
        XCTAssertEqual(keys(IssueListStore.keeping([], of: old, in: try rows("A-1"))), ["A-1"])
    }

    /// A refresh of a whole list: the keys in the server's order, each once, each the newest copy there is (a changed
    /// row, else the row as it stands), a key nobody has left out; rows that tie keep the order they stand in.
    @MainActor func testASyncTakesTheServersOrderAndTheNewestRows() throws {
        let st = AccountState(account: Account(site: URL(string: "https://a.atlassian.net")!, email: "e", token: "t"))
        func row(_ key: String, _ second: Int, _ summary: String = "s") throws -> ListRow {
            let issue = try st.client.decoder.decode(
                Issue.self,
                from: Data(
                    issueJSON(
                        key, summary: summary,
                        more: #","updated":"2026-10-05T09:00:\#(String(format: "%02d", second)).000Z""#
                    ).utf8))
            return ListRow(issue: issue, state: st)
        }
        let rows = [try row("A-1", 9), try row("A-2", 8), try row("A-3", 8), try row("A-4", 5), try row("A-5", 3)]
        // A-4 was edited and leads; A-5 left the list; A-6 joined (fetched by key); A-7 is listed but came in neither.
        // The server ties A-3 and A-2 the other way round.
        let out = IssueListStore.synced(
            ["A-4", "A-1", "A-3", "A-2", "A-7", "A-6", "A-4"], rows: rows,
            changed: [try row("A-4", 10, "edited"), try row("A-6", 1)],
            sort: ListFilters.Sort(field: .updated, descending: true))
        XCTAssertEqual(out.map(\.issue.key), ["A-4", "A-1", "A-2", "A-3", "A-6"])
        XCTAssertEqual(out[0].issue.fields.summary, "edited")
        XCTAssertTrue(out[1] === rows[0], "an unchanged row is the same object, which the redraw skips")

        // The changes since the last pass: the list's query narrowed by the server's own clock, newest first.
        XCTAssertEqual(
            IssueListStore.changed(#"project = "KAN" AND statusCategory != Done ORDER BY updated DESC"#, minutes: 8),
            #"(project = "KAN" AND statusCategory != Done) AND (updated >= -8m OR lastViewed >= -8m) ORDER BY updated DESC"#
        )
        XCTAssertEqual(
            IssueListStore.changed("assignee = currentUser() order by created", minutes: 5),
            "(assignee = currentUser()) AND (updated >= -5m OR lastViewed >= -5m) ORDER BY updated DESC")
        XCTAssertEqual(
            IssueListStore.changed("ORDER BY key", minutes: 5),
            "(updated >= -5m OR lastViewed >= -5m) ORDER BY updated DESC")
        // A list's count is kept under its query without the order, so every order finds it (CON-282).
        XCTAssertEqual(
            IssueListStore.countName("assignee = currentUser() ORDER BY updated DESC"),
            IssueListStore.countName("assignee = currentUser() order by statusCategory ASC, status ASC"))
    }

    /// Search suggestions: the five newest issues in memory by key prefix or summary, a key once across accounts.
    @MainActor func testSuggestionsAreTheFiveNewestMatches() async throws {
        let site = { (h: String) in
            AccountState(account: Account(site: URL(string: "https://\(h).atlassian.net")!, email: "e", token: "t"))
        }
        let (a, b) = (site("a"), site("b"))
        func put(_ key: String, _ summary: String, _ second: Int, _ st: AccountState) throws {
            st.peek[key] = try st.client.decoder.decode(
                Issue.self,
                from: Data(
                    issueJSON(
                        key, summary: summary,
                        more: #","updated":"2026-10-05T09:00:\#(String(format: "%02d", second)).000Z""#
                    ).utf8))
        }
        for n in 1...7 { try put("QA-\(n)", "Fix the login", n, a) }
        try put("QA-8", "Unrelated", 50, a)
        try put("QA-7", "Fix the login, the other site's", 59, b)
        try put("ST-1", "Login page", 40, b)
        XCTAssertEqual(
            IssueListView.newestKnown(matching: "login", in: [a, b]).map(\.key),
            ["ST-1", "QA-7", "QA-6", "QA-5", "QA-4"])
        XCTAssertEqual(IssueListView.newestKnown(matching: "qa-8", in: [a, b]).map(\.key), ["QA-8"], "a key prefix")
        XCTAssertEqual(IssueListView.newestKnown(matching: "nothing", in: [a, b]).map(\.key), [])

        // The middle site's old match still claims its key after five newer hits. Its
        // nonmatch leaves the last site's issue with the same key eligible.
        let c = site("c")
        try put("QA-9", "Login", 1, b)
        try put("QA-10", "Other", 2, b)
        try put("QA-9", "Login", 59, c)
        try put("QA-10", "Login", 58, c)
        XCTAssertEqual(
            IssueListView.newestKnown(matching: "login", in: [a, b, c]).map(\.key),
            ["QA-10", "ST-1", "QA-7", "QA-6", "QA-5"])

        let scan = Task { IssueListView.newestKnown(matching: "login", in: [a, b, c]) }
        scan.cancel()
        let superseded = await scan.value
        XCTAssertTrue(superseded.isEmpty)
    }

    /// Jira puts undated issues first under "duedate DESC"; the list puts them last whichever way it sorts.
    @MainActor func testDueDateOrderPutsUndatedLast() throws {
        func issue(_ key: String, due: String?) throws -> Issue {
            let d = due.map { "\"\($0)\"" } ?? "null"
            return try JSONDecoder().decode(
                Issue.self, from: Data(issueJSON(key, id: key, more: #","duedate":\#(d)"#).utf8))
        }
        let early = try issue("A-1", due: "2026-10-01")
        let late = try issue("A-2", due: "2026-10-20")
        let none = try issue("A-3", due: nil)
        let desc = ListFilters.Sort(field: .due, descending: true)
        let asc = ListFilters.Sort(field: .due, descending: false)
        XCTAssertEqual([none, early, late].sorted(by: desc.areInOrder).map(\.key), ["A-2", "A-1", "A-3"])
        XCTAssertEqual([none, late, early].sorted(by: asc.areInOrder).map(\.key), ["A-1", "A-2", "A-3"])
        // Ties go by key the same way, as the queries ask Jira to, so a merge and a page agree.
        let alsoLate = try issue("A-10", due: "2026-10-20")
        let alsoNone = try issue("A-11", due: nil)
        XCTAssertEqual(
            [none, alsoNone, late, alsoLate].sorted(by: desc.areInOrder).map(\.key), ["A-10", "A-2", "A-11", "A-3"])
        XCTAssertEqual(
            [alsoNone, none, alsoLate, late].sorted(by: asc.areInOrder).map(\.key), ["A-2", "A-10", "A-3", "A-11"])
        // Jira itself is asked twice: the dated issues, then the undated, each part in a fixed order.
        var f = ListFilters()
        f.project = "QA"
        f.sort = desc
        XCTAssertEqual(
            f.jqlParts,
            [
                "project = \"QA\" AND statusCategory != Done AND duedate IS NOT EMPTY ORDER BY duedate DESC, key DESC",
                "project = \"QA\" AND statusCategory != Done AND duedate IS EMPTY ORDER BY key DESC",
            ].map { f.status == .notDone ? $0 : $0.replacingOccurrences(of: " AND statusCategory != Done", with: "") })
        f.sort.field = .updated
        XCTAssertEqual(f.jqlParts, [f.jql], "any other order is one query")
    }
}

final class ADFTests: XCTestCase {
    func testPlainTextDocumentHasOneParagraphPerLine() throws {
        let doc = ADFNode.document(markdown: "first\n\nthird")
        XCTAssertEqual(doc.type, "doc")
        XCTAssertEqual(doc.version, 1)
        XCTAssertEqual(doc.content?.count, 2, "a blank line ends a paragraph and makes none of its own")
        XCTAssertEqual(doc.content?[0].content?.first?.text, "first")
        XCTAssertEqual(doc.content?[1].content?.first?.text, "third")
        XCTAssertEqual(doc.plainText, "first\nthird")
    }

    /// A work log or comment read as one line keeps what the page shows for nodes with no text of their own.
    func testPlainTextKeepsMentionsAndOtherInlineNodes() {
        XCTAssertEqual(ADFNode.document(wiki: "Slice 1 *bold* [~perf0042]").plainText, "Slice 1 bold @perf0042")
        let doc = ADFNode(
            type: "doc",
            content: [
                ADFNode(
                    type: "heading",
                    content: [
                        .init(type: "text", text: "Big "),
                        .init(type: "text", text: "news", marks: [.init(type: "strong", attrs: nil)]),
                    ]),
                ADFNode(
                    type: "paragraph",
                    content: [
                        .init(type: "mention", attrs: ["id": .string("abc"), "text": .string("@Chloé")]),
                        .init(type: "text", text: ", "),
                        .init(type: "mention", attrs: ["id": .string("bob")]),
                        .init(type: "text", text: " "),
                        .init(type: "emoji", attrs: ["shortName": .string(":tada:"), "text": .string("🎉")]),
                        .init(type: "text", text: " "),
                        .init(type: "status", attrs: ["text": .string("Done")]),
                        .init(type: "hardBreak"),
                        .init(type: "inlineCard", attrs: ["url": .string("https://example.com")]),
                        .init(type: "text", text: " by "),
                        .init(type: "date", attrs: ["timestamp": .string("1767225600000")]),
                    ]),
            ])
        let date = Date(timeIntervalSince1970: 1_767_225_600).formatted(date: .abbreviated, time: .omitted)
        XCTAssertEqual(doc.plainText, "Big news\n@Chloé, @bob 🎉 Done\nhttps://example.com by \(date)")
    }

    @MainActor func testRealWorldNodesDecodeAndRender() throws {
        let json = """
            {"type":"doc","version":1,"content":[
              {"type":"heading","attrs":{"level":2},"content":[{"type":"text","text":"Контекст"}]},
              {"type":"paragraph","content":[
                {"type":"text","text":"Карточка ","marks":[]},
                {"type":"text","text":"View all","marks":[{"type":"strong"}]},
                {"type":"hardBreak"},
                {"type":"mention","attrs":{"id":"abc","text":"@Vitaly"}},
                {"type":"inlineCard","attrs":{"url":"https://example.com/x"}}]},
              {"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"item"}]}]}]},
              {"type":"mediaSingle","attrs":{"layout":"center"},"content":[{"type":"media","attrs":{"id":"m","type":"file","alt":"shot.png"}}]}
            ]}
            """
        let doc = try JSONDecoder().decode(ADFNode.self, from: Data(json.utf8))
        XCTAssertEqual(doc.content?.count, 4)
        let rendered = ADFAttributed.render(doc, attachments: []) { _ in nil }
        for part in ["Контекст", "Карточка View all", "@Vitaly", "example.com/x"] {
            XCTAssertTrue(rendered.string.contains(part), part)
        }
        var linked = false
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            linked = linked || value as? URL == URL(string: "https://example.com/x")
        }
        XCTAssertTrue(linked, "the inline card links to its page")
        // Round-trips through Codable without losing attrs.
        let again = try JSONDecoder().decode(ADFNode.self, from: JSONEncoder().encode(doc))
        XCTAssertEqual(again, doc)
    }
}

final class DecodingTests: XCTestCase {
    @MainActor func testConnectivityIsPerHostAndOnlyForTransportErrors() {
        let c = Connectivity()
        c.report(URLError(.timedOut), host: "a")
        c.report(JiraError(status: 500, data: Data()), host: "b")  // Jira answered: not offline
        XCTAssertEqual(c.offlineHosts, ["a"])
        let hung = ContinuousClock.now
        c.reportSuccess(host: "a")
        XCTAssertFalse(c.isOffline)
        // Sent before the site answered again: it hung through the outage, and the site is back (CON-287).
        c.report(URLError(.timedOut), host: "a", sent: hung)
        XCTAssertFalse(c.isOffline)
        c.report(URLError(.timedOut), host: "a")
        XCTAssertTrue(c.isOffline)
    }

    /// The sidebar's mark says why in the system's words; a bare error code reads "NSURLErrorDomain error -1004" (CON-514).
    @MainActor func testASiteThatDoesNotAnswerKeepsTheReasonInWords() async throws {
        let c = Connectivity()
        do {
            _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:1")!)  // nothing listens there
        } catch { c.report(error, host: "a") }
        let reason = try XCTUnwrap(c.failures["a"]).localizedDescription
        XCTAssertFalse(reason.contains("NSURLErrorDomain"), reason)
        c.reportSuccess(host: "a")
        XCTAssertNil(c.failures["a"])
    }

    func testAccountIDIsStableAcrossLaunches() {
        let site = URL(string: "https://x.atlassian.net")!
        XCTAssertEqual(
            Account(site: site, email: "E@x.com", token: "a").id, Account(site: site, email: "e@x.com", token: "b").id)
        XCTAssertNotEqual(
            Account(site: site, email: "e@x.com", token: "a").id, Account(site: site, email: "f@x.com", token: "a").id)
    }

    struct Dates: Decodable {
        let a: Date
        let b: Date
    }

    func testBothJiraDateFormatsDecode() throws {
        let decoder = JiraClient(
            account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t")
        ).decoder
        let json = #"{"a":"2026-10-05T09:56:55.551+0300","b":"2026-09-16T15:04:00.000Z"}"#
        let d = try decoder.decode(Dates.self, from: Data(json.utf8))
        XCTAssertEqual(d.a.timeIntervalSince1970, 1791183415.551, accuracy: 0.001)
        XCTAssertEqual(d.b.timeIntervalSince1970, 1_789_571_040, accuracy: 0.001)
    }

    func testStoryPointsComeFromWhicheverPointsFieldIsSet() throws {
        var client = JiraClient(account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t"))
        client.pointsFields = ["customfield_10026", "customfield_10016"]
        let json =
            #"{"id":"1","key":"ES-1","fields":{"summary":"s","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"customfield_10026":null,"customfield_10016":5,"duedate":"2026-10-31","components":[{"id":"7","name":"API"}]}}"#
        let issue = try client.decoder.decode(Issue.self, from: Data(json.utf8))
        XCTAssertEqual(issue.points, 5)
        XCTAssertEqual(issue.fields.components?.map(\.name), ["API"])
        XCTAssertEqual(issue.fields.duedate.flatMap(DueDate.parse).map(DueDate.string), "2026-10-31")
    }

    func testACopyWithFewerCommentsThanTheTotalIsIncomplete() throws {
        let client = JiraClient(account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t"))
        func issue(_ comment: String) throws -> Issue {
            try client.decoder.decode(Issue.self, from: Data(issueJSON(more: comment).utf8))
        }
        let c =
            #"{"id":"10","body":"hi","created":"2026-10-05T09:56:55.551+0300","updated":"2026-10-05T09:56:55.551+0300"}"#
        // A search result carries the first 20 of a longer thread; an issue of its own the newest 100.
        XCTAssertFalse(try issue(#","comment":{"comments":["# + c + #"],"total":3}"#).hasAllComments)
        XCTAssertTrue(try issue(#","comment":{"comments":["# + c + #"],"total":1}"#).hasAllComments)
        XCTAssertTrue(try issue(#","comment":{"comments":[],"total":0}"#).hasAllComments)
        // A list row has no comments at all: not a full record.
        XCTAssertFalse(try issue("").hasAllComments)
    }

    func testWorkLogsCountTowardACompleteCopy() throws {
        let client = JiraClient(account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t"))
        func issue(worklog: String) throws -> Issue {
            let json = issueJSON(more: #","comment":{"comments":[],"total":0}"# + worklog)
            return try client.decoder.decode(Issue.self, from: Data(json.utf8))
        }
        let w = #"{"id":"7","timeSpent":"1h","timeSpentSeconds":3600,"started":"2026-10-05T09:56:55.551+0300"}"#
        // Jira embeds a work log's oldest 20 entries in an issue and in a search result alike.
        XCTAssertFalse(try issue(worklog: #","worklog":{"worklogs":["# + w + #"],"total":30}"#).isComplete)
        XCTAssertTrue(try issue(worklog: #","worklog":{"worklogs":["# + w + #"],"total":1}"#).isComplete)
        XCTAssertTrue(try issue(worklog: "").isComplete, "no work log field: nothing to complete")
    }

    func testRepliesSitUnderTheirThreadInEitherOrder() throws {
        let client = JiraClient(account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t"))
        func comment(_ id: String, _ parent: String = "") throws -> Comment {
            let json =
                #"{"id":"\#(id)","body":"x","created":"2026-10-05T09:56:55.551+0300","updated":"2026-10-05T09:56:55.551+0300""#
                + parent + "}"
            return try client.decoder.decode(Comment.self, from: Data(json.utf8))
        }
        // Jira sends a reply's parent as a number, a copy on disk keeps it as text, a top-level comment has none.
        let all = try [
            comment("1"), comment("2", #","parentId":1"#), comment("3"),
            comment("4", #","parentId":"2""#),  // a reply to a reply: Jira refuses one, but shows what it has
            comment("5", #","parentId":99"#),  // its parent deleted
            comment("6", #","parentId":1"#), comment("7", #","parentId":99"#),
        ]
        XCTAssertEqual(all.map(\.parentId), [nil, "1", nil, "2", "99", "1", "99"])
        XCTAssertEqual(try JSONDecoder().decode(Comment.self, from: JSONEncoder().encode(all[1])), all[1])
        // Replies stay oldest first under their thread whichever way the threads run; orphans lead a thread of
        // their own.
        let oldest = Comment.threads(all, newestFirst: false)
        XCTAssertEqual(oldest.map(\.comment.id), ["1", "2", "4", "6", "3", "5", "7"])
        XCTAssertEqual(oldest.map(\.root), ["1", "1", "1", "1", "3", "99", "99"])
        XCTAssertEqual(Comment.threads(all, newestFirst: true).map(\.comment.id), ["5", "7", "3", "1", "2", "4", "6"])
    }

    @MainActor func testFilesNamedByIDAloneShowAsTheirAttachments() throws {
        let json =
            #"{"type":"doc","version":1,"content":[{"type":"mediaGroup","content":[{"type":"media","attrs":{"type":"file","id":"m1","collection":""}},{"type":"media","attrs":{"type":"file","id":"m2","collection":"","alt":"shot.png"}}]}]}"#
        let doc = try JSONDecoder().decode(ADFNode.self, from: Data(json.utf8))
        XCTAssertTrue(doc.hasUnnamedFiles)
        let named = doc.namingFiles(["m1": "data.json", "m2": "other.png"])
        XCTAssertEqual(named.content?[0].content?.map { $0.attr("alt") }, ["data.json", "shot.png"])
        XCTAssertFalse(named.hasUnnamedFiles)
        let file = Attachment(
            id: "10", filename: "data.json", mimeType: "application/json", size: 62,
            content: URL(string: "https://x.atlassian.net/rest/api/3/attachment/content/10")!, thumbnail: nil,
            created: .now, author: nil)
        let text = ADFAttributed.render(named, attachments: [file]) { _ in nil }
        var cells: [String] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { v, _, _ in
            if let c = (v as? NSTextAttachment)?.attachmentCell { cells.append("\(type(of: c))") }
        }
        XCTAssertEqual(cells, ["FileChipCell", "ChipCell"], "shot.png is none of the issue's attachments")
    }

    func testHistoryReadsLikeTheIssuePage() {
        typealias Item = ChangeGroup.Item
        let spent = Item(field: "timespent", fromString: "3600", toString: "5400", from: "3600", to: "5400")
        XCTAssertEqual(spent.shownFrom.map { String($0.characters) }, "1h")
        XCTAssertEqual(spent.shownTo.map { String($0.characters) }, "1h 30m")
        XCTAssertEqual(spent.label, String(localized: "History.TimeSpent", defaultValue: "Time spent"))
        XCTAssertTrue(Item(field: "WorklogId", fromString: nil, toString: "10169").isNoise)
        XCTAssertTrue(Item(field: "timeestimate", fromString: "0", toString: "0", from: "0", to: "0").isNoise)
        XCTAssertEqual(
            Item(field: "IssueParentAssociation", fromString: nil, toString: "QA-18").label, String(localized: "Parent")
        )
        let due = Item(
            field: "duedate", fromString: "2026-10-18 00:00:00.0", toString: nil, from: "2026-10-18", to: nil)
        XCTAssertEqual(
            due.shownFrom.map { String($0.characters) },
            DueDate.parse("2026-10-18")!.formatted(date: .abbreviated, time: .omitted))
        // Jira keeps texts in wiki markup here: the markup goes, the formatting stays.
        let text = ChangeGroup.Item.fromWiki("*bold* and _it_ and a [link|https://example.com] in QA-18_x")
        XCTAssertEqual(String(text.characters), "bold and it and a link in QA-18_x")
        XCTAssertTrue(text.runs.contains { $0.link == URL(string: "https://example.com") })
        // Block marks go too, and blocks sit a line apart, not two.
        let blocks = ChangeGroup.Item.fromWiki(
            "h1. Heading one\nh2. Heading two\n* item\n# first\n{code}\nlet a = 1\n{code}")
        XCTAssertEqual(String(blocks.characters), "Heading one\nHeading two\n• item\n• first\n  let a = 1")
    }

    func testSiteNormalization() {
        XCTAssertEqual(Account.normalizeSite("team")?.absoluteString, "https://team.atlassian.net")
        XCTAssertEqual(Account.normalizeSite(" team.atlassian.net ")?.absoluteString, "https://team.atlassian.net")
        XCTAssertEqual(
            Account.normalizeSite("https://jira.corp.example/browse/X?y=1")?.absoluteString, "https://jira.corp.example"
        )
        XCTAssertNil(Account.normalizeSite(""))
    }

    /// A clone draft keeps its warning when reopened; a draft saved before that field decodes without it (CON-318).
    func testCreateDraftKeepsTheLossyClone() throws {
        let old =
            #"{"request":{"id":"6F9619FF-8B86-D011-B42D-00CF4FC964FF"},"summary":"s","text":"t","mentions":{},"labels":[],"parentKey":""}"#
        var d = try JSONDecoder().decode(CreateDraft.self, from: Data(old.utf8))
        XCTAssertNil(d.lossyClone)
        d.lossyClone = URL(string: "https://x.atlassian.net/browse/QA-1")
        XCTAssertEqual(try JSONDecoder().decode(CreateDraft.self, from: JSONEncoder().encode(d)), d)
    }
}

/// Reads a real issue with more than 100 comments. Skipped unless the environment names one:
/// TEST_RUNNER_CONDUCTOR_SITE / _EMAIL / _TOKEN / _LONG_THREAD (xcodebuild strips the prefix).
final class LiveReadTests: XCTestCase {
    func testALongThreadLoadsWholeAndInOrder() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SITE"].flatMap(Account.normalizeSite),
            let email = env["CONDUCTOR_EMAIL"], let token = env["CONDUCTOR_TOKEN"],
            let key = env["CONDUCTOR_LONG_THREAD"]
        else { throw XCTSkip("No live credentials in the environment") }
        let c = JiraClient(account: Account(site: site, email: email, token: token))
        // Jira embeds only the newest 100 in an issue: the rest must have come from the comment endpoint.
        let issue = try await c.issue(key)
        let page = try XCTUnwrap(issue.fields.comment)
        XCTAssertGreaterThan(page.total, 100)
        XCTAssertEqual(page.comments.count, page.total)
        XCTAssertEqual(Set(page.comments.map(\.id)).count, page.total)
        XCTAssertEqual(page.comments.map(\.created), page.comments.map(\.created).sorted())
        // A Cloud search result carries the first 20 (Server's carries them all): completing it gives the same thread.
        let search = try await c.search(jql: "key = \(key)", fields: c.detailFields)
        let found = try XCTUnwrap(search.issues.first)
        if !c.account.isServer { XCTAssertFalse(found.hasAllComments) }
        let completed = try await c.completing(found)
        XCTAssertEqual(completed.fields.comment?.comments.map(\.id), page.comments.map(\.id))
    }

    func testALongWorkLogLoadsWhole() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SITE"].flatMap(Account.normalizeSite),
            let email = env["CONDUCTOR_EMAIL"], let token = env["CONDUCTOR_TOKEN"],
            let key = env["CONDUCTOR_LONG_WORKLOG"]
        else { throw XCTSkip("No live credentials in the environment") }
        let c = JiraClient(account: Account(site: site, email: email, token: token))
        // Jira embeds the oldest 20 only: the rest come from the work-log endpoint.
        let issue = try await c.issue(key)
        let page = try XCTUnwrap(issue.fields.worklog)
        XCTAssertGreaterThan(page.total, 20)
        XCTAssertEqual(page.worklogs.count, page.total)
        XCTAssertEqual(Set(page.worklogs.map(\.id)).count, page.total)
        // The Data Center fixture's seeded logs do not add up to its own total (CON-512).
        guard !c.account.isServer else { return }
        XCTAssertEqual(
            page.worklogs.reduce(0) { $0 + $1.timeSpentSeconds }, issue.fields.timetracking?.timeSpentSeconds)
    }

    /// Every person on the site, page after page: each once, active, by name, me among them. It names no issue, so it
    /// asks for TEST_RUNNER_CONDUCTOR_LIVE_READ=1: the other three alone are also how a Debug app signs in.
    func testEveryoneListsTheSitesPeopleWhole() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SITE"].flatMap(Account.normalizeSite),
            let email = env["CONDUCTOR_EMAIL"], let token = env["CONDUCTOR_TOKEN"],
            env["CONDUCTOR_LIVE_READ"] == "1"
        else { throw XCTSkip("No live credentials in the environment") }
        let c = JiraClient(account: Account(site: site, email: email, token: token))
        let me = try await c.myself()
        let people = try await c.everyone()
        XCTAssertEqual(Set(people.map(\.id)).count, people.count)
        XCTAssertTrue(people.allSatisfy { $0.active == true })
        XCTAssertTrue(
            zip(people, people.dropFirst()).allSatisfy {
                $0.displayName.localizedStandardCompare($1.displayName) != .orderedDescending
            })
        XCTAssertTrue(people.contains { $0.id == me.id })
    }
}

/// Drops cards on a real board as the board window does, and puts them back (CON-298). Skipped unless the environment
/// names one: TEST_RUNNER_CONDUCTOR_BOARD, its id, beside the _SITE / _EMAIL / _TOKEN or _SERVER_SITE / _SERVER_TOKEN
/// the other live tests take. It needs three cards in one column.
final class LiveBoardTests: XCTestCase {
    @MainActor func testACardDroppedIsRankedThereInJira() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let id = env["CONDUCTOR_BOARD"].flatMap({ Int($0) }),
            let site = (env["CONDUCTOR_SERVER_SITE"] ?? env["CONDUCTOR_SITE"]).flatMap(Account.normalizeSite),
            let token = env["CONDUCTOR_SERVER_TOKEN"] ?? env["CONDUCTOR_TOKEN"]
        else { throw XCTSkip("No live board in the environment") }
        let state = AccountState(account: Account(site: site, email: env["CONDUCTOR_EMAIL"] ?? "", token: token))
        let c = state.client
        let store = BoardStore()
        // With an active sprint, the board is that sprint's.
        store.board = Board(id: id, name: "", type: env["CONDUCTOR_BOARD_TYPE"] ?? "scrum")
        await store.loadBoard(c)
        XCTAssertNil(store.error)
        // Not Server's subtasks: it lists them right after their parents, which take them along.
        func order(_ s: BoardStore) -> [String] {
            s.issues.filter { !(c.account.isServer && $0.fields.issuetype.isSubtask) }.map(\.key)
        }
        let before = order(store)
        try requireQA(before)
        func cards(_ n: Int) -> [Issue] { store.lanes(.none)[0].columns[n] }
        let from = try XCTUnwrap(store.columns.indices.first { cards($0).count >= 3 })
        let to = try XCTUnwrap(store.columns.indices.first { $0 != from && !cards($0).isEmpty })
        /// The board's own order once its index has followed, as another window would load it.
        func fresh(until done: ([String]) -> Bool) async throws -> [String] {
            var keys: [String] = []
            for _ in 0..<20 {
                let other = BoardStore()
                (other.board, other.sprint) = (store.board, store.sprint)
                await other.loadIssues(c)
                keys = order(other)
                if done(keys) { break }
                try await Task.sleep(for: .milliseconds(500))
            }
            return keys
        }
        let (card, next, last) = (cards(from)[0], cards(from)[1].key, cards(from)[2].key)
        let neighbour = before[before.firstIndex(of: card.key)! + 1]  // of any column

        // Inside its column: after the third card, then back.
        await store.rank(card.key, before: false, last, in: store.columns[from], state: state)?.value
        XCTAssertNil(store.error)
        XCTAssertEqual(cards(from).prefix(3).map(\.key), [next, last, card.key])
        var keys = try await fresh { $0.firstIndex(of: card.key)! > $0.firstIndex(of: last)! }
        XCTAssertGreaterThan(keys.firstIndex(of: card.key)!, keys.firstIndex(of: last)!)
        await store.rank(card.key, before: true, neighbour, in: store.columns[from], state: state)?.value
        keys = try await fresh { $0 == before }
        XCTAssertEqual(keys, before)

        // To another column, before its first card; and back to its place.
        func drop(_ n: Int, before other: String) async {
            let column = store.columns[n]
            store.move(store.issues.first { $0.key == card.key }!, to: column, state: state) { status in
                store.issues[store.issues.firstIndex { $0.key == card.key }!].fields.status = status
            } finish: {
            } transfer: {
                try await store.transfer(card.key, from: $0, to: column, client: c)
            }
            await store.rank(card.key, before: true, other, in: column, state: state)?.value
        }
        let first = cards(to)[0].key
        await drop(to, before: first)
        XCTAssertNil(store.error)
        XCTAssertEqual(cards(to).prefix(2).map(\.key), [card.key, first])
        keys = try await fresh { $0.firstIndex(of: card.key)! == $0.firstIndex(of: first)! - 1 }
        XCTAssertEqual(keys.firstIndex(of: card.key)!, keys.firstIndex(of: first)! - 1)
        let moved = try await c.issue(card.key)
        XCTAssertTrue(store.columns[to].statuses.contains { $0.id == moved.fields.status.id })
        await drop(from, before: neighbour)
        XCTAssertNil(store.error)
        keys = try await fresh { $0 == before }
        XCTAssertEqual(keys, before)
        let home = try await c.issue(card.key)
        XCTAssertEqual(home.fields.status.id, card.fields.status.id)
    }
}

/// Exercises every write path against a real issue in project QA. Skipped unless the environment names one:
/// TEST_RUNNER_CONDUCTOR_SITE / _EMAIL / _TOKEN / _TEST_ISSUE (xcodebuild strips the prefix).
final class LiveWriteTests: XCTestCase {
    func testCommentAssignTransitionRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SITE"].flatMap(Account.normalizeSite),
            let email = env["CONDUCTOR_EMAIL"], let token = env["CONDUCTOR_TOKEN"],
            let key = env["CONDUCTOR_TEST_ISSUE"]
        else { throw XCTSkip("No live credentials in the environment") }
        var c = JiraClient(account: Account(site: site, email: email, token: token))
        c.sprintField = try await c.customFieldIds().sprint
        let me = try await c.myself()
        let before = try await c.issue(key)
        try requireQA([before.key])
        // Puts back what a failure below leaves changed.
        addTeardownBlock { [c] in
            let left = try await c.issue(key)
            let known = Set(before.fields.comment?.comments.map(\.id) ?? [])
            let added = left.fields.comment?.comments.filter {
                !known.contains($0.id) && $0.body.plainText.hasPrefix("Conductor self-test")
            }
            for comment in (added ?? []).reversed() { try await c.deleteComment(key, id: comment.id) }
            if left.fields.assignee?.accountId != before.fields.assignee?.accountId {
                try await c.assign(key, to: before.fields.assignee?.accountId)
            }
            let status = before.fields.status.id
            if left.fields.status.id != status,
                let back = try await c.transitions(key).first(where: { $0.to.id == status })
            {
                try await c.transition(key, to: back.id)
            }
        }

        // Comment, then remove it so the issue is left as found.
        let doc = ADFNode.document(markdown: "Conductor self-test, safe to ignore.\nSecond line.")
        let sentAt = Date.now
        try await c.addComment(key, body: doc)
        let withComment = try await c.issue(key)
        XCTAssertEqual(withComment.fields.comment?.total, (before.fields.comment?.total ?? 0) + 1)
        let mine = try XCTUnwrap(withComment.fields.comment?.comments.last)
        XCTAssertEqual(mine.author?.accountId, me.accountId)
        XCTAssertEqual(mine.body.content?.count, 1, "one paragraph: text, hard break, text")
        // That send, tried again, finds it. The same words sent later do not.
        func earlier(_ firstSent: Date) async throws -> String? {
            try await c.matchingComment(key, author: me.accountId, root: nil, body: doc, firstSent: firstSent)?.id
        }
        let (again, later) = (try await earlier(sentAt), try await earlier(mine.created.addingTimeInterval(61)))
        XCTAssertEqual(again, mine.id)
        XCTAssertNil(later)
        if !c.account.isServer {
            // A reply names its parent.
            try await c.addComment(key, body: .document(markdown: "Conductor self-test reply."), parentId: mine.id)
            let replied = try await c.issue(key)
            let reply = try XCTUnwrap(replied.fields.comment?.comments.last)
            XCTAssertEqual(reply.parentId, mine.id)
            try await c.deleteComment(key, id: reply.id)
        }
        try await c.deleteComment(key, id: mine.id)
        let afterDelete = try await c.issue(key)
        XCTAssertEqual(afterDelete.fields.comment?.total, before.fields.comment?.total)

        // Assign to me, then put the previous assignee back.
        try await c.assign(key, to: me.accountId)
        let assigned = try await c.issue(key)
        XCTAssertEqual(assigned.fields.assignee?.accountId, me.accountId)
        try await c.assign(key, to: before.fields.assignee?.accountId)
        let restored = try await c.issue(key)
        XCTAssertEqual(restored.fields.assignee?.accountId, before.fields.assignee?.accountId)

        // Transition somewhere else and back, if the workflow allows a return trip.
        let transitions = try await c.transitions(key)
        guard let away = transitions.first(where: { $0.to.id != before.fields.status.id }) else { return }
        try await c.transition(key, to: away.id)
        let moved = try await c.issue(key)
        XCTAssertEqual(moved.fields.status.id, away.to.id)
        let returnTrips = try await c.transitions(key)
        if let back = returnTrips.first(where: { $0.to.id == before.fields.status.id }) {
            try await c.transition(key, to: back.id)
            let home = try await c.issue(key)
            XCTAssertEqual(home.fields.status.id, before.fields.status.id)
        }
    }
}

/// Check the stamp used on return against the real Cloud and Server sites named by the environment.
final class LiveStampTests: XCTestCase {
    /// The stamp is the full record's own, or every check would load the page again; a comment moves it.
    func testAStampIsTheFullRecordsUntilTheIssueChanges() async throws {
        let env = ProcessInfo.processInfo.environment
        var sites: [(JiraClient, String)] = []
        if let site = env["CONDUCTOR_SITE"].flatMap(Account.normalizeSite), let email = env["CONDUCTOR_EMAIL"],
            let token = env["CONDUCTOR_TOKEN"], let key = env["CONDUCTOR_TEST_ISSUE"]
        {
            sites.append((JiraClient(account: Account(site: site, email: email, token: token)), key))
        }
        if let site = env["CONDUCTOR_SERVER_SITE"].flatMap(Account.normalizeSite),
            let token = env["CONDUCTOR_SERVER_TOKEN"], let project = env["CONDUCTOR_SERVER_PROJECT"]
        {
            let c = JiraClient(account: Account(site: site, email: "", token: token))
            // Data Center rejects IS NOT EMPTY here. It accepts the two directions of each link type.
            let directions = try await c.linkTypes().flatMap { [$0.inward, $0.outward] }
                .map { String(reflecting: $0) }.joined(separator: ", ")
            let found = try await c.search(
                jql: "project = \(project) AND issueLinkType in (\(directions))", maxResults: 1)
            sites.append((c, try XCTUnwrap(found.issues.first).key))
        }
        guard !sites.isEmpty else { throw XCTSkip("No live credentials in the environment") }
        for (c, key) in sites {
            let before = try await c.stamp(key)
            XCTAssertNotNil(before.fields.updated)
            let full = try await c.issue(key)
            XCTAssertEqual(before, JiraClient.Stamp(full), "\(c.account.site)")
            try requireQA([full.key])
            let added = try await c.addComment(key, body: .document(markdown: "Conductor self-test, safe to ignore."))
            let mine = try XCTUnwrap(added)
            addTeardownBlock { try await c.deleteComment(key, id: mine.id) }
            let after = try await c.stamp(key)
            XCTAssertNotEqual(after, before, "\(c.account.site)")
        }
    }
}

final class MarkdownTests: XCTestCase {
    /// Text typed on a closing fence's line is the next paragraph: it was dropped on save (CON-341).
    func testTextAfterAClosingFenceIsKept() {
        let doc = ADFNode.document(markdown: "```\nlet a = 1\n```xx\n\nafter")
        XCTAssertEqual(doc.content?.map(\.type), ["codeBlock", "paragraph", "paragraph"])
        XCTAssertEqual(doc.content?.first?.content?.first?.text, "let a = 1")
        XCTAssertEqual(doc.content?[1].content?.first?.text, "xx")
        XCTAssertEqual(ADFNode.document(markdown: "```\na\n```").content?.map(\.type), ["codeBlock"])
    }

    func testPipeTablesRoundTrip() {
        let md = "| Name | Size |\n| --- | --- |\n| **a** | 1 |\n| b | 2 |"
        let doc = ADFNode.document(markdown: md)
        XCTAssertEqual(doc.content?.first?.type, "table")
        XCTAssertEqual(doc.content?.first?.content?.count, 3)
        XCTAssertEqual(doc.content?.first?.content?.first?.content?.first?.type, "tableHeader")
        XCTAssertEqual(doc.content?.first?.content?.last?.content?.first?.type, "tableCell")
        XCTAssertFalse(doc.hasLossyNodes)
        var mentions: [String: String] = [:]
        XCTAssertEqual(doc.markdown(mentions: &mentions), md)
    }

    func testOrderedListsKeepTheirStartingNumbers() {
        let md = "9. First\n  4. Nested\n10. Second"
        let doc = ADFNode.document(markdown: md)
        XCTAssertEqual(doc.content?.first?.attrs?["order"]?.int, 9)
        var mentions: [String: String] = [:]
        XCTAssertEqual(doc.markdown(mentions: &mentions), md)
        let large = "\(Int.max). Reference"
        XCTAssertEqual(ADFNode.document(markdown: large).plainText, large)
    }

    func testBlocksAndMarksRoundTrip() {
        let md = """
            # Title

            Some **bold** and *italic* with `code` and a [link](https://x.y/z).

            - one
            - two
              1. nested

            > quoted

            ```swift
            let a = 1
            ```
            """
        let doc = ADFNode.document(markdown: md)
        XCTAssertEqual(doc.content?.map(\.type), ["heading", "paragraph", "bulletList", "blockquote", "codeBlock"])
        let p = doc.content![1]
        XCTAssertEqual(
            p.content?.map { $0.marks?.first?.type ?? "plain" },
            ["plain", "strong", "plain", "em", "plain", "code", "plain", "link", "plain"])
        XCTAssertEqual(doc.content![2].content?[1].content?[1].type, "orderedList")
        XCTAssertEqual(doc.content![4].attr("language"), "swift")
        var mentions: [String: String] = [:]
        let back = doc.markdown(mentions: &mentions)
        XCTAssertEqual(ADFNode.document(markdown: back), doc, "second pass must be stable")
    }

    func testMentionsBecomeNodesAndBack() {
        let doc = ADFNode.document(markdown: "ping @Ivan K and @Nikita", mentions: ["Ivan K": "a1", "Nikita": "b2"])
        let nodes = doc.content![0].content!
        XCTAssertEqual(nodes.map(\.type), ["text", "mention", "text", "mention"])
        XCTAssertEqual(nodes[1].attr("id"), "a1")
        var found: [String: String] = [:]
        XCTAssertEqual(doc.markdown(mentions: &found), "ping @Ivan K and @Nikita")
        XCTAssertEqual(found, ["Ivan K": "a1", "Nikita": "b2"])
    }

    func testBareURLsAndUnderscoresInIdentifiers() {
        let doc = ADFNode.document(markdown: "see https://a.b/c?d=1 and snake_case_name")
        let nodes = doc.content![0].content!
        XCTAssertEqual(nodes[1].marks?.first?.attrs?["href"]?.string, "https://a.b/c?d=1")
        XCTAssertEqual(nodes.last?.text, " and snake_case_name")
    }

    /// Anything a person can type into the description editor must convert without trapping.
    func testAwkwardMarkdownNeverTraps() throws {
        let cases = [
            "", "\n\n", "**", "*", "`", "~~", "[", "[x](", "[](", "- ", "-", "1.", "1. ", "#", "# ", "####### seven",
            "```", "```\n", "> ", ">",
            "**bold *nested* bold**", "a_b_c", "_", "__", "*a**b*", "- a\n    - b\n  - c\n- d", "1) x\n- y\n2. z",
            "  - indented first",
            "```swift\nlet a = 1", "text\r\nmore\r\n", "@", "@ ", "ping @", "https://", "http://x", "<https://x>",
            "\u{200B}", "😀 **😀**", "a\u{0301}",
        ]
        for md in cases {
            let doc = ADFNode.document(markdown: md, mentions: ["Ivan K": "a1", "": "empty"])
            _ = try JSONValue(doc)
            var m: [String: String] = [:]
            let back = doc.markdown(mentions: &m)
            _ = ADFNode.document(markdown: back, mentions: m)
        }
    }

    func testLossyDetection() {
        XCTAssertTrue(ADFNode(type: "doc", content: [ADFNode(type: "panel")]).hasLossyNodes)  // tables round-trip now
        XCTAssertFalse(ADFNode.document(markdown: "plain").hasLossyNodes)
    }

    /// What goes out as plain text warns; what the editor writes itself does not (CON-292).
    func testCardsStatusesAndCommentFilesAreLossy() throws {
        func doc(_ inline: ADFNode) -> ADFNode {
            ADFNode(type: "doc", content: [ADFNode(type: "paragraph", content: [inline])])
        }
        XCTAssertTrue(doc(ADFNode(type: "status", attrs: ["text": .string("DONE")])).hasLossyNodes)
        XCTAssertTrue(doc(ADFNode(type: "inlineCard", attrs: ["url": .string("https://x.y/z")])).hasLossyNodes)
        let md =
            "Some **bold**, ~~gone~~ and [a link](https://x.y).\n\n- one\n  1. two\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\nping @Ivan K"
        let plain = ADFNode.document(markdown: md, mentions: ["Ivan K": "a1"])
        XCTAssertEqual(plain.content?.map(\.type), ["paragraph", "bulletList", "table", "paragraph"])
        XCTAssertFalse(plain.hasLossyNodes)
        // QA-111's comment 11778, as Jira sent it: a file the editor turned into "(image: qa-reply-data.json)".
        let comment =
            #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"A file node that carries its name (alt), as a picture's does:"}]},{"type":"mediaGroup","content":[{"type":"media","attrs":{"type":"file","id":"d3bb4430-07a1-4d40-a6aa-e3757a242f48","alt":"qa-reply-data.json","collection":""}}]}]}"#
        XCTAssertTrue(try JSONDecoder().decode(ADFNode.self, from: Data(comment.utf8)).hasLossyNodes)
    }

    /// Block cards, extensions and the marks the writer drops warn; the five marks it writes do not (CON-318).
    func testDroppedMarksAndBlockCardsAreLossy() {
        func doc(_ n: ADFNode) -> ADFNode { ADFNode(type: "doc", content: [n]) }
        func text(_ mark: String) -> ADFNode {
            doc(
                ADFNode(
                    type: "paragraph",
                    content: [ADFNode(type: "text", text: "x", marks: [ADFMark(type: mark, attrs: nil)])]))
        }
        for m in ["underline", "textColor", "subsup", "backgroundColor"] { XCTAssertTrue(text(m).hasLossyNodes, m) }
        for m in ["strong", "em", "code", "strike", "link"] { XCTAssertFalse(text(m).hasLossyNodes, m) }
        let centred = ADFNode(
            type: "paragraph", marks: [ADFMark(type: "alignment", attrs: ["align": .string("center")])],
            content: [ADFNode(type: "text", text: "x")])
        XCTAssertTrue(doc(centred).hasLossyNodes)
        for t in ["blockCard", "embedCard", "extension"] {
            let card = doc(ADFNode(type: t, attrs: ["url": .string("https://x.y/z")]))
            var m: [String: String] = [:]
            XCTAssertEqual(card.markdown(mentions: &m), "", "\(t) goes out as nothing")
            XCTAssertTrue(card.hasLossyNodes, t)
        }
    }

    func testTaskListsRoundTrip() {
        let md = "- [ ] todo item\n- [x] done item\n\n- plain bullet"
        let doc = ADFNode.document(markdown: md)
        XCTAssertEqual(doc.content?.map(\.type), ["taskList", "bulletList"])
        let items = doc.content?.first?.content ?? []
        XCTAssertEqual(items.map { $0.attr("state") }, ["TODO", "DONE"])
        XCTAssertEqual(items.first?.content?.first?.text, "todo item", "a task item holds inline text, not a paragraph")
        XCTAssertNotNil(items.first?.attr("localId"))
        XCTAssertFalse(doc.hasLossyNodes)
        var m: [String: String] = [:]
        XCTAssertEqual(doc.markdown(mentions: &m), md)
    }

    /// `doc` as an edit saves it with nothing changed.
    private func edited(_ doc: ADFNode) -> ADFNode {
        var m: [String: String] = [:]
        return .document(markdown: doc.markdown(mentions: &m), mentions: m)
    }

    private func text(_ s: String, _ marks: String..., href: String? = nil) -> ADFNode {
        let link = href.map { [ADFMark(type: "link", attrs: ["href": .string($0)])] } ?? []
        let all = link + marks.map { ADFMark(type: $0, attrs: nil) }
        return ADFNode(type: "text", text: s, marks: all.isEmpty ? nil : all)
    }

    private func doc(_ blocks: ADFNode...) -> ADFNode { ADFNode(type: "doc", version: 1, content: blocks) }
    private func paragraph(_ inline: ADFNode...) -> ADFNode { ADFNode(type: "paragraph", content: inline) }

    /// Asterisks went missing from a cron line or a product, read as marks around spaces (CON-482).
    func testAMarkNeverOpensOrClosesBesideASpace() {
        for s in [
            "0 */4 * * *", "*/5 * * * * and */10 * * * *", "2 * 3 * 4", "2 ** 3 ** 4", "a ~~ b ~~ c",
            "fill _ in _ here",
            "*.swift and *.md", "**/*.swift and **/*.md", "SELECT * FROM a; SELECT count(*) FROM b", "*** NOTE ***",
        ] {
            XCTAssertEqual(ADFNode.document(markdown: s), doc(paragraph(text(s))), s)
            XCTAssertEqual(edited(doc(paragraph(text(s)))), doc(paragraph(text(s))), s)
        }
        for (md, inline) in [
            ("*a*", [text("a", "em")]), ("_a_", [text("a", "em")]), ("**a b**", [text("a b", "strong")]),
            ("~~a~~", [text("a", "strike")]), ("a*b*c", [text("a*b*c")]), ("a**b**c", [text("a**b**c")]),
            ("**W**eb", [text("W", "strong"), text("eb")]),
            ("这是**重点**内容", [text("这是"), text("重点", "strong"), text("内容")]),
            (
                "**a *b* `c` d**",
                [
                    text("a ", "strong"), text("b", "em", "strong"), text(" ", "strong"), text("c", "code"),
                    text(" d", "strong"),
                ]
            ),
            ("**Note:**text", [text("Note:", "strong"), text("text")]), ("*2 * 3*", [text("2 * 3", "em")]),
            ("**a** ** **b**", [text("a", "strong"), text(" ** "), text("b", "strong")]),
        ] { XCTAssertEqual(ADFNode.document(markdown: md).content?.first?.content, inline, md) }
        // Bold up to and over a space, as Jira's editor leaves it: the space goes outside and the text stays bold.
        XCTAssertEqual(
            edited(doc(paragraph(text("Note: ", "strong"), text("text")))),
            doc(paragraph(text("Note:", "strong"), text(" text"))))
        for s in ["Name *", "* required", "0 */4 * * *"] {
            for mark in ["strong", "em", "strike"] {
                XCTAssertEqual(edited(doc(paragraph(text(s, mark)))), doc(paragraph(text(s, mark))), "\(mark) \(s)")
            }
        }
    }

    /// Formulas, schedules, file patterns, paths, expressions and names come through as typed, without a mark, and the
    /// editor shows them without a backslash (CON-482).
    func testLiteralTextStaysAsTyped() {
        for s in [
            // Formulas
            "5*3=15", "2 * 3 * 4", "2*3*4", "a*b*c", "a*x + b*y = c*z", "2**3**2", "x**2 + y**2 = z**2",
            "(a+b)*c*(d-e)",
            "2*(3+4)*5", "$5 * 2", "x < y > z", "-3*-2*-1", "f(x)*g(x)*h(x)", "3 * (4 + 5) * 6", "10^3*2^3*5",
            "~5 ~ ~6",
            // Schedules
            "0 */4 * * *", "*/5 * * * *", "0 0 1,15 * *", "*/5 * * * * and */10 * * * *", "* * * * *", "0 0 * * 1-5",
            "*-*-* 02:00:00", "*-*-01 and *-*-15",
            // File patterns and paths
            "*.log", "*.swift and *.md", "**/*.swift", "**/*.swift and **/*.md", "**/build/**", "src/**/test/**/*.ts",
            "{*.js,*.ts}", "(*.swift|*.md)", "{**/*.js,**/*.ts}", "*.*", "*-prod,*-dev", "prod-*,dev-*", "test*,prod*",
            "~/.config", "~/.ssh and ~/.zshrc", "C:\\*.txt", "C:\\*.txt and D:\\*.txt", "C:\\temp\\*\\*.log",
            "**\\*.cs;**\\*.vb", "\\\\server\\share", "/api/*/users/*", "foo*bar*", "rm -rf ./*",
            // Expressions and code
            "^\\s*(\\w+)\\s*=\\s*(.*)$", ".*foo.*", "a.*b.*c", "[a-z]*[0-9]*", "\\d+\\.\\d*", "\\[.*\\]", "(?:a|b)*?",
            "[^\\]]+",
            "SELECT * FROM a; SELECT count(*) FROM b", "SELECT a.*, b.* FROM a, b", "f(*args, **kwargs)",
            "count(*) + sum(*)",
            "int *p, *q;", "char **argv", "/* comment */", "/*comment*/", "/** doc */", "a && b || !c", "x[i](y",
            "arr[0][1]",
            "#include <stdio.h>", "<b>bold</b>", "`unclosed", "a ` b",
            // Names
            "a_b_c", "snake_case_name", "__init__.py", "__init__ and __main__", "_private", "MAX_*_SIZE",
            "fill _ in _ here",
            // Versions and prose
            ">=1.2 <2.0 || ^3.0", "~> 1.2", "~1.2.3", "1.x || >=2.5.0", "*** NOTE ***", "** note **", "Total: 1. one",
            "see 1. and 2.", "#hashtag", "-flag", "--verbose -x", "+1", "*required", "a ~~ b ~~ c",
            "😀 *️⃣ 😀", "5 > 3", "A|B", "user@example.com", "\\", "a\\", "...", "–", "-", "#", "1.",
        ] {
            XCTAssertEqual(ADFNode.document(markdown: s), doc(paragraph(text(s))), s)
            XCTAssertEqual(edited(places(s)), places(s), s)
        }
        // These start a list, a quote or a rule when typed. From Jira they are text, and stay text.
        for s in [
            "- a", "* required fields*", "+ a", "1. a", "2026. A year", "3) a", "# a", "###### a", "> a", "---", "***",
            "```", "```swift",
            "- [ ] a", "[ ] a", "[x] a", "| a | b |", "\\# a", "\\\\- a", "1\\. a", "\\*a\\*", "*a*", "**a**",
            "***a***", "_a_", "~~a~~", "`a`", "``a``",
            "`a` b `c`", "[a](b)", "[a](<b c>)", "**a** and *b* and `c`", "*a _b* c_", "*a*b*", "a<br>b", "\\<br>",
            "a\\\\",
        ] { XCTAssertEqual(edited(places(s)), places(s), s) }
    }

    /// `s` as Jira stores it in every place a text can stand, alone and beside marks.
    private func places(_ s: String) -> ADFNode {
        let plain = paragraph(text(s))
        let br = ADFNode(type: "hardBreak")
        func list(_ type: String, _ content: ADFNode...) -> ADFNode {
            ADFNode(type: type, content: [ADFNode(type: "listItem", content: content)])
        }
        return doc(
            plain, ADFNode(type: "heading", attrs: ["level": .number(2)], content: [text(s)]),
            list("bulletList", plain, plain),
            list("orderedList", plain), ADFNode(type: "blockquote", content: [plain, plain]),
            paragraph(text("a"), br, text(s), br, text(s)),
            paragraph(text(s, "strong"), text(" and "), text(s, "em"), text(" and "), text(s, "strike")),
            paragraph(text("x"), text(s, "em"), text("y"), text(s, "em", "strong"), text("z")),
            paragraph(text(s + " "), text("b", "strong"), text(" " + s)), paragraph(text(s), text("b", "em"), text(s)),
            paragraph(text(s, "code"), text(" "), text(s, href: "https://x.y/z")),
            ADFNode(
                type: "table", attrs: ["isNumberColumnEnabled": .bool(false), "layout": .string("default")],
                content: ["tableHeader", "tableCell"].map { type in
                    ADFNode(
                        type: "tableRow",
                        content: [
                            [plain], [paragraph(text(s), br, text(s))], [paragraph(text(s, "code"))], [plain, plain],
                        ].map {
                            ADFNode(type: type, content: $0)
                        })
                }))
    }

    /// A list item kept its first line only: the next ones left the list and split it (CON-482).
    func testListItemsKeepAllTheirText() {
        func item(_ content: ADFNode...) -> ADFNode { ADFNode(type: "listItem", content: content) }
        func list(_ type: String = "bulletList", _ items: ADFNode...) -> ADFNode { ADFNode(type: type, content: items) }
        let br = ADFNode(type: "hardBreak")
        let (a, b, c) = (paragraph(text("a")), paragraph(text("b")), paragraph(text("c")))
        for type in ["bulletList", "orderedList"] {
            for d in [
                doc(list(type, item(paragraph(text("a"), br, text("b"))), item(c))),
                doc(list(type, item(a, b), item(c))),
                doc(list(type, item(a, b, list("bulletList", item(paragraph(text("x"), br, text("y"))))), item(c))),
                doc(list(type, item(a, list("bulletList", item(b)), list("orderedList", item(b))), item(c))),
                doc(list(type, item(a, list("bulletList", item(b)), list("bulletList", item(b))), item(c)), b),
            ] { XCTAssertEqual(edited(d), d) }
            // A break left at the end of an item, and leading spaces after a list, change neither.
            XCTAssertEqual(
                edited(doc(list(type, item(paragraph(text("a"), br)), item(c)))), doc(list(type, item(a), item(c))))
            XCTAssertEqual(edited(doc(list(type, item(a)), paragraph(text("  b")))), doc(list(type, item(a)), b))
        }
        let tasks = edited(
            doc(
                ADFNode(
                    type: "taskList",
                    content: ["a", "c"].map { s in
                        ADFNode(
                            type: "taskItem", attrs: ["state": .string("TODO")],
                            content: s == "a" ? [text("a"), br, br, text("b")] : [text(s)])
                    })))
        XCTAssertEqual(tasks.content?.count, 1)
        XCTAssertEqual(
            tasks.content?.first?.content?.map(\.content), [[text("a"), br, br, text("b")], [text("c")]])
        // Typed: text without an indent still ends the list, and so do the blocks Jira allows in no item. Code stays in.
        for (md, types) in [
            ("- a\nb\n- c", ["bulletList", "paragraph", "bulletList"]), ("- a\n\n b", ["bulletList", "paragraph"]),
            ("- a\n  > b", ["bulletList", "blockquote"]), ("- a\n  # b", ["bulletList", "heading"]),
            ("- a\n\n- c", ["bulletList", "bulletList"]), ("- a\n  ```\n  b\n  ```", ["bulletList"]),
            ("- a\n  | b |\n  | --- |", ["bulletList", "table"]),
        ] { XCTAssertEqual(ADFNode.document(markdown: md).content?.map(\.type), types, md) }
    }

    /// Code in an item, text after its list, mixed kinds three levels deep, tasks under tasks, quotes and cells of
    /// several blocks: each was flattened, split or moved by an edit (CON-482).
    func testNestedBlocksSurviveAnEdit() {
        func node(_ type: String, _ content: ADFNode...) -> ADFNode { ADFNode(type: type, content: content) }
        func code(_ s: String, _ language: String? = nil) -> ADFNode {
            ADFNode(
                type: "codeBlock", attrs: language.map { ["language": .string($0)] },
                content: s.isEmpty ? [] : [text(s)])
        }
        func item(_ content: ADFNode...) -> ADFNode { ADFNode(type: "listItem", content: content) }
        let br = ADFNode(type: "hardBreak")
        let (a, b, c) = (paragraph(text("a")), paragraph(text("b")), paragraph(text("c")))
        let deep = node(
            "bulletList",
            item(
                a, node("orderedList", item(b, node("bulletList", item(c), item(c)), b), item(b)),
                node("bulletList", item(c))),
            item(a))
        let broken = paragraph(text("a"), br, br, text("b"), br, text("- c"))
        for d in [
            doc(deep), doc(deep, deep), doc(node("blockquote", a, b, deep, code("x\n\n  y"))),
            doc(
                node(
                    "bulletList", item(a, code("  x\n\n\ty", "swift"), b), item(code("z")),
                    item(a, code("x"), code("y")))),
            doc(node("orderedList", item(a, node("bulletList", item(b)), c, code("x"), c), item(a))),
            doc(node("bulletList", item(broken), item(broken, broken), item(paragraph()), item(a))),
            doc(broken, broken),
            doc(code("```\nx\n```"), code("a ```` b"), code(""), a),
            doc(
                ADFNode(type: "heading", attrs: ["level": .number(1)], content: [text("a")]), node("blockquote", a),
                node("blockquote", b), code("x"), ADFNode(type: "rule"), a, node("bulletList", item(a)),
                node("orderedList", item(b)), ADFNode(type: "heading", attrs: ["level": .number(3)], content: [])),
        ] { XCTAssertEqual(edited(d), d) }
        let cells = [[a, b], [deep], [broken, node("bulletList", item(a))], [code("a|b\n<br>")], [paragraph()]]
        let table = doc(
            ADFNode(
                type: "table", attrs: ["isNumberColumnEnabled": .bool(false), "layout": .string("default")],
                content: ["tableHeader", "tableCell"].map { type in
                    ADFNode(type: "tableRow", content: cells.map { ADFNode(type: type, content: $0) })
                }))
        XCTAssertEqual(edited(table), table)
        // A task under a task is its list's own list, as Jira stores it.
        let tasks = ADFNode.document(markdown: "- [ ] a\n  - [x] b\n    - [ ] c\n- [ ] d\n  - e")
        XCTAssertEqual(tasks.content?.map(\.type), ["taskList", "bulletList"])
        XCTAssertEqual(tasks.content?[0].content?.map(\.type), ["taskItem", "taskList", "taskItem"])
        XCTAssertEqual(tasks.content?[0].content?[1].content?.map(\.type), ["taskItem", "taskList"])
        var m: [String: String] = [:]
        XCTAssertEqual(tasks.markdown(mentions: &m), "- [ ] a\n  - [x] b\n    - [ ] c\n- [ ] d\n\n- e")
        // Typed without blank lines, each block is its own.
        for (md, types) in [
            (
                "# a\nb\n# c\n> d\n```\ne\n```\nf",
                ["heading", "paragraph", "heading", "blockquote", "codeBlock", "paragraph"]
            ),
            ("> a\nb\n- c\n---\nd", ["blockquote", "paragraph", "bulletList", "rule", "paragraph"]),
            ("```a``` b", ["paragraph"]), ("  - a\n- b\n\t- c", ["bulletList"]),
        ] { XCTAssertEqual(ADFNode.document(markdown: md).content?.map(\.type), types, md) }
    }

    /// Labels with brackets, addresses with brackets and spaces, pipes in a cell's code (CON-482).
    func testLinksAndCellsKeepTheirSigns() {
        for label in ["a]b", "a[b", "[a]", "a[0]", "]a[", "\\[a\\]", "a\\", "**", "`", "*a*", "https://a.b/c"] {
            for href in [
                "https://x.y/z", "https://x.y/a b", "https://x.y/(", "https://x.y/)(", "<x>", "C:\\a\\", "#a", "a*b*c",
            ] {
                for d in [
                    doc(paragraph(text(label, href: href))),
                    doc(paragraph(text("[a] "), text(label, "strong", href: href), text("(b)"))),
                    doc(
                        paragraph(
                            text(label, href: href), text("x", "code", href: href), text(label, href: "https://a.b"))),
                ] { XCTAssertEqual(edited(d), d, "\(label) \(href)") }
            }
        }
        for (md, cells) in [
            ("| `a\\|b` | c |", ["a|b", "c"]), ("| `a|b` | c |", ["a|b", "c"]), ("| ` | ` |", ["`", "`"]),
            ("| a<br>b | \\<br> |", ["a\nb", "<br>"]),
        ] {
            let table = ADFNode.document(markdown: "| 1 | 2 |\n| --- | --- |\n" + md)
            XCTAssertEqual(table.content?.first?.content?.last?.content?.map(\.plainText), cells, md)
        }
        for code in ["a|b", "a`b", "`a`", " a ", "  ", "a``b`", "\\", "**a**"] {
            let d = doc(paragraph(text("x "), text(code, "code"), text(" y")))
            XCTAssertEqual(edited(d), d, code)
        }
    }

    /// Each command on a selection («…»), and what it leaves selected (CON-482).
    func testFormattingCommandsWrapTheWordsAlone() {
        func press(_ mark: String, _ typed: String) -> String? {
            let parts = typed.split(separator: /[«»]/, omittingEmptySubsequences: false).map(String.init)
            let text = parts.joined()
            let from = text.index(text.startIndex, offsetBy: parts[0].count)
            let to = text.index(from, offsetBy: parts.count == 3 ? parts[1].count : 0)
            guard let edit = ADFNode.formatting(text, from..<to, mark) else { return nil }
            var new = Array(edit.new)
            new.insert("»", at: edit.selected.upperBound)
            new.insert("«", at: edit.selected.lowerBound)
            return text.replacingCharacters(in: edit.range, with: String(new))
        }
        for (mark, typed, left) in [
            ("strong", "a «word » b", "a **«word»**  b"), ("em", " « two words\n»next", "  *«two words»*\nnext"),
            ("strike", "«a»", "~~«a»~~"), ("code", "«a b» c", "`«a b»` c"), ("code", "«a`b»", "``«a`b»``"),
            ("link", "see « this »", "see  [«this»](https://) "),
            // Again takes it back, with the signs in the selection or around it.
            ("strong", "a **«word»** b", "a «word» b"), ("strong", "a «**word**» b", "a «word» b"),
            ("em", "***«a»***", "**«a»**"), ("strong", "***«a»***", "*«a»*"), ("em", "**«a»**", "***«a»***"),
            ("em", "_«a»_", "«a»"), ("code", "`«a»`", "«a»"), ("link", "[«a»](https://x.y)", "«a»"),
            ("strong", "**one «two» three**", "**one** «two» **three**"), ("strong", "**«one» two**", "«one» **two**"),
            // Part of the text has it already: then all of it does.
            ("strong", "«a **b** c»", "**«a b c»**"), ("strong", "a **b «c** d»", "a **«b c d»**"),
            ("strong", "«a *b» c* d", "**«a *b c*»** d"), ("strong", "«a `b» c` d", "**«a `b c`»** d"),
            // Lines, items, quotes and cells each get their own.
            ("strong", "«a\n\nb »c", "**«a**\n\n**b»** c"), ("strong", "**«a**\n\n**b»** c", "«a\n\nb» c"),
            ("em", "«- a\n  1. b\n- [ ] c»", "- *«a*\n  1. *b*\n- [ ] *c»*"),
            ("strong", "«# a\n> - b»", "# **«a**\n> - **b»**"),
            (
                "strong", "«| a | b\\|c |\n| --- | --- |\n| d |  |»",
                "| **«a** | **b\\|c** |\n| --- | --- |\n| **d»** |  |"
            ),
            ("strong", "«a\n```\nb\n```\nc»", "**«a**\n```\nb\n```\n**c»**"),
            ("strong", "**«a**\nb»", "**«a**\n**b»**"),
            // Inside a word a sign alone is text.
            ("em", "a«b»c", "a\u{2060}*«b»*\u{2060}c"), ("strong", "«W»eb", "**«W»**eb"),
            // Nothing selected.
            ("strong", "a «»", "a **«»**"), ("strong", "a **«»**", "a «»"), ("em", "**«»**", "***«»***"),
            ("em", "*«»*", "«»"),
            ("strong", "**a«»** b", "**a**«» b"), ("link", "«»", "[«»](https://)"), ("code", "- «»", "- `«»`"),
        ] { XCTAssertEqual(press(mark, typed), left, "\(mark) \(typed)") }
        for (mark, typed) in [
            ("strong", "a« »b"), ("em", "«\n\n»"), ("strong", "```\n«a»\n```"), ("strong", "```\n«»\n```"),
            ("strong", "«---»"),
            ("strong", "`«a»`"), ("strong", "**a «»b**"),
        ] { XCTAssertNil(press(mark, typed), "\(mark) \(typed)") }
    }

    /// Bold italics came back as bold "*x" and an asterisk, a bold link as its Markdown (CON-482).
    func testStackedMarksSurviveAnEdit() {
        for href in [nil, "https://x.y/z"] {
            for marks in [
                ["em", "strong"], ["em", "strike"], ["strong", "strike"], ["em", "strong", "strike"], ["strong"],
                ["em"],
            ] {
                var node = text("x", href: href)
                node.marks = (node.marks ?? []) + marks.map { ADFMark(type: $0, attrs: nil) }
                var docs = [doc(paragraph(node)), doc(paragraph(text("a "), node, text(" b")))]
                // Beside text of the same one mark it would be one text.
                if href != nil || marks.count > 1 {
                    docs.append(doc(paragraph(text("a", "strong"), node, text("b", "em"))))
                }
                for d in docs { XCTAssertEqual(edited(d), d) }
            }
        }
        let code = doc(paragraph(text("x", "code", href: "https://x.y/z")))
        XCTAssertEqual(edited(code), code)
        let address = doc(paragraph(text("https://x.y/z", "strong", href: "https://x.y/z")))
        XCTAssertEqual(edited(address), address)
        var m: [String: String] = [:]
        XCTAssertEqual(address.markdown(mentions: &m), "**https://x.y/z**")
        // Jira refuses bold code: typed, it is code.
        XCTAssertEqual(ADFNode.document(markdown: "**`x`**"), doc(paragraph(text("x", "code"))))
    }

    /// The dot that ends a sentence went into the link, and a bracket cut the link short (CON-482).
    func testAddressesKeepTheirBracketsAndLeaveTheSentencesDot() {
        func link(_ s: String, _ href: String? = nil) -> ADFNode { text(s, href: href ?? s) }
        let wiki = "https://en.wikipedia.org/wiki/A_(b)"
        for (md, inline) in [
            ("See https://a.b/c.", [text("See "), link("https://a.b/c"), text(".")]),
            ("https://a.b/c, then", [link("https://a.b/c"), text(", then")]),
            ("(https://a.b/c).", [text("("), link("https://a.b/c"), text(").")]),
            ("\"https://a.b/c?d=1\"", [text("\""), link("https://a.b/c?d=1"), text("\"")]),
            (wiki, [link(wiki)]), ("(\(wiki))", [text("("), link(wiki), text(")")]),
            ("[w](\(wiki))", [link("w", wiki)]),
            ("https://a.b/?c[]=1", [link("https://a.b/?c[]=1")]),
            ("[w](https://a.b/(c)", [link("w", "https://a.b/(c")]),
            ("https://...", [text("https://...")]),
        ] { XCTAssertEqual(ADFNode.document(markdown: md).content?.first?.content, inline, md) }
        for d in [
            doc(paragraph(link("w", wiki), text(")"))), doc(paragraph(link("w", "https://a.b/)c"))),
            doc(paragraph(link(wiki), text(" x"))), doc(paragraph(link("https://a.b/c"), text("x"))),
            doc(paragraph(link("https://a.b/c"), text("x", "strong"))), doc(paragraph(link("ftp://a.b"))),
        ] { XCTAssertEqual(edited(d), d) }
        // An address that would lose its end to the sentence goes in brackets.
        for (s, md) in [
            ("https://a.b/c", "https://a.b/c"), ("https://a.b/c.", "[https://a.b/c.](https://a.b/c.)"),
            ("https://a.b/c)", "[https://a.b/c)](<https://a.b/c)>)"),
        ] {
            var m: [String: String] = [:]
            XCTAssertEqual(doc(paragraph(link(s))).markdown(mentions: &m), md)
            XCTAssertEqual(edited(doc(paragraph(link(s)))), doc(paragraph(link(s))))
        }
    }

    /// A pipe in a cell split it in two (CON-482).
    func testAPipeInATableCellStaysThere() {
        let md = "| a\\|b | C:\\\\|D |\n| --- | --- |\n| \\| | c\\| |"
        let table = ADFNode.document(markdown: md)
        XCTAssertEqual(
            table.content?.first?.content?.map { $0.content?.map(\.plainText) }, [["a|b", "C:\\|D"], ["|", "c|"]])
        var m: [String: String] = [:]
        XCTAssertEqual(table.markdown(mentions: &m), md)
    }

    /// An empty code block came back holding an empty text, which ADF has no such thing as (CON-482).
    func testAnEmptyCodeBlockHoldsNoText() {
        let empty = doc(ADFNode(type: "codeBlock", content: []))
        XCTAssertEqual(edited(empty), empty)
        XCTAssertEqual(ADFNode.document(markdown: "```\n\n\n```").plainText, "\n")
    }

    func testJiraErrorsReadAsPlainSentences() {
        let body = Data(
            #"{"errorMessages":[],"errors":{"parentId":"Parent issue cannot be found.","parent":"Parent issue cannot be found.","summary":"Summary can't exceed 255 characters."}}"#
                .utf8)
        XCTAssertEqual(
            JiraError(status: 400, data: body).messages,
            ["Parent issue cannot be found.", "Summary can't exceed 255 characters."],
            "no field keys, and one text for a parent Jira reports under two keys")
    }
}

final class FilterAndDurationTests: XCTestCase {
    /// A project row and a filter saved from it with another status and order each light up their own row; a
    /// built-in entry keeps its name with its chips or order changed (CON-296).
    @MainActor func testASavedFilterMatchesOnlyAsSaved() {
        let id = UUID()
        var project = ListFilters()
        (project.account, project.project) = (id, "QA")
        var saved = project
        saved.status = .inProgress
        saved.sort = .init(field: .created, descending: false)
        let assigned = Smart.assigned.filters(account: id)
        let all = [
            Preset(id: "a", name: "Assigned", symbol: "", filters: assigned),
            Preset(id: "s", name: "In progress", symbol: "", filters: saved, custom: true),
        ]
        XCTAssertNil(Session.preset(matching: project, in: all), "the project row's own list")
        XCTAssertEqual(Session.preset(matching: saved, in: all)?.id, "s")
        var typed = saved
        typed.text = "login"
        XCTAssertEqual(Session.preset(matching: typed, in: all)?.id, "s", "a search typed on it")
        var resorted = assigned
        resorted.status = .done
        resorted.sort = .init(field: .key, descending: true)
        XCTAssertEqual(Session.preset(matching: resorted, in: all)?.id, "a")
    }

    /// Return pressed Save with the name as it was when the button was first enabled: a new filter was called by its
    /// first letter, and a renamed one kept its name (CON-506).
    @MainActor func testReturnSavesTheFilterNameAsTyped() async throws {
        let suite = "FilterEditor.\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let session = Session(accounts: [], defaults: UserDefaults(suiteName: suite)!)
        for typed in ["Quarterly", "Renamed"] {
            let editing = session.presets(account: nil).first(where: \.custom)
            let window = NSWindow(
                contentViewController: NSHostingController(
                    rootView: FilterEditor(filters: ListFilters(), editing: editing).environment(session)))
            window.isReleasedWhenClosed = false
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            await waitFor("The name takes the keyboard") { window.firstResponder is NSTextView }
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.selectAll(nil)
            for letter in typed {
                editor.insertText(String(letter), replacementRange: editor.selectedRange())
                try await Task.sleep(for: .milliseconds(20))
            }
            editor.selectAll(nil)
            editor.insertText("", replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(press("\r", 36, [], in: window), "a filter needs a name")
            editor.insertText(typed, replacementRange: editor.selectedRange())
            await waitFor("Return saves") { press("\r", 36, [], in: window) }
            XCTAssertEqual(session.customPresets.map(\.name), [typed])
        }
    }

    func testChipsExtendTheQuery() {
        var f = Smart.recent.filters(account: nil)
        f.status = .inProgress
        f.assignee = .me
        f.type = "Bug"
        XCTAssertEqual(
            f.jql,
            "issuekey IN issueHistory() AND statusCategory = \"In Progress\" AND assignee = currentUser() AND issuetype = \"Bug\" ORDER BY lastViewed DESC"
        )
        f.text = "status = Done"
        XCTAssertEqual(f.jql, "status = Done", "raw JQL ignores chips")
        f = Smart.assigned.filters(account: nil)
        f.status = .notDone
        XCTAssertEqual(f.jql, "statusCategory != Done AND assignee = currentUser() ORDER BY updated DESC")
        XCTAssertEqual(ListFilters.Status(rawValue: "Open"), .notDone, "lists saved while the chip said Open")
        f.status = .any
        XCTAssertEqual(
            f.jql, "assignee = currentUser() ORDER BY updated DESC", "Done is a filter, not baked into the list")
        var everything = ListFilters()
        everything.status = .any
        everything.sort.descending = false
        XCTAssertEqual(everything.jql, "ORDER BY updated ASC", "no chips at all is the whole site")
        XCTAssertFalse(everything.isBounded, "Jira refuses that, so the list must not ask")
        everything.text = "es-1"
        XCTAssertTrue(everything.isBounded)
        everything.text = ""
        everything.project = "ES"
        XCTAssertTrue(everything.isBounded)
    }

    /// Today, This week and This month start at midnight on this Mac, as the rows' "Today" does, whatever time zone the
    /// Jira profile is in (CON-506).
    @MainActor func testUpdatedStartsAtTheMacsMidnight() throws {
        for (updated, unit) in [
            (ListFilters.Updated.today, Calendar.Component.day), (.week, .weekOfYear), (.month, .month),
        ] {
            var f = ListFilters(status: .any)
            f.updated = updated
            let found = try XCTUnwrap(f.jql.firstMatch(of: /^updated >= (\d+) ORDER BY updated DESC$/), f.jql)
            let start = Date(timeIntervalSince1970: try XCTUnwrap(Double(found.1)) / 1000)
            XCTAssertEqual(start, Calendar.current.startOfDay(for: start))
            XCTAssertTrue(Calendar.current.isDate(start, equalTo: .now, toGranularity: unit))
            XCTAssertFalse(
                Calendar.current.isDate(start.addingTimeInterval(-1), equalTo: .now, toGranularity: unit),
                "the first moment of it")
            if updated == .today { XCTAssertEqual(relativeDay(start), "Today") }
        }
    }

    func testBoardURL() {
        let c = JiraClient(account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t"))
        XCTAssertEqual(c.boardURL(project: "ES").absoluteString, "https://x.atlassian.net/projects/ES")
        XCTAssertEqual(
            c.boardURL(project: "ES", board: 7).absoluteString,
            "https://x.atlassian.net/secure/RapidBoard.jspa?rapidView=7")
    }

    func testDurationParsing() {
        XCTAssertEqual(LogWorkView.parseDuration("1h 30m"), 5400)
        XCTAssertEqual(LogWorkView.parseDuration("2d"), 16 * 3600)
        XCTAssertEqual(LogWorkView.parseDuration("1w"), 40 * 3600)
        XCTAssertEqual(LogWorkView.parseDuration("45"), 45 * 60)
        XCTAssertNil(LogWorkView.parseDuration("soon"))
        XCTAssertNil(LogWorkView.parseDuration("1h x"))
        // `Double` reads these, and `Int` of them trapped: the app quit as "inf" was typed.
        for text in [
            "inf", "-inf", "infinity", "nan", "1e400", "99999999999999999999", "99999999999999999999w", "0.001",
        ] {
            XCTAssertNil(LogWorkView.parseDuration(text), text)
        }
    }

    func testDurationFormat() {
        XCTAssertEqual(LogWorkView.format(15 * 3600), "1d 7h")
        XCTAssertEqual(LogWorkView.format(5400), "1h 30m")
        XCTAssertEqual(LogWorkView.format(40 * 3600), "1w")
        XCTAssertEqual(LogWorkView.format(0), "0m")
    }

    func testStatusSortReadsLikeABoard() throws {
        let sort = ListFilters.Sort(field: .status, descending: false)
        func issue(_ key: String, _ category: String, _ name: String) throws -> Issue {
            let json = """
                {"id":"1","key":"\(key)","fields":{"summary":"s","status":{"id":"1","name":"\(name)","statusCategory":{"key":"\(category)","name":"c"}},"issuetype":{"id":"1","name":"Task"}}}
                """
            return try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
        }
        let done = try issue("A-1", "done", "Done")
        let todo = try issue("A-2", "new", "To Do")
        let doing = try issue("A-3", "indeterminate", "In Progress")
        XCTAssertEqual([done, doing, todo].sorted(by: sort.areInOrder).map(\.key), ["A-2", "A-3", "A-1"])
        // Children: yet to do first by default, and ties keep Jira's order rather than going by key ("A-10" < "A-9").
        let (open10, open9) = (try issue("A-10", "new", "Open"), try issue("A-9", "new", "Open"))
        XCTAssertEqual(
            ChildSorts.standard.ordered([done, open10, doing, open9], by: ChildSorts.standard.compare).map(\.key),
            ["A-10", "A-9", "A-3", "A-1"])
    }

    @MainActor func testLinkPickerOffersBothDirectionsUnlessIdentical() {
        let blocks = LinkType(id: "1", name: "Blocks", inward: "is blocked by", outward: "blocks")
        let relates = LinkType(id: "2", name: "Relates", inward: "relates to", outward: "relates to")
        let picker = LinkIssueView(key: "A-1", types: [blocks, relates]) { _, _, _ in }
        XCTAssertEqual(picker.relations.map(\.label), ["blocks", "is blocked by", "relates to"])
    }

    /// I takes someone else's issue, or nobody's, and gives up my own; an unknown me is never the assignee.
    func testITogglesBetweenAssigningMeAndUnassigning() {
        XCTAssertEqual(Shortcuts.hint(for: .assignToMe), "I")
        XCTAssertTrue(IssueActions.isMine(assignee: "me", me: "me"))
        XCTAssertFalse(IssueActions.isMine(assignee: "you", me: "me"))
        XCTAssertFalse(IssueActions.isMine(assignee: nil, me: "me"))
        XCTAssertFalse(IssueActions.isMine(assignee: nil, me: nil))
    }

    /// A user as a site sends them; Server sends no account type.
    private func user(
        _ id: String, _ name: String, email: String? = nil, type: String? = "atlassian", active: Bool = true
    ) throws -> JiraUser {
        var json: [String: Any] = ["accountId": id, "displayName": name, "active": active]
        json["emailAddress"] = email
        json["accountType"] = type
        return try JSONDecoder().decode(JiraUser.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// The site's people are its active humans, by name: apps, service desk customers and the deactivated are no
    /// one to filter by. Every active Server user is a person.
    func testTheSitesPeopleAreItsActiveHumansByName() throws {
        let users = [
            try user("1", "zoe"), try user("2", "Automation", type: "app"), try user("3", "Customer", type: "customer"),
            try user("4", "Gone", active: false), try user("5", "Émile"), try user("jdoe", "ada", type: nil),
        ]
        XCTAssertEqual(JiraClient.people(users).map(\.displayName), ["ada", "Émile", "zoe"])
    }

    /// People cached before the account type was kept still load, and the type and fetch date survive the disk.
    func testCachedPeopleLoadAcrossTheAccountTypeChange() throws {
        let old = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"1","displayName":"Ada","active":true}"#.utf8))
        XCTAssertNil(old.accountType)
        let people = AccountState.People(
            fetched: Date(timeIntervalSince1970: 1_790_000_000), users: [old, try user("2", "Bot", type: "app")])
        let back = try JSONDecoder().decode(AccountState.People.self, from: JSONEncoder().encode(people))
        XCTAssertEqual(back.users, people.users)
        XCTAssertEqual(back.users.last?.accountType, "app")
        XCTAssertEqual(back.fetched, people.fetched)
    }

    /// Up to 500 people the Assignee chip names them all; past that only Choose person…, which searches them. The
    /// chosen person is listed either way, once, even when no longer among the people.
    @MainActor func testTheAssigneeMenuNamesUpTo500PeopleThenOffersThePicker() throws {
        let people = try (1...501).map { try user("\($0)", "Person \($0)") }
        let five = ListFilters.Person(id: "5", name: "Person 5")
        let all = IssueListView.assigneeMenu(Array(people.prefix(500)), chosen: five)
        XCTAssertEqual(all.listed.count, 500)
        XCTAssertFalse(all.picker)
        XCTAssertEqual(all.listed.filter { $0.id == "5" }.count, 1)
        let gone = ListFilters.Person(id: "ada", name: "Ada")
        XCTAssertEqual(
            IssueListView.assigneeMenu(Array(people.prefix(2)), chosen: gone).listed.map(\.id), ["ada", "1", "2"])
        let many = IssueListView.assigneeMenu(people, chosen: nil)
        XCTAssertEqual(many.listed, [])
        XCTAssertTrue(many.picker)
        XCTAssertEqual(IssueListView.assigneeMenu(people, chosen: five).listed, [five])
        let none = IssueListView.assigneeMenu([], chosen: nil)
        XCTAssertTrue(none.listed.isEmpty && !none.picker, "a list of several accounts keeps the built-ins alone")
    }

    /// Choose person… searches the cached people as you type: any part of a name or email, whatever the case or
    /// accents, in the list's order, never more than 200 rows.
    @MainActor func testThePickerSearchesTheCachedPeopleLocally() throws {
        let people = [try user("1", "Zoë Adams", email: "zoe@x.com"), try user("2", "Bob", email: "robert@x.com")]
        XCTAssertEqual(PeoplePicker.matching(people, "").map(\.id), ["1", "2"])
        XCTAssertEqual(PeoplePicker.matching(people, "zoe").map(\.id), ["1"])
        XCTAssertEqual(PeoplePicker.matching(people, "ADA").map(\.id), ["1"])
        XCTAssertEqual(PeoplePicker.matching(people, "robert").map(\.id), ["2"])
        XCTAssertEqual(PeoplePicker.matching(people, " bob ").map(\.id), ["2"])
        XCTAssertEqual(PeoplePicker.matching(people, "nobody"), [])
        let crowd = try (1...300).map { try user("\($0)", "Person \($0)") }
        XCTAssertEqual(PeoplePicker.matching(crowd, "").count, 200)
        XCTAssertEqual(PeoplePicker.matching(crowd, "Person 299").map(\.id), ["299"])
    }

    func testIssueKeyFromLinks() {
        XCTAssertEqual(Session.issueKey(in: URL(string: "https://x.atlassian.net/browse/es-12")!), "ES-12")
        XCTAssertEqual(
            Session.issueKey(
                in: URL(string: "https://x.atlassian.net/jira/software/projects/ES/boards/62?selectedIssue=ES-9")!),
            "ES-9")
        XCTAssertEqual(
            Session.issueKey(in: URL(string: "https://x.atlassian.net/jira/software/c/projects/ES/issues/ES-7?jql=")!),
            "ES-7")
        XCTAssertNil(Session.issueKey(in: URL(string: "https://x.atlassian.net/browse/ES")!))
        XCTAssertNil(Session.issueKey(in: URL(string: "https://x.atlassian.net/")!))
        // A link with no key opens nothing: "conductor://issue/" gave "/" (CON-343).
        XCTAssertFalse(Session.isKey(URL(string: "conductor://issue/")!.lastPathComponent.uppercased()))
        XCTAssertFalse(Session.isKey(""))
        XCTAssertTrue(Session.isKey(URL(string: "conductor://issue/qa-14")!.lastPathComponent.uppercased()))
        // Pasted into a search field (the list's, Link Issue's, Parent's).
        let link = Session.issueLink(" https://x.atlassian.net/browse/NOC-262726\n")
        XCTAssertEqual(link?.key, "NOC-262726")
        XCTAssertEqual(link?.host, "x.atlassian.net")
        XCTAssertNil(Session.issueLink("NOC-262726"))
        XCTAssertNil(Session.issueLink("https://x.atlassian.net/browse/NOC"))
        XCTAssertNil(Session.issueLink("ftp://x.atlassian.net/browse/NOC-1"))
    }

    func testAServersOwnLinksAreFetchedWhereItIsSignedIn() {
        // Icons and avatars carry the base URL; they go to the address signed in through, under its path (CON-344).
        let (base, site) = (
            URL(string: "https://jira.tailnet.example/jira")!, URL(string: "http://127.0.0.1:8080/jira/")!
        )
        XCTAssertEqual(
            Session.moved(
                URL(string: "https://jira.tailnet.example/jira/secure/viewavatar?size=xsmall&avatarId=10318")!,
                from: base, to: site
            ).absoluteString, "http://127.0.0.1:8080/jira/secure/viewavatar?size=xsmall&avatarId=10318")
        let other = URL(string: "https://secure.gravatar.com/avatar/abc?d=mm")!
        XCTAssertEqual(Session.moved(other, from: base, to: site), other)
        XCTAssertEqual(Session.moved(base.appending(path: "images/a.svg"), from: base, to: base).host(), base.host())
    }
}

final class BoardTests: XCTestCase {
    private func issue(_ key: String, assignee: String?) throws -> Issue {
        let who = assignee.map { #"{"accountId":"\#($0)","displayName":"\#($0.capitalized)"}"# } ?? "null"
        let json = issueJSON(key, id: key, more: #","assignee":\#(who)"#)
        return try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
    }

    func testAssigneeLanesKeepFirstSeenOrderWithUnassignedLast() throws {
        let issues = try [
            issue("A-1", assignee: nil), issue("A-2", assignee: "bo"), issue("A-3", assignee: "al"),
            issue("A-4", assignee: "bo"),
        ]
        let lanes = Swimlanes.assignee.lanes(issues)
        XCTAssertEqual(lanes.map(\.title), ["Bo", "Al", "Unassigned"])
        XCTAssertEqual(lanes[0].issues.map(\.key), ["A-2", "A-4"])
        XCTAssertEqual(Swimlanes.none.lanes(issues).first?.issues.count, 4)
    }

    /// View › Open Board follows the list on screen: the menu's value changes with its project's board (CON-294).
    func testListActionsChangeWithTheirBoard() {
        let id = UUID()
        func actions(_ key: String) -> ListActions {
            ListActions(saveFilter: nil, board: BoardTarget(accountID: id, projectKey: key), sort: nil)
        }
        XCTAssertNotEqual(actions("KAN"), actions("QA"))
        XCTAssertEqual(actions("QA"), actions("QA"))
    }
}

final class LocalizationTests: XCTestCase {
    static let languages = [
        "ar", "de", "es", "fr", "hi", "it", "ja", "ko", "pl", "pt-BR", "ru", "tr", "uk", "zh-Hans", "zh-Hant",
    ]

    private func catalog() throws -> [String: [String: Any]] {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(
            path: "../Conductor/Localizable.xcstrings")
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
    }

    private func text(_ l: [String: Any]?) -> String? { (l?["stringUnit"] as? [String: Any])?["value"] as? String }

    private func plural(_ l: [String: Any]?) -> [String: String] {
        ((l?["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] ?? [:]).compactMapValues(text)
    }

    /// Every string in the catalog is translated into every shipped language, keeping the English placeholders.
    func testCatalogIsCompleteInEveryLanguage() throws {
        let strings = try catalog()
        func placeholders(_ s: String) -> [String] {
            s.matches(of: /%(?:\d+\$)?(lld|@)/).map { String($0.1) }.sorted()
        }
        /// The value, or every plural form of it. A phrase with two counts has the forms of each in its place. Arabic
        /// says one and two with the noun alone ("رابطان", two links), so those forms need not hold the number.
        func forms(_ l: [String: Any]?, _ lang: String) -> [String] {
            func all(_ l: [String: Any]?, _ count: String) -> [String] {
                plural(l).map { category, form in
                    lang == "ar" && ["one", "two"].contains(category) && !form.contains("%") ? form + count : form
                }
            }
            guard var values = text(l).map({ [$0] }) else { return all(l, "%lld") }
            for (name, count) in l?["substitutions"] as? [String: [String: Any]] ?? [:] {
                values = values.flatMap { v in
                    all(count, "%arg").map {
                        v.replacing("%#@\(name)@", with: $0.replacing("%arg", with: "%\(count["argNum"] ?? 1)$lld"))
                    }
                }
            }
            return values
        }
        for (key, entry) in strings where entry["shouldTranslate"] as? Bool != false {
            let localizations = entry["localizations"] as? [String: [String: Any]]
            let english = forms(localizations?["en"], "en").first ?? key
            for lang in Self.languages {
                let values = forms(localizations?[lang], lang)
                XCTAssertFalse(values.isEmpty, "\(lang) has no translation for \"\(key)\"")
                for v in values {
                    XCTAssertEqual(placeholders(v), placeholders(english), "\(lang): \"\(key)\" → \"\(v)\"")
                }
            }
        }
    }

    /// CON-585: one form for every count cannot agree with it: "Copied links: 6", "Copy links (6)".
    func testAWordBesideACountHasEveryPluralForm() throws {
        // No word to agree with: an error code, a limit, "3 of 5", an abbreviation.
        let numberAlone: Set = [
            "%lldd", "%lld of %lld done", "Downloading issues… %lld of %lld", "Jira returned HTTP %lld",
            "Couldn't read the Keychain (error %lld).", "WIP limit %lld", "WIP limit %lld, exceeded",
            "A summary can be 255 characters at most; this one is %lld.",
        ]
        let slavic: Set = ["one", "few", "many", "other"]
        let categories = ["ru": slavic, "uk": slavic, "pl": slavic, "ar": slavic.union(["zero", "two"])]
        for (key, entry) in try catalog()
        where key.contains("%lld") && entry["shouldTranslate"] as? Bool != false
            && !numberAlone.contains(key)
        {
            let localizations = entry["localizations"] as? [String: [String: Any]]
            for (lang, expected) in categories {
                let l = localizations?[lang]
                let counts = (l?["substitutions"] as? [String: [String: Any]]).map { Array($0.values) } ?? [l ?? [:]]
                for count in counts {
                    XCTAssertEqual(Set(plural(count).keys), expected, "\(lang): \"\(key)\"")
                }
            }
        }
    }

    private func say(_ lang: String, _ value: String.LocalizationValue) throws -> String {
        let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"))
        return String(localized: value, bundle: try XCTUnwrap(Bundle(path: path)), locale: Locale(identifier: lang))
    }

    /// CON-585: what the app says for a count, from its own bundle. "#" is the number, "|" parts the plural forms.
    func testCountsAgreeWithTheirWords() throws {
        let phrases: [String: (Int) -> String.LocalizationValue] = [
            "copy": { "Copy \($0) Links" }, "copied": { "Copied \($0) Links" }, "comments": { "\($0) comments" },
            "outbox": { "\($0) items are waiting in the Outbox." }, "days": { "Not updated for \($0) days" },
            "hidden": { "Show \($0) Hidden Sidebar Items" }, "selected": { "\($0) Issues Selected" },
            "more": { "\($0) more issues" }, "plus": { "\($0)+ issues" },
        ]
        let slavic = [[1, 21, 101], [2, 3, 4, 22], [0, 5, 6, 11, 12, 13, 14, 25, 111]]
        let counts = [
            "ru": slavic, "uk": slavic, "pl": [[1], [2, 3, 4, 22], [0, 5, 6, 11, 12, 13, 14, 21, 25, 101, 111]],
            "ar": [[1], [2], [3, 5, 6, 10, 103], [11, 12, 13, 14, 21, 22, 25, 99], [0, 100, 101, 102]],
        ]
        let expected = """
            ru copy|Скопировать # ссылку|Скопировать # ссылки|Скопировать # ссылок
            ru copied|Скопирована # ссылка|Скопировано # ссылки|Скопировано # ссылок
            ru comments|# комментарий|# комментария|# комментариев
            ru outbox|В исходящих ждёт # элемент.|В исходящих ждут # элемента.|В исходящих ждут # элементов.
            ru days|Без обновлений # день|Без обновлений # дня|Без обновлений # дней
            ru selected|Выбрана # задача|Выбрано # задачи|Выбрано # задач
            ru more|Ещё # задача|Ещё # задачи|Ещё # задач
            ru plus|#+ задача|#+ задачи|#+ задач
            uk copy|Скопіювати # посилання|Скопіювати # посилання|Скопіювати # посилань
            uk copied|Скопійовано # посилання|Скопійовано # посилання|Скопійовано # посилань
            uk comments|# коментар|# коментарі|# коментарів
            uk outbox|У вихідних чекає # елемент.|У вихідних чекають # елементи.|У вихідних чекають # елементів.
            uk days|Не оновлювалася # день|Не оновлювалася # дні|Не оновлювалася # днів
            uk selected|Вибрано # задачу|Вибрано # задачі|Вибрано # задач
            uk more|Ще # задача|Ще # задачі|Ще # задач
            uk plus|#+ задача|#+ задачі|#+ задач
            pl copy|Kopiuj # łącze|Kopiuj # łącza|Kopiuj # łączy
            pl copied|Skopiowano # łącze|Skopiowano # łącza|Skopiowano # łączy
            pl comments|# komentarz|# komentarze|# komentarzy
            pl hidden|Pokaż # ukryty element paska bocznego|Pokaż # ukryte elementy paska bocznego|Pokaż # ukrytych elementów paska bocznego
            pl days|Bez aktualizacji od # dnia|Bez aktualizacji od # dni|Bez aktualizacji od # dni
            pl selected|Zaznaczono # zgłoszenie|Zaznaczono # zgłoszenia|Zaznaczono # zgłoszeń
            pl more|Jeszcze # zgłoszenie|Jeszcze # zgłoszenia|Jeszcze # zgłoszeń
            pl plus|#+ zgłoszenie|#+ zgłoszenia|#+ zgłoszeń
            ar copy|نسخ رابط واحد|نسخ رابطين|نسخ # روابط|نسخ # رابطًا|نسخ # رابط
            ar copied|تم نسخ رابط واحد|تم نسخ رابطين|تم نسخ # روابط|تم نسخ # رابطًا|تم نسخ # رابط
            ar comments|تعليق واحد|تعليقان|# تعليقات|# تعليقًا|# تعليق
            ar days|لم تُحدَّث منذ يوم واحد|لم تُحدَّث منذ يومين|لم تُحدَّث منذ # أيام|لم تُحدَّث منذ # يومًا|لم تُحدَّث منذ # يوم
            ar selected|تم تحديد مشكلة واحدة|تم تحديد مشكلتين|تم تحديد # مشكلات|تم تحديد # مشكلة|تم تحديد # مشكلة
            ar more|مشكلة أخرى|مشكلتان أخريان|# مشكلات أخرى|# مشكلة أخرى|# مشكلة أخرى
            en copy|Copy # Link|Copy # Links
            en copied|Copied # Link|Copied # Links
            en selected|# Issue Selected|# Issues Selected
            en more|# more issue|# more issues
            de copy|# Link kopieren|# Links kopieren
            de copied|# Link kopiert|# Links kopiert
            de selected|# Vorgang ausgewählt|# Vorgänge ausgewählt
            de more|# weiterer Vorgang|# weitere Vorgänge
            es copy|Copiar # enlace|Copiar # enlaces
            es copied|# enlace copiado|# enlaces copiados
            es selected|# incidencia seleccionada|# incidencias seleccionadas
            fr copy|Copier # lien|Copier # liens
            fr copied|# lien copié|# liens copiés
            fr selected|# ticket sélectionné|# tickets sélectionnés
            hi copied|# लिंक कॉपी किया गया|# लिंक कॉपी किए गए
            hi hidden|साइडबार का # छिपा आइटम दिखाएँ|साइडबार के # छिपे आइटम दिखाएँ
            it copied|# link copiato|# link copiati
            it more|# altro ticket|Altri # ticket
            pt-BR copy|Copiar # Link|Copiar # Links
            pt-BR copied|# Link Copiado|# Links Copiados
            pt-BR selected|# item selecionado|# itens selecionados
            tr copied|# Bağlantı Kopyalandı|# Bağlantı Kopyalandı
            ja copied|# 件のリンクをコピーしました|# 件のリンクをコピーしました
            ko copied|링크 #개 복사됨|링크 #개 복사됨
            zh-Hans copied|已拷贝 # 个链接|已拷贝 # 个链接
            zh-Hant copied|已拷貝 # 個連結|已拷貝 # 個連結
            """
        for line in expected.split(separator: "\n") {
            let forms = line.split(separator: "|").map(String.init)
            let name = forms[0].split(separator: " ").map(String.init)
            let phrase = try XCTUnwrap(phrases[name[1]])
            for (form, counts) in zip(forms.dropFirst(), counts[name[0]] ?? [[1], [2, 5, 11, 21]]) {
                for n in counts {
                    XCTAssertEqual(try say(name[0], phrase(n)), form.replacing("#", with: "\(n)"), "\(name) \(n)")
                }
            }
        }
    }

    /// CON-585: two counts in one phrase, and each has its own word to agree with.
    func testSubtaskProgressAgreesWithBothCounts() throws {
        let counts = [(1, 1), (1, 5), (2, 2), (5, 11), (22, 101)]
        let expected = """
            en|1 of 1 subtask done|1 of 5 subtasks done|2 of 2 subtasks done|5 of 11 subtasks done|22 of 101 subtasks done
            ru|Выполнена 1 из 1 подзадачи|Выполнена 1 из 5 подзадач|Выполнено 2 из 2 подзадач|Выполнено 5 из 11 подзадач|Выполнено 22 из 101 подзадачи
            uk|Виконано 1 з 1 підзадачі|Виконано 1 з 5 підзадач|Виконано 2 з 2 підзадач|Виконано 5 з 11 підзадач|Виконано 22 з 101 підзадачі
            pl|Ukończono 1 z 1 podzadania|Ukończono 1 z 5 podzadań|Ukończono 2 z 2 podzadań|Ukończono 5 z 11 podzadań|Ukończono 22 z 101 podzadań
            ar|تم إنجاز 1 من أصل مهمة فرعية واحدة|تم إنجاز 1 من أصل 5 مهام فرعية|تم إنجاز 2 من أصل مهمتين فرعيتين|تم إنجاز 5 من أصل 11 مهمة فرعية|تم إنجاز 22 من أصل 101 مهمة فرعية
            de|1 von 1 Unteraufgabe erledigt|1 von 5 Unteraufgaben erledigt|2 von 2 Unteraufgaben erledigt
            es|1 subtarea completada de 1|1 subtarea completada de 5|2 subtareas completadas de 2
            fr|1 sous-tâche terminée sur 1|1 sous-tâche terminée sur 5|2 sous-tâches terminées sur 2
            it|1 sottotask completato su 1|1 sottotask completato su 5|2 sottotask completati su 2
            """
        for line in expected.split(separator: "\n") {
            let phrases = line.split(separator: "|").map(String.init)
            for (phrase, (done, total)) in zip(phrases.dropFirst(), counts) {
                XCTAssertEqual(try say(phrases[0], "\(done) of \(total) subtasks done"), phrase)
            }
        }
        XCTAssertEqual(try say("ru", "\(1) of \(5) done"), "Готова 1 из 5")
        XCTAssertEqual(try say("ru", "\(3) of \(5) done"), "Готово 3 из 5")
        XCTAssertEqual(try say("es", "\(1) of \(5) done"), "1 completada de 5")
    }

    func testAppShipsEveryLanguage() {
        XCTAssertEqual(
            Set(Bundle.main.localizations).intersection(Self.languages + ["en"]), Set(Self.languages + ["en"]))
    }

    /// The sidebar's own names in full at the width it opens with, 220 points, which leaves a name 145. The selected one
    /// is semibold (CON-547).
    func testListNamesFitTheSidebar() throws {
        for lang in Self.languages {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
            for key in ["Assigned to Me", "Reported by Me", "Recently Viewed", "Watching", "All Projects"] {
                let name = bundle.localizedString(forKey: key, value: nil, table: nil)
                let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
                let width = (name as NSString).size(withAttributes: [.font: font]).width
                XCTAssertLessThanOrEqual(width, 145, "\(lang): \(name)")
            }
        }
    }
}

/// Observe the four ways the client sends a request, including the HEAD that names a Cloud file.
private final class CookieProbe: StubProtocol {
    static let requests = Mutex<[URLRequest]>([])
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "cookies.atlassian.net" }
    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        let issue = """
            {"id":"1","key":"QA-1","fields":{"summary":"File","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},
            "issuetype":{"id":"1","name":"Task"},"description":{"type":"doc","version":1,"content":[{"type":"mediaGroup",
            "content":[{"type":"media","attrs":{"type":"file","id":"a1","collection":""}}]}]},
            "attachment":[{"id":"1","filename":"a","size":1,"content":"https://cookies.atlassian.net/file",
            "created":"2026-10-05T09:56:55.551+0300"}]}}
            """
        answer(request.url?.lastPathComponent == "QA-1" ? issue : "[]")
    }
}

/// Keeps what is asked of requests.atlassian.net and of the Jira Server requests.invalid, and gives the answers set, one
/// each: a status and its headers, or no network for nil. After those, all is well and empty.
private final class RequestStub: StubProtocol {
    static let answers = Mutex<[(status: Int, headers: [String: String])?]>([])
    static let requests = Mutex<[(request: URLRequest, body: Data)]>([])
    override class func canInit(with request: URLRequest) -> Bool {
        ["requests.atlassian.net", "requests.invalid"].contains(request.url?.host())
    }
    override func startLoading() {
        let body = sent
        Self.requests.withLock { $0.append((request, body)) }
        let next: (status: Int, headers: [String: String])? = Self.answers.withLock {
            $0.isEmpty ? (200, [:]) : $0.removeFirst()
        }
        guard let next else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let empty =
            switch request.url!.lastPathComponent {
            case "jql": #"{"issues":[],"isLast":true}"#
            case "picker": #"{"sections":[]}"#
            default: "[]"
            }
        answer(empty, status: next.status, headers: next.headers)
    }
}

/// Two files of one name, whose content URLs redirect to their own Media Services ids.
private final class SameNameProbe: StubProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "samename.atlassian.net" }
    override func startLoading() {
        let id = request.url!.lastPathComponent
        answer("", status: 303, headers: ["Location": "https://api.media.atlassian.com/file/\(id)-aa/binary?token=t"])
    }
}

final class JiraRequestTests: XCTestCase {
    private let cloud = JiraClient(
        account: Account(site: URL(string: "https://requests.atlassian.net")!, email: "e", token: "t"))
    private let server = JiraClient(
        account: Account(site: URL(string: "https://requests.invalid")!, email: "", token: "t"))

    override func setUp() {
        RequestStub.answers.withLock { $0 = [] }
        RequestStub.requests.withLock { $0 = [] }
        URLProtocol.registerClass(RequestStub.self)
    }
    override func tearDown() { URLProtocol.unregisterClass(RequestStub.self) }

    /// CON-495: Jira reads a "+" in a query as a space, as every Java server does, so the label "c++" found nothing.
    /// The issue picker is still to get the space: it finds nothing for "C++" itself.
    func testAPlusReachesJiraAsAPlus() async throws {
        let jql = #"labels = "c++" AND text ~ "50%2B & a=b;c é""#
        _ = try await cloud.search(jql: jql)
        _ = try await cloud.users(matching: "a+b@x.com")
        _ = try await cloud.pickIssues(query: "C++ parser")
        let asked = RequestStub.requests.withLock { $0.map { $0.request.url!.query(percentEncoded: true)! } }
        let read = asked.map { query in
            query.split(separator: "&").map { $0.replacing("+", with: " ").removingPercentEncoding! }
        }
        XCTAssertEqual(asked.count, 3)
        XCTAssertTrue(read[0].contains("jql=" + jql), asked[0])
        XCTAssertTrue(read[1].contains("query=a+b@x.com"), asked[1])
        XCTAssertTrue(read[2].contains("query=C   parser"), asked[2])
    }

    /// CON-495: a file turned away by the rate limiter goes out again, whole, once the wait Jira named is over.
    func testAnUploadWaitsOutTheRateLimiterAsOtherWritesDo() async throws {
        RequestStub.answers.withLock { $0 = [(429, ["Retry-After": "0"])] }
        _ = try await cloud.uploadAttachment("QA-1", data: Data("hello".utf8), filename: #"a "b".txt"#)
        let sent = RequestStub.requests.withLock { $0 }
        XCTAssertEqual(sent.count, 2)
        for (request, body) in sent {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path(), "/rest/api/3/issue/QA-1/attachments")
            XCTAssertNil(request.url?.query())
            XCTAssertEqual(request.timeoutInterval, 60)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Atlassian-Token"), "no-check")
            let type = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
            let boundary = try XCTUnwrap(type.split(separator: "multipart/form-data; boundary=").first)
            XCTAssertEqual(
                String(decoding: body, as: UTF8.self),
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a _b_.txt\"\r\n"
                    + "Content-Type: application/octet-stream\r\n\r\nhello\r\n--\(boundary)--\r\n")
        }
        // Without a wait named, or with another refusal, it is not repeated.
        let refusals: [(Int, [String: String])] = [(429, [:]), (503, ["Retry-After": "0"]), (413, [:])]
        for (status, headers) in refusals {
            RequestStub.answers.withLock { $0 = [(status, headers)] }
            RequestStub.requests.withLock { $0 = [] }
            do {
                _ = try await cloud.uploadAttachment("QA-1", data: Data(), filename: "a")
                XCTFail("\(status) passed")
            } catch { XCTAssertEqual((error as? JiraError)?.status, status) }
            XCTAssertEqual(RequestStub.requests.withLock { $0.count }, 1)
        }
    }

    /// CON-495: an upload is the only request a page may have out: it too says that the site is gone, or back.
    @MainActor func testAnUploadTellsWhetherItsSiteAnswers() async throws {
        let host = "requests.atlassian.net"
        defer { Connectivity.shared.reportSuccess(host: host) }
        RequestStub.answers.withLock { $0 = [nil] }
        do {
            _ = try await cloud.uploadAttachment("QA-1", data: Data(), filename: "a")
            XCTFail("There is no network")
        } catch { XCTAssertTrue(error.isOffline) }
        XCTAssertTrue(Connectivity.shared.offlineHosts.contains(host))
        _ = try await cloud.uploadAttachment("QA-1", data: Data(), filename: "a")
        XCTAssertFalse(Connectivity.shared.offlineHosts.contains(host))
    }

    /// CON-495: Server takes a dead token for an anonymous visitor, who may not see the issue (404).
    func testAnUploadWithADeadServerTokenIsARejectedSignIn() async {
        RequestStub.answers.withLock { $0 = [(404, ["X-AUSERNAME": "anonymous"])] }
        do {
            _ = try await server.uploadAttachment("QA-1", data: Data(), filename: "a")
            XCTFail("An anonymous answer passed as a signed-in one")
        } catch { XCTAssertTrue(error.isRejectedSignIn, "\(error)") }
    }

    /// CON-507: a document names both files by id alone, and each chip is its own file's, not the first of that name's.
    @MainActor func testFilesOfOneNameShowAsTheirOwnAttachments() async throws {
        URLProtocol.registerClass(SameNameProbe.self)
        defer { URLProtocol.unregisterClass(SameNameProbe.self) }
        let site = "https://samename.atlassian.net"
        let files = ["10", "11"].map {
            #"{"id":"\#($0)","filename":"dup.txt","size":1,"content":"\#(site)/\#($0)","created":"2026-10-05T09:56:55.551+0300"}"#
        }
        let nodes = { (type: String) in
            ["11", "10"].map { #"{"type":"\#(type)","attrs":{"type":"file","id":"\#($0)-aa","collection":""}}"# }
                .joined(separator: ",")
        }
        let more =
            #","attachment":[\#(files.joined(separator: ","))],"description":{"type":"doc","version":1,"content":["#
            + #"{"type":"paragraph","content":[\#(nodes("mediaInline"))]},{"type":"mediaGroup","content":[\#(nodes("media"))]}]}"#
        let jira = JiraClient(account: Account(site: URL(string: site)!, email: "e", token: "t"))
        let issue = try await jira.completing(
            try jira.decoder.decode(Issue.self, from: Data(issueJSON(more: more).utf8)))
        let text = ADFAttributed.render(
            try XCTUnwrap(issue.fields.description), attachments: issue.fields.attachment ?? []
        ) { _ in nil }
        var shown: [String?] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { v, _, _ in
            if let c = (v as? NSTextAttachment)?.attachmentCell as? MediaCell { shown.append(c.file?.id) }
        }
        XCTAssertEqual(shown, ["11", "10", "11", "10"])
    }

    func testJiraRequestsIgnoreCookies() async throws {
        let url = URL(string: "https://cookies.atlassian.net")!
        var jira = JiraClient(account: Account(site: url, email: "e", token: "t"))
        // The separate media session does not use URLProtocol's global registration.
        let config = jira.mediaSession.configuration
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
        config.protocolClasses = [CookieProbe.self]
        jira.mediaSession = URLSession(configuration: config)
        defer { jira.mediaSession.invalidateAndCancel() }
        CookieProbe.requests.withLock { $0 = [] }
        URLProtocol.registerClass(CookieProbe.self)
        defer { URLProtocol.unregisterClass(CookieProbe.self) }
        _ = try await jira.cloneSource("QA-1")
        _ = try await jira.data(for: url.appending(path: "avatar"))
        _ = try await jira.uploadAttachment("QA-1", data: Data([1]), filename: "a")
        let requests = CookieProbe.requests.withLock { $0 }
        XCTAssertEqual(
            requests.map { ($0.httpMethod ?? "") + " " + ($0.url?.lastPathComponent ?? "") },
            ["GET QA-1", "HEAD file", "GET avatar", "POST attachments"])
        for request in requests {
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        }
    }
}

final class CacheTests: XCTestCase {
    func testAccountMoveTakesQueuedWritesAlong() async {
        var account = Account(site: URL(string: "https://old.test")!, email: UUID().uuidString, token: "")
        defer { try? FileManager.default.removeItem(at: DiskCache.folder(account)) }
        for i in 0..<10 { DiskCache.saveAsync(i, account: account, name: "value") }
        account.site = URL(string: "https://new.test")!
        await DiskCache.drained()
        XCTAssertEqual(DiskCache.load(Int.self, account: account, name: "value"), 9)
    }

    func testLegacyCacheKeepsOnlyUnambiguousCopiesAndNeverReplacesCurrentData() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let site = URL(string: "https://qa.invalid")!
        let accounts = ["reader", "qa+team", "qa_team", "lone_user", "existing"].map {
            Account(site: site, email: $0, token: "")
        }
        let current = DiskCache.folder(accounts[4], in: root)
        try fm.createDirectory(at: current, withIntermediateDirectories: true)
        for name in [
            "qa.invalid|reader", "qa.invalid|qa_team", "qa.invalid|lone_user", "qa.invalid|existing",
            "qa.invalid|gone", "unrelated",
        ] {
            let dir = root.appending(path: name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appending(path: "me.json"))
        }
        for _ in 0..<2 { DiskCache.migrateLegacyFolders(for: accounts, in: root) }
        await DiskCache.drained()
        XCTAssertEqual(
            try Set(fm.contentsOfDirectory(atPath: root.path)),
            [accounts[0].id.uuidString, accounts[4].id.uuidString, "unrelated"])
        XCTAssertTrue(fm.fileExists(atPath: DiskCache.folder(accounts[0], in: root).appending(path: "me.json").path))
        XCTAssertFalse(fm.fileExists(atPath: current.appending(path: "me.json").path))
    }

    @MainActor func testPasteSnapshotsOriginalJPEGBeforeConverting() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 6, bitsPerSample: 8, samplesPerPixel: 3,
                hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        XCTAssertTrue(board.setData(jpeg, forType: NSPasteboard.PasteboardType("public.jpeg")))
        let paste = try XCTUnwrap(PastedImage.read(from: board))
        guard case .image(let data) = paste.source else { return XCTFail("Already converted on paste") }
        XCTAssertEqual(data, jpeg)
        board.setString("Caption", forType: .string)
        XCTAssertNil(PastedImage.read(from: board))
        board.clearContents()
        let png = try await paste.bytes()
        XCTAssertTrue(png.starts(with: [137, 80, 78, 71]))
        XCTAssertEqual(NSBitmapImageRep(data: png)?.pixelsWide, 8)
    }

    func testCachedIconsIncludeBothDisplayScales() throws {
        let svg =
            #"<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><rect width="16" height="16"/></svg>"#
        let image = try XCTUnwrap(ImageCache.svg(Data(svg.utf8)))
        let widths = Set(image.representations.map(\.pixelsWide))
        for size in [12, 14, 16, 18, 20, 22, 26] {
            XCTAssertTrue(widths.contains(size))
            XCTAssertTrue(widths.contains(size * 2))
        }
    }

    /// The list store looks rows up in memory by `list-<hash of JQL>`; launch fills that memory from disk by file name.
    func testRecentListsComeBackUnderTheNameTheyWereSavedAs() throws {
        let account = Account(site: URL(string: "https://cache-test.test")!, email: "t@cache.test", token: "")
        let issue = try JSONDecoder().decode(Issue.self, from: Data(issueJSON("T-1").utf8))
        let name = "list-" + DiskCache.hash("assignee = currentUser() ORDER BY updated DESC")
        DiskCache.save([issue], account: account, name: name)
        defer {
            try? FileManager.default.removeItem(at: DiskCache.folder(account))
        }
        XCTAssertEqual(DiskCache.recentLists(account: account)[name]?.map(\.key), ["T-1"])
    }
}

final class RowDateTests: XCTestCase {
    /// The date on a row follows the sort: updated, created, due, or created for orders that are not dates.
    func testSortPicksTheDateItOrdersBy() throws {
        let decoder = JiraClient(
            account: Account(site: URL(string: "https://x.atlassian.net")!, email: "e", token: "t")
        ).decoder
        let issue = try decoder.decode(
            Issue.self,
            from: Data(
                #"{"id":"1","key":"ES-1","fields":{"summary":"s","created":"2026-10-01T09:00:00.000Z","updated":"2026-10-05T09:00:00.000Z","duedate":"2026-10-31","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"}}}"#
                    .utf8))
        func date(_ f: ListFilters.Sort.Field) -> Date? { ListFilters.Sort(field: f, descending: true).date(of: issue) }
        XCTAssertEqual(date(.updated), issue.fields.updated)
        XCTAssertEqual(date(.viewed), issue.fields.updated, "no lastViewed on this row: the update stands in")
        XCTAssertEqual(date(.created), issue.fields.created)
        XCTAssertEqual(date(.priority), issue.fields.created)
        XCTAssertEqual(date(.key), issue.fields.created)
        XCTAssertEqual(date(.due).map(DueDate.string), "2026-10-31")
    }

    @MainActor func testRelativeDayNamesWholeDays() {
        let cal = Calendar.current
        func day(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: .now)! }
        XCTAssertEqual(relativeDay(.now), "Today")
        XCTAssertEqual(relativeDay(day(-1)), "Yesterday")
        XCTAssertEqual(relativeDay(day(1)), "Tomorrow")
        XCTAssertEqual(relativeDay(day(5)), "In 5 days")
        XCTAssertEqual(relativeDay(day(8)), "In 8 days", "a count, not \"next week\", up to two weeks out")
        XCTAssertEqual(relativeDay(day(13)), "In 13 days")
        XCTAssertEqual(relativeDay(day(-9)), "9 days ago")
        XCTAssertFalse(relativeDay(day(30)).contains("days"), "further out the named style stands")
    }
}

final class ServerTests: XCTestCase {
    func testBusyProxyMayRetryReadsButNeverRepeatWrites() {
        for status in [429, 503] {
            for told in [true, false] {
                XCTAssertTrue(JiraClient.canRetry(status, "GET", path: "issue/QA-14", told: told))
                XCTAssertTrue(JiraClient.canRetry(status, "POST", path: "search/approximate-count", told: told))
            }
        }
        XCTAssertFalse(JiraClient.canRetry(500, "GET", path: "issue/QA-14", told: true))
        for (method, path) in [
            ("POST", "issue"), ("POST", "issue/QA-14/comment"), ("POST", "issue/QA-14/transitions"),
            ("POST", "issue/QA-14/worklog"), ("PUT", "issue/QA-14"), ("DELETE", "issue/QA-14/comment/1"),
        ] {
            XCTAssertFalse(JiraClient.canRetry(503, method, path: path, told: true), path)
            XCTAssertFalse(JiraClient.canRetry(429, method, path: path, told: false), path)
            XCTAssertTrue(JiraClient.canRetry(429, method, path: path, told: true), "turned away undone: \(path)")
        }
    }

    private let server = JiraClient(
        account: Account(site: URL(string: "http://localhost:8080")!, email: "admin", token: "t"))

    func testWikiMarkupReadsAsTheDocumentCloudWouldSend() {
        let wiki = """
            h2. Goal
            Work *without* a _network_, -now- +really+ {{mono}} [Atlassian|https://atlassian.com] [~tester]

            * cache issues
            ** nested item
            * queue writes

            # first
            # second

            {code:swift}
            let x = 1
            {code}

            {quote}A quote{quote}

            ||Head 1||Head 2||
            |cell a|[x|https://x.y]|

            See !shot.png|thumbnail!
            ----
            """
        let doc = ADFNode.document(wiki: wiki)
        XCTAssertEqual(
            doc.content?.map(\.type),
            [
                "heading", "paragraph", "bulletList", "orderedList", "codeBlock", "blockquote", "table", "paragraph",
                "mediaSingle", "rule",
            ])
        let p = doc.content![1].content!
        XCTAssertEqual(
            p.map { $0.type == "text" ? ($0.marks?.first?.type ?? "plain") : $0.type },
            [
                "plain", "strong", "plain", "em", "plain", "strike", "plain", "underline", "plain", "code", "plain",
                "link",
                "plain", "mention",
            ])
        XCTAssertEqual(p.last?.attr("id"), "tester")
        XCTAssertEqual(doc.content![2].content?.first?.content?.last?.type, "bulletList", "** nests in the item above")
        XCTAssertEqual(doc.content![4].attr("language"), "swift")
        XCTAssertEqual(doc.content![4].plainText, "let x = 1")
        XCTAssertEqual(doc.content![6].content?.first?.content?.first?.type, "tableHeader")
        XCTAssertEqual(doc.content![6].content?.last?.content?.count, 2, "a pipe inside a link stays in its cell")
        XCTAssertEqual(doc.content![8].content?.first?.attr("alt"), "shot.png")
    }

    /// What the composer writes goes to Server as markup and comes back as the same document.
    func testMarkdownSurvivesTheTripThroughWikiMarkup() {
        let samples = [
            "# Title\n\nSome **bold** and *italic* with `code` and a [link](https://x.y/z).",
            "- one\n- two\n  1. nested\n\n> quoted",
            "```swift\nlet a = 1\n```\n\n```\nplain\n```",
            "| Name | Size |\n| --- | --- |\n| **a** | 1 |",
            "snake_case_name, a - b, well-known, x+y, C++, 50%! [not a link] {braces} pipe | here",
            "* starts with a star\n\n# not a heading\n\n- [ ] todo\n- [x] done",
            "line one\nline two",
        ]
        for md in samples {
            let doc = ADFNode.document(markdown: md)
            let back = ADFNode.document(wiki: doc.wiki)
            var m: [String: String] = [:]
            // Server has no task list: its items are bullets with a box for text, which goes back as the same markup.
            if !md.contains("- [") {
                XCTAssertEqual(back.markdown(mentions: &m), doc.markdown(mentions: &m), "via \(doc.wiki)")
            }
            let again = ADFNode.document(wiki: ADFNode.document(markdown: back.markdown(mentions: &m)).wiki)
            XCTAssertEqual(again.markdown(mentions: &m), back.markdown(mentions: &m), "via \(doc.wiki)")
        }
    }

    /// {code} and {noformat} come back as themselves after an edit; +underline+, which Markdown cannot write,
    /// warns rather than going quietly (CON-299).
    func testCodeAndNoformatSurviveAnEditAndUnderlineWarns() {
        let wiki = "{code}\nlet a = 1\n{code}\n\n{noformat}\nraw *x*\n{noformat}\n\n{code:swift}\nlet b = 2\n{code}"
        let doc = ADFNode.document(wiki: wiki)
        var m: [String: String] = [:]
        XCTAssertEqual(ADFNode.document(markdown: doc.markdown(mentions: &m), mentions: m).wiki, wiki)
        XCTAssertFalse(doc.hasLossyNodes)
        XCTAssertEqual(ADFNode.document(markdown: "```\nplain\n```").wiki, "{code}\nplain\n{code}")
        XCTAssertTrue(ADFNode.document(wiki: "Some +underlined+ text").hasLossyNodes)
    }

    /// What Server is sent for a list: code under an item stays in it, as do its later lines. Text after an item's own
    /// list ends the list, for Jira would put it in the last item of that one.
    func testListsWithCodeAndLaterLinesGoToServer() {
        for (md, wiki) in [
            ("- a\n  ```\n  x\n  ```\n- b", "* a\n{code}\nx\n{code}\n* b"),
            ("1. a\n   ```swift\n   x\n   ```\n2. b", "# a\n{code:swift}\nx\n{code}\n# b"),
            ("- a\n  - n\n    ```\n    x\n    ```\n- b", "* a\n** n\n{code}\nx\n{code}\n* b"),
            ("- a\n- b\n\n```\nx\n```\n\nafter", "* a\n* b\n\n{code}\nx\n{code}\n\nafter"),
            ("- a\n  - n\n  more\n- c", "* a\n** n\n\nmore\n\n* c"),
            ("- a\n  b\n- c", "* a \\\\ b\n* c"), ("- [ ] a\n  b\n- [ ] c", "* \\[ \\] a\nb\n* \\[ \\] c"),
            ("- [ ] a\n  - [x] b\n- [ ] c", "* \\[ \\] a\n** \\[x\\] b\n* \\[ \\] c"),
        ] { XCTAssertEqual(ADFNode.document(markdown: md).wiki, wiki, md) }
    }

    /// A document as short text: "⏎" for a break, <type …> for a mark, an image or a block, [cell][cell] for a table
    /// row, with "¶" between the blocks of a cell, an item or the document.
    private func outline(_ n: ADFNode) -> String {
        let inner = (n.content ?? []).map(outline)
        let marks = { (s: String) in
            (n.marks ?? []).filter { $0.type != "wiki" }.reversed().reduce(s) { "<\($1.type) \($0)>" }
        }
        switch n.type {
        case "text": return marks(n.text!)
        case "hardBreak": return "⏎"
        case "emoji": return n.attr("text")!
        case "mention": return marks("@" + n.attr("id")!)
        case "inlineExtension": return ""
        case "media": return marks("<image \(n.attr("alt")!)>")
        case "mediaSingle", "paragraph": return inner.joined()
        case "tableRow": return "[" + inner.joined(separator: "][") + "]"
        case "tableCell", "tableHeader", "listItem", "doc": return inner.joined(separator: "¶")
        case "table": return inner.joined()
        case "bulletList", "orderedList":
            return "<" + (n.type == "bulletList" ? "ul" : "ol") + inner.map { " (\($0))" }.joined() + ">"
        case "rule": return "<rule>"
        default: return "<\(n.type) \(inner.joined(separator: "¶"))>"
        }
    }

    /// Each as Jira Data Center renders it, measured there (CON-483).
    func testWikiReadsAsJiraShowsIt() {
        for (wiki, expected) in [
            // A sign starts a word and ends one, or stands in braces.
            ("foo*bar*baz *a*b c*", "foo*bar*baz *a*b c*"), ("a{*}b{*}c {_}d{_}e", "a<strong b>c <em d>e"),
            ("*a _b* c_", "<strong a ><strong <em b>><em  c>"), ("**a**", "*<strong a>*"),
            ("x^2^ H{~}2{~}O", "x^2^ H<subsup 2>O"),
            ("{{*a*}} {{x}}y", "<code <strong a>> {{x}}y"), ("{{{}a{}}}b", "<code a>b"), ("*a\nb*", "*a⏎b*"),
            ("*[a|https://x.y]*", "<strong <link a>>"), ("a ?? b ?? ??c??", "a ?? b ?? <em c>"),
            // Dashes and emoticons stand apart from words.
            ("a -- b --- c d--e --f", "a – b — c d--e --f"), ("(y) x:) (!)", "👍 x🙂 ⚠️"),
            (#"(y)a :Da \:) \(y)"#, "(y)a :Da :) (y)"),
            // Brackets hold an address, a key, a person or a file. Anything else is text, and so is what is in it.
            ("[a] [*b*|c] [http://x.y]", "[a] [*b*|c] <link http://x.y>"), ("[a|QA-1] [QA-1]", "<link a> <link QA-1>"),
            ("[a|http://x.y|tip] [mailto:a@b.c]", "<link a> <link a@b.c>"),
            ("[^a.pdf] [b|^a.pdf] [b|~me]", "a.pdf b @me"),
            ("[a|http://x.y/[1]]", "<link a>"), ("(http://x.y/a_b_).", "(<link http://x.y/a_b_>)."),
            // An item runs on to a blank line or the next marker, and holds any block.
            ("* a\nb\n* c\n\nd", "<ul (a⏎b) (c)>¶d"), ("* a\n{code}\nx\n{code}\n* b", "<ul (a¶<codeBlock x>) (b)>"),
            ("- a\n-- b\n* c", "<ul (a¶<ul (b)>)>¶<ul (c)>"), ("* a\n*# b\n** c", "<ul (a¶<ol (b)>¶<ul (c)>)>"),
            ("#* a\n# b", "<ol (<ul (a)>) (b)>"), ("-- a", "– a"), ("* h1. a", "<ul (<heading a>)>"),
            // So does a cell, and a row may take several lines.
            ("|a\nb|* c\n* d|", "[a⏎b][<ul (c) (d)>]"), ("|a|b|\nc", "[a][b]¶c"), ("||a|b||c||", "[a][b][c]"),
            ("|{code}\nx|y\n{code}|b|", "[<codeBlock x|y>][b]"), ("|[a|http://x.y]|[a|b]|", "[<link a>][[a|b]]"),
            ("|a\\||b|", "[a|b]"), ("|{{a|b}}|", "[{{a][b}}]"),
            // Colour runs over lines and reads no blocks; quotes and panels do.
            ("{color:red}a\n* *b*{color}", "<textColor a>⏎<textColor * ><textColor <strong b>>"),
            ("a {quote}* b{quote} c", "a ¶<blockquote <ul (b)>>¶ c"), ("bq. a\nb", "<blockquote a>¶b"),
            ("{panel:title=T}a{panel}", "<panel <strong T>¶a>"),
            ("{code:title=T|x=y}a{code}", "<strong T>¶<codeBlock a>"),
            ("{code}a", "<codeBlock >¶a"), ("{anchor:x}a", "a"), ("a {foo} b", "a ¶{foo}¶ b"),
            ("${foo} {}", "${foo} {}"),
            ("&#42;a&#42; &copy; &foo;", "*a* © &foo;"), ("-----\n------", "<rule>¶------"),
            ("h1.a\nh7. b", "<heading a>¶h7. b"),
        ] {
            XCTAssertEqual(outline(.document(wiki: wiki)), expected, wiki)
        }
    }

    /// Typed text goes out so that Jira shows it as typed, escaped only where it would read markup, and comes back as
    /// itself: alone, in an item and in a cell (CON-483).
    func testTypedTextGoesOutAsJiraShowsIt() {
        for (typed, wiki) in [
            ("C++ a_b_c 2*3 --amend 50%! a | b", "C++ a_b_c 2*3 --amend 50%! a | b"), ("~/a [b", #"~/a \[b"#),
            ("*a* _b_ x^2^", #"\*a* \_b_ x^2^"#), ("__init__ a **b**", #"\_\_init__ a \*\*b**"#),
            ("(y) :) :D (!) (*)", #"\(y) \:) \:D \(!) \(*)"#), ("(y)es a:Da", "(y)es a:Da"),
            ("a -- b --- c", #"a \-- b \--- c"#), ("{code} {{x}}", #"\{code} \{&#123;x}}"#),
            ("[a|b] [~me] [^f]", #"\[a|b] \[~me] \[^f]"#), ("!a.png! hi!", #"\!a.png! hi!"#),
            ("h1. a", "h1&#46; a"), ("bq. a", "bq&#46; a"), ("# a", ##"\# a"##), ("* a", #"\* a"#), ("- a", #"\- a"#),
            ("----", #"\----"#), ("|a|", #"\|a|"#), ("&copy; &#42; a&b;", "&#38;copy; &#38;#42; a&#38;b;"),
            ("mailto:a@b.c", "mailto&#58;a@b.c"), ("??a??", #"\?\?a??"#),
        ] {
            let p = ADFNode(type: "paragraph", content: [ADFNode(type: "text", text: typed)])
            XCTAssertEqual(ADFNode(type: "doc", content: [p]).wiki, wiki)
            let item = ADFNode(type: "bulletList", content: [ADFNode(type: "listItem", content: [p])])
            let cell = ADFNode(type: "tableRow", content: [ADFNode(type: "tableCell", content: [p])])
            for block in [p, item, ADFNode(type: "blockquote", content: [p]), ADFNode(type: "table", content: [cell])] {
                let sent = ADFNode(type: "doc", content: [block]).wiki
                XCTAssertEqual(outline(.document(wiki: sent)), outline(block), "via \(sent)")
            }
        }
    }

    /// Marks beside letters take braces, and keep the signs typed in them (CON-483).
    func testMarksGoOutAsJiraReadsThem() {
        for (runs, wiki) in [
            (["a", "strong:b", "c ", "strong:d", " e"], "a{*}b{*}c *d* e"),
            (["strong:a ", "strong+em:b", " c"], "*a _b_* c"),
            (["code:a", " ", "code:b", "c"], "{{a}} {{b{}}}c"), (["strike: a ", "b"], "-a- b"),
            (["strong:*a*"], #"*\*a\**"#), (["code:*x*"], #"{{\*x*}}"#), (["code:{a}", "|"], "{{&#123;a&#125;}}|"),
            (["strong:a ", "strong+link:b", "strong: c"], "*a [b|https://x.y] c*"),
            (["link:a ", "link+strong:b"], "[a *b*|https://x.y]"),
            (["link:a|b]"], #"[a&#124;b\]|https://x.y]"#), (["link+code:a"], "[{{a}}|https://x.y]"),
            (["link: a"], "[a|https://x.y]"),
            (["link:a", "strong:b"], "[a|https://x.y]*b*"), (["code:http://a.b/_c_"], "{{http://a.b/_c_}}"),
            (["code:http://a.b/_c_", "strong:d"], "{{http://a.b/_c_}}*d*"), (["strong:½"], "*&#189;*"),
            (["strong:-", "a"], "*-{*}a"),
        ] {
            let nodes = runs.map { run in
                let parts = run.split(separator: ":", maxSplits: 1).map(String.init)
                let marks = parts[0].split(separator: "+").map {
                    ADFMark(type: String($0), attrs: $0 == "link" ? ["href": .string("https://x.y")] : nil)
                }
                return run.contains(":")
                    ? ADFNode(type: "text", text: parts[1], marks: marks) : ADFNode(type: "text", text: run)
            }
            XCTAssertEqual(ADFNode(type: "doc", content: [ADFNode(type: "paragraph", content: nodes)]).wiki, wiki)
        }
        let links = ["https://x.y", "https://x.z"].map { ADFMark(type: "link", attrs: ["href": .string($0)]) }
        let two = links.map { ADFNode(type: "text", text: "a", marks: [$0]) }
        XCTAssertEqual(
            ADFNode(type: "doc", content: [ADFNode(type: "paragraph", content: two)]).wiki,
            "[a|https://x.y]{color}[a|https://x.z]{color}", "Jira reads no second link in a word")
    }

    /// What the document model has no place for goes back as it came (CON-483).
    func testWikiComesBackFromTheReaderAsItWas() {
        for wiki in [
            "!a.png|thumbnail! !b.png|width=300,height=200! !c d.png!", "|!a.png|align=right,vspace=4!|b|",
            "[^a b.pdf] [the log|^a.log]", "{color:red}a{color} {color:#ff0000}b{color} {color:pink}*c*{color}",
            "{panel:title=My title|borderStyle=dashed|bgColor=#FFFFCE}\na\n\n* b\n{panel}",
            "{code:java|title=Foo.java|borderStyle=solid}\nint x;\n{code}", "{noformat:title=T}\n*a*\n{noformat}",
            "{quote}\na\n\nb\n{quote}", "bq. a *b*", "{anchor:top}a [b|#top]", "[~me] a [~you]",
            "+a+ ^b^ ~c~ ??d?? -e- {{f}} *_g_*", "||a||b||\n|c|d|\n||e|f|",
            "* a\n** b\n*# c\n*## d\n* e\n\n- f\n-- g\n\n# h",
            "{{a&#123;b&#125;}} {{&#123;x&#125;}}", "(y) a :) (*r) (flagoff)",
            "[a|http://x.y|smart-link] [QA-1] [b|QA-1]",
            "|* a\n* b|{code}\nx|y\n{code}|", "* a\n{code}\nx\n{code}\n* b", "{toc:maxLevel=2}",
            "{expand:More}\n\n* a\n\n{expand}",
            "!http://x.y/a.png|width=10!", "[!a.png|thumbnail!|http://x.y]",
            "[!http://x.y/a.png!|http://x.y]", "{color:red}[^a.pdf]{color}", "h2. a *b* {color:red}c{color}",
            "a{*}b{*}c x{^}2^",
        ] {
            XCTAssertEqual(ADFNode.document(wiki: wiki).wiki, wiki)
        }
    }

    /// Each as Jira Data Center renders it: a backslash escapes markup punctuation only, two break the line unless
    /// another follows in the same word, and three or more stand for themselves (CON-483).
    func testBackslashesReadAsJiraShowsThem() {
        for (wiki, expected) in [
            (#"C:\Users"#, #"C:\Users"#), (#"C:\\Users"#, "C:⏎Users"), (#"a\\b"#, "a⏎b"), (#"a \\ b"#, "a ⏎ b"),
            (#"\*not bold\*"#, "*not bold*"), (#"a\1 b\ c \.txt \"d \é"#, #"a\1 b\ c \.txt \"d \é"#),
            (##"\!\#\%\(\)\*\+\-\?\@\[\]\^\_\{\|\}\~"##, "!#%()*+-?@[]^_{|}~"),
            (#"\,\.\;\:\/\'\"\$\&\=\<\>\`"#, #"\,\.\;\:\/\'\"\$\&\=\<\>\`"#),
            (#"\\server\share"#, #"\\server\share"#), (#"\\server"#, "⏎server"), (#"\\server \x"#, #"⏎server \x"#),
            (#"C:\\Users\\me"#, #"C:\\Users⏎me"#), (#"a\\b\*c"#, "a⏎b*c"), (#"a\\\b"#, #"a\\\b"#),
            (#"x\\\*b*"#, #"x\\\*b*"#), (#"C:\"#, #"C:\"#), (#"C:&#92;*.log"#, #"C:\*.log"#), (##"&\#92;"##, "&#92;"),
            (#"{{a\b}}"#, #"<code a\b>"#), (#"{{a\*b}} \d"#, #"<code a*b> \d"#),
            (#"{{C:\Users\}} x"#, #"<code C:\Users> x"#),
            (#"{{a\\b}}"#, "<code a>⏎<code b>"), (#"{{a\\}} b"#, "{{a⏎}} b"),
            (#"{{a\b}} and {{c\d}}"#, #"<code a\b> and <code c\d>"#),
            (#"*C:\Users* _a\_b_"#, #"<strong C:\Users> <em a_b>"#), (#"*a\\* b"#, "*a⏎* b"),
            (#"[C:\Users|https://x.y]"#, #"<link C:\Users>"#), (#"[\\server|https://x.y]"#, #"<link \\server>"#),
            (#"\[a] [a\]b|https://x.y]"#, "[a] <link a]b>"),
        ] {
            XCTAssertEqual(outline(.document(wiki: wiki)), expected, wiki)
        }
    }

    /// Text goes out as markup Jira shows as that text, and comes back as itself, alone, marked and in a table cell.
    func testBackslashesGoOutAsJiraShowsThem() {
        func text(_ s: String, _ mark: String? = nil) -> ADFNode {
            let marks = mark.map { [ADFMark(type: $0, attrs: nil)] }
            return ADFNode(type: "paragraph", content: [ADFNode(type: "text", text: s, marks: marks)])
        }
        for (typed, wiki, monospace) in [
            (#"C:\Users"#, #"C:\Users"#, #"{{C:\Users}}"#),
            (#"C:\Users\"#, #"C:\Users\"#, "{{C:\\Users&#92;}}"),
            (#"\\server\share"#, #"\\server\share"#, #"{{\\server\share}}"#),
            (#"\\server"#, "&#92;&#92;server", "{{&#92;&#92;server}}"),
            (#"C:\\Users\\me"#, "C:&#92;&#92;Users&#92;&#92;me", "{{C:&#92;&#92;Users&#92;&#92;me}}"),
            (#"C:\*.log"#, #"C:&#92;*.log"#, #"{{C:&#92;*.log}}"#),
            (#"^\[.*\]$"#, #"^&#92;\[.*&#92;]$"#, #"{{^&#92;\[.*&#92;]$}}"#),
            (#"\d+\.\w"#, #"\d+\.\w"#, #"{{\d+\.\w}}"#),
            (#"%A%\%B%"#, #"%A%&#92;%B%"#, #"{{%A%&#92;%B%}}"#),
            (#"a\\\b"#, #"a\\\b"#, #"{{a\\\b}}"#),
            ("&#92;", "&#38;#92;", "{{&#38;#92;}}"),
        ] {
            for (mark, expected) in [(nil, wiki), ("code", monospace)] {
                let doc = ADFNode(type: "doc", version: 1, content: [text(typed, mark)])
                XCTAssertEqual(doc.wiki, expected)
                XCTAssertEqual(ADFNode.document(wiki: doc.wiki), doc, "via \(doc.wiki)")
            }
            let bold = ADFNode(type: "doc", version: 1, content: [text(typed, "strong")])
            XCTAssertEqual(ADFNode.document(wiki: bold.wiki), bold, "via \(bold.wiki)")
            let cells = [text(typed), text(typed, "code"), text("end")].map {
                ADFNode(type: "tableCell", content: [$0])
            }
            let table = ADFNode(
                type: "doc", content: [ADFNode(type: "table", content: [ADFNode(type: "tableRow", content: cells)])])
            XCTAssertEqual(outline(.document(wiki: table.wiki)), outline(table), "via \(table.wiki)")
        }
    }

    /// A link keeps the backslashes of its label and its target, and an address shown as itself stays in one piece.
    func testLinksKeepTheirBackslashes() {
        for (label, href, wiki) in [
            (#"C:\Users"#, "https://x.y", #"[C:\Users|https://x.y]"#),
            (#"\\server"#, "https://x.y", "[&#92;&#92;server|https://x.y]"),
            ("share", #"file:\\server\a\_b"#, "[share|file:&#92;&#92;server&#92;a&#92;_b]"),
            ("share", #"\\server\a b"#, #"[share|\\server\a b]"#),
            ("https://x.y/a_[1]", "https://x.y/a_[1]", #"[https://x.y/a_\[1\]|https://x.y/a_&#91;1&#93;]"#),
            ("https://x.y/?a=1&#top", "https://x.y/?a=1&#top", "[https://x.y/?a=1&#top]"),
        ] {
            let link = ADFMark(type: "link", attrs: ["href": .string(href)])
            let text = ADFNode(type: "text", text: label, marks: [link])
            let doc = ADFNode(type: "doc", version: 1, content: [ADFNode(type: "paragraph", content: [text])])
            XCTAssertEqual(doc.wiki, wiki)
            XCTAssertEqual(ADFNode.document(wiki: doc.wiki), doc, "via \(doc.wiki)")
        }
    }

    /// The pipe before an image's properties is the image's, by Jira's word boundaries, and they go back with it. Two
    /// "!" in different cells keep them apart, and an edit warns that it cannot keep the image (CON-483).
    func testAnImageWithPropertiesStaysInItsTableCell() {
        for (row, expected) in [
            ("|!a.png|thumbnail!|", "[<image a.png>]"), ("|!a.png!|b|", "[<image a.png>][b]"),
            ("|!my shot.png|width=10,height=5!|!b.png|thumbnail!|c|", "[<image my shot.png>][<image b.png>][c]"),
            ("||!a.png|thumbnail!||b||", "[<image a.png>][b]"),
            ("|see !a.png|thumbnail! here|c|", "[see ¶<image a.png>¶ here][c]"),
            ("|1!a.png|thumbnail!|c|", "[1!a.png][thumbnail!][c]"),
            ("|!a.png|thumbnail!d|c|", "[!a.png][thumbnail!d][c]"),
            (#"|\!a.png|thumbnail!|c|"#, "[!a.png][thumbnail!][c]"),
            (#"|x\\!a.png|thumbnail!|"#, "[x⏎!a.png][thumbnail!]"), ("|!a.png|thumbnail|c|", "[!a.png][thumbnail][c]"),
            ("|wow!|great!|", "[wow!][great!]"), ("|a !b|c! d|", "[a !b][c! d]"), ("|!x|y!|", "[!x][y!]"),
            ("|a !=b|c !=d|", "[a !=b][c !=d]"), (#"|a\|b|c\d|"#, #"[a|b][c\d]"#), (#"|a\\b|c\d|"#, #"[a⏎b][c\d]"#),
        ] {
            XCTAssertEqual(outline(.document(wiki: row)), expected, row)
        }
        let doc = ADFNode.document(wiki: "|!a.png|thumbnail!|b|")
        XCTAssertEqual(doc.wiki, "|!a.png|thumbnail!|b|")
        XCTAssertTrue(doc.hasLossyNodes)
    }

    func testMentionsGoOutAsUsernames() {
        let doc = ADFNode.document(markdown: "ping @Taylor Tester", mentions: ["Taylor Tester": "tester"])
        XCTAssertEqual(doc.wiki, "ping [~tester]")
    }

    func testAwkwardWikiNeverTraps() {
        for s in [
            "", "*", "**", "{code}", "{code}\nnever closed", "{quote}", "|", "||", "|a", "[", "[~]", "!", "!!", "h1.",
            "h7. x", "# ", "#", "\\", "\\\\", "a\\", "{color:red}x", "{{", "-", "----", "* a\n### b\n* c", "+", "^x",
            "😀 *😀*", "a\u{0301}", "\r\n\r\n",
        ] {
            let doc = ADFNode.document(wiki: s)
            _ = ADFNode.document(wiki: doc.wiki)
        }
    }

    func testServerSprintFieldDecodes() throws {
        let s =
            #""com.atlassian.greenhopper.service.sprint.Sprint@78214809[activatedDate=2026-10-12T01:00:14.672Z,autoStartStop=false,completeDate=<null>,endDate=2026-10-24T09:00:00.000Z,goal=<null>,id=1,incompleteIssuesDestinationId=<null>,name=QA, Sprint 1,rapidViewId=3,sequence=1,startDate=2026-10-10T09:00:00.000Z,state=ACTIVE,synced=false]""#
        let sprint = try JSONDecoder().decode(Sprint.self, from: Data(s.utf8))
        XCTAssertEqual(sprint.id, 1)
        XCTAssertEqual(sprint.name, "QA, Sprint 1")
        XCTAssertEqual(sprint.state, "active")
    }

    func testEpicLinkReadsAsTheParentAndEpicsHaveALevel() throws {
        var c = server
        c.epics = EpicFields(link: "customfield_10100", name: "customfield_10102", type: "10000")
        let issue = try c.decoder.decode(
            Issue.self,
            from: Data(
                #"{"id":"1","key":"QA-2","fields":{"summary":"s","customfield_10100":"QA-1","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"10001","name":"Story","subtask":false}}}"#
                    .utf8))
        XCTAssertEqual(issue.fields.parent?.key, "QA-1")
        XCTAssertEqual(issue.fields.issuetype.hierarchyLevel, 0)
        let epic = try c.decoder.decode(
            IssueType.self, from: Data(#"{"id":"10000","name":"Epic","subtask":false}"#.utf8))
        XCTAssertEqual(epic.hierarchyLevel, 1)
        XCTAssertEqual(c.parentFields("QA-1", subtask: false), ["customfield_10100": .string("QA-1")])
        XCTAssertEqual(c.parentFields("QA-1", subtask: true), ["parent": .object(["key": .string("QA-1")])])
        XCTAssertEqual(c.childrenJQL(["QA-1"]), #"(parent in ("QA-1") OR cf[10100] in ("QA-1"))"#)
    }

    /// Jira at localhost:8080 names itself by its base URL, where the token would not go: its attachments are
    /// fetched through the site signed in through. Cloud's links, and avatars on other hosts, stay as Jira sent them.
    func testServerAttachmentsLoadThroughTheSiteSignedInThrough() throws {
        let sent = "https://jira.example.ts.net/jira/secure/attachment/10000/my%20shot.png"
        let json =
            #"{"id":"1","key":"QA-2","fields":{"summary":"s","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"assignee":{"name":"tester","displayName":"T","avatarUrls":{"48x48":"https://www.gravatar.com/avatar/5b?s=48"}},"attachment":[{"id":"10000","filename":"my shot.png","size":157,"content":"\#(sent)","thumbnail":"https://jira.example.ts.net/jira/secure/thumbnail/10000/_thumb_10000.png","created":"2026-10-05T09:56:55.551+0300"}]}}"#
        func issue(_ site: String) throws -> Issue {
            try JiraClient(account: Account(site: URL(string: site)!, email: "e", token: "t")).decoder.decode(
                Issue.self, from: Data(json.utf8))
        }
        let local = try issue("http://localhost:8080/jira")
        XCTAssertEqual(
            local.fields.attachment?.first?.content.absoluteString,
            "http://localhost:8080/jira/secure/attachment/10000/my%20shot.png")
        XCTAssertEqual(
            local.fields.attachment?.first?.thumbnail?.absoluteString,
            "http://localhost:8080/jira/secure/thumbnail/10000/_thumb_10000.png")
        XCTAssertEqual(local.fields.assignee?.avatar?.host(), "www.gravatar.com")
        XCTAssertEqual(
            try issue("https://jira.example.ts.net/jira").fields.attachment?.first?.content.absoluteString, sent)
        XCTAssertEqual(try issue("https://x.atlassian.net").fields.attachment?.first?.content.absoluteString, sent)
    }

    func testLocalServerSitesStayAsTyped() {
        XCTAssertEqual(Account.normalizeSite("http://localhost:8080")?.absoluteString, "http://localhost:8080")
        XCTAssertEqual(Account.normalizeSite("localhost:8080/jira")?.absoluteString, "https://localhost:8080/jira")
        XCTAssertEqual(Account.normalizeSite("jira:8443")?.absoluteString, "https://jira:8443")
        XCTAssertTrue(server.account.isServer)
    }

    func testServerWithoutTLSFallsBackToHTTPOnlyWhenTypedWithoutScheme() {
        let tls = URLError(.secureConnectionFailed)
        XCTAssertEqual(
            Account.plainHTTPSite(" localhost:8080/jira ", after: tls)?.absoluteString, "http://localhost:8080/jira")
        XCTAssertNil(Account.plainHTTPSite("https://localhost:8080", after: tls))
        XCTAssertNil(Account.plainHTTPSite("team", after: tls))
        XCTAssertNil(Account.plainHTTPSite("localhost:8080", after: URLError(.serverCertificateUntrusted)))
        XCTAssertNil(Account.plainHTTPSite("localhost:8080", after: JiraError(status: 401, data: Data())))
    }

    /// The token link goes over http only for a Server typed without a scheme whose HTTPS probe failed at the TLS handshake; the
    /// probe goes to the HTTPS site itself, and a typed scheme or Cloud is never probed (CON-324).
    func testTokenPageFallsBackToHTTPOnlyWhenTypedWithoutSchemeAndNoTLS() async {
        let tab = "?selectedTab=com.atlassian.pats.pats-plugin:jira-user-personal-access-tokens"
        let noTLS: @Sendable (URL) async throws -> Void = {
            XCTAssertEqual($0.absoluteString, "https://localhost:8080/jira")
            throw URLError(.secureConnectionFailed)
        }
        let never: @Sendable (URL) async throws -> Void = { XCTFail("probed \($0)") }
        let page = { (raw: String, probe: @escaping @Sendable (URL) async throws -> Void) in
            await Account.tokenPage(for: raw, probe: probe)?.absoluteString
        }
        var got = await page(" localhost:8080/jira ", noTLS)
        XCTAssertEqual(got, "http://localhost:8080/jira/secure/ViewProfile.jspa" + tab)
        got = await page("localhost:8080/jira", { _ in })
        XCTAssertEqual(got, "https://localhost:8080/jira/secure/ViewProfile.jspa" + tab)
        got = await page("localhost:8080", { _ in throw URLError(.serverCertificateUntrusted) })
        XCTAssertEqual(got, "https://localhost:8080/secure/ViewProfile.jspa" + tab)
        got = await page("localhost:8080", { _ in throw URLError(.timedOut) })
        XCTAssertEqual(got, "https://localhost:8080/secure/ViewProfile.jspa" + tab)
        got = await page("https://localhost:8080/jira", never)
        XCTAssertEqual(got, "https://localhost:8080/jira/secure/ViewProfile.jspa" + tab)
        got = await page("http://localhost:8080/jira", never)
        XCTAssertEqual(got, "http://localhost:8080/jira/secure/ViewProfile.jspa" + tab)
        got = await page("team", never)
        XCTAssertEqual(got, "https://team.atlassian.net/secure/ViewProfile.jspa" + tab)
        got = await page("user:secret@localhost:8080", never)
        XCTAssertNil(got)
        got = await page("file://localhost/path", never)
        XCTAssertNil(got)
        got = await page("  ", never)
        XCTAssertNil(got)
    }

    /// A link on a Server's base URL goes to the account signed in through another address; a site no account is
    /// on finds none, rather than the first account (CON-295).
    @MainActor func testALinkFindsItsAccountByHostOrServerBaseURL() {
        let cloud = AccountState(
            account: Account(site: URL(string: "https://a.atlassian.net")!, email: "e", token: "t"))
        let dc = AccountState(account: Account(site: URL(string: "http://localhost:8080")!, email: "", token: "t"))
        dc.baseURL = URL(string: "https://codex-host.possum-everest.ts.net")
        XCTAssertTrue(Session.state(host: "A.atlassian.net", in: [cloud, dc]) === cloud)
        XCTAssertTrue(Session.state(host: "localhost", in: [cloud, dc]) === dc)
        XCTAssertTrue(Session.state(host: "codex-host.possum-everest.ts.net", in: [cloud, dc]) === dc)
        XCTAssertNil(Session.state(host: "elsewhere.example.com", in: [cloud, dc]))
    }
}

/// Every Server-specific path against a real Jira Data Center. Skipped unless the environment names one:
/// TEST_RUNNER_CONDUCTOR_SERVER_SITE / _TOKEN and a project key in _PROJECT (xcodebuild strips the prefix).
final class LiveServerTests: XCTestCase {
    /// Server's user search stops at 100 matches whatever the paging; the user list's cursor reaches everyone.
    func testEveryoneWalksTheWholeUserList() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SERVER_SITE"].flatMap(Account.normalizeSite),
            let token = env["CONDUCTOR_SERVER_TOKEN"]
        else { throw XCTSkip("No live Server in the environment") }
        let c = JiraClient(account: Account(site: site, email: "", token: token))
        let me = try await c.myself()
        let people = try await c.everyone()
        XCTAssertEqual(Set(people.map(\.id)).count, people.count)
        XCTAssertTrue(people.contains { $0.id == me.id })
    }

    /// The assignee picker's typed search finds by name and by username, and only those (CON-311).
    /// Uses the Data Center fixture users in the same project as the write tests.
    func testAssignableSearchFindsWhatIsTyped() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SERVER_SITE"].flatMap(Account.normalizeSite),
            let token = env["CONDUCTOR_SERVER_TOKEN"], let project = env["CONDUCTOR_SERVER_PROJECT"]
        else { throw XCTSkip("No live Server in the environment") }
        let c = JiraClient(account: Account(site: site, email: "", token: token))
        let chlo = try await c.assignableUsers(project: project, query: "Chlo")
        XCTAssertFalse(chlo.isEmpty)
        XCTAssertTrue(chlo.allSatisfy { $0.displayName.localizedStandardContains("Chlo") })
        let inProject = try await c.assignableUsers(project: project, query: "perf0042")
        XCTAssertEqual(inProject.map(\.id), ["perf0042"])
        let page = try await c.search(jql: "project = \(project)", maxResults: 1)
        let issue = try XCTUnwrap(page.issues.first)
        let onIssue = try await c.assignableUsers(issue.key, query: "perf0042")
        XCTAssertEqual(onIssue.map(\.id), ["perf0042"])
    }

    func testEveryReadAndWriteSpeaksServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SERVER_SITE"].flatMap(Account.normalizeSite),
            let token = env["CONDUCTOR_SERVER_TOKEN"], let project = env["CONDUCTOR_SERVER_PROJECT"]
        else { throw XCTSkip("No live Server in the environment") }
        var c = JiraClient(account: Account(site: site, email: "", token: token))
        XCTAssertTrue(c.account.isServer)
        try requireQA([project + "-"])
        let me = try await c.myself()
        let base = try await c.baseURL()
        XCTAssertNotNil(base.host(), "serverInfo names the site's base URL")
        let ids = try await c.customFieldIds()
        c.sprintField = ids.sprint
        c.pointsFields = ids.points
        c.epics = ids.epics
        let epics = try XCTUnwrap(ids.epics, "Jira Software's epic fields")
        XCTAssertNotNil(epics.type)
        XCTAssertNotNil(ids.sprint)

        // Create: the type list and fields decode, the epic link shows as the parent, an epic gets its name.
        let types = try await c.createIssueTypes(project: project)
        let story = try XCTUnwrap(types.first { $0.name == "Story" })
        let epicType = try XCTUnwrap(types.first { $0.id == epics.type })
        XCTAssertEqual(epicType.hierarchyLevel, 1)
        let fields = try await c.createFields(project: project, issueType: story.id)
        XCTAssertTrue(fields.contains { $0.fieldId == "parent" })
        XCTAssertFalse(fields.contains { $0.fieldId == epics.link })
        let epicFields = try await c.createFields(project: project, issueType: epicType.id)
        XCTAssertFalse(epicFields.contains { $0.fieldId == epics.name }, "the epic name follows the summary")
        let epic = try await c.createIssue(fields: [
            "project": .object(["key": .string(project)]), "issuetype": .object(["id": .string(epicType.id)]),
            "summary": .string("[DC test] Epic"),
        ])
        // Torn down whatever fails below, so a run leaves nothing on the site.
        addTeardownBlock { [c] in try await c.deleteIssue(key: epic.key) }
        let doc = ADFNode.document(markdown: "## Plan\n\n- **one**\n- two\n\n```swift\nlet a = 1\n```")
        var f: [String: JSONValue] = [
            "project": .object(["key": .string(project)]), "issuetype": .object(["id": .string(story.id)]),
            "summary": .string("[DC test] Story"), "description": try JSONValue(doc),
            "labels": .array([.string("dc-test")]), "assignee": .object(["name": .string(me.accountId)]),
        ]
        f.merge(c.parentFields(epic.key, subtask: false)) { $1 }
        let created = try await c.createIssue(fields: f)
        addTeardownBlock { [c] in try await c.deleteIssue(key: created.key) }

        // Read: the description comes back as the document sent, the epic as the parent with its summary.
        var issue = try await c.issue(created.key)
        var m: [String: String] = [:]
        XCTAssertEqual(issue.fields.description?.markdown(mentions: &m), doc.markdown(mentions: &m))
        XCTAssertEqual(issue.fields.parent?.key, epic.key)
        XCTAssertEqual(issue.fields.parent?.fields.summary, "[DC test] Epic")
        XCTAssertEqual(issue.fields.assignee?.accountId, me.accountId)
        let found = try await c.search(jql: "key = \(created.key)")
        XCTAssertEqual(found.issues.first?.fields.parent?.fields.summary, "[DC test] Epic")
        let kids = try await c.search(jql: c.childrenJQL([epic.key]))
        XCTAssertEqual(kids.issues.map(\.key), [created.key])
        let parents = try await c.search(jql: "project = \(project) AND \(c.levelJQL(1))")
        XCTAssertTrue(parents.issues.contains { $0.key == epic.key })
        let count = try await c.approximateCount(jql: "project = \(project)")
        XCTAssertGreaterThanOrEqual(count, 2)

        // Edit: the parent goes through the epic link, which the edit screen offers as `parent`.
        let meta = try await c.editMeta(created.key)
        XCTAssertNotNil(meta.fields["parent"])
        try await c.editIssue(created.key, fields: c.parentFields(nil, subtask: false))
        issue = try await c.issue(created.key)
        XCTAssertNil(issue.fields.parent)
        try await c.editIssue(created.key, fields: c.parentFields(epic.key, subtask: false))
        try await c.editIssue(created.key, fields: ["summary": .string("[DC test] Story, edited")])

        // Comments in markup, a mention by username, then gone again.
        try await c.addComment(
            created.key, body: .document(markdown: "Hi @Me, *see* `this`", mentions: ["Me": me.accountId]))
        issue = try await c.issue(created.key)
        let comment = try XCTUnwrap(issue.fields.comment?.comments.last)
        XCTAssertEqual(
            comment.body.content?.first?.content?.map(\.type), ["text", "mention", "text", "text", "text", "text"])
        try await c.updateComment(created.key, id: comment.id, body: .document(markdown: "edited"))
        try await c.deleteComment(created.key, id: comment.id)

        // Work log, watching, assignment, transitions, sprints, labels, links, attachments, history.
        try await c.addWorklog(
            created.key, seconds: 1800, comment: .document(markdown: "**half** an hour"), started: .now,
            adjustsEstimate: false)
        issue = try await c.issue(created.key)
        let log = try XCTUnwrap(issue.fields.worklog?.worklogs.last)
        XCTAssertEqual(log.comment?.content?.first?.content?.first?.marks?.first?.type, "strong")
        try await c.deleteWorklog(created.key, id: log.id)
        try await c.watch(created.key, false, me: me.accountId)
        let unwatched = try await c.watchers(created.key)
        XCTAssertFalse(unwatched.contains { $0.accountId == me.accountId })
        try await c.watch(created.key, true, me: me.accountId)
        let watched = try await c.watchers(created.key)
        XCTAssertTrue(watched.contains { $0.accountId == me.accountId })
        try await c.assign(created.key, to: nil)
        let assignable = try await c.assignableUsers(created.key, query: me.accountId)
        XCTAssertFalse(assignable.isEmpty)
        let people = try await c.users(matching: me.accountId)
        XCTAssertFalse(people.isEmpty)
        let transitions = try await c.transitions(created.key)
        if let t = transitions.first(where: { $0.to.statusCategory.key == "indeterminate" }) {
            try await c.transition(created.key, to: t.id)
        }
        // Server's full list stops at its 15 most used labels; the editors ask it for the typed prefix too.
        let labels = try await c.account.isServer ? c.labelSuggestions("dc-") : c.labels()
        XCTAssertTrue(labels.contains("dc-test"))
        let boards = try await c.boards(project: project)
        let board = try XCTUnwrap(boards.first)
        _ = try await c.boardConfiguration(board.id)
        _ = try await c.quickFilters(board: board.id)
        if let sprint = try await c.sprints(board: board.id).first, let field = c.sprintField {
            try await c.editIssue(created.key, fields: [field: .number(Double(sprint.id))])
            issue = try await c.issue(created.key)
            XCTAssertEqual(issue.sprints?.first?.id, sprint.id)
            XCTAssertEqual(issue.sprints?.first?.state, sprint.state)
            let page = try await c.boardIssues(board.id, sprint: sprint.id)
            XCTAssertTrue(page.issues.contains { $0.key == created.key })
            try await c.editIssue(created.key, fields: [field: .null])
        }
        let linkTypes = try await c.linkTypes()
        let type = try XCTUnwrap(linkTypes.first)
        try await c.link(type: type.name, from: created.key, to: epic.key)
        issue = try await c.issue(created.key)
        let link = try XCTUnwrap(issue.fields.issuelinks?.first)
        try await c.deleteLink(id: link.id)
        let uploaded = try await c.uploadAttachment(created.key, data: Data("hello".utf8), filename: "note.txt")
        // As the page does: through the issue, which moves Server's links onto the site signed in through.
        issue = try await c.issue(created.key)
        let attachment = try XCTUnwrap(issue.fields.attachment?.first { $0.id == uploaded.first?.id })
        let bytes = try await c.data(for: attachment.content)
        XCTAssertEqual(bytes, Data("hello".utf8))
        try await c.deleteAttachment(id: attachment.id)
        let history = try await c.changelog(created.key)
        XCTAssertFalse(history.isEmpty)
        let picked = try await c.pickIssues(query: created.key)
        XCTAssertFalse(picked.isEmpty)
        _ = try await c.jqlAutocomplete()
        _ = try await c.favouriteFilters()
        let projects = try await c.projects()
        XCTAssertFalse(projects.isEmpty)
    }
}

/// A 700-point clip under a 52-point toolbar, over a 3000-point page: the page's top is at clip y -52 and 648 points show.
final class PageRevealTests: XCTestCase {
    /// A pull refreshes once, from the top only: a scroll thrown at the top from further down bounces as far.
    func testAPullRefreshesOnceFromTheTop() {
        let far = PullToRefresh.threshold
        XCTAssertTrue(PullToRefresh.fires(pull: far, fired: false, fromTop: true))
        XCTAssertFalse(PullToRefresh.fires(pull: far - 1, fired: false, fromTop: true))
        XCTAssertFalse(PullToRefresh.fires(pull: far + 40, fired: true, fromTop: true))
        XCTAssertFalse(PullToRefresh.fires(pull: far + 40, fired: false, fromTop: false))
        // The spinner comes up only inside a scroll, and then stays until the gap closes.
        XCTAssertTrue(PullToRefresh.shows(pull: 52, side: 16, live: true, shown: false))
        XCTAssertFalse(PullToRefresh.shows(pull: 52, side: 16, live: false, shown: false))
        XCTAssertTrue(PullToRefresh.shows(pull: 52, side: 16, live: false, shown: true))
        XCTAssertFalse(PullToRefresh.shows(pull: 20, side: 16, live: true, shown: true))
    }

    func y(_ r: CGRect, _ p: PageReveal.Placement, from clipY: CGFloat) -> CGFloat? {
        PageReveal.destination(
            showing: r, p, visible: CGRect(x: 0, y: clipY, width: 600, height: 700), top: 52, bottom: 0, page: 3000)
    }

    func testInViewWithRoomStays() {
        XCTAssertNil(y(CGRect(x: 0, y: 300, width: 600, height: 20), .middle, from: -52))
    }

    func testRowOffScreenOrTightAgainstAnEdgeIsCentred() {
        XCTAssertEqual(y(CGRect(x: 0, y: 1500, width: 600, height: 20), .middle, from: -52), 1510 - 324 - 52)
        // 8 points under the toolbar: in view, but cramped.
        XCTAssertEqual(y(CGRect(x: 0, y: 1060, width: 600, height: 20), .middle, from: 1000), 1070 - 324 - 52)
    }

    func testEditorNearThePageTopGoesToTheTop() {
        XCTAssertEqual(y(CGRect(x: 0, y: 200, width: 600, height: 1000), .start, from: 2000), -52)
    }

    func testEditorFarDownStopsAMarginUnderTheToolbar() {
        XCTAssertEqual(y(CGRect(x: 0, y: 2000, width: 600, height: 100), .start, from: -52), 2000 - 48 - 52)
    }

    func testScrollStopsAtThePageEnd() {
        XCTAssertEqual(y(CGRect(x: 0, y: 2980, width: 600, height: 20), .middle, from: -52), 3000 - 700)
    }

    /// CON-300: the comment box far down a long thread had left its frame, and M scrolled nowhere.
    func testATargetOffScreenIsSoughtWhereItWasLast() {
        let box = CGRect(x: 0, y: 27462, width: 600, height: 80)
        let card = CGRect(x: 0, y: 900, width: 600, height: 200)
        XCTAssertEqual(PageReveal.frame(of: ["composer"], laidOut: [:], last: ["composer": box]), box)
        XCTAssertNil(PageReveal.frame(of: ["composer"], laidOut: [:], last: [:]))
        // Laid out wins over last seen, the target over its card, and a laid-out card over the target's old place.
        let moved = box.offsetBy(dx: 0, dy: 400)
        XCTAssertEqual(PageReveal.frame(of: ["composer"], laidOut: ["composer": moved], last: ["composer": box]), moved)
        XCTAssertEqual(
            PageReveal.frame(of: ["status", "fields"], laidOut: ["status": box, "fields": card], last: [:]), box)
        XCTAssertEqual(
            PageReveal.frame(of: ["status", "fields"], laidOut: ["fields": card], last: ["status": box]), card)
        XCTAssertEqual(PageReveal.frame(of: ["status", "fields"], laidOut: [:], last: ["fields": card]), card)
    }

    /// From the page's top the box 27 000 points down is scrolled to, not focused where it stands.
    func testTheCommentBoxFarDownIsScrolledTo() {
        let box = CGRect(x: 0, y: 27462, width: 600, height: 80)
        let to = PageReveal.destination(
            showing: box, .middle, visible: CGRect(x: 0, y: -52, width: 600, height: 700), top: 52, bottom: 0,
            page: 28000)
        XCTAssertEqual(to, box.midY - 324 - 52)
    }
}

/// CON-300: a click on the description's or a comment's text left the single keys dead.
final class ShortcutTypingTests: XCTestCase {
    @MainActor func testTextBeingReadLeavesTheSingleKeysTheirs() {
        XCTAssertFalse(Shortcuts.isTyping(in: CommentTextView()))
        XCTAssertFalse(Shortcuts.isTyping(in: nil))
        XCTAssertFalse(Shortcuts.isTyping(in: NSView()))
    }

    @MainActor func testTextBeingWrittenKeepsItsLetters() {
        XCTAssertTrue(Shortcuts.isTyping(in: NSTextView()))
        let greyed = NSTextView()
        greyed.isEditable = false  // a comment box while its comment goes out
        XCTAssertTrue(Shortcuts.isTyping(in: greyed))
    }
}

final class TimeoutTests: XCTestCase {
    func testASlowTaskGivesWayAtTheLimit() async {
        let slow = Task<Int, Error> {
            try await Task.sleep(for: .seconds(10))
            return 1
        }
        let start = ContinuousClock.now
        let value = await IssueDetailStore.first(of: slow, within: .milliseconds(100))
        XCTAssertNil(value)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        slow.cancel()
    }

    func testAQuickTaskGivesItsValue() async {
        let value = await IssueDetailStore.first(of: Task<Int, Error> { 7 }, within: .seconds(5))
        XCTAssertEqual(value, 7)
    }
}

/// A list folds a subtask under its parent when it holds both; a board column folds it into the parent's card.
final class NestAndBoardColumnTests: XCTestCase {
    /// A Task in `status`, or a subtask of `parent`, updated `minute` minutes past nine.
    func issue(_ key: String, status: String = "1", parent: String? = nil, minute: Int = 0) throws -> Issue {
        let up = parent.map { #","parent":{"id":"\#($0)","key":"\#($0)","fields":{"summary":"p"}}"# } ?? ""
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(
            Issue.self,
            from: Data(
                #"{"id":"\#(key)","key":"\#(key)","fields":{"summary":"s","updated":"2026-10-05T09:\#(String(format: "%02d", minute)):00Z","status":{"id":"\#(status)","name":"S","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task","subtask":\#(parent != nil)}\#(up)}}"#
                    .utf8))
    }

    @MainActor func testOffscreenRowsKeepTheirHeightsWhenShown() throws {
        let session = Session(accounts: [])
        let state = AccountState(account: Account(site: URL(string: "https://sizing.invalid")!, email: "e", token: "t"))
        // On a plain and a Retina display, and at a zoom on each (CON-529).
        let sizers = ([1, 2, 1.1, 2.2, 2.6] as [CGFloat]).map { (pixels: $0, sizer: IssueRowSizer(pixels: $0)) }
        let visible = IssueTableRow()
        for (i, title) in [
            "Short", "مرحبا بكم في تجربة العناوين الطويلة", "Issue with an emoji 👩🏽‍💻 and a date",
            "日本語の文章と英語のテキストを混ぜる", "First\nsecond", "Title with a trailing space ", "Trailing line break\n",
            String(repeating: "A very long summary ", count: 10),
        ].enumerated() {
            var task = try issue("QA-\(i + 1)", parent: i.isMultiple(of: 2) ? "QA-99" : nil)
            task.fields.summary = title
            // A second account puts a ticket beside the status, including on rows scrolled into view (CON-539).
            for (inset, site, selected) in [
                (0, false, false), (1, false, false), (2, false, false), (0, true, false), (1, true, true),
            ] {
                let row = ListRowView(
                    d: DisplayRow(
                        row: ListRow(issue: task, state: state), continues: Array(repeating: false, count: inset)),
                    site: site, sort: .init(field: inset == 0 ? .due : .updated, descending: true),
                    selected: selected, emphasized: selected, above: false, below: false, expanded: false,
                    pending: false, stale: false, tips: false, toggle: nil)
                let edge =
                    (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)])
                    .width + 66
                for (pixels, sizer) in sizers {
                    visible.show(
                        TableCell(content: .issue(row), separator: true, session: session, pixels: pixels), id: row.d.id
                    )
                    for width: CGFloat in [edge - 0.5, edge, edge + 0.5, 420, 425.5, 650] {
                        XCTAssertEqual(
                            sizer.height(row, width: width), visible.height(width: width), accuracy: 0.001,
                            "\(title) at \(width), \(pixels) pixels to a point, site \(site), selected \(selected)")
                    }
                }
            }
        }
    }

    @MainActor func testEditsKeepVisibleAndFoldedChildrenInSyncAndRebuildWhenTheyMove() throws {
        let state = AccountState(account: Account(site: URL(string: "https://list.invalid")!, email: "e", token: "t"))
        for folded in [true, false] {
            let store = IssueListStore()
            var epic = try issue("A-1", minute: 5)
            epic.fields.issuetype.hierarchyLevel = 1
            var child = try issue("A-2", parent: "A-1", minute: 20)
            child.fields.issuetype = try issue("A-2").fields.issuetype
            store.rows = try [epic, child, issue("A-3", minute: 30)].map { ListRow(issue: $0, state: state) }
            let target = store.rows[1].target
            let toggled: Set<String> = folded ? [store.rows[0].foldID] : []
            func check() {
                let fresh = DisplayRow.nest(store.rows, toggled: toggled, sort: store.shown.sort)
                XCTAssertEqual(store.displayRows(toggled: toggled), fresh)
            }
            check()
            store.patch([target]) { $0.fields.watches = Watches(watchCount: 1, isWatching: true) }
            check()
            var later = try issue("A-2", parent: "A-1", minute: 45)
            later.fields.issuetype = child.fields.issuetype
            store.apply(.init(targets: [target], change: { [later] in $0 = later }))
            check()
            store.patch([target]) { $0.fields.parent = nil }
            check()
            store.patch([target]) { $0.fields.issuetype.hierarchyLevel = 1 }
            check()
        }
    }

    @MainActor func testEpicFoldsSurviveReopeningByAccountAndLeaveSubtasksTemporary() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func rows(_ site: String) throws -> [ListRow] {
            let state = AccountState(
                account: Account(site: URL(string: "https://\(site).invalid")!, email: "e", token: "t"))
            var epic = try issue("QA-1")
            epic.fields.issuetype.hierarchyLevel = 1
            var task = try issue("QA-2", parent: "QA-1")
            task.fields.issuetype = try issue("QA-2").fields.issuetype
            return try [epic, task, issue("QA-3", parent: "QA-2")].map { ListRow(issue: $0, state: state) }
        }
        func visible(_ store: IssueListStore) -> [String] {
            store.displayRows(toggled: store.toggled).map(\.id)
        }
        let first = IssueListStore(defaults: defaults)
        let otherWindow = IssueListStore(defaults: defaults)
        let a = try rows("a")
        let b = try rows("b")
        first.rows = a
        XCTAssertEqual(visible(first), [a[0].id, a[1].id])
        first.toggleFold(a[1])
        XCTAssertEqual(visible(first), a.map(\.id))
        first.toggleFold(a[0])
        XCTAssertEqual(visible(first), [a[0].id])
        let reopened = IssueListStore(defaults: defaults)
        reopened.rows = try rows("a") + rows("b")
        XCTAssertEqual(visible(reopened), [a[0].id, b[0].id, b[1].id])
        otherWindow.toggleFold(b[0])
        reopened.toggleFold(reopened.rows[0])
        let again = IssueListStore(defaults: defaults)
        again.rows = a + b
        XCTAssertEqual(visible(again), [a[0].id, a[1].id, b[0].id])
    }

    @MainActor func testSearchFoldsNeverHideMatchesInTheNextSearchOrChangeSavedEpics() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AccountState(account: Account(site: URL(string: "https://qa.invalid")!, email: "e", token: "t"))
        var epic = try issue("QA-1")
        epic.fields.issuetype.hierarchyLevel = 1
        let row = ListRow(issue: epic, state: state)
        let store = IssueListStore(defaults: defaults)
        store.toggleFold(row)
        var filters = ListFilters()
        filters.text = "first"
        await store.load(filters, accounts: [])
        XCTAssertTrue(store.toggled.isEmpty)
        store.toggleFold(row)
        XCTAssertTrue(store.toggled.contains(row.foldID))
        filters.text = "second"
        await store.load(filters, accounts: [])
        XCTAssertTrue(store.toggled.isEmpty)
        await store.load(ListFilters(), accounts: [])
        XCTAssertTrue(store.toggled.contains(row.foldID))
        XCTAssertEqual(IssueListStore(defaults: defaults).toggled, store.toggled)
    }

    @MainActor func testEpicBranchesFollowSiblingOrderAndStandaloneTasksStayAtTheRoot() throws {
        let state = AccountState(
            account: Account(site: URL(string: "https://a.atlassian.net")!, email: "e", token: "t"))
        var epic = try issue("A-1", minute: 5)
        epic.fields.issuetype.hierarchyLevel = 1
        func task(_ key: String, _ date: Int) throws -> Issue {
            var child = try issue(key, parent: "A-1", minute: date)
            child.fields.issuetype = try issue(key).fields.issuetype
            return child
        }
        let rows = try [
            issue("A-2", minute: 40), task("A-3", 30), task("A-4", 10), epic,
            issue("A-5", parent: "A-4", minute: 50), issue("A-6", minute: 1),
        ].map { ListRow(issue: $0, state: state) }
        let sort = ListFilters.Sort(field: .updated, descending: true)
        let visible = DisplayRow.nest(rows, toggled: [], sort: sort)
        XCTAssertEqual(visible.map(\.row.issue.key), ["A-1", "A-4", "A-3", "A-2", "A-6"])
        XCTAssertEqual(visible.map(\.depth), [0, 1, 1, 0, 0])
        XCTAssertEqual(visible.map(\.continues), [[], [true], [false], [], []])
        XCTAssertTrue(visible.allSatisfy { $0.parentCrumb == nil })
        let open = DisplayRow.nest(rows, toggled: [rows[2].id], sort: sort)
        XCTAssertEqual(open.map(\.depth), [0, 1, 2, 1, 0, 0])
        XCTAssertEqual(open.map(\.continues), [[], [true], [true, false], [false], [], []])
        let reversed = DisplayRow.nest(rows, toggled: [rows[2].id], sort: .init(field: .updated, descending: false))
        XCTAssertEqual(reversed.map(\.row.issue.key), ["A-6", "A-2", "A-1", "A-3", "A-4", "A-5"])
        XCTAssertEqual(reversed.map(\.continues), [[], [], [], [true], [false], [false, false]])
        let closed = DisplayRow.nest(rows, toggled: [rows[2].foldID, rows[3].foldID], sort: sort)
        XCTAssertEqual(closed.map(\.row.issue.key), ["A-1", "A-2", "A-6"])
        XCTAssertTrue(closed.allSatisfy { $0.continues.isEmpty })
        let server = DisplayRow.nest(rows, toggled: [], sort: .init(field: .created, descending: true))
        XCTAssertEqual(server.map(\.row.issue.key), ["A-2", "A-1", "A-3", "A-4", "A-6"])
        let other = AccountState(
            account: Account(site: URL(string: "https://b.atlassian.net")!, email: "e", token: "t"))
        let partial = [rows[1], ListRow(issue: epic, state: other)]
        let before = DisplayRow.nest(partial, toggled: [], sort: sort)
        XCTAssertEqual(before.first?.parentCrumb?.key, "A-1")
        let after = DisplayRow.nest(partial + [rows[3]], toggled: [], sort: sort)
        XCTAssertEqual(after.map(\.id), [rows[3].id, rows[1].id, partial[1].id])
        XCTAssertNil(after[1].parentCrumb)
    }

    @MainActor func testSubtasksFoldUnderAParentInTheListAndCarryItUpTheUpdatedOrder() throws {
        let state = AccountState(
            account: Account(site: URL(string: "https://a.atlassian.net")!, email: "e", token: "t"))
        // A-3 is A-2's subtask and was touched last; A-4's parent A-9 is not in the list.
        let rows = try [
            issue("A-1", minute: 30), issue("A-2", minute: 10), issue("A-3", parent: "A-2", minute: 50),
            issue("A-4", parent: "A-9", minute: 20),
        ].map { ListRow(issue: $0, state: state) }
        let byUpdate = ListFilters.Sort(field: .updated, descending: true)
        let folded = DisplayRow.nest(rows, toggled: [], sort: byUpdate)
        XCTAssertEqual(folded.map(\.row.issue.key), ["A-2", "A-1", "A-4"], "A-2 moves up with its subtask")
        XCTAssertEqual(folded.map(\.depth), [0, 0, 0])
        XCTAssertEqual(folded.first?.children.map(\.issue.key), ["A-3"])
        let open = DisplayRow.nest(rows, toggled: ["\(state.id)|A-2"], sort: byUpdate)
        XCTAssertEqual(open.map(\.row.issue.key), ["A-2", "A-3", "A-1", "A-4"])
        XCTAssertEqual(open.map(\.depth), [0, 1, 0, 0])
        let byCreated = ListFilters.Sort(field: .created, descending: true)
        XCTAssertEqual(
            DisplayRow.nest(rows, toggled: [], sort: byCreated).map(\.row.issue.key), ["A-1", "A-2", "A-4"],
            "any other order is the server's")
        // A-4, marked done while selected, stays greyed where it was though its fresh copy was touched last.
        let done = rows.dropLast() + [ListRow(issue: try issue("A-4", parent: "A-9", minute: 59), state: state)]
        XCTAssertEqual(DisplayRow.nest(Array(done), toggled: [], sort: byUpdate).first?.row.issue.key, "A-4")
        XCTAssertEqual(
            DisplayRow.nest(Array(done), toggled: [], sort: byUpdate, stale: ["\(state.id)|A-4"]).map(\.row.issue.key),
            ["A-2", "A-1", "A-4"], "a greyed row keeps its place")
    }

    /// Rows that tie on the update keep the order they came in, Jira's within an account (key descending, here)
    /// and the merge's across accounts: their ids compared as text put KAN-88 between KAN-879 and KAN-883 (CON-245).
    @MainActor func testRowsThatTieKeepJirasOrder() throws {
        let site = { (h: String) in
            AccountState(account: Account(site: URL(string: "https://\(h).atlassian.net")!, email: "e", token: "t"))
        }
        let (a, b) = (site("a"), site("b"))
        let rows = try [
            ListRow(issue: issue("KAN-883", minute: 5), state: a),
            ListRow(issue: issue("KAN-879", minute: 5), state: a),
            ListRow(issue: issue("KAN-88", minute: 5), state: a), ListRow(issue: issue("KAN-9", minute: 5), state: b),
            ListRow(issue: issue("KAN-1", minute: 1), state: b), ListRow(issue: issue("KAN-2", minute: 5), state: a),
        ]
        for descending in [true, false] {
            XCTAssertEqual(
                DisplayRow.nest(rows, toggled: [], sort: .init(field: .updated, descending: descending))
                    .map(\.row.issue.key),
                descending
                    ? ["KAN-883", "KAN-879", "KAN-88", "KAN-9", "KAN-2", "KAN-1"]
                    : ["KAN-1", "KAN-883", "KAN-879", "KAN-88", "KAN-9", "KAN-2"])
        }
    }

    @MainActor func testGroupedCardsKeepTheHeightOfWrappedDetails() throws {
        let session = Session(accounts: [])
        func height(_ key: String, deferred: Bool) throws -> CGFloat {
            var task = try issue(key)
            task.fields.priority = Priority(id: "3", name: "Medium", iconUrl: nil)
            let card = BoardCard(issue: task, deferred: deferred)
                .environment(session).frame(width: 256).fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: card).fittingSize.height
        }
        let wide = String(repeating: "LONGKEY", count: 8) + "-123456"
        XCTAssertGreaterThan(try height(wide, deferred: false), try height("QA-1", deferred: false))
        for key in ["QA-1", "PROJECT-1234", wide, String(repeating: "日本語", count: 15) + "-1"] {
            XCTAssertEqual(try height(key, deferred: true), try height(key, deferred: false), key)
        }
    }

    @MainActor func testAColumnHoldsItsStatusesAndFoldsOnlySubtasksWhoseParentIsOnTheBoard() throws {
        let store = BoardStore()
        // A-3's parent A-2 sits in another column; A-4's parent A-9 is not on the board.
        store.issues = try [
            issue("A-1"), issue("A-2", status: "2"), issue("A-3", parent: "A-2"), issue("A-4", parent: "A-9"),
        ]
        let column = BoardConfiguration.Column(
            name: "To Do", statuses: [.init(id: "1"), .init(id: "3")], min: nil, max: nil)
        store.config = BoardConfiguration(type: "kanban", columnConfig: .init(columns: [column]))
        let ada = try JSONDecoder().decode(
            JiraUser.self, from: Data(#"{"accountId":"ada","displayName":"Ada"}"#.utf8))
        for i in 2...3 { store.issues[i].fields.assignee = ada }
        func cards(_ s: Swimlanes) -> [[String]] { store.lanes(s).map { $0.columns[0].map(\.key) } }
        XCTAssertEqual(cards(.parent), [["A-3"], ["A-4"], ["A-1"]])
        XCTAssertEqual(cards(.none), [["A-1", "A-4"]])
        XCTAssertEqual(cards(.assignee), [["A-4"], ["A-1"]], "the parent counts from the board")
    }
}

final class JQLDetectionTests: XCTestCase {
    func testOnlyJQLShapedTextIsRawJQL() {
        for q in [
            "status = Done", "status=Done", "project = \"IN\" ORDER BY updated DESC", "assignee in (a,b)",
            "issuekey IN issueHistory()", "sprint in openSprints()", "labels is EMPTY", "resolution is not empty",
            "text ~ \"login\"", "summary !~ x", "created >= -1d", "order by created", "(a = 1 or b = 2)",
            "cf[10100] in (x)", "status = Done order by created",
        ] {
            XCTAssertTrue(ListFilters.looksLikeJQL(q), q)
        }
        // "in" and "is" are plain words too; an issue key is isKey's.
        for q in [
            "sign in", "login is broken", "check in with team", "what is this", "in progress", "is it done",
            "billing engine", "ES-12",
        ] {
            XCTAssertFalse(ListFilters.looksLikeJQL(q), q)
        }
    }

    func testPlainWordsSearchTextAndJQLPassesThrough() {
        var f = ListFilters()
        f.status = .any
        f.text = "sign in"
        XCTAssertEqual(f.jql, "(text ~ \"sign in\" OR text ~ \"sign in*\") ORDER BY updated DESC")
        f.text = "status = Done"
        XCTAssertEqual(f.jql, "status = Done")
    }
}

final class LabelMatchTests: XCTestCase {
    func testStartsWithThenWordThenContainsEachAlphabetical() {
        let all = ["boards", "composer", "qa-scratch", "security", "sidebar", "sync", "notifications", "Status"]
        let expected = ["security", "sidebar", "Status", "sync", "qa-scratch", "boards"]
        XCTAssertEqual(Labels.matches("s", in: all, excluding: []), expected)
        XCTAssertEqual(Labels.matches("S", in: all, excluding: []), expected)
        XCTAssertEqual(Labels.matches("x", in: all, excluding: []), [])
        XCTAssertEqual(Labels.matches(" ", in: all, excluding: []), [])
        XCTAssertEqual(
            Labels.matches("s", in: all, excluding: ["security", "sync"]),
            ["sidebar", "Status", "qa-scratch", "boards", "composer", "notifications"])
        // The site's list plus Server's answer for the prefix may name a label twice.
        XCTAssertEqual(
            Labels.matches("dc", in: ["dc-test", "old-dc", "dc-test"], excluding: []), ["dc-test", "old-dc"])
    }

    func testParseSplitsOnCommasAndTurnsSpacesIntoDashes() {
        XCTAssertEqual(Labels.parse("a, b c,,"), ["a", "b-c"])
    }
}

final class IssueTableTests: XCTestCase {
    /// The table's rows follow the list by steps the outline view takes one after another; a page landing is one
    /// insert and an edited row gone to the top is one move, the glide.
    func testStepsTakeTheRowsToTheirNewOrder() {
        typealias Table = IssueTable.Coordinator
        func run(_ old: [String], _ new: [String]) -> [String] {
            var rows = old
            for step in Table.steps(from: old, to: new)! {
                switch step {
                case .remove(let r): rows = rows.indices.filter { !r.contains($0) }.map { rows[$0] }
                case .move(let a, let b): rows.insert(rows.remove(at: a), at: b)
                case .insert(let r): rows.insert(contentsOf: new[r], at: r.lowerBound)
                }
            }
            return rows
        }
        XCTAssertEqual(
            Table.steps(from: ["a", "b", "~spinner"], to: ["a", "b", "c", "d"]), [.remove([2]), .insert(2..<4)])
        XCTAssertEqual(Table.steps(from: ["a", "b", "c", "d"], to: ["c", "a", "b", "d"]), [.move(2, 0)])
        XCTAssertEqual(Table.steps(from: ["a", "b"], to: ["a", "b"]), [])
        XCTAssertEqual(Table.steps(from: [], to: ["a", "b"]), [.insert(0..<2)])
        XCTAssertEqual(Table.steps(from: ["a", "x", "b"], to: ["a", "b"]), [.remove([1])])
        var g = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let old = (0..<Int.random(in: 0...12, using: &g)).map { "r\($0)" }
            let added = (0..<Int.random(in: 0...4, using: &g)).map { "n\($0)" }
            let new = (old.filter { _ in Bool.random(using: &g) } + added).shuffled(using: &g)
            XCTAssertEqual(run(old, new), new, "\(old) → \(new)")
        }
        // A whole list sorted anew is too many moves to take one by one: the table reloads instead.
        XCTAssertNil(Table.steps(from: ["a", "b", "c", "d"], to: ["d", "c", "b", "a"], moves: 2))
        XCTAssertEqual(Table.steps(from: ["a", "b", "c", "d"], to: ["c", "a", "b", "d"], moves: 1), [.move(2, 0)])
    }

    /// In a list loaded whole, a row not measured yet stands at the mean of the measured ones, in whole points, and
    /// keeps the height it was first given until it is measured: a stand-in that followed the mean moved every row
    /// below it.
    @MainActor func testAnUnmeasuredRowStandsAtTheMeanItWasFirstGiven() throws {
        typealias Table = IssueTable.Coordinator
        let c = Table()
        let height = { (id: String) in c.outlineView(NSOutlineView(), heightOfRowByItem: Table.Item(id)) }
        c.record("a", Table.RowKey(), 400, 56)
        c.record("b", Table.RowKey(), 400, 72)
        XCTAssertEqual(height("x"), 64)
        c.record("c", Table.RowKey(), 400, 57)
        XCTAssertEqual(height("x"), 64, "given once")
        XCTAssertEqual(height("y"), 62)
        c.record("b", Table.RowKey(), 400, 56)  // measured again: counted once
        XCTAssertEqual(height("z"), 56)
    }

    /// A run of selected rows is one block: no line at its rows or over its first, and none under the last row.
    /// A row is at the height it was last measured at, whatever width or content that was for, else the estimate.
    @MainActor func testARowIsAtItsLastMeasureElseTheEstimate() {
        typealias Table = IssueTable.Coordinator
        let c = Table()
        c.heights["a"] = (Table.RowKey(), -1, 72)
        XCTAssertEqual(c.outlineView(NSOutlineView(), heightOfRowByItem: Table.Item("a")), 72)
        XCTAssertEqual(c.outlineView(NSOutlineView(), heightOfRowByItem: Table.Item("b")), IssueTable.estimate)
    }

    /// A row is measured again for what moves its height (its summary, its date, its place), not for its status.
    @MainActor func testARowIsMeasuredAgainForItsSummaryNotItsStatus() throws {
        let st = AccountState(account: Account(site: URL(string: "https://a.atlassian.net")!, email: "e", token: "t"))
        func row(_ summary: String, _ status: String, _ second: Int) throws -> DisplayRow {
            let issue = try st.client.decoder.decode(
                Issue.self,
                from: Data(
                    #"{"id":"1","key":"A-1","fields":{"summary":"\#(summary)","updated":"2026-10-05T09:00:\#(String(format: "%02d", second)).000Z","status":{"id":"1","name":"\#(status)","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"}}}"#
                        .utf8))
            return DisplayRow(row: ListRow(issue: issue, state: st))
        }
        let key = IssueTable.Coordinator.key
        XCTAssertEqual(key(try row("Fix it", "To Do", 1)), key(try row("Fix it", "Doing", 1)))
        XCTAssertNotEqual(key(try row("Fix it", "To Do", 1)), key(try row("Fix it now", "To Do", 1)))
        XCTAssertNotEqual(key(try row("Fix it", "To Do", 1)), key(try row("Fix it", "To Do", 2)))
    }

    /// A measured row the table holds at another height is told again, against the height the table was given, not
    /// the last measure: rows the table took at the estimate stayed squashed when the measure was compared with itself.
    /// A row the table has not asked for yet takes its measure when it does.
    func testRowsTheTableHasAtAnotherHeightAreToldAgain() {
        let told: [CGFloat?] = [24, 24, 56, nil]
        let changes = { IssueTable.Coordinator.changes($0) { told[$0] } }
        XCTAssertEqual(changes([(0, 56), (1, 56), (2, 56), (3, 72)]), [0, 1])
        XCTAssertEqual(changes([(2, 56)]), [])
    }

    /// The table takes a row's measure only when told: asked again, it gets the height it was given last.
    @MainActor func testTheTableKeepsTheHeightItWasGivenUntilTold() {
        typealias Table = IssueTable.Coordinator
        let c = Table()
        let height = { (id: String) in c.outlineView(NSOutlineView(), heightOfRowByItem: Table.Item(id)) }
        c.heights["a"] = (Table.RowKey(), 400, 56)
        XCTAssertEqual(height("a"), 56)
        c.record("a", Table.RowKey(), 400, 72)
        XCTAssertEqual(height("a"), 56, "measured since, not told yet")
    }

    /// While rows change around it, the window holds the first row under the toolbar and chips where it is, or the
    /// list's end once End was pressed or the reader is within a row of it; nothing at the top, where rows that come
    /// in above push the others down, or while every row fits.
    func testTheWindowHoldsItsFirstRowOrTheEnd() {
        typealias Table = IssueTable.Coordinator
        let visible = [
            (id: "a", frame: NSRect(x: 0, y: 400, width: 420, height: 56)),
            (id: "b", frame: NSRect(x: 0, y: 456, width: 420, height: 72)),
            (id: "c", frame: NSRect(x: 0, y: 528, width: 420, height: 56)),
        ]
        // 89 points of toolbar and chips over the rows: "a" ends under them, "b" is the first row in sight.
        let mid = NSRect(x: 0, y: 380, width: 420, height: 700)
        XCTAssertEqual(
            Table.anchor(clip: mid, inset: 89, height: 10_000, pinned: false, visible: visible), .row("b", 76))
        XCTAssertEqual(Table.anchor(clip: mid, inset: 89, height: 10_000, pinned: true, visible: visible), .end)
        let nearEnd = NSRect(x: 0, y: 9_250, width: 420, height: 700)  // 50 points short of the end, the last row 56
        XCTAssertEqual(Table.anchor(clip: nearEnd, inset: 89, height: 10_000, pinned: false, visible: visible), .end)
        XCTAssertNotEqual(
            Table.anchor(clip: nearEnd, inset: 89, height: 10_000, pinned: false, settled: false, visible: visible),
            .end, "a list still coming in ends where its rows so far stop")
        let top = NSRect(x: 0, y: -89, width: 420, height: 700)
        XCTAssertNil(Table.anchor(clip: top, inset: 89, height: 10_000, pinned: false, visible: visible))
        XCTAssertNil(Table.anchor(clip: mid, inset: 89, height: 600, pinned: true, visible: visible))
        // Rows above "b" grew by 40: the window moves down with it; the end follows the document, kept inside it.
        let grown = { (id: String) in id == "b" ? NSRect(x: 0, y: 496, width: 420, height: 72) : nil }
        XCTAssertEqual(Table.origin(for: .row("b", 76), frame: grown, height: 10_040, clip: 700, inset: 89), 420)
        XCTAssertEqual(Table.origin(for: .end, frame: grown, height: 10_040, clip: 700, inset: 89), 9_340)
        XCTAssertNil(Table.origin(for: .row("gone", 0), frame: grown, height: 10_040, clip: 700, inset: 89))
        XCTAssertEqual(Table.origin(for: .end, frame: grown, height: 300, clip: 700, inset: 89), -89)
    }

    /// A list opens on the first row of its place that is still there with the next one right under it, at that row's
    /// offset: an issue edited away since (to the top, or out of the list) takes the window nowhere. The end stays the
    /// end; with none of its rows left, or no place, the list opens at its top.
    func testAListOpensOnTheRowItWasLeftOn() {
        typealias Table = IssueTable.Coordinator
        let place: [Table.Anchor] = [.row("a", -5), .row("b", 51), .row("c", 107)]
        XCTAssertEqual(Table.restored(place, in: ["x", "a", "b", "c", "y"]), .row("a", -5))
        XCTAssertEqual(Table.restored(place, in: ["a", "x", "y", "b", "c"]), .row("b", 51), "a went to the top")
        XCTAssertEqual(Table.restored(place, in: ["x", "b", "c"]), .row("b", 51), "a left the list")
        XCTAssertEqual(Table.restored(place, in: ["a", "c", "x"]), .row("a", -5), "b left the list, c is under a")
        XCTAssertEqual(Table.restored(place, in: ["x", "c"]), .row("c", 107))
        XCTAssertEqual(Table.restored(place, in: ["a", "n", "b", "c"]), .row("b", 51), "an issue came in under a")
        XCTAssertNil(Table.restored(place, in: ["x", "y"]))
        XCTAssertNil(Table.restored([], in: ["x", "y"]))
        XCTAssertEqual(Table.restored([.end], in: ["x"]), .end)
        XCTAssertEqual(Table.origin(for: .top, frame: { _ in nil }, height: 10_000, clip: 700, inset: 89), -89)
        // The memory keeps places in the defaults as JSON.
        let data = try! JSONEncoder().encode(place + [.end, .top])
        XCTAssertEqual(try! JSONDecoder().decode([Table.Anchor].self, from: data), place + [.end, .top])
        // A typed search over the same JQL is a list of its own.
        let id = UUID()
        XCTAssertNotEqual(ListKey(accounts: [id], jql: "j"), ListKey(accounts: [id], jql: "j", typed: true))
        // Places kept before CON-523 have the accounts in the sidebar's order of the day.
        let other = UUID()
        let kept = Data(#"{"accounts":["\#(other)","\#(id)"],"jql":"j","typed":false}"#.utf8)
        XCTAssertEqual(try! JSONDecoder().decode(ListKey.self, from: kept), ListKey(accounts: [id, other], jql: "j"))
    }

    /// While rows change, the window holds a row that keeps its place among the rows both orders have, not one an edit
    /// moved away, nor the rows it left; a row gone or come in between moves nothing. When every row moved, any row
    /// still there does.
    func testTheWindowHoldsARowThatKeptItsPlace() {
        typealias Table = IssueTable.Coordinator
        let old = ["a", "b", "c", "d", "e", "f", "g", "h"]
        XCTAssertEqual(Table.staying(0..<8, of: old, in: old), Set(old))
        XCTAssertEqual(
            Table.staying(0..<8, of: old, in: ["c", "a", "b", "d", "e", "f", "g", "h"]), ["e", "f", "g", "h"])
        XCTAssertEqual(Table.staying(0..<4, of: ["a", "b", "c", "d"], in: ["a", "c", "d"]), ["a", "c", "d"])
        XCTAssertEqual(Table.staying(0..<3, of: ["a", "b", "c"], in: ["a", "x", "b", "c"]), ["a", "b", "c"])
        XCTAssertEqual(Table.staying(0..<3, of: ["a", "b", "c"], in: ["c", "b", "a"]), ["a", "b", "c"])
        XCTAssertEqual(Table.staying(2..<4, of: old, in: old), ["c", "d"])
    }

    func testSeparatorsStopAtSelectedRowsAndTheLastRow() {
        let selected: Set<Int> = [1, 2, 3]
        let lines = (0..<6).map { IssueTable.Coordinator.separates($0, of: 6, selected: selected.contains) }
        XCTAssertEqual(lines, [false, false, false, false, true, false])
        XCTAssertFalse(IssueTable.Coordinator.separates(0, of: 1) { _ in false })
    }

    /// Sorted by update, a parent whose subtask was touched last comes first with it; equal dates keep id order.
    @MainActor func testAParentSortsByItsLatestSubtask() throws {
        let st = AccountState(account: Account(site: URL(string: "https://a.atlassian.net")!, email: "e", token: "t"))
        func row(_ key: String, _ second: Int, parent: String? = nil) throws -> ListRow {
            let parentJSON = parent.map { #","parent":{"id":"9","key":"\#($0)","fields":{"summary":"p"}}"# } ?? ""
            let issue = try st.client.decoder.decode(
                Issue.self,
                from: Data(
                    #"{"id":"1","key":"\#(key)","fields":{"summary":"s","updated":"2026-10-05T09:00:\#(String(format: "%02d", second)).000Z","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task","subtask":\#(parent != nil)}\#(parentJSON)}}"#
                        .utf8))
            return ListRow(issue: issue, state: st)
        }
        let rows = [try row("A-2", 20), try row("A-3", 20), try row("A-1", 10), try row("A-4", 30, parent: "A-1")]
        let sort = ListFilters.Sort(field: .updated, descending: true)
        let nested = DisplayRow.nest(rows, toggled: [], sort: sort)
        XCTAssertEqual(nested.map(\.row.issue.key), ["A-1", "A-2", "A-3"])
        XCTAssertEqual(nested.first?.children.map(\.issue.key), ["A-4"])
        XCTAssertEqual(
            DisplayRow.nest(rows, toggled: ["\(st.id)|A-1"], sort: sort).map(\.row.issue.key),
            ["A-1", "A-4", "A-2", "A-3"])
    }
}

/// The changes of 29–30 October: a sort's words and starting direction, statuses as a board reads, children's
/// orders, a count named by the issues alone, and an account whose token Jira rejects.
final class SortWordsAndSignInTests: XCTestCase {
    typealias Field = ListFilters.Sort.Field

    /// Due dates, types and statuses start ascending; the menu names each direction in the field's own words.
    func testEachFieldStartsInItsOwnDirectionAndNamesIt() {
        XCTAssertEqual(Field.allCases.filter { !$0.startsDescending }, [.due, .type, .status])
        XCTAssertEqual(Field.updated.direction(descending: true), "Newest first")
        XCTAssertEqual(Field.viewed.direction(descending: false), "Oldest first")
        XCTAssertEqual(Field.due.direction(descending: false), "Earliest first")
        XCTAssertEqual(Field.priority.direction(descending: true), "Highest first")
        XCTAssertEqual(Field.key.direction(descending: false), "A to Z")
        XCTAssertEqual(Field.key.direction(descending: true), "Z to A")
        XCTAssertEqual(Field.type.direction(descending: false), "A to Z")
        XCTAssertEqual(Field.status.direction(descending: false), "Yet To Do first")
        XCTAssertEqual(Field.status.direction(descending: true), "Completed first")
        // A status sort asks Jira for its category first; status, type and priority end on the key (CON-346).
        XCTAssertEqual(
            ListFilters.Sort(field: .status, descending: true).clause, "statusCategory DESC, status DESC, key DESC")
        XCTAssertEqual(ListFilters.Sort(field: .type, descending: false).clause, "issuetype ASC, key DESC")
        XCTAssertEqual(ListFilters.Sort(field: .updated, descending: true).clause, "updated DESC")
        // Equal statuses: the newer key first, whatever the ids say and whichever way the sort runs.
        let tie = { (key: String, id: String) in
            try! JSONDecoder().decode(Issue.self, from: Data(issueJSON(key, id: id).utf8))
        }
        for descending in [true, false] {
            let sort = ListFilters.Sort(field: .status, descending: descending)
            XCTAssertTrue(sort.areInOrder(tie("QA-10", "5"), tie("QA-9", "70")))
            XCTAssertFalse(sort.areInOrder(tie("QA-9", "70"), tie("QA-10", "5")))
        }
        XCTAssertEqual(ListFilters.Sort(field: .due, descending: false).clause, "duedate ASC")
        XCTAssertEqual(ListFilters.Sort(field: .viewed, descending: true).clause, "lastViewed DESC")
    }

    func testStatusesReadAsABoardByNameWithinAndUnknownOnesWithTheWorkInProgress() {
        func s(_ name: String, _ category: String) -> Status {
            Status(id: name, name: name, statusCategory: StatusCategory(key: category, name: category))
        }
        XCTAssertEqual(Status.compare(s("To Do", "new"), s("Done", "done")), .orderedAscending)
        XCTAssertEqual(Status.compare(s("Done", "done"), s("In Progress", "indeterminate")), .orderedDescending)
        XCTAssertEqual(
            Status.compare(s("In Review", "indeterminate"), s("In Progress", "indeterminate")), .orderedDescending)
        XCTAssertEqual(Status.compare(s("Open", "new"), s("Open", "new")), .orderedSame)
        // Jira's "undefined" category, and no status at all, sit among the work in progress.
        XCTAssertEqual(Status.compare(nil, s("To Do", "new")), .orderedDescending)
        XCTAssertEqual(Status.compare(nil, s("Done", "done")), .orderedAscending)
        XCTAssertEqual(Status.compare(s("Odd", "undefined"), s("Zzz", "indeterminate")), .orderedAscending)
    }

    /// Subtasks come in Jira's rank: `ordered` keeps a tie's order either way, where the lists' `areInOrder` breaks
    /// it by key.
    func testOrderedKeepsTiesInBothDirections() throws {
        func issue(_ key: String, _ category: String) throws -> Issue {
            try JSONDecoder().decode(
                Issue.self,
                from: Data(
                    #"{"id":"\#(key)","key":"\#(key)","fields":{"summary":"s","status":{"id":"1","name":"S","statusCategory":{"key":"\#(category)","name":"c"}},"issuetype":{"id":"1","name":"Task"}}}"#
                        .utf8))
        }
        let rows = [try issue("A-3", "new"), try issue("A-1", "done"), try issue("A-2", "new")]
        let asc = ListFilters.Sort(field: .status, descending: false)
        let desc = ListFilters.Sort(field: .status, descending: true)
        XCTAssertEqual(asc.ordered(rows, by: asc.compare).map(\.key), ["A-3", "A-2", "A-1"])
        XCTAssertEqual(desc.ordered(rows, by: desc.compare).map(\.key), ["A-1", "A-3", "A-2"])
        XCTAssertEqual(rows.sorted(by: asc.areInOrder).map(\.key), ["A-3", "A-2", "A-1"])
    }

    func testChildSortsSurviveTheTripThroughDefaultsAndShrugOffGarbage() throws {
        XCTAssertEqual(ChildSorts.standard, .init(field: .status, descending: false))
        XCTAssertTrue(ChildSorts.decode(Data()).isEmpty)
        XCTAssertTrue(ChildSorts.decode(Data("nonsense".utf8)).isEmpty)
        let saved = ["QA-18": ListFilters.Sort(field: .priority, descending: true)]
        XCTAssertEqual(ChildSorts.decode(try JSONEncoder().encode(saved)), saved)
    }

    /// An epic, or a type above one, takes child issues under ⇧⌘N; everything else takes subtasks.
    func testAnEpicOrAnythingAboveOneTakesChildrenNotSubtasks() throws {
        func issue(level: Int?) throws -> Issue {
            let l = level.map(String.init) ?? "null"
            return try JSONDecoder().decode(
                Issue.self,
                from: Data(
                    #"{"id":"1","key":"A-1","fields":{"summary":"s","status":{"id":"1","name":"S","statusCategory":{"key":"new","name":"c"}},"issuetype":{"id":"1","name":"T","hierarchyLevel":\#(l)}}}"#
                        .utf8))
        }
        XCTAssertTrue(try issue(level: 1).isEpic)
        XCTAssertTrue(try issue(level: 2).isEpic)
        XCTAssertFalse(try issue(level: 0).isEpic)
        XCTAssertFalse(try issue(level: -1).isEpic)
        XCTAssertFalse(try issue(level: nil).isEpic)
    }

    /// ⇧⌘N's window offers the types one level under its parent, by level on Cloud and by the subtask flag on Server.
    @MainActor func testANewChildOffersOnlyTheTypesALevelUnderItsParent() {
        func type(_ name: String, _ level: Int?, subtask: Bool = false) -> IssueType {
            IssueType(id: name, name: name, iconUrl: nil, subtask: subtask, hierarchyLevel: level)
        }
        let cloud = [type("Epic", 1), type("Task", 0), type("Story", 0), type("Subtask", -1, subtask: true)]
        let names = { (all: [IssueType], level: Int?) in CreateIssueModel.types(all, under: level).map(\.name) }
        XCTAssertEqual(names(cloud, nil), ["Epic", "Task", "Story", "Subtask"])
        XCTAssertEqual(names(cloud, 1), ["Task", "Story"])
        XCTAssertEqual(names(cloud, 0), ["Subtask"])
        // Nothing goes under a subtask.
        XCTAssertEqual(names(cloud, -1), [])
        let server = [type("Task", nil), type("Sub-task", nil, subtask: true)]
        XCTAssertEqual(names(server, 0), ["Sub-task"])
    }

    /// A count is kept under the issues a query matches, whatever their order and however "order by" is written.
    @MainActor func testACountIsNamedByTheIssuesNotTheirOrder() {
        XCTAssertEqual(IssueListStore.unordered("project = QA ORDER BY updated DESC"), "project = QA")
        XCTAssertEqual(IssueListStore.unordered("project = QA order by statusCategory ASC, status ASC"), "project = QA")
        XCTAssertEqual(IssueListStore.unordered("project = QA"), "project = QA")
        XCTAssertEqual(IssueListStore.unordered("ORDER BY updated DESC"), "")
        XCTAssertEqual(
            IssueListStore.countName("project = QA ORDER BY key ASC"), IssueListStore.countName("project = QA"))
        XCTAssertNotEqual(IssueListStore.countName("project = QA"), IssueListStore.countName("project = ST"))
        XCTAssertEqual(
            IssueListStore.changed("project = QA ORDER BY statusCategory ASC, status ASC", minutes: 5),
            "(project = QA) AND (updated >= -5m OR lastViewed >= -5m) ORDER BY updated DESC")
    }

    /// The sidebar's mark shows a transport failure only while the site is still silent; a rejected token stays
    /// until a new one (CON-287, CON-285).
    @MainActor func testTheMarkShowsATransportFailureOnlyWhileTheSiteIsStillSilent() {
        let st = AccountState(
            account: Account(site: URL(string: "https://mark-test.invalid")!, email: "a@b.c", token: "t"))
        st.error = URLError(.timedOut)
        XCTAssertNil(st.mark, "nothing says the site is still down")
        Connectivity.shared.report(URLError(.timedOut), host: st.host)
        XCTAssertNotNil(st.mark)
        Connectivity.shared.reportSuccess(host: st.host)
        XCTAssertNil(st.mark)
        st.error = JiraError(status: 401, data: Data())
        XCTAssertEqual(st.mark?.isRejectedSignIn, true)
        st.error = JiraError(status: 500, data: Data())
        XCTAssertEqual(st.mark?.isRejectedSignIn, false, "Jira answered: the mark stays until a check passes")
        st.error = nil
        XCTAssertNil(st.mark)
    }

    func testARejectedTokenReadsAsOneAndNamesItsKind() {
        XCTAssertEqual(
            JiraError(status: 401, data: Data(), server: true).errorDescription, "Invalid personal access token.")
        XCTAssertEqual(JiraError(status: 401, data: Data()).errorDescription, "Invalid email or API token.")
        XCTAssertTrue(JiraError(status: 401, data: Data()).isRejectedSignIn)
        XCTAssertFalse(JiraError(status: 403, data: Data()).isRejectedSignIn)
        XCTAssertFalse(URLError(.timedOut).isRejectedSignIn)
        XCTAssertEqual(
            Account(site: URL(string: "http://localhost:8080")!, email: "", token: "t").updateTokenTitle,
            "Update Personal Access Token…")
        XCTAssertEqual(
            Account(site: URL(string: "https://x.atlassian.net")!, email: "a@b.c", token: "t").updateTokenTitle,
            "Update API Token…")
    }

    /// Data Center answers a token it no longer takes as an anonymous visitor (an empty catalog, a 400 from search),
    /// where Cloud says 401: the client reads X-AUSERNAME and says 401 itself (CON-285).
    func testLiveServerAnswersARejectedTokenAs401NotAsAnEmptySite() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let site = env["CONDUCTOR_SERVER_SITE"].flatMap(Account.normalizeSite) else {
            throw XCTSkip("No live Server in the environment")
        }
        let c = JiraClient(account: Account(site: site, email: "", token: "not-a-token"))
        let calls: [(String, () async throws -> Void)] = [
            ("myself", { _ = try await c.myself() }),
            ("search", { _ = try await c.search(jql: "project = QA", fields: "key") }),
            ("projects", { _ = try await c.projects() }),
        ]
        for (name, call) in calls {
            do {
                try await call()
                XCTFail("\(name): an anonymous answer passed as a signed-in one")
            } catch let e as JiraError {
                XCTAssertEqual(e.status, 401, name)
                XCTAssertEqual(e.errorDescription, "Invalid personal access token.", name)
            }
        }
    }
}

/// Sixty open issues, L-1 the latest updated, of which L-55 was just written: lag.atlassian.net answers as Cloud, whose
/// index has not seen the write (CON-342: L-55 set to Done is still listed, on top; L-55 assigned is still in its old
/// place and not among the changed; L-55 just created is not found, even by its key) unless the search names the issue
/// to reconcile; lag.example.com as Server, which has seen it. The fields an answer carries are fresh either way.
final class LagStub: StubProtocol {
    enum Write { case none, done, assigned, created }
    static let write = Mutex(Write.none)
    /// The page token of each search and the issues it named to reconcile.
    static let asked = Mutex<[(token: String?, named: [String])]>([])

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host()?.hasPrefix("lag.") == true }

    private static func issue(_ n: Int, _ write: Write) -> String {
        let written = n == 55 && write != .none
        let updated =
            written ? "2026-12-24T09:00:00.000+0000" : String(format: "2026-10-05T09:%02d:00.000+0000", 60 - n)
        let status =
            written && write == .done
            ? #"{"id":"3","name":"Done","statusCategory":{"key":"done","name":"Done"}}"#
            : #"{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}}"#
        return
            #"{"id":"\#(n)","key":"L-\#(n)","fields":{"summary":"s","updated":"\#(updated)","status":\#(status),"issuetype":{"id":"1","name":"Task"}}}"#
    }

    override func startLoading() {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value }
        let last = request.url!.lastPathComponent
        var body = last == "approximate-count" ? #"{"count":60}"# : "{}"
        if ["jql", "search"].contains(last) {
            let named = query.filter { $0.name == "reconcileIssues" }.compactMap(\.value)
            let search = (token: value("nextPageToken"), named: named)
            Self.asked.withLock { $0.append(search) }
            let (write, jql) = (Self.write.withLock { $0 }, value("jql") ?? "")
            let others = (1...60).filter { $0 != 55 }
            var (found, changed) = (Array(1...60), [Int]())
            switch (write, last == "search" || named.contains("55")) {
            case (.none, _), (.assigned, false), (.created, true): break
            case (.assigned, true), (.done, false): (found, changed) = ([55] + others, [55])
            case (.done, true), (.created, false): found = others
            }
            if jql.contains("updated >=") { found = changed }
            if jql.contains("key in") {
                let keys = jql.components(separatedBy: CharacterSet(charactersIn: "(\",)"))
                found = (write == .created ? found : Array(1...60)).filter { keys.contains("L-\($0)") }
            }
            let start = (value("nextPageToken") ?? value("startAt")).flatMap(Int.init) ?? 0
            let end = min(start + (value("maxResults").flatMap(Int.init) ?? 50), found.count)
            let page = found[min(start, end)..<end].map {
                value("fields") == "key" ? #"{"key":"L-\#($0)"}"# : Self.issue($0, write)
            }
            let next = end < found.count ? #""nextPageToken":"\#(end)""# : #""isLast":true"#
            body = #"{"issues":[\#(page.joined(separator: ","))],"total":\#(found.count),\#(next)}"#
        }
        answer(body)
    }
}

/// CON-342: the reload right after a write, on a Cloud site whose search has not caught up with it.
final class SearchLagTests: XCTestCase {
    override func setUp() {
        URLProtocol.registerClass(LagStub.self)
        LagStub.asked.withLock { $0 = [] }
    }
    override func tearDown() { URLProtocol.unregisterClass(LagStub.self) }

    /// The list with L-55 selected, reloaded once after `write` to it; `places` is each place the row had on screen.
    @MainActor private func reload(after write: LagStub.Write, host: String) async throws -> (
        store: IssueListStore, target: IssueTarget, places: [Int?]
    ) {
        let state = AccountState(account: Account(site: URL(string: "https://\(host)")!, email: "e", token: "t"))
        let store = IssueListStore()
        var typed = ListFilters()
        typed.text = "project = L AND statusCategory != Done ORDER BY updated DESC"
        let filters = typed
        LagStub.write.withLock { $0 = .none }
        await store.load(filters, accounts: [state])
        XCTAssertEqual(store.rows.map(\.issue.key), (1...60).map { "L-\($0)" })
        let target = IssueTarget(accountID: state.id, key: "L-55")
        store.keep([target])
        LagStub.write.withLock { $0 = write }
        state.writes.committed(target.key, id: "55")
        var places: [Int?] = []
        func look() {
            let place = store.displayRows(toggled: []).firstIndex { $0.row.target == target }
            if places.last != .some(place) { places.append(place) }
        }
        look()
        let load = Task { await store.load(filters, accounts: [state]) }
        while !store.isLoading { await Task.yield() }
        while store.isLoading {
            look()
            await Task.yield()
        }
        await load.value
        look()
        return (store, target, places)
    }

    /// A row set to Done far down greys where it stands, on Cloud as on Server, and goes with the selection.
    @MainActor func testARowSetToDoneStaysInItsPlaceUntilTheSelectionLeavesIt() async throws {
        for host in ["lag.atlassian.net", "lag.example.com"] {
            let (store, target, places) = try await reload(after: .done, host: host)
            XCTAssertEqual(places, [54], host)
            XCTAssertEqual(store.stale, ["\(target.accountID)|L-55"], host)
            store.keep([])
            await waitFor { store.rows.count != 60 }
            XCTAssertEqual(store.rows.map(\.issue.key), (1...60).filter { $0 != 55 }.map { "L-\($0)" }, host)
        }
    }

    /// A row edited far down goes to the top of a list sorted by update, once, with its new date.
    @MainActor func testAnEditedRowGoesStraightToTheTop() async throws {
        for host in ["lag.atlassian.net", "lag.example.com"] {
            let (store, _, places) = try await reload(after: .assigned, host: host)
            XCTAssertEqual(places, [54, 0], host)
            XCTAssertTrue(store.stale.isEmpty, host)
            XCTAssertEqual(store.rows.count, 60, host)
            XCTAssertEqual(
                store.rows.first?.issue.fields.updated, JiraClient.fastDate("2026-12-24T09:00:00.000+0000"), host)
        }
    }

    /// Server, whose index does not lag, is never asked to reconcile.
    @MainActor func testServerIsNotAskedToReconcile() async throws {
        _ = try await reload(after: .done, host: "lag.example.com")
        XCTAssertTrue(LagStub.asked.withLock { $0.allSatisfy { $0.named.isEmpty } })
    }

    /// Jira wants the same issues named on every page of a search: a write between two pages does not join them.
    func testEveryPageOfASearchNamesTheIssuesTheFirstDid() async throws {
        let client = JiraClient(
            account: Account(site: URL(string: "https://lag.atlassian.net")!, email: "e", token: "t"))
        for first in [[], ["55", "7"]] {
            LagStub.asked.withLock { $0 = [] }
            let page = try await client.search(jql: "project = L", written: first)
            _ = try await client.search(jql: "project = L", nextPageToken: page.nextPageToken, written: ["9"])
            let asked = LagStub.asked.withLock { $0 }
            XCTAssertEqual(asked.map { $0.token }, [nil, "50"])
            XCTAssertEqual(asked.map { $0.named }, [first, first])
        }
    }

    /// CON-486: an issue just created is not found by its key for a second or two: a write to its card brings the card
    /// back as Jira has it, and a page gets its details.
    @MainActor func testAnIssueJustCreatedIsRefetchedByItsKey() async throws {
        let state = AccountState(
            account: Account(site: URL(string: "https://lag.atlassian.net")!, email: "just-created", token: "t"))
        defer { DiskCache.remove(state.account) }
        LagStub.write.withLock { $0 = .none }
        let store = BoardStore()
        store.restore(state, project: "L")
        store.issues = try await state.client.search(jql: "key in (L-54,L-55)").issues
        for i in store.issues.indices { store.issues[i].fields.summary = "before" }
        LagStub.write.withLock { $0 = .created }
        state.writes.committed("L-55", id: "55")
        await store.refresh(["L-54", "L-55"], client: state.client)
        XCTAssertEqual(store.issues.map(\.key), ["L-54", "L-55"])
        XCTAssertEqual(store.issues.map(\.fields.summary), ["s", "s"])
        let details = await state.fetchDetails(["L-54", "L-55"])
        XCTAssertEqual(details.map(\.key), ["L-54", "L-55"])
        await DiskCache.drained()
    }

    /// The last 50 written, the newest last, each once: what Jira reconciles in one search.
    @MainActor func testTheIssuesToReconcileAreTheLastFiftyWritten() {
        let writes = IssueWrites()
        for n in (1...60) + [20] { writes.committed("L-\(n)", id: "\(n)") }
        writes.committed("L-61", id: nil)
        XCTAssertEqual(writes.recent, ((11...60).filter { $0 != 20 } + [20]).map(String.init))
    }
}
