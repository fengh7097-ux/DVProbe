import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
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
    enum Step { case response(String,Int);case failure(URLError.Code) }
    var requests:[URLRequest]=[]
    private var responses:[Step]
    init(_ entries:[(String,Int)]) { responses=entries.map { .response($0.0,$0.1) } }
    init(steps:[Step]) { responses=steps }
    func send(_ request:URLRequest) async throws -> (Data,Int) {
        requests.append(request)
        guard !responses.isEmpty else { throw ProbeError.invalid("意外多出的网络请求") }
        switch responses.removeFirst() {
        case .response(let body,let status):return (Data(body.utf8),status)
        case .failure(let code):throw URLError(code,userInfo:[NSURLErrorFailingURLStringErrorKey:"https://private.example/?access_token=must-not-appear"])
        }
    }
}
private final class DelayRecorder:@unchecked Sendable {
    private let lock=NSLock()
    private var values:[Double]=[]
    func add(_ value:Double) {lock.lock();defer{lock.unlock()};values.append(value)}
    func snapshot()->[Double] {lock.lock();defer{lock.unlock()};return values}
}
final class GuangyaClientTests:XCTestCase {
    private func authorization() throws -> DeviceAuthorization {
        try DeviceAuthorization.parse(Data(#"{"device_code":"same-code","verification_uri_complete":"https://account.guangyapan.com/verify?code=synthetic","expires_in":30,"interval":0.005}"#.utf8))
    }
    private var success:String { #"{"sub":"42","access_token":"granted-access","refresh_token":"granted-refresh","expires_in":3600}"# }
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
    func testDevicePollingRecoversLostConnectionAndPersistsGrant() async throws {
        let store=MemoryStore(nil)
        let transport=ScriptedTransport(steps:[.failure(.networkConnectionLost),.response(#"{"error":"authorization_pending"}"#,400),.response(success,200)])
        let client=GuangyaClient(deviceID:"device",storage:store,transport:transport)
        try await client.waitForLogin(authorization())
        XCTAssertEqual(try store.load()?.refreshToken,"granted-refresh")
        let requests=await transport.requests
        XCTAssertEqual(requests.count,3)
        for request in requests {
            let body=try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? [String:Any])
            XCTAssertEqual(body["device_code"] as? String,"same-code")
            XCTAssertNil(request.value(forHTTPHeaderField:"Authorization"))
        }
    }
    func testDevicePollingStopsAfterThreeConsecutiveConnectionFailures() async throws {
        let transport=ScriptedTransport(steps:Array(repeating:.failure(.networkConnectionLost),count:4))
        let client=GuangyaClient(deviceID:"device",storage:MemoryStore(nil),transport:transport)
        do {try await client.waitForLogin(authorization());XCTFail("连续断线应有上限")}
        catch {
            XCTAssertTrue(error.localizedDescription.contains("取回登录凭据"))
            XCTAssertTrue(error.localizedDescription.contains("-1005"))
            XCTAssertFalse(error.localizedDescription.contains("must-not-appear"))
        }
        let count=await transport.requests.count;XCTAssertEqual(count,3)
    }
    func testPollingPausesInBackgroundAndResumesTheSameAuthorization() async throws {
        let transport=ScriptedTransport(steps:[.response(success,200)])
        let store=MemoryStore(nil)
        let client=GuangyaClient(deviceID:"device",storage:store,transport:transport)
        await client.setLoginForeground(false)
        let authorization=try authorization()
        let task=Task {try await client.waitForLogin(authorization)}
        try await Task.sleep(nanoseconds:30_000_000)
        let before=await transport.requests.count;XCTAssertEqual(before,0,"后台不应新发轮询")
        await client.setLoginForeground(true)
        try await task.value
        let after=await transport.requests.count;XCTAssertEqual(after,1)
        XCTAssertEqual(try store.load()?.accessToken,"granted-access")
    }
    func testTLSFailureIsNotRetriedAndErrorIdentifiesTheStage() async throws {
        let transport=ScriptedTransport(steps:[.failure(.serverCertificateUntrusted),.response(success,200)])
        let client=GuangyaClient(deviceID:"device",storage:MemoryStore(nil),transport:transport)
        do {try await client.waitForLogin(authorization());XCTFail("证书错误必须停止")}
        catch {
            XCTAssertTrue(error.localizedDescription.contains("取回登录凭据"))
            XCTAssertTrue(error.localizedDescription.contains("-1202"))
            XCTAssertFalse(error.localizedDescription.contains("private.example"))
        }
        let count=await transport.requests.count;XCTAssertEqual(count,1)
    }
    func testLostGrantThenInvalidGrantAsksForNewScanWithoutSavingAnything() async throws {
        let store=MemoryStore(nil)
        let transport=ScriptedTransport(steps:[.failure(.networkConnectionLost),.response(#"{"error":"invalid_grant"}"#,400)])
        let client=GuangyaClient(deviceID:"device",storage:store,transport:transport)
        do {try await client.waitForLogin(authorization());XCTFail("丢失的 grant 不可凭空恢复")}
        catch {XCTAssertTrue(error.localizedDescription.contains("重新扫码"))}
        XCTAssertNil(try store.load())
        let count=await transport.requests.count;XCTAssertEqual(count,2)
    }
    func testAccessDeniedIsTerminalAndDoesNotPollAgain() async throws {
        let transport=ScriptedTransport(steps:[.response(#"{"error":"access_denied"}"#,400),.response(success,200)])
        let client=GuangyaClient(deviceID:"device",storage:MemoryStore(nil),transport:transport)
        do {try await client.waitForLogin(authorization());XCTFail("拒绝授权应结束")}
        catch {XCTAssertTrue(error.localizedDescription.contains("取消"))}
        let count=await transport.requests.count;XCTAssertEqual(count,1)
    }
    func testNormalPendingResponseResetsTemporaryNetworkBackoff() async throws {
        let pending=ScriptedTransport.Step.response(#"{"error":"authorization_pending"}"#,400)
        let transport=ScriptedTransport(steps:[.failure(.networkConnectionLost),pending,.failure(.networkConnectionLost),pending,.failure(.networkConnectionLost),.response(success,200)])
        let client=GuangyaClient(deviceID:"device",storage:MemoryStore(nil),transport:transport)
        let recorder=DelayRecorder()
        try await client.waitForLogin(authorization(),progress:{progress in
            if case .reconnecting(_,_,let delay)=progress {recorder.add(delay)}
        })
        XCTAssertEqual(recorder.snapshot(),[0.01,0.01,0.01],"彼此独立的断线不应把间隔一直拉长到二维码过期")
    }
    func testStaleBackgroundEventCannotOverrideNewerForegroundEvent() async throws {
        let transport=ScriptedTransport(steps:[.response(success,200)])
        let client=GuangyaClient(deviceID:"device",storage:MemoryStore(nil),transport:transport)
        await client.setLoginForeground(false,revision:1)
        await client.setLoginForeground(true,revision:3)
        await client.setLoginForeground(false,revision:2)
        let auth=try authorization()
        let task=Task {try await client.waitForLogin(auth)}
        for _ in 0..<75 {
            if await transport.requests.count>0 {break}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        let count=await transport.requests.count
        if count==0 {task.cancel()}
        do {try await task.value} catch is CancellationError {}
        XCTAssertEqual(count,1,"已返回前台时，迟到的后台事件不能再次暂停轮询")
    }
}
