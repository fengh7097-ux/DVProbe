import Foundation
public enum ProbeError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
}
public struct TokenGrant: Codable, Sendable, Equatable {
    public let subject: String
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date?
    public static func parse(_ data: Data, previous: TokenGrant? = nil, now: Date = Date()) throws -> TokenGrant {
        throw ProbeError.invalid("RED: 尚未实现授权解析")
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
        throw ProbeError.invalid("RED: 尚未实现目录解析")
    }
}
public struct DownloadTicket: Sendable {
    public let url: URL
    public let headers: [String: String]
    public static func parse(_ data: Data) throws -> DownloadTicket {
        throw ProbeError.invalid("RED: 尚未实现下载回执")
    }
}
