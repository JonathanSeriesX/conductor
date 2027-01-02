import SwiftUI
import Synchronization
import XCTest

@testable import Conductor

/// Answers the board endpoints of race.atlassian.net, and of the Jira Server race.invalid, from memory, board N's
/// configuration after N tenths of a second, so a test decides which of two picks answers first. A board's issues are
/// R-1, R-2 and R-3 of status 1, board 4's R-1 to R-250; a rank is kept as sent, and a rank of R-3 refused. Board 2
/// draws them against their rank; board 3 has a subtask of a later rank second, as Server lists it under its parent;
/// board 6's filter is not ordered by Rank, which Server tells with an empty `ranking`.
/// A project's boards are the scrum boards 0 and 1, the first with sprints 1 and 2, the other 11 and 12, the lower one
/// active; every board has a quick filter that only R-2 passes.
final class BoardStub: StubProtocol {
    /// What a board asked for its sprints answers instead: an HTTP status, or 0 for no network. Board -1 is the
    /// project's list of boards, and -2 the issue pages.
    static let refused = Mutex<[Int: Int]>([:])
    /// Each rank asked for: its method, path and body.
    static let ranks = Mutex<[String]>([])
    /// Each page of cards asked for: its path, and its query but for the fields.
    static let pages = Mutex<[String]>([])
    /// Each request for issues' full details: the issue's key, or a search's JQL.
    static let details = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool {
        ["race.atlassian.net", "race.invalid"].contains(request.url?.host())
    }

    override func startLoading() {
        let url = request.url!
        let parts = url.pathComponents
        let id = parts.firstIndex(of: "board").flatMap { parts.dropFirst($0 + 1).first }.flatMap { Int($0) } ?? 0
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if items.contains(where: { $0.name == "fields" && $0.value!.split(separator: ",").contains("description") }) {
            Self.details.withLock { $0.append(items.first { $0.name == "jql" }?.value ?? parts.last!) }
        }
        var status = 200
        let body: String
        switch parts.last {
        case "R-1", "R-2", "R-3":
            guard Self.refused.withLock({ $0[-2] }) == nil else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            body = issueJSON(
                parts.last!, id: "\(parts.last!.suffix(1))", summary: "whole",
                more: #","updated":"2026-12-01T10:00:00.000+0000","comment":{"comments":[],"total":0}"#)
        case "rank":
            let sent = try! JSONDecoder().decode([String: JSONValue].self, from: self.sent)
            Self.ranks.withLock { $0.append("\(request.httpMethod!) \(url.path()) \(sent.sorted { $0.key < $1.key })") }
            let refused = sent["issues"] == .array([.string("R-3")])
            status = refused ? 207 : 204
            body = refused ? #"{"entries":[{"issueId":3,"status":403,"errors":["No ranking for you."]}]}"# : ""
        case "configuration":
            body =
                #"{"type":"kanban","columnConfig":{"columns":[{"name":"Board \#(id)","statuses":[{"id":"1"}]}]},"ranking":{\#(id == 6 ? "" : #""rankCustomFieldId":7"#)}}"#
        case "quickfilter": body = #"{"values":[{"id":\#(id),"name":"Two","jql":"key = R-2"}]}"#
        case "board":
            status = Self.refused.withLock { $0[-1] } ?? 200
            body = #"{"values":[{"id":0,"name":"0","type":"scrum"},{"id":1,"name":"1","type":"scrum"}],"isLast":true}"#
        case "sprint":
            if let refusal = Self.refused.withLock({ $0[id] }) {
                guard refusal != 0 else {
                    client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                    return
                }
                status = refusal
            }
            body =
                #"{"values":[{"id":\#(id * 10 + 1),"name":"Now","state":"active"},{"id":\#(id * 10 + 2),"name":"Next","state":"future"}]}"#
        case "issue":
            // Cloud pages by token, 120 cards at most here whatever is asked, and no longer answers under /agile/;
            // Server pages by offset and counts.
            let cloud = url.host() == "race.atlassian.net"
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.filter {
                $0.name != "fields"
            }
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            Self.pages.withLock {
                $0.append("\(url.path()) " + query.map { "\($0.name)=\($0.value!)" }.sorted().joined(separator: "&"))
            }
            if cloud == (parts[2] == "agile") { status = 410 }
            let total = id == 4 ? 250 : 3
            let start = Int(value(cloud ? "nextPageToken" : "startAt")?.dropFirst(cloud ? 1 : 0) ?? "0")!
            let end = min(total, start + min(Int(value("maxResults")!)!, 120))
            let paging =
                cloud
                ? end < total ? #""isLast":false,"nextPageToken":"t\#(end)""# : #""isLast":true"#
                : #""total":\#(total),"startAt":\#(start),"maxResults":100"#
            let two = value("jql")?.contains("R-2") == true
            let new = value("jql")?.hasPrefix("key = R-4") == true  // created since the board was loaded
            let cards = (new ? 4..<5 : start + 1..<end + 1).filter { !two || $0 == 2 }.map {
                #"{"id":"\#($0)","key":"R-\#($0)","fields":{"summary":"s","updated":"2026-12-01T10:00:00.000+0000","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task","subtask":\#(id == 3 && $0 == 2)},"customfield_7":"0|i\#(id == 2 ? 9 - $0 : id == 3 && $0 == 2 ? 9 : $0):"}}"#
            }
            body = #"{"issues":[\#(cards.joined(separator: ","))],\#(paging)}"#
        default:
            status = 404
            body = "{}"
        }
        nonisolated(unsafe) let me = self
        DispatchQueue.global().asyncAfter(
            deadline: .now() + (parts.last == "configuration" ? Double(id) / 10 : 0)
        ) { [status] in me.answer(body, status: status) }
    }
}

/// gone.atlassian.net lists one project, KEPT, and answers 404 for everything else, as Jira does for a deleted project.
final class GoneStub: StubProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "gone.atlassian.net" }
    override func startLoading() {
        let listed = request.url!.path().hasSuffix("project/search")
        answer(
            listed ? #"{"values":[{"id":"1","key":"KEPT","name":"KEPT"}],"isLast":true}"# : "{}",
            status: listed ? 200 : 404)
    }
}

/// Project QA of newissue.atlassian.net: Task (2), Bug (3) and Story (4), whose create screen fails; `offers`: the type
/// whose screen has a priority. The issue to clone, of the type `source`, is of priority High. Until it is `cloned` no
/// create screen comes, as on a slow site. Project CON's types fail to load.
private final class NewIssueStub: StubProtocol {
    static let state = Mutex((source: "2", offers: "3", cloned: false, held: [Unchecked<NewIssueStub>]()))
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "newissue.atlassian.net" }

    override func startLoading() {
        let me = Unchecked(value: self)
        switch request.url!.lastPathComponent {
        case "issuetypes" where request.url!.pathComponents.contains("CON"): answer("{}", status: 500)
        case "issuetypes":
            answer(#"{"issueTypes":[{"id":"2","name":"Task"},{"id":"3","name":"Bug"},{"id":"4","name":"Story"}]}"#)
        case "2", "3", "4":
            if Self.state.withLock({
                if !$0.cloned { $0.held.append(me) }
                return $0.cloned
            }) {
                screen()
            }
        case "QA-1":
            let source = Self.state.withLock { $0.source }
            answer(
                issueJSON(summary: "Source", more: #","priority":{"id":"20","name":"High"}"#)
                    .replacing(#""issuetype":{"id":"1""#, with: #""issuetype":{"id":"\#(source)""#))
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                let held = Self.state.withLock {
                    $0.cloned = true
                    defer { $0.held = [] }
                    return $0.held
                }
                for stub in held { stub.value.screen() }
            }
        default: answer("{}", status: 403)
        }
    }

    private func screen() {
        let field = { (id: String, more: String) in
            #"{"fieldId":"\#(id)","name":"\#(id)","required":false,"schema":{"type":"string"}\#(more)}"#
        }
        let priority = field(
            "priority", #","allowedValues":[{"id":"20","name":"High"},{"id":"30","name":"Medium"}]"#)
        let type = request.url!.lastPathComponent
        let fields = [field("summary", "")] + (type == Self.state.withLock { $0.offers } ? [priority] : [])
        answer(#"{"fields":[\#(fields.joined(separator: ","))]}"#, status: type == "4" ? 404 : 200)
    }
}

/// CON-490: what New Issue keeps when its account, its type or its source issue changes.
@MainActor final class NewIssueTests: XCTestCase {
    private let account = Account(site: URL(string: "https://newissue.atlassian.net")!, email: "e", token: "t")

    override func setUp() async throws {
        NewIssueStub.state.withLock { $0 = ("2", "3", true, []) }
        URLProtocol.registerClass(NewIssueStub.self)
    }
    override func tearDown() async throws {
        URLProtocol.unregisterClass(NewIssueStub.self)
        await DiskCache.drained()
        try? FileManager.default.removeItem(at: DiskCache.folder(account))
    }

    private func state(_ account: Account, projects: String...) -> AccountState {
        let st = AccountState(account: account)
        st.colorName = "blue"  // not dealt one, which is saved
        st.projects = projects.map {
            Project(id: $0, key: $0, name: $0, projectTypeKey: nil, avatarUrls: nil, favourite: nil)
        }
        return st
    }

    /// The people and the parent belong to one site: they stay for its other projects, also past a project that is
    /// gone, and never go to another account's. The description keeps a person mentioned as text (CON-503).
    func testAnotherAccountTakesNeitherThePeopleNorTheParent() throws {
        let ours = state(account, projects: "QA", "CON")
        let other = state(
            Account(site: URL(string: "https://other.invalid")!, email: "e", token: "t"), projects: "QA")
        let session = Session(accounts: [])
        session.attach(ours)
        session.attach(other)
        let ann = try JSONDecoder().decode(JiraUser.self, from: Data(#"{"accountId":"a","displayName":"Ann"}"#.utf8))
        func choice(_ st: AccountState, _ n: Int = 0) -> ProjectChoice {
            ProjectChoice(project: st.projects[n], accountID: st.id)
        }
        func kept(_ m: CreateIssueModel) -> [String?] { [m.assignee?.accountId, m.parentKey, m.mentions["Ann"]] }
        let request = CreateRequest(accountID: ours.id, projectKey: "QA")
        defer { Drafts.shared.removeCreate(request.id) }
        // A new window; a draft reopened; a draft whose project is gone, which opens with none.
        for saved in [nil, "QA", "GONE"] {
            for gone in [false, true] {
                if let saved {
                    Drafts.shared.set(
                        CreateDraft(
                            request: request, accountID: ours.id, projectKey: saved, summary: "s", text: "@Ann",
                            mentions: ["Ann": "a"], assignee: ann, parentKey: "QA-3"))
                }
                let m = CreateIssueModel(request: request, session: session)
                XCTAssertEqual(m.choice, saved == "GONE" ? nil : choice(ours))
                if saved == nil {
                    (m.assignee, m.parentKey, m.text, m.mentions) = (ann, "QA-3", "@Ann", ["Ann": "a"])
                }
                if gone { m.choice = nil }
                XCTAssertEqual(kept(m), ["a", "QA-3", "a"])
                m.choice = choice(ours, 1)
                XCTAssertEqual(kept(m), ["a", "QA-3", "a"], "another project of the account")
                if gone { m.choice = nil }
                m.choice = choice(other)
                XCTAssertEqual(kept(m), [nil, "", nil], "\(saved ?? "new"), \(gone)")
                XCTAssertEqual(m.text, "@Ann")
            }
        }
        // Straight from a project that is gone to another account.
        let m = CreateIssueModel(request: request, session: session)
        XCTAssertNil(m.choice)
        m.choice = choice(other)
        XCTAssertEqual(kept(m), [nil, "", nil])
    }

    /// A clone has all of the description it is made from, with what was typed in the form, as long as it stays in the
    /// account. Anywhere else it is the text, and the window says so (CON-527).
    func testACloneHasTheWholeDescription() async throws {
        let st = state(account, projects: "QA")
        let elsewhere = state(
            Account(site: URL(string: "https://newissue.atlassian.net")!, email: "other", token: "t"), projects: "QA")
        let session = Session(accounts: [])
        session.attach(st)
        session.attach(elsewhere)
        let m = CreateIssueModel(request: CreateRequest(accountID: st.id, projectKey: "QA"), session: session)
        m.summary = "s"
        await m.loadTypes(st)
        func panel(_ text: String) -> ADFNode {
            ADFNode(
                type: "doc", version: 1,
                content: [
                    ADFNode(
                        type: "panel", attrs: ["panelType": .string("note")],
                        content: [ADFNode(type: "paragraph", content: [ADFNode(type: "text", text: text)])])
                ])
        }
        m.cloned = ClonedText(document: panel("some words"), accountID: st.id, isWhole: true)
        m.lossyClone = account.site
        m.text = panel("some words").editorMarkdown(mentions: &m.mentions)
        XCTAssertEqual(try m.payload()["description"], try JSONValue(panel("some words")))
        m.text = m.text.replacing("words", with: "more")
        XCTAssertEqual(try m.payload()["description"], try JSONValue(panel("some more")))
        XCTAssertFalse(m.warnsOfClone)
        XCTAssertFalse(m.holdsBack())
        m.choice = ProjectChoice(project: elsewhere.projects[0], accountID: elsewhere.id)
        m.state = elsewhere
        XCTAssertTrue(m.warnsOfClone)
    }

    /// CON-503: a project whose types fail to load says so, rather than offer the last one's. A draft of such a project
    /// keeps its own.
    func testAProjectWhoseTypesFailToLoadDropsTheLastOnes() async {
        let st = state(account, projects: "QA", "CON")
        let session = Session(accounts: [])
        session.attach(st)
        let m = CreateIssueModel(request: CreateRequest(accountID: st.id, projectKey: "QA"), session: session)
        m.summary = "s"
        await m.loadTypes(st)
        await m.loadFields(st)
        XCTAssertEqual(m.type?.name, "Task")
        XCTAssertTrue(m.canSubmit)
        m.choice = ProjectChoice(project: st.projects[1], accountID: st.id)
        await m.loadTypes(st)
        XCTAssertEqual(m.types, [])
        XCTAssertNil(m.type)
        XCTAssertEqual(m.fields, [])
        XCTAssertEqual(m.error, "Couldn't load CON")
        XCTAssertFalse(m.isLoadingMeta)
        XCTAssertFalse(m.canSubmit)
        m.choice = ProjectChoice(project: st.projects[0], accountID: st.id)
        await m.loadTypes(st)
        XCTAssertEqual(m.type?.name, "Task")

        let request = CreateRequest(accountID: st.id, projectKey: "CON")
        defer { Drafts.shared.removeCreate(request.id) }
        let story = IssueType(id: "4", name: "Story", iconUrl: nil, subtask: false)
        Drafts.shared.set(
            CreateDraft(request: request, accountID: st.id, projectKey: "CON", type: story, summary: "s"))
        let reopened = CreateIssueModel(request: request, session: session)
        await reopened.loadTypes(st)
        XCTAssertEqual(reopened.type, story)
        XCTAssertEqual(reopened.error, "Couldn't load CON")
    }

    /// A type whose create screen fails to load says so, rather than stand under the last one's fields.
    func testATypeWhoseFieldsFailToLoadDropsTheLastOnes() async {
        let st = state(account, projects: "QA")
        let session = Session(accounts: [])
        session.attach(st)
        let m = CreateIssueModel(request: CreateRequest(accountID: st.id, projectKey: "QA"), session: session)
        await m.loadTypes(st)
        m.type = m.types[1]
        await m.loadFields(st)
        XCTAssertEqual(m.fields.map(\.fieldId), ["summary", "priority"])
        XCTAssertNil(m.error)
        m.type = m.types[2]
        await m.loadFields(st)
        XCTAssertEqual(m.fields, [])
        XCTAssertEqual(m.error, "Couldn't load the fields for Story.")
        XCTAssertFalse(m.isLoadingMeta)
    }

    /// CON-510: ⌫ in the empty label field takes the last label back; in a field with text it deletes a letter.
    func testBackspaceInTheEmptyLabelFieldTakesTheLastLabelBack() async throws {
        let session = Session(accounts: [account])
        session.attach(state(account, projects: "QA"))
        let request = CreateRequest(accountID: account.id, projectKey: "QA")
        Drafts.shared.set(
            CreateDraft(
                request: request, accountID: account.id, projectKey: "QA",
                type: IssueType(id: "4", name: "Story", iconUrl: nil, subtask: false), summary: "s",
                labels: ["one", "two"]))
        defer { Drafts.shared.removeCreate(request.id) }
        let window = NSWindow(
            contentViewController: NSHostingController(
                rootView: CreateIssueView(request: request, session: session).environment(session)))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()
        func fields(_ v: NSView) -> [NSTextField] { [v as? NSTextField].compactMap { $0 } + v.subviews.flatMap(fields) }
        let field = try XCTUnwrap(
            fields(try XCTUnwrap(window.contentView)).first {
                $0.placeholderString == "Add label" || $0.placeholderAttributedString?.string == "Add label"
            })
        try await Task.sleep(for: .milliseconds(200))  // the window gives the summary the keyboard as it opens
        window.makeFirstResponder(field)
        func backspace() throws {
            window.sendEvent(
                try XCTUnwrap(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false,
                        keyCode: 51)))
        }
        var labels: [String]? { Drafts.shared.creates.first { $0.id == request.id }?.labels }
        try backspace()
        await waitFor("the last label stayed") { labels == ["one"] }

        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("ab", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(100))
        try backspace()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(editor.string, "a")
        XCTAssertEqual(labels, ["one"])
    }

    /// The clone's priority waits for the create screen that offers it, and is dropped by one that does not.
    func testACloneKeepsItsPriorityWhenItsCreateScreenComesLast() async throws {
        // Of Task, the type the window opens on; of Bug, which the clone changes it to; of Bug, with none on its screen.
        for (source, offers, priority) in [("2", "2", "20"), ("3", "3", "20"), ("3", "2", nil)] {
            let account = Account(site: account.site, email: "e", token: "t")
            NewIssueStub.state.withLock { $0 = (source, offers, false, []) }
            let session = Session(accounts: [account])
            session.attach(state(account, projects: "QA"))
            let request = CreateRequest(accountID: account.id, projectKey: "QA", cloneKey: "QA-1")
            let window = NSWindow(
                contentViewController: NSHostingController(
                    rootView: CreateIssueView(request: request, session: session).environment(session)))
            window.isReleasedWhenClosed = false
            window.layoutIfNeeded()
            var draft: CreateDraft? { Drafts.shared.creates.first { $0.id == request.id } }
            await waitFor("the clone did not land") { draft?.type?.id == source && draft?.summary == "Source" }
            if priority != nil {
                await waitFor("the priority was dropped") { draft?.priority?.id == priority }
            } else {
                await waitFor { NewIssueStub.state.withLock { $0.cloned } }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertNil(draft?.priority)
            }
            window.close()
            Drafts.shared.removeCreate(request.id)
            await DiskCache.drained()
            try? FileManager.default.removeItem(at: DiskCache.folder(account))
        }
    }
}

final class MetaRaceTests: XCTestCase {
    private let client = JiraClient(
        account: Account(site: URL(string: "https://race.atlassian.net")!, email: "e", token: "t"))

    override func setUp() { URLProtocol.registerClass(BoardStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(BoardStub.self) }

    /// A project deleted on the site since the sidebar listed it: New Issue says so and waits for another project,
    /// and the project leaves the account's list rather than a window with no types and no word why.
    @MainActor func testNewIssueForADeletedProjectSaysSoAndDropsIt() async {
        URLProtocol.registerClass(GoneStub.self)
        defer { URLProtocol.unregisterClass(GoneStub.self) }
        let st = AccountState(
            account: Account(site: URL(string: "https://gone.atlassian.net")!, email: "e", token: "t"))
        let project = { Project(id: $0, key: $0, name: $0, projectTypeKey: nil, avatarUrls: nil, favourite: nil) }
        st.projects = [project("KEPT"), project("GONE")]
        let m = CreateIssueModel(request: CreateRequest(), session: Session(accounts: []))
        m.choice = ProjectChoice(project: project("GONE"), accountID: st.id)
        await m.loadTypes(st)
        XCTAssertEqual(st.projects.map(\.key), ["KEPT"])
        XCTAssertNil(m.choice)
        XCTAssertEqual(m.error, "Can't find GONE in Jira")
        XCTAssertFalse(m.isLoadingMeta)
        XCTAssertFalse(m.canSubmit)
    }

    /// A list of a project its account no longer has says so, rather than "No issues"; a project still there, a
    /// list of no project and an account whose projects are not known yet say nothing.
    @MainActor func testAListNamesAProjectItsAccountNoLongerHas() {
        let st = AccountState(
            account: Account(site: URL(string: "https://gone.atlassian.net")!, email: "e", token: "t"))
        var filters = ListFilters()
        (filters.account, filters.project) = (st.id, "GONE")
        XCTAssertNil(filters.goneProject(in: [st]))
        st.projects = [
            Project(id: "1", key: "KEPT", name: "Kept", projectTypeKey: nil, avatarUrls: nil, favourite: nil)
        ]
        XCTAssertEqual(filters.goneProject(in: [st]), "GONE")
        filters.project = "KEPT"
        XCTAssertNil(filters.goneProject(in: [st]))
        filters.project = nil
        XCTAssertNil(filters.goneProject(in: [st]))
    }

    @MainActor func testRetryAfterAccountRemovalCannotSignItInOrRestoreItsError() async {
        let session = Session()
        let removed = client.account
        // A retry scheduled from the sidebar can start after Remove Account has run.
        XCTAssertFalse(session.accounts.contains { $0.id == removed.id })
        await session.retry(removed)
        XCTAssertNil(session.unreachable[removed.id])
        XCTAssertNil(session.state(removed.id))
        XCTAssertFalse(session.accounts.contains { $0.id == removed.id })
    }

    /// The list in a window's first frame: the system's own for that window, else the last one shown, else "Open at
    /// launch"; never one of an account that is gone.
    @MainActor func testAWindowOpensOnItsListThenTheLastOneThenTheLaunchList() throws {
        let session = Session()
        let state = AccountState(account: client.account)
        session.attach(state)
        let gone = ListFilters(account: UUID(), project: "GONE")
        let last = ListFilters(account: state.id, project: "QA")
        let own = ListFilters(account: state.id, project: "CON")
        func json(_ f: ListFilters) throws -> String { String(decoding: try JSONEncoder().encode(f), as: UTF8.self) }
        session.lastFilters = nil
        let launch = RootView.opening(session)
        XCTAssertNotNil(launch)
        session.lastFilters = last
        XCTAssertEqual(RootView.opening(session), last)
        XCTAssertEqual(RootView.opening(session, stored: try json(own)), own)
        XCTAssertEqual(RootView.opening(session, stored: try json(gone)), last)
        session.lastFilters = gone
        XCTAssertEqual(RootView.opening(session), launch)
    }

    /// AppKit gives every toolbar of one id the same items: a board without sprints, or with no other board to pick, took
    /// the pickers out of the other boards' windows as soon as its own toolbar changed, and a second board with them
    /// crashed on the doubled items (CON-514).
    @MainActor func testABoardKeepsItsPickersBesideABoardWithoutThem() async throws {
        let session = Session(accounts: [])
        func window(_ host: String) throws -> NSWindow {
            let state = AccountState(
                account: Account(site: try XCTUnwrap(URL(string: "https://\(host)")), email: "e", token: "t"))
            session.attach(state)
            let host = NSHostingController(
                rootView: BoardView(target: BoardTarget(accountID: state.id, projectKey: "R")).environment(session))
            host.sceneBridgingOptions = .all
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            return window
        }
        func pickers(_ w: NSWindow) -> [String] {
            (w.toolbar?.visibleItems ?? []).map(\.itemIdentifier.rawValue).filter { $0.hasSuffix("Picker") }
        }
        let bare = try window("offline.invalid")
        defer { bare.close() }
        await waitFor("no toolbar") { bare.toolbar?.items.isEmpty == false }
        let scrum = try window("race.invalid")
        defer { scrum.close() }
        await waitFor("no pickers") { pickers(scrum) == ["boardPicker", "sprintPicker"] }
        defer { UserDefaults.conductor.removeObject(forKey: "boardSwimlanes") }
        for lanes in Swimlanes.allCases.reversed() {
            UserDefaults.conductor.set(lanes.rawValue, forKey: "boardSwimlanes")
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(pickers(scrum), ["boardPicker", "sprintPicker"], lanes.rawValue)
            XCTAssertEqual(pickers(bare), [], lanes.rawValue)
        }
        let second = try window("race.atlassian.net")
        defer { second.close() }
        await waitFor("no pickers") { pickers(second) == ["boardPicker", "sprintPicker"] }
        XCTAssertEqual(pickers(scrum), ["boardPicker", "sprintPicker"])
    }

    /// Picks board `first`, then `second` while the first's configuration is still out, as the toolbar menu does.
    @MainActor private func pick(_ first: Int, then second: Int) async -> (
        BoardStore, Task<Void, Never>, Task<Void, Never>
    ) {
        let store = BoardStore()
        store.isLoading = false
        store.board = Board(id: first, name: "\(first)", type: "kanban")
        let a = Task { await store.loadBoard(client) }
        while !store.isLoading { await Task.yield() }
        store.board = Board(id: second, name: "\(second)", type: "kanban")
        let b = Task { await store.loadBoard(client) }
        return (store, a, b)
    }

    @MainActor func testALateAnswerForABoardPickedBeforeDoesNotLand() async {
        let (store, a, b) = await pick(5, then: 1)
        await b.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 1")
        XCTAssertFalse(store.isLoading)
        await a.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 1", "board 5's late configuration landed")
        XCTAssertNil(store.error)
    }

    @MainActor func testAnEarlierPickAnsweringFirstLeavesTheSpinnerToTheNewerOne() async {
        let (store, a, b) = await pick(1, then: 5)
        await a.value
        XCTAssertNil(store.config, "board 1's configuration landed under board 5")
        XCTAssertTrue(store.isLoading, "board 1's load cleared the spinner while board 5's was still out")
        await b.value
        XCTAssertEqual(store.config?.columnConfig.columns.first?.name, "Board 5")
        XCTAssertFalse(store.isLoading)
    }

    /// CON-348: Cloud's cards come from the calls that replace the Agile ones it retires, page by page on the last
    /// one's token. A refresh behind cards asks for a large page at once; every page names the issues just written.
    @MainActor func testACloudBoardPagesByToken() async throws {
        let store = BoardStore()
        store.board = Board(id: 4, name: "4", type: "kanban")
        BoardStub.pages.withLock { $0 = [] }
        for _ in 0..<2 {
            await store.loadIssues(client)
            XCTAssertNil(store.error)
            XCTAssertEqual(store.issues.map(\.key), (1...250).map { "R-\($0)" })
            XCTAssertFalse(store.truncated)
        }
        let first = try await client.boardIssues(4, sprint: 8, jql: "a = b", written: ["9"])
        _ = try await client.boardIssues(4, sprint: 8, jql: "a = b", nextPageToken: first.nextPageToken)
        let board = "/rest/software/1.0/board/4"
        XCTAssertEqual(
            BoardStub.pages.withLock { $0 },
            [
                "\(board)/issue maxResults=100",
                "\(board)/issue maxResults=1000&nextPageToken=t100",
                "\(board)/issue maxResults=1000&nextPageToken=t220",
                "\(board)/issue maxResults=1000",
                "\(board)/issue maxResults=1000&nextPageToken=t120",
                "\(board)/issue maxResults=1000&nextPageToken=t240",
                "\(board)/sprint/8/issue jql=a = b&maxResults=100&reconcileIssues=9",
                "\(board)/sprint/8/issue jql=a = b&maxResults=100&nextPageToken=t100&reconcileIssues=9",
            ])
    }

    /// A Server has only the Agile calls, which count: a board's pages after the first go out together by offset and land
    /// in Jira's order, each asked once.
    @MainActor func testAServerBoardPagesByOffset() async {
        let server = JiraClient(account: Account(site: URL(string: "https://race.invalid")!, email: "", token: "t"))
        let store = BoardStore()
        store.board = Board(id: 4, name: "4", type: "kanban")
        BoardStub.pages.withLock { $0 = [] }
        await store.loadIssues(server)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.issues.map(\.key), (1...250).map { "R-\($0)" })
        let path = "/rest/agile/1.0/board/4/issue maxResults=100&startAt="
        XCTAssertEqual(BoardStub.pages.withLock { $0 }.sorted(), ["\(path)0", "\(path)100", "\(path)200"])
    }

    /// CON-298: a card dropped between two others is there at once, is ranked there in Jira and stays there over a
    /// reload from before Jira's board index followed (the stub's order never does); a refused one goes back.
    @MainActor func testACardDroppedInItsColumnIsRankedThereAndStays() async throws {
        let state = AccountState(account: client.account)
        let store = BoardStore()
        store.board = Board(id: 0, name: "0", type: "kanban")
        await store.loadBoard(client)
        let column = try XCTUnwrap(store.columns.first)
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-2", "R-3"])
        BoardStub.ranks.withLock { $0 = [] }

        let up = store.rank("R-2", before: true, "R-1", in: column, state: state)
        XCTAssertEqual(store.issues.map(\.key), ["R-2", "R-1", "R-3"])
        await store.loadIssues(client)  // while the rank is on its way
        await up?.value
        await store.loadIssues(client)
        XCTAssertEqual(store.issues.map(\.key), ["R-2", "R-1", "R-3"])
        await store.rank("R-2", before: false, "R-3", in: column, state: state)?.value
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-3", "R-2"])
        XCTAssertNil(store.error)

        let refused = store.rank("R-3", before: true, "R-1", in: column, state: state)
        XCTAssertEqual(store.issues.map(\.key), ["R-3", "R-1", "R-2"])
        await refused?.value
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-3", "R-2"])
        XCTAssertEqual(store.error, "No ranking for you.")

        func sent(_ key: String, _ side: String, _ other: String) -> String {
            let body: [String: JSONValue] = ["issues": .array([.string(key)]), side: .string(other)]
            return "PUT /rest/agile/1.0/issue/rank \(body.sorted { $0.key < $1.key })"
        }
        XCTAssertEqual(
            BoardStub.ranks.withLock { $0 },
            [
                sent("R-2", "rankBeforeIssue", "R-1"), sent("R-2", "rankAfterIssue", "R-3"),
                sent("R-3", "rankBeforeIssue", "R-1"),
            ])
    }

    /// CON-298 on Server: a subtask under its parent does not make a board one in another order.
    @MainActor func testABoardWithSubtasksUnderTheirParentsIsRanked() async throws {
        for (board, ranked) in [(0, true), (2, false), (3, true), (6, false)] {
            let answer = try await client.isRanked(board: board)
            XCTAssertEqual(answer, ranked, "board \(board)")
        }
    }

    /// A card whose move Jira refused is not in the column it was dropped on, and a board sorted by something else
    /// than Rank has no place for it: nothing is ranked, the order returns.
    @MainActor func testNothingIsRankedAfterARefusedMoveOrOnABoardInAnotherOrder() async throws {
        for (board, status) in [(0, "3"), (2, "1"), (6, "1")] {
            try await dropWithoutARank(board: board, status: status)
        }
    }

    @MainActor private func dropWithoutARank(board: Int, status: String) async throws {
        let store = BoardStore()
        store.board = Board(id: board, name: "\(board)", type: "kanban")
        await store.loadIssues(client)
        BoardStub.ranks.withLock { $0 = [] }
        let other = BoardConfiguration.Column(name: "Drop", statuses: [.init(id: status)], min: nil, max: nil)
        await store.rank(
            "R-3", before: true, "R-1", in: other, state: AccountState(account: client.account))?.value
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-2", "R-3"])
        XCTAssertEqual(BoardStub.ranks.withLock { $0 }, [])
        XCTAssertNil(store.error)
    }
}

/// CON-486: a project's board, opened as its window does.
@MainActor final class BoardLoadTests: XCTestCase {
    private var state: AccountState!
    private var cards: String { "/rest/software/1.0/board" }

    override func setUp() async throws {
        URLProtocol.registerClass(BoardStub.self)
        BoardStub.pages.withLock { $0 = [] }
        BoardStub.details.withLock { $0 = [] }
        BoardStub.refused.withLock { $0 = [:] }
        state = AccountState(
            account: Account(site: URL(string: "https://race.atlassian.net")!, email: "board-load", token: "t"))
    }
    override func tearDown() async throws {
        URLProtocol.unregisterClass(BoardStub.self)
        await DiskCache.drained()
        DiskCache.remove(state.account)
    }

    private func reopened(_ state: AccountState) -> BoardStore {
        let store = BoardStore()
        store.restore(state, project: "R")
        XCTAssertEqual(store.activeFilters, [])
        return store
    }

    /// A board asks for no card's details, in its window or behind a launch. A card opened asks for its own, once, and
    /// keeps them; offline, one never opened shows what the board knows of it.
    func testACardsDetailsAreFetchedAsItOpens() async throws {
        let store = BoardStore()
        await store.load(state, project: "R")
        await store.loadIssues(state.client)
        await BoardStore.prefetch("R", state: state)
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-2", "R-3"])

        let page = IssueDetailStore()
        await page.load(state, key: "R-2")
        XCTAssertEqual(page.issue?.fields.summary, "whole")
        XCTAssertEqual(BoardStub.details.withLock { $0 }, ["R-2"])

        // After a relaunch without a network.
        IssueDetailStore.forget(account: state.id)
        await DiskCache.drained()
        BoardStub.refused.withLock { $0 = [-2: 0] }
        let later = AccountState(account: state.account)
        XCTAssertEqual(reopened(later).issues.count, 3)
        for (key, summary, whole) in [("R-2", "whole", true), ("R-3", "s", false)] {
            let page = IssueDetailStore()
            await page.load(later, key: key)
            XCTAssertEqual(page.issue?.key, key)
            XCTAssertEqual(page.issue?.fields.summary, summary)
            XCTAssertEqual(page.isPartial, !whole)
            XCTAssertNil(page.error)
        }
    }

    /// A board closed with a quick filter on comes back whole, from memory and from disk, with the cards changed under
    /// the filter as they are now.
    func testABoardClosedWithAQuickFilterOnReopensWhole() async throws {
        let store = BoardStore()
        await store.load(state, project: "R")
        let filter = try XCTUnwrap(store.quickFilters.first)
        await store.toggle(filter, client: state.client)
        XCTAssertEqual(store.issues.map(\.key), ["R-2"])
        XCTAssertEqual(reopened(state).issues.map(\.key), ["R-1", "R-2", "R-3"])

        let done = Status(id: "3", name: "Done", statusCategory: .init(key: "done", name: "Done"))
        let column = BoardConfiguration.Column(name: "Done", statuses: [.init(id: "3")], min: nil, max: nil)
        await store.move(store.issues[0], to: column, state: state) {
            store.issues[0].fields.status = $0
        } finish: {
        } transfer: { _ in
            done
        }?.value
        XCTAssertEqual(reopened(state).issues.map(\.fields.status.id), ["1", "3", "1"])

        // After a relaunch only the copy on disk is left, and a filter may be on before anything whole was loaded.
        await DiskCache.drained()
        let later = AccountState(account: state.account)
        let restored = reopened(later)
        restored.activeFilters = [filter.id]
        await restored.load(later, project: "R")
        XCTAssertEqual(restored.issues.map(\.key), ["R-2"])
        XCTAssertEqual(reopened(later).issues.map(\.key), ["R-1", "R-2", "R-3"])
    }

    /// CON-510: an issue created in the app joins the board in front for one card's request, unless a filter holds it
    /// back, and stays when the window comes back.
    func testANewIssueJoinsTheBoard() async throws {
        let store = BoardStore()
        await store.load(state, project: "R")
        let filter = try XCTUnwrap(store.quickFilters.first)
        await store.toggle(filter, client: state.client)
        await store.add("R-4", client: state.client)
        XCTAssertEqual(store.issues.map(\.key), ["R-2"])

        await store.toggle(filter, client: state.client)
        BoardStub.pages.withLock { $0 = [] }
        await store.add("R-4", client: state.client)
        await store.add("R-4", client: state.client)
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-2", "R-3", "R-4"])
        XCTAssertEqual(
            BoardStub.pages.withLock { $0 }.first, "\(cards)/0/sprint/1/issue jql=key = R-4&maxResults=1")
        XCTAssertEqual(reopened(state).issues.map(\.key), ["R-1", "R-2", "R-3", "R-4"])
    }

    /// The sprint picked under a filter is the one the board reopens on, without another sprint's cards or only some
    /// of its own.
    func testASprintPickedUnderAQuickFilterIsKeptWithoutCards() async throws {
        let store = BoardStore()
        await store.load(state, project: "R")
        await store.toggle(try XCTUnwrap(store.quickFilters.first), client: state.client)
        store.sprint = try XCTUnwrap(store.sprints.last)
        await store.loadIssues(state.client)
        XCTAssertEqual(store.issues.map(\.key), ["R-2"])
        XCTAssertEqual(reopened(state).sprint?.id, 2)
        XCTAssertEqual(reopened(state).issues.map(\.key), [])
        await store.toggle(store.quickFilters[0], client: state.client)
        XCTAssertEqual(reopened(state).issues.map(\.key), ["R-1", "R-2", "R-3"])
    }

    /// Sprints that fail to load are not "no sprints": the backlog is neither shown nor saved, and ⌘R gets the sprint.
    func testAFailedSprintRequestDoesNotLoadTheWholeBoard() async throws {
        BoardStub.refused.withLock { $0 = [0: 500, 1: 500] }
        let store = BoardStore()
        await store.load(state, project: "R")
        XCTAssertNotNil(store.error)
        XCTAssertEqual(BoardStub.pages.withLock { $0 }, [])
        XCTAssertNil(state.boardSnapshots["R"])

        BoardStub.refused.withLock { $0 = [1: 500] }
        store.error = nil
        await store.refreshBoard()
        XCTAssertNil(store.error)
        XCTAssertEqual(store.sprint?.id, 1)
        XCTAssertEqual(BoardStub.pages.withLock { $0 }, ["\(cards)/0/sprint/1/issue maxResults=100"])

        // The same on a board picked after: its first load that works brings its own columns and sprint.
        store.board = store.boards[1]
        await store.loadBoard(state.client)
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.issues.map(\.key), [])
        XCTAssertEqual(state.boardSnapshots["R"]?.board?.id, 0)
        BoardStub.refused.withLock { $0 = [:] }
        BoardStub.pages.withLock { $0 = [] }
        await store.refreshBoard()
        XCTAssertEqual(store.columns.map(\.name), ["Board 1"])
        XCTAssertEqual(store.sprint?.id, 11)
        XCTAssertEqual(BoardStub.pages.withLock { $0 }, ["\(cards)/1/sprint/11/issue maxResults=100"])
    }

    /// Sprints that fail behind a restored board leave its sprint and cards on screen.
    func testAFailedSprintRequestKeepsTheRestoredSprint() async throws {
        await BoardStore().load(state, project: "R")
        BoardStub.refused.withLock { $0 = [0: 500] }
        let store = reopened(state)
        await store.load(state, project: "R")
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.sprints.map(\.id), [1, 2])
        XCTAssertEqual(store.sprint?.id, 1)
        XCTAssertEqual(store.issues.map(\.key), ["R-1", "R-2", "R-3"])
    }

    /// Jira's own no, as it gives for a board without sprints, still opens the board.
    func testABoardWithoutSprintsLoadsWhole() async {
        for status in [400, 403, 404] {
            BoardStub.refused.withLock { $0 = [0: status] }
            BoardStub.pages.withLock { $0 = [] }
            let store = BoardStore()
            store.board = Board(id: 0, name: "0", type: "scrum")
            await store.loadBoard(state.client)
            XCTAssertNil(store.error)
            XCTAssertEqual(store.sprints, [])
            XCTAssertEqual(BoardStub.pages.withLock { $0 }, ["\(cards)/0/issue maxResults=100"])
        }
    }

    /// A project's sprints with one board cut off by the network, or failed by Jira, are kept nowhere: the next page
    /// asks again.
    func testSprintsMissingABoardThatDidNotAnswerAreNotKept() async throws {
        for failure in [0, 500] {
            BoardStub.refused.withLock { $0 = [1: failure] }
            let partial = await state.sprints(project: "R\(failure)")
            XCTAssertEqual(partial.map(\.id), [1, 2])
            await DiskCache.drained()
            let kept = await state.cachedSprints(project: "R\(failure)")
            XCTAssertEqual(kept, [])
            BoardStub.refused.withLock { $0 = [:] }
            let whole = await state.sprints(project: "R\(failure)")
            XCTAssertEqual(whole.map(\.id), [1, 2, 11, 12])

            // Nor do they replace the last run's.
            _ = await state.sprints(project: "K\(failure)")
            await DiskCache.drained()
            BoardStub.refused.withLock { $0 = [1: failure] }
            let later = AccountState(account: state.account)
            _ = await later.sprints(project: "K\(failure)")
            try await Task.sleep(for: .milliseconds(300))  // the fresh ones land behind them
            await DiskCache.drained()
            for state in [later, AccountState(account: state.account)] {
                let known = await state.cachedSprints(project: "K\(failure)")
                XCTAssertEqual(known.map(\.id), [1, 2, 11, 12])
            }
        }
        // A board Jira refuses has none.
        BoardStub.refused.withLock { $0 = [1: 403] }
        let refused = await state.sprints(project: "S")
        XCTAssertEqual(refused.map(\.id), [1, 2])

        // Its no to the project's boards stands for the session (CON-239), a failure does not.
        for (status, later) in [(403, []), (500, [1, 2, 11, 12])] {
            BoardStub.refused.withLock { $0 = [-1: status] }
            let none = await state.sprints(project: "T\(status)")
            XCTAssertEqual(none, [])
            BoardStub.refused.withLock { $0 = [:] }
            let next = await state.sprints(project: "T\(status)")
            XCTAssertEqual(next.map(\.id), later)
        }
    }
}

/// Answers every request to writes.atlassian.net as a Mac with no network would: a page that moves to another issue
/// shows what memory holds and nothing Jira says.
final class OfflineWriteStub: StubProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "writes.atlassian.net" }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
}

/// Holds a write's request until the test lets it answer.
actor WriteGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

actor WriteLog {
    private(set) var entries: [String] = []
    func add(_ entry: String) { entries.append(entry) }
}

/// The optimistic write queue (CON-330) under rapid presses, ↓ and ↑ between issues, failures and two windows on one
/// issue. Writes go through `IssueDetailStore.perform` as the page's `set` sends them; Jira is `OfflineWriteStub`.
final class WriteQueueRaceTests: XCTestCase {
    override func setUp() { URLProtocol.registerClass(OfflineWriteStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(OfflineWriteStub.self) }

    private let me = try! JSONDecoder().decode(
        JiraUser.self, from: Data(#"{"accountId":"me","displayName":"Me"}"#.utf8))

    @MainActor private func account() -> AccountState {
        AccountState(account: Account(site: URL(string: "https://writes.atlassian.net")!, email: "e", token: "t"))
    }

    /// A whole page (its thread loaded), so leaving it keeps it among the recent pages as `load` does.
    @MainActor private func page(_ target: IssueTarget, assignee: JiraUser? = nil) throws -> IssueDetailStore {
        let json = issueJSON(target.key, summary: "S", more: #","comment":{"comments":[],"total":0}"#)
        var issue = try JSONDecoder().decode(Issue.self, from: Data(json.utf8))
        issue.fields.assignee = assignee
        return IssueDetailStore(
            seed: PageSeed(
                target: target, issue: issue, children: [], related: [:], editMeta: nil, transitions: [], sprints: []))
    }

    /// The page's assignee change, as `IssueDetailView.set` stages it. `session` tells the issue's other windows.
    @MainActor private func assign(
        _ store: IssueDetailStore, _ state: AccountState, _ user: JiraUser?, in session: Session,
        _ op: @escaping @Sendable () async throws -> Void
    ) throws -> Task<Bool, Never> {
        let target = try XCTUnwrap(store.displayed)
        let finish = state.writes.stage(try XCTUnwrap(store.issue), \.fields.assignee, user)
        return store.show({ $0.fields.assignee = user }, finish, on: target, in: session) {
            store.perform(state, key: target.key, finish: $0, refresh: {}) { _ in try await op() }
        }
    }

    /// I, then ↓ before Jira answers; the assignment fails; ↑ back. The page came back from the recent pages as it was
    /// left, assigned to me, and with no network it stayed so: Jira never had the assignment.
    @MainActor func testAnAssignmentThatFailedWhileThePageWasAwayIsNotShownOnReturn() async throws {
        let state = account()
        let a = IssueTarget(accountID: state.id, key: "WQ-11")
        let b = IssueTarget(accountID: state.id, key: "WQ-12")
        let store = try page(a)
        let gate = WriteGate()
        let write = try assign(store, state, me, in: Session(accounts: [])) {
            await gate.wait()
            throw URLError(.notConnectedToInternet)
        }
        await store.load(state, key: b.key, full: false)
        XCTAssertEqual(store.displayed, b)
        await gate.open()
        let ok = await write.value
        XCTAssertFalse(ok)
        XCTAssertFalse(state.writes.hasEdits(a.key))
        await store.load(state, key: a.key, full: false)
        XCTAssertEqual(store.displayed, a)
        XCTAssertNil(store.issue?.fields.assignee, "the failed assignment came back with the page")
    }

    /// I to unassign, ↓ and ↑ while Jira is still answering: the page comes back unassigned, and stays so once Jira
    /// accepts. A nil value staged must win over the assignee the page was left with.
    @MainActor func testAnUnassignmentStillOutWhenThePageComesBackShowsUnassigned() async throws {
        let state = account()
        let a = IssueTarget(accountID: state.id, key: "WQ-31")
        let b = IssueTarget(accountID: state.id, key: "WQ-32")
        let store = try page(a, assignee: me)
        let gate = WriteGate()
        let write = try assign(store, state, nil, in: Session(accounts: [])) { await gate.wait() }
        await store.load(state, key: b.key, full: false)
        await store.load(state, key: a.key, full: false)
        XCTAssertEqual(store.displayed, a)
        XCTAssertNil(store.issue?.fields.assignee, "the page came back assigned while the unassignment was out")
        await gate.open()
        let ok = await write.value
        XCTAssertTrue(ok)
        XCTAssertNil(store.issue?.fields.assignee)
        XCTAssertFalse(state.writes.hasEdits(a.key))
    }

    /// I in one window, then I in a second window on the same issue, which reads the first's change and unassigns.
    /// The unassignment goes out only after the assignment has answered, whatever order Jira answers in, and both
    /// windows end on the last write Jira accepted.
    @MainActor func testAssignInOneWindowAndUnassignInAnotherSettleOnTheLastSuccess() async throws {
        for (firstOK, secondOK) in [(true, true), (true, false), (false, true), (false, false)] {
            let label = "assign \(firstOK ? "ok" : "fails"), unassign \(secondOK ? "ok" : "fails")"
            let state = account()
            let t = IssueTarget(accountID: state.id, key: "WQ-21")
            let (w1, w2) = (try page(t), try page(t))
            let session = Session(accounts: [])
            let windows = [w1, w2].map { window in session.issueChanges.sink { window.apply($0) } }
            defer { windows.forEach { $0.cancel() } }
            let (g1, g2) = (WriteGate(), WriteGate())
            let log = WriteLog()
            let first = try assign(w1, state, me, in: session) {
                await log.add("assign")
                await g1.wait()
                if !firstOK { throw URLError(.timedOut) }
            }
            XCTAssertEqual(w2.issue?.fields.assignee, me, label)
            let to = IssueActions.isMine(assignee: w2.issue?.fields.assignee?.accountId, me: me.accountId) ? nil : me
            XCTAssertNil(to, "window 2's I read the issue from before window 1's press: \(label)")
            let second = try assign(w2, state, to, in: session) {
                await log.add("unassign")
                await g2.wait()
                if !secondOK { throw URLError(.timedOut) }
            }
            XCTAssertNil(w1.issue?.fields.assignee, label)
            await g2.open()  // the unassignment's answer is ready first; it must still wait its turn
            while await log.entries.isEmpty { await Task.yield() }
            for _ in 0..<50 { await Task.yield() }
            let started = await log.entries
            XCTAssertEqual(started, ["assign"], "both writes were out at once: \(label)")
            await g1.open()
            _ = await (first.value, second.value)
            let ended = await log.entries
            XCTAssertEqual(ended, ["assign", "unassign"], label)
            let expected: JiraUser? = secondOK ? nil : firstOK ? me : nil
            XCTAssertEqual(w1.issue?.fields.assignee, expected, "window 1: \(label)")
            XCTAssertEqual(w2.issue?.fields.assignee, expected, "window 2: \(label)")
            XCTAssertFalse(state.writes.hasEdits(t.key), label)
        }
    }

    /// A comment sent, then ↓ before Jira's receipt; ↑ back: it is on the thread, as Jira's own once that came, and
    /// gone if Jira refused it. With no network nothing but memory can say so.
    @MainActor func testACommentSentBeforeLeavingThePageIsThereOnReturn() async throws {
        for refused in [false, true] {
            let state = account()
            let a = IssueTarget(accountID: state.id, key: refused ? "WQ-43" : "WQ-41")
            let b = IssueTarget(accountID: state.id, key: "WQ-42")
            let store = try page(a)
            let gate = WriteGate()
            let sent = Sent(.document(markdown: "Sent"), parent: nil, author: me, among: [])
            let real = Comment(
                id: "9", author: me, body: .document(markdown: "Sent"), created: .now, updated: .now, parentId: nil)
            // As the page's `change`.
            let (apply, finish) = state.writes.stage(try XCTUnwrap(store.issue), \.thread, sent.draft.id) {
                sent.show(in: &$0)
            }
            let post = store.show(apply, finish, on: a, in: Session(accounts: [])) {
                store.perform(state, key: a.key, finish: $0, refresh: {}) { _ in
                    await gate.wait()
                    if refused { throw URLError(.notConnectedToInternet) }
                    await MainActor.run { sent.receipt = real }
                }
            }
            await store.load(state, key: b.key, full: false)
            await store.load(state, key: a.key, full: false)
            XCTAssertEqual(store.issue?.thread?.map(\.id), [sent.draft.id], "gone while still on its way")
            await store.load(state, key: b.key, full: false)
            await gate.open()
            let ok = await post.value
            XCTAssertEqual(ok, !refused)
            XCTAssertNil(store.issue?.thread, "it landed on another issue's page")
            await store.load(state, key: a.key, full: false)
            XCTAssertEqual(store.displayed, a)
            XCTAssertEqual(store.issue?.thread, refused ? [] : [real])
            XCTAssertEqual(store.issue?.fields.comment?.total, refused ? 0 : 1)
        }
    }
}

/// Takes or refuses a comment posted to bin.atlassian.net, a little later; everything else is not found.
final class BinStub: StubProtocol {
    static let refuses = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "bin.atlassian.net" }
    override func startLoading() {
        let posts = request.httpMethod == "POST" && request.url?.lastPathComponent == "comment"
        let status = !posts ? 404 : Self.refuses.withLock { $0 } ? 403 : 201
        nonisolated(unsafe) let me = self
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
            me.answer(#"{"errorMessages":["No"]}"#, status: status)
        }
    }
}

/// A site that keeps what it is asked and refuses the requests that carry what the test says.
private final class BinnedStub: StubProtocol {
    static let asked = Mutex<[String]>([])
    static let refuses = Mutex<String?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "binned.atlassian.net" }
    override func startLoading() {
        let line = "\(request.httpMethod ?? "") \(request.url?.lastPathComponent ?? "")"
        let all = line + " " + String(decoding: sent, as: UTF8.self)
        Self.asked.withLock { $0.append(all) }
        let refused = Self.refuses.withLock { $0 }.map(all.contains) == true
        answer(refused ? "{}" : line == "GET 7" ? "bytes" : "[]", status: refused ? 400 : 200)
    }

    /// What it was asked since the last call.
    static func take() -> [String] {
        asked.withLock { all in
            defer { all = [] }
            return all
        }
    }
}

final class BinRestoreTests: XCTestCase {
    override func setUp() { URLProtocol.registerClass(BinStub.self) }
    override func tearDown() { URLProtocol.unregisterClass(BinStub.self) }

    /// An item restored leaves the list at once and the disk only once Jira has it; refused, it is back in its place.
    /// Emptying the Bin meanwhile takes the others and never that one.
    @MainActor func testARestoredItemIsGoneAtOnceAndBackIfJiraRefusesIt() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/items.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let session = Session()
        let state = AccountState(
            account: Account(site: URL(string: "https://bin.atlassian.net")!, email: "e", token: "t"))
        session.attach(state)
        let all = (1...3).map {
            BinItem(
                id: UUID(), date: Date(timeIntervalSinceReferenceDate: Double($0)), accountID: state.id, key: "B-\($0)",
                kind: .comment(.document(markdown: "\($0)"), parent: nil))
        }
        func onDisk() throws -> [String] {
            try JSONDecoder().decode([BinItem].self, from: Data(contentsOf: file)).map(\.key)
        }
        for (refuses, empties) in [(false, false), (true, false), (false, true), (true, true)] {
            let label = "refuses \(refuses), empties \(empties)"
            BinStub.refuses.withLock { $0 = refuses }
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: file)
            let bin = Bin(file: file)
            let sent = bin.restore(all[1], session: session)
            XCTAssertEqual(bin.shown.map(\.key), ["B-1", "B-3"], label)
            XCTAssertEqual(try onDisk(), ["B-1", "B-2", "B-3"], label)
            if empties {
                bin.empty()
                XCTAssertTrue(bin.shown.isEmpty, label)
                try await Task.sleep(for: .milliseconds(450))  // past the writer's delay, before Jira answers
                XCTAssertEqual(try onDisk(), ["B-2"], "\(label): emptied with one on its way")
            }
            do {
                try await sent.value
                XCTAssertFalse(refuses, label)
            } catch {
                XCTAssertTrue(refuses, label)
                XCTAssertEqual(error.localizedDescription, "No", label)
            }
            let left = empties ? (refuses ? ["B-2"] : []) : refuses ? ["B-1", "B-2", "B-3"] : ["B-1", "B-3"]
            XCTAssertEqual(bin.shown.map(\.key), left, label)
            for _ in 0..<200 where try onDisk() != left { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(try onDisk(), left, label)
        }
    }
}

extension BinRestoreTests {
    /// An account at the site above and a folder for its Bin, not made yet.
    @MainActor private func binned() -> (session: Session, state: AccountState, folder: URL) {
        URLProtocol.registerClass(BinnedStub.self)
        BinnedStub.asked.withLock { $0 = [] }
        BinnedStub.refuses.withLock { $0 = nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock {
            URLProtocol.unregisterClass(BinnedStub.self)
            try? FileManager.default.removeItem(at: folder)
        }
        let state = AccountState(
            account: Account(site: URL(string: "https://binned.atlassian.net")!, email: "e", token: "t"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BinnedStub.self]
        state.client.mediaSession = URLSession(configuration: config)
        let session = Session(accounts: [])
        session.attach(state)
        return (session, state, folder)
    }

    /// The Bin has a file's bytes before Jira drops it: with no room for them it stays in Jira (CON-484).
    @MainActor func testAFileIsDeletedOnlyOnceTheBinHasItsBytes() async throws {
        let (session, state, folder) = binned()
        let bin = Bin(file: folder.appending(path: "items.json"))
        let name = String(repeating: "n", count: 251) + ".txt"  // as long as Jira and the disk take
        let file = Attachment(
            id: "7", filename: name, mimeType: nil, size: 5, content: state.account.site.appending(path: "7"),
            thumbnail: nil, created: .now, author: nil)
        func delete() async -> Bool {
            do { try await bin.delete(file, of: "QA-1", client: state.client) } catch { return false }
            return true
        }

        try Data().write(to: folder)  // no folder can be made here, so nothing can be kept
        let unkept = await delete()
        XCTAssertFalse(unkept)
        XCTAssertEqual(BinnedStub.take(), ["GET 7 "], "deleted with no copy of it")
        XCTAssertTrue(bin.items.isEmpty)
        try FileManager.default.removeItem(at: folder)

        BinnedStub.refuses.withLock { $0 = "DELETE" }
        let refused = await delete()
        XCTAssertFalse(refused)
        XCTAssertEqual(BinnedStub.take(), ["GET 7 ", "DELETE 7 "])
        XCTAssertTrue(bin.items.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])

        BinnedStub.refuses.withLock { $0 = nil }
        let deleted = await delete()
        XCTAssertTrue(deleted)
        XCTAssertEqual(BinnedStub.take(), ["GET 7 ", "DELETE 7 "])
        try await bin.restore(try XCTUnwrap(bin.items.first), session: session).value
        let upload = try XCTUnwrap(BinnedStub.take().first)
        XCTAssertTrue(upload.hasPrefix("POST attachments") && upload.contains(name) && upload.contains("bytes"), upload)
        XCTAssertTrue(bin.items.isEmpty)
    }

    /// A reply goes back under its parent, or on its own where that thread is gone. One saved before replies kept their
    /// parent still opens (CON-484).
    @MainActor func testAReplyGoesBackUnderItsParent() async throws {
        let (session, state, folder) = binned()
        /// A Bin of its own for each, with what the disk has.
        func bin(_ saved: Data) throws -> Bin {
            let file = folder.appending(path: "\(UUID())/items.json")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try saved.write(to: file)
            return Bin(file: file)
        }
        let saved = """
            [{"id":"\(UUID())","date":5,"accountID":"\(state.id)","key":"QA-1","kind":{"comment":{"_0":
            {"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Old"}]}]}}}}]
            """
        let old = try XCTUnwrap(bin(Data(saved.utf8)).items.first)
        XCTAssertEqual(old.detail, "Old")
        let reply = BinItem(
            id: UUID(), date: .now, accountID: state.id, key: "QA-1",
            kind: .comment(.document(markdown: "Reply"), parent: "9"))

        /// The parent each comment sent to Jira names, and whether the item left the Bin.
        func restore(_ item: BinItem, refusing: String? = nil) async throws -> (parents: [Bool], left: Bool) {
            let bin = try bin(JSONEncoder().encode([item]))
            BinnedStub.refuses.withLock { $0 = refusing }
            try? await bin.restore(try XCTUnwrap(bin.items.first), session: session).value
            let sent = BinnedStub.take()
            XCTAssertTrue(sent.allSatisfy { $0.hasPrefix("POST comment") && $0.contains(item.detail) }, "\(sent)")
            return (sent.map { $0.contains(#""parentId":"9""#) }, bin.items.isEmpty)
        }
        for (item, refusing, parents, left) in [
            (old, nil, [false], true), (reply, nil, [true], true), (reply, "parentId", [true, false], true),
            (reply, "POST", [true, false], false), (old, "POST", [false], false),
        ] as [(BinItem, String?, [Bool], Bool)] {
            let result = try await restore(item, refusing: refusing)
            let label = "\(item.detail), refusing \(refusing ?? "nothing")"
            XCTAssertEqual(result.parents, parents, label)
            XCTAssertEqual(result.left, left, label)
        }
    }
}

/// CON-306 on the testers' 1512×982 screen: menu bar to y 949, Dock up to y 54 (AppKit's y, up).
final class WindowFitTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 54, width: 1512, height: 895)

    func testAWindowInsideTheFreeAreaStaysAsItIs() {
        let f = CGRect(x: 300, y: 100, width: 640, height: 600)
        XCTAssertEqual(WindowFit.fitted(f, in: visible, minHeight: 600), f)
        XCTAssertEqual(WindowFit.cascaded(f, from: [], in: visible, step: 28, minHeight: 600), f)
    }

    /// Tester D: a New Issue window at (14, 322) from the top grew to 653 pt after a clone, its bottom at 975.
    func testANewIssueWindowGrownUnderTheDockMovesUpWhole() {
        let grown = CGRect(x: 14, y: 982 - 322 - 653, width: 640, height: 653)
        let f = WindowFit.fitted(grown, in: visible, minHeight: grown.height)
        XCTAssertEqual(f, CGRect(x: 14, y: 54, width: 640, height: 653))
    }

    /// Tester A: an issue window 820 tall cascaded to 135 from the top, 27 pt under the Dock.
    func testAnIssueWindowUnderTheDockShrinksKeepingItsCascadedTop() {
        let stepped = CGRect(x: 40, y: 982 - 135 - 820, width: 980, height: 820)
        let f = WindowFit.fitted(stepped, in: visible, minHeight: 508)
        XCTAssertEqual(f.maxY, stepped.maxY, "the cascade's offset was lost")
        XCTAssertEqual(f.minY, visible.minY)
        XCTAssertEqual(f.minX, 40)
    }

    func testAnIssueWindowAtItsLeastHeightMovesUpInstead() {
        let low = CGRect(x: 40, y: 0, width: 980, height: 540)  // 486 pt above the Dock
        XCTAssertEqual(
            WindowFit.fitted(low, in: visible, minHeight: 508), CGRect(x: 40, y: 54, width: 980, height: 508))
    }

    func testTallerThanTheFreeAreaKeepsTheTitleBarBelowTheMenuBar() {
        let tall = CGRect(x: 14, y: 0, width: 640, height: 960)
        let f = WindowFit.fitted(tall, in: visible, minHeight: tall.height)
        XCTAssertEqual(f.maxY, visible.maxY)
        XCTAssertEqual(f.height, 960)
    }

    func testOffTheRightEdgeComesBackLeftEdgeFirst() {
        let f = WindowFit.fitted(CGRect(x: 1200, y: 100, width: 640, height: 500), in: visible, minHeight: 500)
        XCTAssertEqual(f.maxX, visible.maxX)
        let wide = WindowFit.fitted(CGRect(x: 100, y: 100, width: 1600, height: 500), in: visible, minHeight: 500)
        XCTAssertEqual(wide.minX, visible.minX)
    }

    /// Tester D: every window of a ⌘N burst opened at the same spot under the Dock.
    func testANewIssueBurstCascadesInsideTheFreeAreaOnNoOtherWindow() {
        let spot = CGRect(x: 14, y: 982 - 322 - 653, width: 640, height: 653)
        var placed: [CGRect] = []
        for _ in 0..<5 {
            let f = WindowFit.cascaded(spot, from: placed, in: visible, step: 28, minHeight: spot.height)
            XCTAssertTrue(visible.contains(f), "\(f) leaves the free area")
            XCTAssertFalse(WindowFit.covers(f, placed), "\(f) lies on another window")
            XCTAssertEqual(f.size, spot.size)
            placed.append(f)
        }
    }

    func testACascadeWithEverySpotTakenEnds() {
        let f = CGRect(x: 0, y: 54, width: 1512, height: 895)
        XCTAssertEqual(WindowFit.cascaded(f, from: [f], in: visible, step: 28, minHeight: f.height), f)
    }
}
/// The Composer's per-keystroke work on a long text (CON-315): the mention query reads only the caret's last
/// characters and the sizing text stops once it is past the box's height, with the results the whole text gave.
final class ComposerLongTextTests: XCTestCase {
    @MainActor func testReturnOnANumberedListChecksTheNextNumber() {
        let tv = NSTextView()
        for (line, continuation) in [
            ("9. Item", "\n10. "), ("4) [x] Done", "\n5) [ ] "), ("- Bullet", "\n- "),
            ("\(Int.max). Item", ""), ("\(Int.max)0. Item", ""),
        ] {
            tv.string = line
            tv.setSelectedRange(NSRange(location: line.utf16.count, length: 0))
            XCTAssertEqual(Composer.continueList(in: tv), !continuation.isEmpty)
            XCTAssertEqual(tv.string, line + continuation)
        }
    }

    @MainActor func testTextFromTheEditorKeepsExactUnicodeInNativeStorage() {
        let value = String(repeating: "Cafe\u{301} 👩🏽‍💻 日本語\r\n", count: 1600)
        let fromEditor = NSMutableString(string: value)
        let text = Composer.native(fromEditor as String)
        fromEditor.append("!")
        XCTAssertTrue(text.isContiguousUTF8)
        XCTAssertTrue(text.utf8.elementsEqual(value.utf8))
    }

    /// A view with an editor in it, in a window off screen.
    @MainActor private final class Screen {
        let window = NSWindow(
            contentRect: NSRect(x: -30_000, y: -30_000, width: 700, height: 600), styleMask: [.borderless],
            backing: .buffered, defer: false)
        init() {
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AnyView(EmptyView()))
            window.orderFrontRegardless()
        }
        func show(_ view: some View) {
            (window.contentView as? NSHostingView<AnyView>)?.rootView =
                AnyView(view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
            turn()
        }
        func turn(_ seconds: TimeInterval = 0.05) {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
            window.layoutIfNeeded()
        }
        func textView() throws -> NSTextView {
            func find(_ v: NSView) -> NSTextView? { v as? NSTextView ?? v.subviews.lazy.compactMap(find).first }
            return try XCTUnwrap(window.contentView.flatMap(find))
        }
        /// Its text view, with the keyboard, the caret at the end.
        func editor() throws -> NSTextView {
            let tv = try textView()
            window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
            return tv
        }
        func type(_ s: String) throws {
            let tv = try editor()
            for c in s {
                tv.insertText(String(c), replacementRange: tv.selectedRange())
                turn(0.005)
            }
        }
    }

    /// The owner of a composer's text, and how often it was told of it.
    @MainActor @Observable fileprivate final class Owner {
        var text: String { didSet { writes += 1 } }
        @ObservationIgnored var writes = 0
        /// The draft it was given to keep.
        @ObservationIgnored var kept: String?
        @ObservationIgnored var upload: ((Data, String) async throws -> URL)?
        init(_ text: String) { self.text = text }
        var composer: some View {
            Composer(
                text: Binding(get: { self.text }, set: { self.text = $0 }), mentions: .constant([:]), minHeight: 44,
                maxHeight: 260, uploadImage: upload, keep: { self.kept = $0 })
        }
    }

    /// Direct insertions share XCTest's event, and with it one step of undo.
    @MainActor private func asItsOwnEvent(_ undo: UndoManager, _ edit: () -> Void) {
        let automatic = undo.groupsByEvent
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        edit()
        undo.endUndoGrouping()
        undo.groupsByEvent = automatic
    }

    /// The comment box as the issue page holds it.
    private struct CommentBox: View {
        let target: IssueTarget
        var access = Account.CacheAccess()
        var body: some View {
            CommentComposer(
                target: target, access: access, disabled: false, focusRequest: 0,
                uploadImage: { _, _ in throw CancellationError() },
                send: { _ in Task { false } })
        }
    }

    /// CON-524: a press on the rim does what one on a text view's own inset does. Let go over its bounds, the text view
    /// alone would select from there to the text's start.
    @MainActor func testAPressOnTheRimIsOneOnTheTextBesideIt() throws {
        let (owner, screen) = (Owner("one two three\nfour five six\nseven eight nine"), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer.padding(20))
        let (w, tv) = (screen.window, try screen.textView())
        /// The selection after a press at the first point, drags to the others and a release at the last.
        func selected(_ points: [(CGFloat, CGFloat)], clicks: Int = 1) throws -> NSRange {
            let path = points.map { tv.convert(NSPoint(x: $0.0, y: $0.1), to: nil) }
            for p in path.dropFirst() {
                NSApp.postEvent(try mouse(.leftMouseDragged, at: p, in: w, clicks: clicks), atStart: false)
            }
            NSApp.postEvent(try mouse(.leftMouseUp, at: path[path.count - 1], in: w, clicks: clicks), atStart: false)
            let rim = try XCTUnwrap(w.contentView?.hitTest(path[0]))
            XCTAssertFalse(rim is NSTextView)
            rim.mouseDown(with: try mouse(.leftMouseDown, at: path[0], in: w, clicks: clicks))
            XCTAssertTrue(w.firstResponder === tv)
            return tv.selectedRange()
        }
        let under = tv.bounds.height + 3
        XCTAssertEqual(try selected([(40, -3)]), NSRange(location: 5, length: 0))
        XCTAssertEqual(try selected([(40, -3), (41, -2), (40, -2)]), NSRange(location: 5, length: 0), "a shaking hand")
        XCTAssertEqual(try selected([(-3, 24)]), NSRange(location: 14, length: 0))
        XCTAssertEqual(try selected([(tv.bounds.width + 3, 24)]), NSRange(location: 27, length: 0))
        XCTAssertEqual(try selected([(40, under)]), NSRange(location: 44, length: 0))
        XCTAssertEqual(try selected([(40, -3)], clicks: 2), NSRange(location: 4, length: 3))
        XCTAssertEqual(try selected([(40, -3), (45, 10), (60, 24)]), NSRange(location: 5, length: 19))
        XCTAssertEqual(try selected([(-3, 8), (-3, 40)]), NSRange(location: 0, length: 28))
    }

    /// CON-315: SwiftUI laid the page out around the editor on every key. The first edit can arrive before
    /// SwiftUI reports focus, so the AppKit editing notification must take it too.
    @MainActor func testTypingTellsTheOwnerOnlyWhenAskedAndKeepsTheDraftOnEveryKey() throws {
        for start in ["Short", String(repeating: "A paragraph of a long text, café 🙂\n\n", count: 900)] {
            let (owner, screen) = (Owner(start), Screen())
            defer { screen.window.close() }
            screen.show(owner.composer)
            let tv = try screen.editor()
            // In the first word, to see that the caret stays.
            tv.setSelectedRange(NSRange(location: 3, length: 0))
            func type(_ s: String) {
                for c in s {
                    tv.insertText(String(c), replacementRange: tv.selectedRange())
                    screen.turn(0.005)
                }
            }
            let writes = owner.writes
            type("x")
            XCTAssertEqual(owner.writes, writes)
            type("one two three four five")
            XCTAssertEqual(owner.writes, writes)
            let whole = start.prefix(3) + "xone two three four five" + start.dropFirst(3)
            XCTAssertEqual(tv.string, String(whole))
            XCTAssertEqual(owner.kept, String(whole))
            screen.show(owner.composer)  // the page renders for a reason of its own
            XCTAssertEqual(tv.string, String(whole))
            XCTAssertEqual(owner.writes, writes)
            Composer.handOverTyping()
            XCTAssertEqual(owner.text, String(whole))
            screen.turn()
            XCTAssertEqual(tv.selectedRange(), NSRange(location: 27, length: 0))
            XCTAssertTrue(tv.undoManager?.canUndo == true)
            type("y")
            XCTAssertEqual(owner.writes, writes + 1, "SwiftUI must not have the text view's edits back")
            Composer.handOverTyping()
            XCTAssertTrue(owner.text.hasPrefix(start.prefix(3) + "xone two three four fivey"))
        }
    }

    /// What an input method or a dead key does, by the same calls: a text underlined while it is composed, replaced a few
    /// times, then settled. It goes on through the text view undisturbed, and all of it arrives.
    @MainActor func testAnInputMethodComposesUndisturbed() throws {
        for start in ["", "Short "] {
            let (owner, screen) = (Owner(start), Screen())
            defer { screen.window.close() }
            screen.show(owner.composer)
            try screen.type("a")
            screen.turn()
            let tv = try screen.editor()
            let (before, nowhere) = (tv.string, NSRange(location: NSNotFound, length: 0))
            for part in ["n", "に", "にほ", "にほん", "日本"] {
                tv.setMarkedText(
                    part, selectedRange: NSRange(location: part.utf16.count, length: 0), replacementRange: nowhere)
                screen.turn()
                XCTAssertEqual(tv.string, before + part)
                XCTAssertEqual(tv.markedRange(), NSRange(location: before.utf16.count, length: part.utf16.count))
            }
            tv.insertText("日本", replacementRange: nowhere)
            tv.insertText("!", replacementRange: nowhere)
            screen.turn()
            XCTAssertFalse(tv.hasMarkedText())
            XCTAssertEqual(tv.string, start + "a日本!")
            XCTAssertEqual(owner.kept, start + "a日本!")
            Composer.handOverTyping()
            XCTAssertEqual(owner.text, start + "a日本!")
        }
    }

    @MainActor func testChangingOwnersWithTheSameTextKeepsTypingAndUndoWithTheNewOwner() throws {
        let (one, screen) = (Owner("draft"), Screen())
        defer { screen.window.close() }
        screen.show(one.composer)
        let tv = try screen.editor()
        let undo = try XCTUnwrap(tv.undoManager)
        let automatic = undo.groupsByEvent
        undo.groupsByEvent = false
        defer { undo.groupsByEvent = automatic }
        // Direct insertions share XCTest's event. Model two separate key presses.
        func insert(_ text: String) {
            tv.breakUndoCoalescing()
            undo.beginUndoGrouping()
            tv.insertText(text, replacementRange: tv.selectedRange())
            undo.endUndoGrouping()
            screen.turn()
        }
        insert("1")
        Composer.handOverTyping()
        screen.turn()
        XCTAssertEqual(one.text, "draft1")
        let two = Owner(one.text)
        screen.show(two.composer)
        XCTAssertTrue(try screen.textView() === tv)
        XCTAssertTrue(screen.window.firstResponder === tv)
        insert("2")
        XCTAssertEqual(two.kept, "draft12")
        Composer.handOverTyping()
        screen.turn()
        XCTAssertEqual(two.text, "draft12")
        undo.undo()
        screen.turn()
        XCTAssertEqual(tv.string, "draft1")
        XCTAssertEqual(two.kept, "draft1")
        Composer.handOverTyping()
        XCTAssertEqual(two.text, "draft1")
        XCTAssertEqual(one.text, "draft1")
        XCTAssertEqual(one.kept, "draft1")
        XCTAssertEqual(one.writes, 1)
    }

    /// A picture takes a while to upload, and by then its author may be typing in another box: the link took the keyboard
    /// back, and the rest of the words with it (CON-496).
    @MainActor func testAnUploadedPictureLeavesTheKeyboardInTheOtherBox() async throws {
        for stays in [true, false] {
            let (owner, other) = (Owner("Some text here"), Owner("Other"))
            let (gate, upload) = AsyncStream<Void>.makeStream()
            var uploading = false
            owner.upload = { _, _ in
                uploading = true
                for await _ in gate {}
                return URL(string: "https://uploads.invalid/1")!
            }
            // A panel takes the keyboard even while another app is active.
            let window = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled, .nonactivatingPanel],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(
                rootView: VStack {
                    owner.composer
                    other.composer
                })
            window.makeKeyAndOrderFront(nil)
            func views<V: NSView>(_ v: NSView?, _: V.Type) -> [V] {
                guard let v else { return [] }
                return ((v as? V).map { [$0] } ?? []) + v.subviews.flatMap { views($0, V.self) }
            }
            func editor(_ text: String) -> NSTextView? {
                views(window.contentView, NSTextView.self).first { $0.string == text }
            }
            await waitFor("no boxes") { editor(owner.text) != nil && editor(other.text) != nil }
            let box = try XCTUnwrap(editor(owner.text))
            let elsewhere = try XCTUnwrap(editor(other.text))
            window.makeFirstResponder(box)
            box.setSelectedRange(NSRange(location: 14, length: 0))
            asItsOwnEvent(try XCTUnwrap(box.undoManager)) {
                box.insertText("!", replacementRange: box.selectedRange())
            }
            box.setSelectedRange(NSRange(location: 5, length: 4))
            await waitFor("no box takes ⌘V") {
                pastePicture(in: views(window.contentView, WindowEventMonitor.MonitorView.self), of: window)
            }
            await waitFor("the picture is not uploading") { uploading }
            if !stays { window.makeFirstResponder(elsewhere) }
            upload.finish()
            await waitFor("no link") {
                if !window.isKeyWindow { window.makeKey() }  // another app's window can take that away
                return owner.text.contains("uploads.invalid") && box.string == owner.text
            }
            let link = owner.text.utf16.count - "Some text here!".utf16.count
            // In front of the selection, which stays; or at the end, with the caret after it.
            let selection = stays ? NSRange(location: 5 + link, length: 4) : NSRange(location: 15 + link, length: 0)
            await waitFor("the selection is elsewhere") {
                if !window.isKeyWindow { window.makeKey() }
                return box.selectedRange() == selection
            }
            for _ in 0..<10 { try await Task.sleep(for: .milliseconds(10)) }  // time for a box to take the keyboard
            XCTAssertTrue(window.firstResponder === (stays ? box : elsewhere))
            XCTAssertTrue(owner.text.hasPrefix(stays ? "Some [" : "Some text here!["), owner.text)
            XCTAssertTrue(
                owner.text.hasSuffix("](https://uploads.invalid/1)" + (stays ? "text here!" : "")), owner.text)
            XCTAssertEqual(elsewhere.string, "Other")
            guard stays else { continue }
            // ⌘Z takes the link back, then the "!" typed before it: that took out a letter of the link (CON-503).
            box.undoManager?.undo()
            XCTAssertEqual(box.string, "Some text here!")
            box.undoManager?.undo()
            XCTAssertEqual(box.string, "Some text here")
        }
    }

    /// Whether a box takes ⌘V with a picture.
    @MainActor private func pastePicture(in boxes: [WindowEventMonitor.MonitorView], of window: NSWindow) -> Bool {
        paste(in: boxes, of: window) { $0.setData(Data("picture".utf8), forType: .png) }
    }

    @MainActor func testTheOwnersOwnTextWinsOverWhatWasTyped() throws {
        let (owner, screen) = (Owner("a"), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer)
        try screen.type("bcd")
        XCTAssertEqual(try screen.editor().string, "abcd")
        owner.text = "another text"
        screen.turn(0.7)
        XCTAssertEqual(try screen.editor().string, "another text")
        Composer.handOverTyping()
        XCTAssertEqual(owner.text, "another text")
        try screen.type("!")
        Composer.handOverTyping()
        XCTAssertEqual(owner.text, "another text!")
    }

    /// The placeholder, the owner's button and the height of the box do not wait to be asked.
    @MainActor func testWhatShowsFollowsTheKeyAtOnce() throws {
        let (owner, screen) = (Owner(""), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer)
        try screen.type(" ")
        XCTAssertEqual(owner.text, " ")
        try screen.type("a")
        XCTAssertEqual(owner.text, " a")
        let tv = try screen.editor()
        let box = try XCTUnwrap(tv.enclosingScrollView)
        // At every number of lines the height the owner's text gives it, up from the least and to the most.
        func grown() -> [CGFloat] {
            (1...18).map { _ in
                tv.insertNewline(nil)
                screen.turn()
                let height = box.frame.height
                Composer.handOverTyping()
                screen.turn()
                XCTAssertEqual(height, box.frame.height, "\(tv.string.count) characters")
                return height
            }
        }
        XCTAssertEqual(box.frame.height, 44)
        let heights = grown()
        XCTAssertEqual(Array(heights.prefix(3)), [44, 50, 66])
        XCTAssertEqual(heights.last, 260)
        for height in heights.dropLast().reversed() {
            tv.deleteBackward(nil)
            screen.turn()
            XCTAssertEqual(box.frame.height, height)
        }
        tv.deleteBackward(nil)
        screen.turn()
        XCTAssertEqual(box.frame.height, 44)
        tv.selectAll(nil)
        tv.deleteBackward(nil)
        XCTAssertEqual(owner.text, "")
    }

    @MainActor func testUndoAndRedoRestoreTheEditorsDraftAndHeight() throws {
        let original = String(repeating: "A paragraph of a long text, café 🙂\n\n", count: 950)
        let (owner, screen) = (Owner(original), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer)
        let tv = try screen.editor()
        let box = try XCTUnwrap(tv.enclosingScrollView)
        XCTAssertEqual(box.frame.height, 260)
        tv.selectAll(nil)
        tv.deleteBackward(nil)
        screen.turn()
        XCTAssertEqual(tv.string, "")
        XCTAssertEqual(owner.kept, "")
        XCTAssertEqual(owner.text, "")
        XCTAssertEqual(box.frame.height, 44)
        tv.undoManager?.undo()
        screen.turn()
        XCTAssertTrue(tv.string == original, "Undo should restore the complete description")
        XCTAssertTrue(owner.kept == original, "Undo should also restore the persisted draft")
        XCTAssertTrue(owner.text == original, "Undo should also restore the owner's text")
        XCTAssertEqual(box.frame.height, 260)
        tv.undoManager?.redo()
        screen.turn()
        XCTAssertEqual(tv.string, "")
        XCTAssertEqual(owner.kept, "")
        XCTAssertEqual(owner.text, "")
        XCTAssertEqual(box.frame.height, 44)
    }

    @MainActor func testEditingAcrossTheHeightLimitKeepsTheSameEditorAndHistory() throws {
        let start = String(repeating: "長い\r\n", count: 30)
        let (owner, screen) = (Owner(start), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer)
        let tv = try screen.editor()
        let box = try XCTUnwrap(tv.enclosingScrollView)
        XCTAssertEqual(box.frame.height, 260)
        tv.selectAll(nil)
        tv.insertText("short", replacementRange: tv.selectedRange())
        screen.turn()
        XCTAssertTrue(try screen.textView() === tv)
        XCTAssertEqual(box.frame.height, 44)
        XCTAssertEqual(owner.kept, "short")
        tv.undoManager?.undo()
        screen.turn()
        XCTAssertTrue(try screen.textView() === tv)
        XCTAssertEqual(box.frame.height, 260)
        XCTAssertEqual(tv.string, start)
        XCTAssertEqual(owner.kept, start)
        tv.undoManager?.redo()
        screen.turn()
        XCTAssertEqual(box.frame.height, 44)
        Composer.handOverTyping()
        XCTAssertEqual(owner.text, "short")
    }

    /// Marks put in behind the text view left the undo of what was typed before them at its old place, where it took out
    /// another character (CON-503).
    @MainActor func testUndoAfterAFormatShortcutTakesBackItsMarksAndThenTheTyping() async throws {
        for (key, code, marked) in [("b", 11, "**Some** words!"), ("k", 40, "[Some](https://) words!")] {
            let (owner, screen) = (Owner("Some words"), Screen())
            defer { screen.window.close() }
            screen.show(owner.composer)
            let tv = try screen.editor()
            let undo = try XCTUnwrap(tv.undoManager)
            asItsOwnEvent(undo) { tv.insertText("!", replacementRange: tv.selectedRange()) }
            tv.setSelectedRange(NSRange(location: 0, length: 4))
            await waitFor("no editor takes ⌘\(key)") { press(key, UInt16(code), .command, in: screen.window) }
            XCTAssertEqual(tv.string, marked)
            XCTAssertEqual((tv.string as NSString).substring(with: tv.selectedRange()), "Some")
            XCTAssertEqual(owner.text, marked)
            undo.undo()
            XCTAssertEqual(tv.string, "Some words!")
            undo.undo()
            XCTAssertEqual(tv.string, "Some words")
            XCTAssertEqual(owner.kept, "Some words")
        }
    }

    /// What SwiftUI hands down around an editor, changed without a look at the editor itself.
    @MainActor @Observable fileprivate final class Surroundings {
        var scale: CGFloat = 2
        var scheme = ColorScheme.light
        var state = ControlActiveState.key
        static let changes: [(Surroundings) -> Void] = [
            { $0.scale += 0.2 }, { $0.scheme = $0.scheme == .light ? .dark : .light },
            { $0.state = $0.state == .key ? .inactive : .key },
        ]
    }
    private struct Surrounded<Content: View>: View {
        let around: Surroundings
        let content: Content
        var body: some View {
            content.environment(\.displayScale, around.scale).environment(\.colorScheme, around.scheme)
                .environment(\.controlActiveState, around.state)
        }
    }

    /// A zoom, another appearance or the window's key state had SwiftUI write the text it knew into the text view: the one
    /// from before the last mark, name or save. The next key made it the draft (CON-641).
    @MainActor func testAChangeOfSurroundingsLeavesTheTextCaretAndUndoAlone() async throws {
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        defer { Drafts.shared.update(target) { $0 = IssueDraft() } }
        for (start, comment) in [("", false), ("Jira's text\n\n", false), ("", true)] {
            let (owner, around, screen, other) = (Owner(start), Surroundings(), Screen(), Screen())
            defer { for s in [screen, other] { s.window.close() } }
            if comment {  // the draft is in another window too, which changes with this one
                for s in [other, screen] { s.show(Surrounded(around: around, content: CommentBox(target: target))) }
            } else {
                screen.show(Surrounded(around: around, content: owner.composer))
            }
            let tv = try screen.editor()
            let undo = try XCTUnwrap(tv.undoManager)
            var text = start
            func intact(_ what: String, _ caret: Int, _ length: Int = 0, line: UInt = #line) {
                for s in [other, screen] { s.turn() }
                XCTAssertEqual(tv.string, text, what, line: line)
                XCTAssertEqual(tv.selectedRange(), NSRange(location: caret, length: length), what, line: line)
            }
            func kept(_ what: String, line: UInt = #line) {
                XCTAssertEqual(comment ? Drafts.shared[target].comment : owner.kept, text, what, line: line)
            }
            for (i, change) in Surroundings.changes.enumerated() {
                let what = "\(start) comment \(comment) change \(i)"
                let at = text.utf16.count
                asItsOwnEvent(undo) { tv.insertText("new", replacementRange: tv.selectedRange()) }
                text += "new"
                change(around)
                intact("typing, \(what)", at + 3)
                tv.setSelectedRange(NSRange(location: at, length: 3))
                await waitFor("no editor takes ⌘B") { press("b", 11, .command, in: screen.window) }
                text = text.dropLast(3) + "**new**"
                intact("⌘B, \(what)", at + 2, 3)
                change(around)
                intact("marks, \(what)", at + 2, 3)
                kept(what)
                // No edit tells of what an input method is still composing.
                let (end, nowhere) = (text.utf16.count, NSRange(location: NSNotFound, length: 0))
                tv.setSelectedRange(NSRange(location: end, length: 0))
                tv.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
                text += "に"
                change(around)
                intact("composing, \(what)", end + 1)
                XCTAssertEqual(tv.markedRange(), NSRange(location: end, length: 1), what)
                tv.insertText("日", replacementRange: nowhere)
                text = text.dropLast() + "日"
                change(around)
                intact("composed, \(what)", end + 1)
                kept(what)
                Composer.handOverTyping()
                change(around)
                intact("handed over, \(what)", end + 1)
                if !comment { XCTAssertEqual(owner.text, text, what) }
            }
            while undo.canUndo { undo.undo() }
            XCTAssertEqual(tv.string, start)
            while undo.canRedo { undo.redo() }
            XCTAssertEqual(tv.string, text)
        }
    }

    @MainActor func testUndoRestoresTheDraftsExactUnicode() throws {
        let composed = "café"
        let decomposed = "cafe\u{301}"
        let (owner, screen) = (Owner(composed), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer)
        let tv = try screen.editor()
        tv.selectAll(nil)
        tv.insertText(decomposed, replacementRange: tv.selectedRange())
        screen.turn()
        XCTAssertTrue(owner.kept?.utf8.elementsEqual(decomposed.utf8) == true)
        tv.undoManager?.undo()
        screen.turn()
        XCTAssertTrue(owner.kept?.utf8.elementsEqual(composed.utf8) == true)
    }

    /// The window resized in the middle of the typing: the box fits all of the text at the new width, not what the owner has.
    @MainActor func testTheBoxFitsWhatIsTypedAtAnotherWidth() throws {
        let (owner, screen) = (Owner("a"), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer)
        for _ in 0..<3 { try screen.type("\n") }
        try screen.type(String(repeating: "word ", count: 20))
        XCTAssertNotEqual(owner.text, try screen.editor().string)
        let box = try XCTUnwrap(screen.editor().enclosingScrollView)
        let wide = box.frame.height
        screen.window.setContentSize(NSSize(width: 260, height: 600))
        screen.turn(0.1)
        let narrow = box.frame.height
        XCTAssertGreaterThan(narrow, wide)
        Composer.handOverTyping()
        screen.turn(0.1)
        XCTAssertEqual(box.frame.height, narrow)
    }

    @MainActor func testOnlyAnUntouchedCommentBoxFollowsTheSelection() throws {
        let one = IssueTarget(accountID: UUID(), key: "QA-1")
        let two = IssueTarget(accountID: UUID(), key: "QA-1")
        let screen = Screen()
        defer {
            screen.window.close()
            for t in [one, two] { Drafts.shared.update(t) { $0 = IssueDraft() } }
        }
        screen.show(CommentBox(target: one))
        let first = try screen.textView()
        screen.show(CommentBox(target: two))
        XCTAssertTrue(try screen.textView() === first)
        try screen.type("x")
        XCTAssertTrue(try screen.textView() === first)
        first.deleteBackward(nil)
        screen.turn()
        XCTAssertEqual(first.string, "")
        screen.show(CommentBox(target: one))
        let next = try screen.textView()
        XCTAssertFalse(next === first, "An empty box with Undo history still belongs to the previous account")
        XCTAssertEqual(next.string, "")
        XCTAssertEqual(Drafts.shared[one].comment, "")
        XCTAssertEqual(Drafts.shared[two].comment, "")
    }

    /// The untouched box of a preview goes from issue to issue: on the next, it lets go of a draft typed in another
    /// window.
    @MainActor func testABoxThatMovesOnLeavesTheDraftOfAnotherWindowAlone() throws {
        let (one, two) = (
            IssueTarget(accountID: UUID(), key: "QA-1"), IssueTarget(accountID: UUID(), key: "QA-2")
        )
        let (preview, window) = (Screen(), Screen())
        defer {
            for s in [preview, window] { s.window.close() }
            for t in [one, two] { Drafts.shared.update(t) { $0 = IssueDraft() } }
        }
        Drafts.shared.update(two) { $0.comment = "Two" }
        preview.show(CommentBox(target: one))
        window.show(CommentBox(target: one))
        try window.type("A long text, longer than the other")
        let box = try preview.textView()
        XCTAssertEqual(box.string, "A long text, longer than the other")
        preview.show(CommentBox(target: two))
        XCTAssertTrue(try preview.textView() === box)
        XCTAssertEqual(box.string, "Two")
        XCTAssertEqual(box.selectedRange(), NSRange(location: 3, length: 0))
        // SwiftUI looks at the text view again with what it had for it before.
        preview.show(CommentBox(target: two).disabled(true))
        preview.show(CommentBox(target: two).font(.title))
        Composer.handOverTyping()
        for s in [preview, window] { s.turn() }
        try window.type("!")
        XCTAssertEqual(try preview.textView().string, "Two")
        XCTAssertEqual(try window.textView().string, "A long text, longer than the other!")
        try preview.type("?")
        XCTAssertEqual(Drafts.shared[one].comment, "A long text, longer than the other!")
        XCTAssertEqual(Drafts.shared[two].comment, "Two?")
    }

    /// The link of a picture pasted in one box is in the draft's other boxes too, once the keyboard has moved on.
    @MainActor func testAnUploadedPicturesLinkIsInEveryBoxOfTheDraft() async throws {
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        let (gate, upload) = AsyncStream<Void>.makeStream()
        var uploading = false
        func box() -> NSPanel {
            let window = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled, .nonactivatingPanel],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: CommentComposer(
                    target: target, access: .init(), disabled: false, focusRequest: 0,
                    uploadImage: { _, _ in
                        uploading = true
                        for await _ in gate {}
                        return URL(string: "https://uploads.invalid/1")!
                    }, send: { _ in Task { false } }))
            window.makeKeyAndOrderFront(nil)
            return window
        }
        func views<V: NSView>(_ v: NSView?, _: V.Type) -> [V] {
            guard let v else { return [] }
            return ((v as? V).map { [$0] } ?? []) + v.subviews.flatMap { views($0, V.self) }
        }
        let (other, window) = (box(), box())
        defer {
            for w in [other, window] { w.close() }
            Drafts.shared.update(target) { $0 = IssueDraft() }
        }
        await waitFor("no boxes") { Drafts.shared.live(target).boxes.count == 2 }
        let tv = try XCTUnwrap(views(window.contentView, NSTextView.self).first)
        window.makeFirstResponder(tv)
        asItsOwnEvent(try XCTUnwrap(tv.undoManager)) { tv.insertText("Look: ", replacementRange: tv.selectedRange()) }
        await waitFor("no box takes ⌘V") {
            pastePicture(in: views(window.contentView, WindowEventMonitor.MonitorView.self), of: window)
        }
        await waitFor("the picture is not uploading") { uploading }
        window.makeFirstResponder(nil)
        upload.finish()
        await waitFor("no link") { Drafts.shared[target].comment.hasSuffix("](https://uploads.invalid/1)") }
        let text = Drafts.shared[target].comment
        XCTAssertTrue(text.hasPrefix("Look: ["), text)
        XCTAssertEqual(Drafts.shared.live(target).boxes.map(\.string), [text, text])
        XCTAssertFalse(window.firstResponder === tv)
        tv.undoManager?.undo()
        XCTAssertEqual(Drafts.shared[target].comment, "Look: ")
    }

    @MainActor func testAClosingCommentBoxCannotRecreateASignedOutDraft() throws {
        let user = Account(site: URL(string: "https://drafts.invalid")!, email: UUID().uuidString, token: "")
        let target = IssueTarget(accountID: user.id, key: "QA-14")
        let session = Session(accounts: [user])
        let screen = Screen()
        defer {
            screen.window.close()
            Drafts.shared.update(target) { $0 = IssueDraft() }
        }
        screen.show(CommentBox(target: target, access: user.cacheAccess))
        try screen.type("private")
        XCTAssertEqual(Drafts.shared[target].comment, "private")
        XCTAssertTrue(session.remove(user) { $0.isEmpty })
        // A final text callback lands before SwiftUI has taken the view off screen.
        try screen.type("late")
        screen.show(EmptyView())
        XCTAssertNil(Drafts.shared.issues[target])
    }

    /// A comment being typed is in its issue's draft for whoever reads it, and never in the next issue's.
    @MainActor func testACommentBeingTypedStaysWithItsIssue() throws {
        let (one, two) = (
            IssueTarget(accountID: UUID(), key: "QA-1"), IssueTarget(accountID: UUID(), key: "QA-2")
        )
        let screen = Screen()
        defer {
            screen.window.close()
            for t in [one, two] { Drafts.shared.update(t) { $0 = IssueDraft() } }
        }
        screen.show(CommentBox(target: one))
        try screen.type("draft")
        XCTAssertEqual(Drafts.shared[one].comment, "draft")
        try screen.type(" more")
        XCTAssertEqual(Drafts.shared.issues[one]?.comment, "draft more")
        try screen.type("!")
        screen.show(CommentBox(target: two))
        XCTAssertEqual(try screen.editor().string, "")
        XCTAssertEqual(Drafts.shared.issues[one]?.comment, "draft more!")
        XCTAssertNil(Drafts.shared.issues[two])
        try screen.type("other")
        XCTAssertEqual(Drafts.shared[two].comment, "other")
        XCTAssertEqual(Drafts.shared.issues[one]?.comment, "draft more!")

        // Back to a draft that reads as the box did before the last keys.
        Drafts.shared.update(one) { $0.comment = "other" }
        try screen.type(" keys")
        screen.show(CommentBox(target: one))
        XCTAssertEqual(try screen.editor().string, "other")
        XCTAssertEqual(Drafts.shared.issues[two]?.comment, "other keys")
        XCTAssertEqual(Drafts.shared.issues[one]?.comment, "other")
    }

    /// A window closed and opened again at once shows the issue on a page made anew: the keys just before are there.
    @MainActor func testTheLastKeysOutliveTheirPage() throws {
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        let screen = Screen()
        defer {
            screen.window.close()
            Drafts.shared.update(target) { $0 = IssueDraft() }
        }
        screen.show(CommentBox(target: target).id(1))
        try screen.type("one two")
        screen.show(CommentBox(target: target).id(2))
        XCTAssertEqual(Drafts.shared.issues[target]?.comment, "one two")
        XCTAssertEqual(try screen.editor().string, "one two")
        try screen.type(" three")
        screen.show(EmptyView())
        XCTAssertEqual(Drafts.shared.issues[target]?.comment, "one two three")
    }

    /// The same where the text is the page's and only the editor is made anew: a reply has no draft on disk.
    @MainActor func testTheLastKeysReachAnOwnerThatOutlivesTheEditor() throws {
        let (owner, screen) = (Owner("a"), Screen())
        defer { screen.window.close() }
        screen.show(owner.composer.id(1))
        try screen.type("bcd")
        screen.show(owner.composer.id(2))
        XCTAssertEqual(try screen.editor().string, "abcd")
        try screen.type("ef")
        screen.show(EmptyView())
        XCTAssertEqual(owner.text, "abcdef")
    }

    /// SwiftUI tells the box's owner of the first key in its next update, which can come after the second: the draft on
    /// disk must not go back to the first.
    @MainActor func testALateUpdateDoesNotTakeTheDraftBack() throws {
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        let screen = Screen()
        defer {
            screen.window.close()
            Drafts.shared.update(target) { $0 = IssueDraft() }
        }
        screen.show(CommentBox(target: target))
        let tv = try screen.editor()
        tv.insertText("o", replacementRange: tv.selectedRange())
        tv.insertText("n", replacementRange: tv.selectedRange())
        screen.turn()
        XCTAssertEqual(Drafts.shared.issues[target]?.comment, "on")
    }

    /// CON-330, with the text still being typed as Jira answers: a refused comment comes back above all of it.
    @MainActor func testARefusedCommentComesBackAboveWhatIsBeingTyped() throws {
        let target = IssueTarget(accountID: UUID(), key: "QA-1")
        let screen = Screen()
        defer {
            screen.window.close()
            Drafts.shared.update(target) { $0 = IssueDraft() }
        }
        screen.show(CommentBox(target: target))
        try screen.type("sent")
        Drafts.shared.send(target, text: "sent", mentions: [:])
        let tv = try screen.editor()
        tv.selectAll(nil)
        tv.deleteBackward(nil)
        screen.turn()
        XCTAssertEqual(Drafts.shared.issues[target]?.pendingComment?.text, "sent", "on disk until Jira has it")
        try screen.type("typed since")
        Drafts.shared.sent(target, ok: false)
        screen.turn()
        XCTAssertEqual(Drafts.shared.issues[target]?.comment, "sent\n\ntyped since")
        XCTAssertEqual(try screen.editor().string, "sent\n\ntyped since")
    }

    /// Kept while its New Issue window has a draft, and never a draft again once that was deleted or its issue made.
    @MainActor func testADescriptionBeingTypedIsKeptOnlyInADraftThatExists() {
        let request = CreateRequest()
        defer { Drafts.shared.removeCreate(request.id) }
        var text: String? { Drafts.shared.creates.first { $0.id == request.id }?.text }
        Drafts.shared.keep(request.id, text: "typed")
        XCTAssertNil(text)
        Drafts.shared.set(CreateDraft(request: request, summary: "[QA] unit test", text: "t"))
        Drafts.shared.keep(request.id, text: "typed")
        XCTAssertEqual(text, "typed")
        Drafts.shared.removeCreate(request.id)
        Drafts.shared.keep(request.id, text: "typed more")
        XCTAssertNil(text)
    }

    /// The query as it was found before: the pattern over all the text before the caret.
    private func whole(_ head: Substring, _ known: [String]) -> String? {
        guard let m = head.firstMatch(of: /@([\p{L}\p{N}][\p{L}\p{N} .'-]{0,30})$/) else { return nil }
        let name = String(m.1)
        return known.contains(where: { name.hasPrefix($0 + " ") || name == $0 }) ? nil : name
    }

    func testTheMentionQueryMatchesTheWholeTextsAnswer() {
        let long = String(repeating: "Steps to reproduce, café 🙂 ünïcödé\r\n", count: 900)  // over 31 000 characters
        let tails = [
            "", "@", "@a", "@Ann", "@Ann Lee", "@Ann Lee ", "@Ann Lee x", "hi @Zoë O'Neil-Smith", "e-mail a@b.c",
            "@" + String(repeating: "a", count: 31), "@" + String(repeating: "a", count: 32),
            "@x " + String(repeating: "b", count: 29), "@x @y", "@😀", "@Ann\n", "@1 2 3", "@@Bob", "x@Bob",
        ]
        for tail in tails {
            for known in [[], ["Ann Lee"], ["Bob", "Zoë O'Neil-Smith"]] {
                for text in [tail, long + tail] {
                    let head = text[...]
                    XCTAssertEqual(
                        Composer.mentionQuery(before: head, known: known), whole(head, known), "\(tail) \(known)")
                }
            }
        }
        XCTAssertEqual(Composer.mentionQuery(before: (long + "@Ann Le")[...], known: ["Ann Lee"]), "Ann Le")
        XCTAssertNil(Composer.mentionQuery(before: (long + "@Ann Lee ")[...], known: ["Ann Lee"]))
    }

    func testTheMentionQueryBeforeACaretMidText() {
        let text = String(repeating: "x\n", count: 16_000) + "@Ann" + String(repeating: " tail", count: 2_000)
        let caret = text.range(of: "@Ann")!.upperBound
        XCTAssertEqual(Composer.mentionQuery(before: text[..<caret], known: [String]()), "Ann")
    }

    func testOnlyEnoughExplicitLinesCanSkipMeasuringTheWrappedText() {
        XCTAssertFalse(Composer.fillsBox("", maxHeight: 420))
        XCTAssertFalse(Composer.fillsBox(String(repeating: "word ", count: 7_000), maxHeight: 420))
        for maxHeight: CGFloat in [260, 420] {
            let lines = String(repeating: "Paragraph café 🙂\r\n", count: Int(maxHeight / 10))
            XCTAssertFalse(Composer.fillsBox(lines, maxHeight: maxHeight))
            XCTAssertTrue(Composer.fillsBox(lines + "\n", maxHeight: maxHeight))
            XCTAssertTrue(Composer.fillsBox(String(repeating: lines, count: 50), maxHeight: maxHeight))
        }
    }
}

final class IssueWindowsTests: XCTestCase {
    /// One window for an issue, and a closed one goes to the next issue with nothing of the last. All in one turn of the
    /// run loop, before any of them comes on screen.
    @MainActor func testAClosedWindowTakesTheNextIssueAfresh() throws {
        let session = Session(accounts: [])
        let hint = UserDefaults.conductor.data(forKey: "lastIssueWindows")
        defer {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))  // the closed windows' bookkeeping
            UserDefaults.conductor.set(hint, forKey: "lastIssueWindows")
        }
        // Signed in: a window whose account is gone closes itself.
        let state = AccountState(
            account: Account(site: URL(string: "https://windows.invalid")!, email: "e", token: "t"))
        state.colorName = "blue"  // not dealt one, which is saved
        session.attach(state)
        let (a, b, c) = (
            IssueTarget(accountID: state.id, key: "QA-1"), IssueTarget(accountID: state.id, key: "QA-2"),
            IssueTarget(accountID: state.id, key: "QA-3")
        )
        IssueWindows.open(a)
        let first = try XCTUnwrap(IssueWindows.window(for: a))
        IssueWindows.open(a)
        XCTAssertTrue(IssueWindows.window(for: a) === first)
        IssueWindows.open(b)
        let second = try XCTUnwrap(IssueWindows.window(for: b))
        defer { second.close() }
        XCTAssertFalse(second === first)

        let page = try XCTUnwrap(first.delegate as? IssueWindowController).page
        let store = page.store
        first.close()
        XCTAssertNil(IssueWindows.window(for: a))
        XCTAssertTrue(store.paused, "a closed window's page must ask Jira for nothing")

        IssueWindows.open(c)
        defer {
            first.orderBack(nil)  // closed before and not on screen since, it took no second close and stayed open
            first.close()
            XCTAssertTrue(page.store.paused)
        }
        XCTAssertTrue(IssueWindows.window(for: c) === first)
        XCTAssertEqual(page.target, c)
        XCTAssertFalse(page.store === store)
        XCTAssertFalse(page.store.paused)
        XCTAssertTrue(first.isRestorable)
    }
}
