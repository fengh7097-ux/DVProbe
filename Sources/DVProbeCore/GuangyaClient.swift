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
    public init(deviceID: String, storage: any SessionStorage, transport: any HTTPTransport) {}
    public func list(parent: String, page: Int) async throws -> DrivePage { throw ProbeError.invalid("RED: 请求尚未实现") }
}
