import Foundation
import CoreFoundation
public enum ProbeError: Error, LocalizedError {
    case invalid(String)
    case network(stage:RequestStage,code:Int,attempts:Int)
    public var errorDescription: String? {
        switch self {
        case .invalid(let message):return message
        case .network(let stage,let code,let attempts):
            let detail:String
            switch code {
            case -1005:detail="连接中断"
            case -1001:detail="请求超时"
            case -1009:detail="网络暂不可用"
            case -1004:detail="无法连接服务"
            default:detail="网络请求失败"
            }
            return "阶段：\(stage.rawValue)；\(detail)（URLError \(code)，连续 \(attempts) 次）"
        }
    }
}
public enum RequestStage:String,Sendable {
    case deviceCode="申请二维码",poll="取回登录凭据",directory="读取目录",download="获取视频地址",refresh="刷新登录凭据"
}
public enum LoginProgress:Sendable {
    case paused,resumed,polling,pending,storing
    case reconnecting(code:Int,nextAttempt:Int,delay:Double)
    public var message:String {
        switch self {
        case .paused:return "已暂停取回凭据；返回 DVProbe 后继续本次授权"
        case .resumed:return "已返回前台，继续本次授权"
        case .polling:return "阶段：取回登录凭据；正在请求光鸭"
        case .pending:return "阶段：取回登录凭据；光鸭尚未回传授权，继续等待"
        case .storing:return "阶段：保存登录凭据；已收到授权回执"
        case .reconnecting(let code,let attempt,let delay):
            return "阶段：取回登录凭据；URLError \(code)，\(String(format:"%.1f",delay)) 秒后恢复（第 \(attempt)/3 次请求）"
        }
    }
}
public struct TokenGrant: Codable, Sendable, Equatable {
    public let subject: String
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date?
    public static func parse(_ data: Data, previous: TokenGrant? = nil, now: Date = Date()) throws -> TokenGrant {
        let json = try object(data)
        let subject = stringValue(json["sub"]) ?? previous?.subject
        let access = json["access_token"] as? String
        let refresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? previous?.refreshToken
        guard let subject, !subject.isEmpty, let access, let refresh,
              validToken(access), validToken(refresh) else {
            throw ProbeError.invalid("光鸭授权回执缺少有效账号或 token")
        }
        if let previous, previous.subject != subject { throw ProbeError.invalid("续期返回了不同账号，请重新登录") }
        var expiry: Date?
        if let ttl = numberValue(json["expires_in"]), ttl.isFinite, ttl > 0 {
            expiry = now.addingTimeInterval(ttl)
        } else if let absolute = numberValue(json["expires_at"]), absolute.isFinite {
            expiry = Date(timeIntervalSince1970:absolute)
        }
        return TokenGrant(subject:subject,accessToken:access,refreshToken:refresh,expiresAt:expiry)
    }
}
public struct DriveFile: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let size: Int64
    public let isDirectory: Bool
}
public struct DrivePage: Sendable {
    public let files: [DriveFile]
    public let hasMore: Bool
    public static func parse(_ data: Data, page: Int, pageSize: Int) throws -> DrivePage {
        let root = try object(data)
        guard let payload = root["data"] as? [String:Any], page >= 0, pageSize > 0 else {
            throw ProbeError.invalid("光鸭未返回有效目录")
        }
        if payload.isEmpty { return DrivePage(files:[],hasMore:false) }
        guard let raw = payload["list"] as? [[String:Any]] else { throw ProbeError.invalid("光鸭目录列表无效") }
        if let raw=payload["page"] {
            guard let actual=numberValue(raw), let integer=Int(exactly:actual), integer==page else {
                throw ProbeError.invalid("目录页码无效或不匹配")
            }
        }
        var actualPageSize=pageSize
        if let raw=payload["pageSize"] {
            guard let value=numberValue(raw), let size=Int(exactly:value), size>0, size<=1000000 else {
                throw ProbeError.invalid("目录每页条数无效")
            }
            actualPageSize=size
        }
        let rows = try raw.map { row -> DriveFile in
            guard let id = row["fileId"] as? String, !id.isEmpty,
                  let name = row["fileName"] as? String, !name.isEmpty,
                  let kind = stringValue(row["resType"]), kind == "1" || kind == "2" else {
                throw ProbeError.invalid("光鸭目录条目缺少有效文件编号")
            }
            let size = (row["fileSize"] as? NSNumber)?.int64Value ?? 0
            guard size >= 0 else { throw ProbeError.invalid("文件大小无效") }
            return DriveFile(id:id,name:name,size:size,isDirectory:kind == "2")
        }
        let more: Bool
        if let flag = payload["hasMore"] as? Bool { more = flag }
        else if let raw=payload["total"], !(raw is NSNull) {
            guard let total=numberValue(raw),total.isFinite,total>=0 else { throw ProbeError.invalid("目录总数无效") }
            more = Double(page)*Double(actualPageSize)+Double(rows.count) < total
        } else { more = rows.count == actualPageSize }
        return DrivePage(files:rows,hasMore:more)
    }
}
public struct DownloadTicket: Sendable {
    public let url: URL
    public let headers: [String: String]
    public static func parse(_ data: Data) throws -> DownloadTicket {
        let root = try object(data)
        guard let payload = root["data"] as? [String:Any],
              let raw = payload["signedURL"] as? String,
              let url = URL(string:raw), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw ProbeError.invalid("光鸭未返回有效的 HTTPS 原文件地址")
        }
        var headers = ["Accept-Encoding":"identity"]
        for (key,value) in payload["headers"] as? [String:String] ?? [:] {
            guard !["authorization","proxy-authorization","host","cookie"].contains(key.lowercased()),
                  !key.contains("\r"), !key.contains("\n"), !value.contains("\r"), !value.contains("\n") else { continue }
            headers[key] = value
        }
        return DownloadTicket(url:url,headers:headers)
    }
}

public struct DeviceAuthorization: Sendable {
    public let deviceCode: String
    public let verificationURL: URL
    public let expiresAt: Date
    public let interval: Double
    public static func parse(_ data: Data, now: Date = Date()) throws -> DeviceAuthorization {
        let root = try object(data)
        let links = [root["verification_uri_complete"],root["short_uri_complete"]].compactMap { $0 as? String }
        guard let code = root["device_code"] as? String, !code.isEmpty,
              let url = links.compactMap(URL.init(string:)).first(where: {
                  $0.scheme == "https" && $0.host?.lowercased() == "account.guangyapan.com" && $0.user == nil && $0.password == nil
              }) else { throw ProbeError.invalid("光鸭设备授权地址无效") }
        let ttl = numberValue(root["expires_in"]) ?? 300
        let interval = numberValue(root["interval"]) ?? 3
        guard ttl.isFinite, interval.isFinite, ttl > 0, ttl <= 86400, interval > 0, interval <= 86400 else {
            throw ProbeError.invalid("设备授权有效期无效")
        }
        return DeviceAuthorization(deviceCode:code,verificationURL:url,expiresAt:now.addingTimeInterval(ttl),interval:interval)
    }
}

private func object(_ data: Data) throws -> [String:Any] {
    guard let value = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
        throw ProbeError.invalid("光鸭响应不是 JSON 对象")
    }
    return value
}
private func stringValue(_ value: Any?) -> String? {
    if let value = value as? String { return value }
    if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return value.stringValue }
    return nil
}
private func numberValue(_ value: Any?) -> Double? {
    if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return value.doubleValue }
    if let value = value as? String { return Double(value) }
    return nil
}
private func validToken(_ token: String) -> Bool {
    !token.isEmpty && token.utf8.count <= 16384 && token.utf8.allSatisfy { $0 > 32 && $0 < 127 }
}
