import Foundation

public protocol SessionStorage: Sendable {
    func load() throws -> TokenGrant?
    func save(_ grant: TokenGrant) throws
    func clear() throws
}
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}
public actor GuangyaClient {
    private static let clientID = "atcFkeidp8ndm9yC"
    private let deviceID: String
    private let storage: any SessionStorage
    private let transport: any HTTPTransport
    private var session: TokenGrant?
    private var loaded = false
    private var revision = 0
    private struct RefreshFlight {
        let id: UUID
        let task: Task<TokenGrant, Error>
    }
    private var refreshFlight: RefreshFlight?

    public init(deviceID: String, storage: any SessionStorage, transport: any HTTPTransport) {
        self.deviceID=deviceID; self.storage=storage; self.transport=transport
    }
    public func hasSession() throws -> Bool { try load(); return session != nil }
    // Regression-test seam; foreground coordination is not implemented yet.
    public func setLoginForeground(_ active:Bool) {}

    public func beginLogin() async throws -> DeviceAuthorization {
        let body: [String:Any] = ["client_id":Self.clientID,"scope":"user",
                                "meta":["scene":"skill_desktop_login","device":"DVProbe"]]
        let (data,status)=try await transport.send(request(host:"account.guangyapan.com",path:"/v1/auth/device/code",body:body,authAPI:true))
        guard (200..<300).contains(status) else { throw ProbeError.invalid("光鸭发码失败（HTTP \(status)）") }
        return try DeviceAuthorization.parse(data)
    }

    public func waitForLogin(_ authorization: DeviceAuthorization) async throws {
        var interval=authorization.interval
        while Date() < authorization.expiresAt {
            try Task.checkCancellation()
            let remaining=authorization.expiresAt.timeIntervalSinceNow
            guard remaining>0 else { break }
            try await Task.sleep(nanoseconds:UInt64(min(interval,remaining)*1_000_000_000))
            try Task.checkCancellation()
            guard Date()<authorization.expiresAt else { break }
            let body=["client_id":Self.clientID,"grant_type":"urn:ietf:params:oauth:grant-type:device_code","device_code":authorization.deviceCode]
            let (data,status)=try await transport.send(request(host:"account.guangyapan.com",path:"/v1/auth/token",body:body,authAPI:true))
            let json=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
            if let error=json?["error"] as? String {
                switch error {
                case "authorization_pending": continue
                case "slow_down": interval+=5; continue
                case "expired_token": throw ProbeError.invalid("二维码已过期，请重新登录")
                case "access_denied": throw ProbeError.invalid("光鸭授权已取消")
                default: throw ProbeError.invalid("光鸭授权失败（HTTP \(status)）")
                }
            }
            guard (200..<300).contains(status) else { throw ProbeError.invalid("光鸭授权失败（HTTP \(status)）") }
            let grant=try TokenGrant.parse(data)
            try Task.checkCancellation()
            try storage.save(grant)
            revision+=1; loaded=true; session=grant
            refreshFlight?.task.cancel();refreshFlight=nil
            return
        }
        throw ProbeError.invalid("二维码已过期，请重新登录")
    }

    public func list(parent: String, page: Int) async throws -> DrivePage {
        guard page>=0 && page<100000 else { throw ProbeError.invalid("目录页码无效") }
        let body:[String:Any] = ["parentId":parent,"page":page,"pageSize":100,"dirType":0,
            "orderBy":0,"sortType":0,"fileTypes":[],"resType":0,"needPlayRecord":false,"needSubFolderStat":true]
        return try DrivePage.parse(await api(path:"/userres/v1/file/get_file_list",body:body),page:page,pageSize:100)
    }

    public func download(fileID: String) async throws -> DownloadTicket {
        try DownloadTicket.parse(await api(path:"/userres/v1/get_res_download_url",body:["fileId":fileID,"requestId":""]))
    }

    private func load() throws {
        if !loaded { session=try storage.load();loaded=true }
    }
    private func api(path:String,body:[String:Any]) async throws -> Data {
        try load()
        guard var grant=session else { throw ProbeError.invalid("请先扫码登录光鸭") }
        if let expiry=grant.expiresAt, expiry.timeIntervalSinceNow<30 { grant=try await refresh(replacing:grant) }
        for attempt in 0...1 {
            try Task.checkCancellation()
            let (data,status)=try await transport.send(request(host:"api.guangyapan.com",path:path,body:body,token:grant.accessToken))
            let json=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
            let code=(json?["code"] as? NSNumber)?.intValue ?? (json?["code"] as? String).flatMap(Int.init)
            if status==401 || [110,117,118].contains(code ?? -1) {
                if attempt==0 { grant=try await refresh(replacing:grant);continue }
                throw ProbeError.invalid("光鸭续期后仍拒绝请求，请重新登录（HTTP \(status)）")
            }
            guard (200..<300).contains(status) else { throw ProbeError.invalid("光鸭请求失败（HTTP \(status)）") }
            if let code, code != 0 { throw ProbeError.invalid("光鸭业务错误 \(code)") }
            return data
        }
        throw ProbeError.invalid("光鸭请求失败")
    }
    private func refresh(replacing old:TokenGrant) async throws -> TokenGrant {
        if let current=session, current != old { return current }
        let generation=revision
        let flight: RefreshFlight
        if let existing=refreshFlight { flight=existing }
        else {
            let req=try request(host:"account.guangyapan.com",path:"/v1/auth/token",
                body:["client_id":Self.clientID,"grant_type":"refresh_token","refresh_token":old.refreshToken],authAPI:true,refresh:true)
            let transport=self.transport
            let task=Task {
                let (data,status)=try await transport.send(req)
                guard (200..<300).contains(status) else { throw ProbeError.invalid("光鸭续期失败（HTTP \(status)），请重新登录") }
                return try TokenGrant.parse(data,previous:old)
            }
            flight=RefreshFlight(id:UUID(),task:task)
            refreshFlight=flight
        }
        do {
            let updated=try await flight.task.value
            guard revision==generation else {
                if let current=session { return current }
                throw ProbeError.invalid("会话已变更，请重新登录")
            }
            // Only the current flight may commit/clear. Late waiters must not
            // overwrite a rotated token or clear a newer refresh operation.
            guard refreshFlight?.id==flight.id else {
                guard let current=session else { throw ProbeError.invalid("会话已失效，请重新登录") }
                return current
            }
            try storage.save(updated);session=updated;refreshFlight=nil
            return updated
        } catch { if refreshFlight?.id==flight.id {refreshFlight=nil};throw error }
    }

    private func request(host:String,path:String,body:[String:Any],token:String?=nil,authAPI:Bool=false,refresh:Bool=false) throws -> URLRequest {
        var req=URLRequest(url:URL(string:"https://\(host)\(path)")!)
        req.httpMethod="POST";req.timeoutInterval=30
        req.httpBody=try JSONSerialization.data(withJSONObject:body)
        var headers=["Content-Type":"application/json","Accept":"application/json",
            "User-Agent":"Mozilla/5.0 (iPhone; DVProbe) guangyapan-drive/1.0.3",
            "x-device-name":"DVProbe","x-device-model":"iPhone","x-platform-version":"13",
            "dt":"13","av":"1.0.3","vc":"28","x-client-id":Self.clientID,"did":deviceID,"x-device-id":deviceID]
        if authAPI {
            headers["x-sdk-version"]="9.1.2";headers["x-protocol-version"]="301"
            headers["x-client-version"]="guangyapan-drive/1.0.3"
        }
        if refresh { headers["x-action"]="401" }
        if let token { headers["Authorization"]="Bearer \(token)" }
        req.allHTTPHeaderFields=headers
        return req
    }
}
