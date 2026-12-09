import Foundation
import XCTest
@testable import DVProbeCore

private final class MemoryStore: SessionStorage, @unchecked Sendable {
    private let lock=NSLock()
    private var value: TokenGrant?
    init(_ grant:TokenGrant?) { value=grant }
    func load() throws -> TokenGrant? { lock.lock();defer {lock.unlock()};return value }
    func save(_ grant:TokenGrant) throws { lock.lock();defer {lock.unlock()};value=grant }
    func clear() throws { lock.lock();defer {lock.unlock()};value=nil }
}
private actor ScriptedTransport: HTTPTransport {
    var requests:[URLRequest]=[]
    private var responses:[(Data,Int)]
    init(_ entries:[(String,Int)]) { responses=entries.map {(Data($0.0.utf8),$0.1)} }
    func send(_ request:URLRequest) async throws -> (Data,Int) {
        requests.append(request)
        guard !responses.isEmpty else { throw ProbeError.invalid("意外多出的网络请求") }
        return responses.removeFirst()
    }
}
final class GuangyaClientTests:XCTestCase {
    private func grant() throws -> TokenGrant {
        try TokenGrant.parse(Data(#"{"sub":"42","access_token":"old-access","refresh_token":"old-refresh"}"#.utf8))
    }
    func test401RefreshesOncePersistsRotatedTokenAndRetriesOriginalPage() async throws {
        let store=MemoryStore(try grant())
        let transport=ScriptedTransport([
            (#"{"code":110}"#,401),
            (#"{"sub":"42","access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#,200),
            (#"{"code":0,"data":{"list":[],"hasMore":false,"page":2}}"#,200)
        ])
        let client=GuangyaClient(deviceID:"device",storage:store,transport:transport)
        let result=try await client.list(parent:"folder",page:2)
        XCTAssertTrue(result.files.isEmpty);XCTAssertFalse(result.hasMore)
        XCTAssertEqual(try store.load()?.refreshToken,"new-refresh")
        let requests=await transport.requests
        XCTAssertEqual(requests.count,3)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField:"Authorization"),"Bearer old-access")
        XCTAssertEqual(requests[1].url?.host,"account.guangyapan.com")
        XCTAssertNil(requests[1].value(forHTTPHeaderField:"Authorization"))
        XCTAssertEqual(requests[2].value(forHTTPHeaderField:"Authorization"),"Bearer new-access")
        let body=try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(requests[2].httpBody)) as? [String:Any])
        XCTAssertEqual(body["parentId"] as? String,"folder");XCTAssertEqual(body["page"] as? Int,2)
    }
    func testRepeated401StopsWithoutInfiniteRefresh() async throws {
        let transport=ScriptedTransport([
            (#"{"code":110}"#,401),
            (#"{"sub":"42","access_token":"new-access","refresh_token":"new-refresh"}"#,200),
            (#"{"code":110}"#,401)
        ])
        let client=GuangyaClient(deviceID:"device",storage:MemoryStore(try grant()),transport:transport)
        do { _=try await client.list(parent:"",page:0);XCTFail("应报告续期后仍被拒绝") } catch {}
        let count=await transport.requests.count;XCTAssertEqual(count,3)
    }
}
