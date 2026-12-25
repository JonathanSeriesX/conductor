import Synchronization
import XCTest

@testable import Conductor

/// Answers more.atlassian.net: issue X-1, and its custom fields only when `up`; every `fields` asked for X-1 is kept.
final class MoreFieldsStub: URLProtocol {
    static let up = Mutex(true)
    static let asked = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "more.atlassian.net" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let more = query.contains { $0.name == "expand" }
        var (status, body) = (404, "{}")
        if url.lastPathComponent == "X-1" {
            Self.asked.withLock { $0.append(query.first { $0.name == "fields" }?.value ?? "") }
            if !more {
                (status, body) = (
                    200,
                    #"{"id":"1","key":"X-1","fields":{"summary":"s","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"},"comment":{"comments":[],"total":0}}}"#
                )
            } else if Self.up.withLock({ $0 }) {
                (status, body) = (
                    200,
                    #"{"id":"1","key":"X-1","fields":{"customfield_1":7},"names":{"customfield_1":"Seats"},"schema":{"customfield_1":{"type":"number","custom":"x:float","customId":1}}}"#
                )
            }
        }
        client?.urlProtocol(
            self,
            didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// The issue page's More Fields card (CON-274): what Jira's custom fields come to, on Cloud and on Server.
final class MoreFieldsTests: XCTestCase {
    private func client(_ site: String = "https://x.atlassian.net") -> JiraClient {
        JiraClient(account: Account(site: URL(string: site)!, email: "e", token: "t"))
    }

    /// One issue with each `(name, custom type, declared type, value as JSON)`, as Jira answers `expand=names,schema`.
    private func decode(_ fields: [(String, String, String, String)], _ client: JiraClient) throws -> [MoreField] {
        let id = { (n: Int) in "customfield_\(10000 + n)" }
        let values = fields.enumerated().map { #""\#(id($0))":\#($1.3)"# }
        let names = fields.enumerated().map { #""\#(id($0))":"\#($1.0)""# }
        let schema = fields.enumerated().map {
            #""\#(id($0))":{"type":"\#($1.2)","custom":"\#($1.1)","customId":1}"#
        }
        let json = """
            {"id":"1","key":"X-1","fields":{"resolution":null,"environment":"mac",\(values.joined(separator: ","))},
            "names":{"resolution":"Resolution","environment":"Environment",\(names.joined(separator: ","))},
            "schema":{"environment":{"type":"string","system":"environment"},\(schema.joined(separator: ","))}}
            """
        return try client.decoder.decode(MoreFieldsPage.self, from: Data(json.utf8)).fields
    }
    private let basic = "com.atlassian.jira.plugin.system.customfieldtypes:"

    func testEachFieldTypeBecomesWhatThePageShows() throws {
        let ann = #"{"accountId":"a1","displayName":"Ann","active":true,"avatarUrls":{"48x48":"https://x.test/a.png"}}"#
        let bob = #"{"accountId":"b1","displayName":"Bob"}"#
        let doc =
            #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Hi"}]}]}"#
        let fields = try decode(
            [
                ("Select", basic + "select", "option", #"{"self":"https://x.test/1","value":"Red","id":"1"}"#),
                ("Choices", basic + "multicheckboxes", "array", #"[{"value":"A","id":"1"},{"value":"B","id":"2"}]"#),
                (
                    "Cascade", basic + "cascadingselect", "option-with-child",
                    #"{"value":"Parent","id":"1","child":{"value":"Child","id":"2"}}"#
                ),
                ("Person", basic + "userpicker", "user", ann),
                ("People", basic + "multiuserpicker", "array", "[\(ann),\(bob)]"),
                ("Day", basic + "datepicker", "date", #""2026-10-31""#),
                ("Moment", basic + "datetime", "datetime", #""2026-10-05T09:56:55.551+0300""#),
                ("Number", basic + "float", "number", "2.5"),
                ("Note", basic + "textfield", "string", #"" two words ""#),
                ("Story", basic + "textarea", "string", doc),
                ("Link", basic + "url", "string", #""https://example.com/a?b=c""#),
                ("Tags", basic + "labels", "array", #"["x","y"]"#),
                ("Version", basic + "version", "version", #"{"self":"s","id":"3","name":"1.0","released":false}"#),
                ("Script", basic + "url", "string", #""javascript:alert(1)""#),
            ], client())
        XCTAssertEqual(
            fields.map(\.name),
            [
                "Cascade", "Choices", "Day", "Link", "Moment", "Note", "Number", "People", "Person", "Script", "Select",
                "Story", "Tags", "Version",
            ], "by name; Jira's own fields (environment) stay out")
        let value = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value) })
        XCTAssertEqual(value["Select"], .text(["Red"]))
        XCTAssertEqual(value["Choices"], .text(["A", "B"]))
        XCTAssertEqual(value["Cascade"], .text(["Parent > Child"]))
        guard case .people(let one) = value["Person"], case .people(let two) = value["People"] else {
            return XCTFail("people")
        }
        XCTAssertEqual(one.map(\.displayName), ["Ann"])
        XCTAssertEqual(one.first?.avatar, URL(string: "https://x.test/a.png"))
        XCTAssertEqual(two.map(\.displayName), ["Ann", "Bob"])
        XCTAssertEqual(value["Day"], .day("2026-10-31"))
        guard case .time(let moment) = value["Moment"] else { return XCTFail("time") }
        XCTAssertEqual(moment.timeIntervalSince1970, 1791183415.551, accuracy: 0.001)
        XCTAssertEqual(value["Number"], .number(2.5))
        XCTAssertEqual(value["Note"], .text(["two words"]))
        guard case .rich(let story) = value["Story"] else { return XCTFail("rich") }
        XCTAssertEqual(story.plainText, "Hi")
        XCTAssertEqual(value["Link"], .link(URL(string: "https://example.com/a?b=c")!))
        XCTAssertEqual(value["Tags"], .text(["x", "y"]))
        XCTAssertEqual(value["Version"], .text(["1.0"]))
        XCTAssertEqual(value["Script"], .text(["javascript:alert(1)"]), "only web addresses open")

        // The copy kept on disk is read back by the plain decoder, and is the same.
        let copy = try JSONDecoder().decode([MoreField].self, from: JSONEncoder().encode(fields))
        XCTAssertEqual(copy, fields)
    }

    func testEmptyFieldsAndJirasOwnStayOut() throws {
        let agile = "com.pyxis.greenhopper.jira:"
        let fields = try decode(
            [
                ("Null", basic + "select", "option", "null"),
                ("Blank", basic + "textfield", "string", #"" ""#),
                ("None", basic + "multiselect", "array", "[]"),
                (
                    "Empty story", basic + "textarea", "string",
                    #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[]}]}"#
                ),
                ("Rank", agile + "gh-lexo-rank", "any", #""0|i0001:""#),
                ("Sprint", agile + "gh-sprint", "array", #"[{"id":1,"name":"S","state":"active"}]"#),
                ("Epic Link", agile + "gh-epic-link", "any", #""X-2""#),
                ("Time in Status", "com.atlassian.jira.ext.charting:timeinstatus", "any", #""1_*:*_1_*:*_0""#),
                (
                    "Development", "com.atlassian.jira.plugins.jira-development-integration-plugin:devsummarycf", "any",
                    #""{pullrequest={}}""#
                ),
                (
                    "Broken SLA", "com.atlassian.servicedesk:sd-sla-field", "sd-servicelevelagreement",
                    #"{"errorMessage":"no goal"}"#
                ),
                (
                    "Idle SLA", "com.atlassian.servicedesk:sd-sla-field", "sd-servicelevelagreement",
                    #"{"id":"1","name":"Idle SLA","completedCycles":[]}"#
                ),
            ], client())
        XCTAssertEqual(fields, [])
    }

    func testAnUnknownShapeReadsAsTextNeverAsJSON() throws {
        let fields = try decode(
            [
                (
                    "Request", "com.atlassian.servicedesk:vp-origin", "any",
                    #"{"_links":{"web":"https://x.test"},"requestType":{"id":"7","name":"Get help"}}"#
                ),
                ("Rating", "com.example:rating", "any", #"{"rating":4}"#),
                (
                    "SLA", "com.atlassian.servicedesk:sd-sla-field", "sd-servicelevelagreement",
                    #"{"name":"SLA","completedCycles":[],"ongoingCycle":{"remainingTime":{"millis":1,"friendly":"3h 5m"}}}"#
                ),
                ("Stored", "com.example:json", "any", #""{\"title\":\"Inside\",\"n\":1}""#),
            ], client())
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value) }),
            [
                "Request": .text(["Get help"]), "Rating": .text(["4"]), "SLA": .text(["3h 5m"]),
                "Stored": .text(["Inside"]),
            ])
    }

    /// Server: rich text is wiki markup and a person has a username.
    func testServerValues() throws {
        let fields = try decode(
            [
                ("Story", basic + "textarea", "string", #""h2. Plan\n\n* *one*\n* two""#),
                ("Person", basic + "userpicker", "user", #"{"name":"ann","key":"JIRAUSER1","displayName":"Ann"}"#),
                ("Group", basic + "grouppicker", "group", #"{"name":"jira-users","self":"s"}"#),
            ], client("https://jira.example.com"))
        guard case .people(let people) = fields.first(where: { $0.name == "Person" })?.value,
            case .rich(let doc) = fields.first(where: { $0.name == "Story" })?.value
        else { return XCTFail("\(fields)") }
        XCTAssertEqual(people.map(\.accountId), ["ann"])
        XCTAssertEqual(doc.content?.map(\.type), ["heading", "bulletList"])
        XCTAssertEqual(fields.first { $0.name == "Group" }?.value, .text(["jira-users"]))
    }

    /// The page's own request stays as it was; the fields come after it, and from the disk the next time.
    @MainActor func testTheFieldsComeInARequestOfTheirOwnAndAreKeptForTheNextTime() async throws {
        URLProtocol.registerClass(MoreFieldsStub.self)
        let account = Account(site: URL(string: "https://more.atlassian.net")!, email: "e@more.test", token: "t")
        defer {
            URLProtocol.unregisterClass(MoreFieldsStub.self)
            Spotlight.forget(host: "more.atlassian.net")
            try? FileManager.default.removeItem(
                at: URL.applicationSupportDirectory.appending(path: "Conductor/cache/more.atlassian.net|e@more.test"))
        }
        let state = AccountState(account: account)
        let seats = [MoreField(id: "customfield_1", name: "Seats", value: .number(7))]
        let store = IssueDetailStore()
        await store.load(state, key: "X-1")
        XCTAssertEqual(store.moreFields, seats)
        let asked = MoreFieldsStub.asked.withLock { $0 }
        XCTAssertEqual(asked.first, state.client.detailFields)
        XCTAssertEqual(asked.count, 2)
        XCTAssertTrue(asked.last?.hasPrefix("*all,-summary,-description,") == true)

        // Jira does not answer for them: what the disk has stays. The launch path reads the same copy.
        MoreFieldsStub.up.withLock { $0 = false }
        for _ in 0..<200 where DiskCache.load([MoreField].self, account: account, name: "more-X-1") == nil {
            try await Task.sleep(for: .milliseconds(5))  // the write is in the background
        }
        let target = IssueTarget(accountID: account.id, key: "X-1")
        IssueDetailStore.prepare([target])
        IssueDetailStore.seed([target], account: account, cached: CachedAccount(account))
        XCTAssertEqual(IssueDetailStore.takeSeed(target, writes: state.writes)?.moreFields, seats)
        await store.load(state, key: "X-1")
        XCTAssertEqual(store.moreFields, seats)
    }
}
