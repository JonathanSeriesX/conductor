import Quartz
import XCTest

@testable import Conductor

/// What every network stub repeats. A subclass says which requests are its own and answers them.
class StubProtocol: URLProtocol {
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    /// The request's body: the loading system hands it over as a stream.
    var sent: Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var (data, chunk) = (Data(), [UInt8](repeating: 0, count: 4096))
        while case let n = stream.read(&chunk, maxLength: chunk.count), n > 0 { data.append(chunk, count: n) }
        return data
    }

    func answer(_ body: String, status: Int = 200, headers: [String: String]? = nil) {
        answer(Data(body.utf8), status: status, headers: headers)
    }
    func answer(_ body: Data, status: Int = 200, headers: [String: String]? = nil) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Carries a stub across to whatever answers it later.
struct Unchecked<T>: @unchecked Sendable { let value: T }

/// A Task in To Do, as Jira sends it. `more` is the rest of its fields, each after a comma.
func issueJSON(_ key: String = "QA-1", id: String = "1", summary: String = "s", more: String = "") -> String {
    #"{"id":"\#(id)","key":"\#(key)","fields":{"summary":"\#(summary)","status":{"id":"1","name":"To Do","statusCategory":{"key":"new","name":"To Do"}},"issuetype":{"id":"1","name":"Task"}\#(more)}}"#
}

extension IssueListStore {
    /// Changes the rows' copies of `targets`, as a change announced from elsewhere does.
    func patch(_ targets: [IssueTarget], _ change: @escaping (inout Issue) -> Void) {
        apply(.init(targets: Set(targets), change: change))
    }
}

extension IssueListView {
    /// The search suggestions over whole accounts.
    static func newestKnown(matching needle: String, in states: [AccountState]) -> [Issue] {
        newestKnown(matching: needle, in: states.map(\.peek))
    }
}

/// Stops a live test before its first write unless every issue is in project QA, the only one tests may change.
func requireQA(_ keys: [String]) throws {
    struct NotInQA: Error { let key: String }
    if let key = keys.first(where: { !$0.hasPrefix("QA-") }) { throw NotInQA(key: key) }
}

/// Whether something in the window takes the key as its shortcut.
@MainActor func press(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags, in w: NSWindow) -> Bool {
    w.performKeyEquivalent(
        with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
}

/// Whether one of `boxes` takes ⌘V with what `put` copies, on a pasteboard of the test's own: the general one is in use.
@MainActor func paste(
    in boxes: [WindowEventMonitor.MonitorView], of window: NSWindow, _ put: (NSPasteboard) -> Void
) -> Bool {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    put(board)
    let method = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general))!
    let own: @convention(block) (AnyObject) -> NSPasteboard = { _ in board }
    let general = method_setImplementation(method, imp_implementationWithBlock(own))
    defer { method_setImplementation(method, general) }
    let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
        context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)!
    return boxes.contains { $0.handler(event) == nil }
}

/// Goes on as soon as `ready`, and fails on the caller's line if that takes longer than `limit`.
@MainActor func waitFor(
    _ what: String = "Timed out", within limit: Duration = .seconds(5), file: StaticString = #filePath,
    line: UInt = #line, _ ready: () -> Bool
) async {
    let deadline = ContinuousClock.now + limit
    // Never asked again once it is true: it may press a key.
    while !ready() {
        guard ContinuousClock.now < deadline else { return XCTFail(what, file: file, line: line) }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Takes Quick Look down if it is up, with a single `close()`: a second one while the panel fades out brings it back,
/// and one before it is on screen, when `isVisible` is true already, does nothing.
@MainActor func closeQuickLook() async {
    guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else {
        return
    }
    await waitFor("Quick Look is not on screen") {
        NSWindow.windowNumbers(options: .allSpaces)?.contains(panel.windowNumber as NSNumber) == true
    }
    panel.close()
    await waitFor("Quick Look did not close") { !panel.isVisible }
}

/// A mouse event at a window point.
@MainActor func mouse(_ type: NSEvent.EventType, at p: NSPoint, in w: NSWindow, clicks: Int = 1) throws -> NSEvent {
    try XCTUnwrap(
        NSEvent.mouseEvent(
            with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
}
