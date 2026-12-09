import Foundation
import Security
import DVProbeCore

final class KeychainSession: SessionStorage, @unchecked Sendable {
    private let service="org.fengh7097.DVProbe.guangya"
    private var query:[String:Any] { [kSecClass as String:kSecClassGenericPassword,
        kSecAttrService as String:service,kSecAttrAccount as String:"device-session"] }
    func load() throws -> TokenGrant? {
        var q=query;q[kSecReturnData as String]=true;q[kSecMatchLimit as String]=kSecMatchLimitOne
        var result:CFTypeRef?
        let status=SecItemCopyMatching(q as CFDictionary,&result)
        if status==errSecItemNotFound { return nil }
        guard status==errSecSuccess,let data=result as? Data else { throw failure(status) }
        return try JSONDecoder().decode(TokenGrant.self,from:data)
    }
    func save(_ grant:TokenGrant) throws {
        let values:[String:Any]=[kSecValueData as String:try JSONEncoder().encode(grant),
            kSecAttrAccessible as String:kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status=SecItemUpdate(query as CFDictionary,values as CFDictionary)
        if status==errSecItemNotFound {
            var q=query;values.forEach{q[$0.key]=$0.value};status=SecItemAdd(q as CFDictionary,nil)
        }
        guard status==errSecSuccess else { throw failure(status) }
    }
    func clear() throws {
        let status=SecItemDelete(query as CFDictionary)
        guard status==errSecSuccess || status==errSecItemNotFound else { throw failure(status) }
    }
    private func failure(_ code:OSStatus)->ProbeError { .invalid("手机 Keychain 读写失败（\(code)）") }
}

final class APITransport:NSObject,HTTPTransport,URLSessionTaskDelegate,@unchecked Sendable {
    private lazy var session:URLSession={
        let config=URLSessionConfiguration.ephemeral
        config.httpCookieStorage=nil;config.httpShouldSetCookies=false;config.urlCache=nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest=30;config.timeoutIntervalForResource=45
        return URLSession(configuration:config,delegate:self,delegateQueue:nil)
    }()
    func send(_ request:URLRequest) async throws -> (Data,Int) {
        do {
            let (data,response)=try await session.data(for:request)
            guard let http=response as? HTTPURLResponse, data.count<=8*1024*1024 else {
                throw ProbeError.invalid("光鸭响应无效或过大")
            }
            return (data,http.statusCode)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw ProbeError.invalid("光鸭网络请求失败（URLError \(error.code.rawValue)）")
        }
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void) {
        // Account/API credentials must stay on their original HTTPS origin.
        guard request.url?.scheme=="https",request.url?.host==task.originalRequest?.url?.host,
              request.url?.port==task.originalRequest?.url?.port else { completionHandler(nil);return }
        completionHandler(request)
    }
}
