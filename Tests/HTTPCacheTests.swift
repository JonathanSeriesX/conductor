import XCTest

@testable import Conductor

/// CON-427: Jira's answers (people's names and emails) stayed in the shared HTTP cache after sign-out.
final class HTTPCacheTests: XCTestCase {
    /// The app the tests run in has already dropped the cache at launch.
    func testSharedHTTPCacheKeepsNothing() throws {
        let url = try XCTUnwrap(URL(string: "https://example.atlassian.net/rest/api/3/user/assignable/search"))
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Cache-Control": "private, max-age=3600"]))
        let request = URLRequest(url: url)
        URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: Data("x".utf8)), for: request)
        XCTAssertNil(URLCache.shared.cachedResponse(for: request))
        XCTAssertEqual(URLCache.shared.diskCapacity, 0)
        XCTAssertEqual(URLCache.shared.memoryCapacity, 0)
    }

    func testAnEarlierVersionsHTTPCacheIsDeleted() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: dir.appending(path: "fsCachedData"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for name in ["Cache.db", "Cache.db-shm", "Cache.db-wal", "fsCachedData/body"] {
            try Data("reviewer@example.com".utf8).write(to: dir.appending(path: name))
        }
        JiraClient.dropHTTPCache(in: dir)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), [])
    }
}
