import XCTest
@testable import DVProbeCore

final class GuangyaModelsTests: XCTestCase {
    func testRotatingRefreshPreservesIdentityAndReplacesToken() throws {
        let first = try TokenGrant.parse(Data(#"{"sub":"42","access_token":"access-one","refresh_token":"refresh-one","expires_in":60}"#.utf8), now: Date(timeIntervalSince1970:1000))
        let next = try TokenGrant.parse(Data(#"{"access_token":"access-two","refresh_token":"refresh-two","expires_in":"120"}"#.utf8), previous: first, now: Date(timeIntervalSince1970:2000))
        XCTAssertEqual(next.subject,"42");XCTAssertEqual(next.refreshToken,"refresh-two")
        XCTAssertEqual(next.accessToken,"access-two");XCTAssertEqual(next.expiresAt,Date(timeIntervalSince1970:2120))
        XCTAssertThrowsError(try TokenGrant.parse(Data(#"{"sub":"other","access_token":"new","refresh_token":"new"}"#.utf8),previous:first))
        let reused = try TokenGrant.parse(Data(#"{"access_token":"three"}"#.utf8),previous:next)
        XCTAssertEqual(reused.refreshToken,"refresh-two")
    }
    func testRejectsInvalidOrMissingTokens() {
        XCTAssertThrowsError(try TokenGrant.parse(Data(#"{"sub":"42","access_token":"has space","refresh_token":"x"}"#.utf8)))
        XCTAssertThrowsError(try TokenGrant.parse(Data(#"{"sub":"42","access_token":"x"}"#.utf8)))
    }
    func testParsesDirectoryAndPaginationWithoutChangingFileIDs() throws {
        let data=Data(#"{"code":0,"data":{"page":0,"pageSize":2,"total":3,"list":[{"fileId":"folder1","fileName":"影片","resType":2},{"fileId":"000042","fileName":"DV.mkv","fileSize":9000000000,"resType":1}]}}"#.utf8)
        let page=try DrivePage.parse(data,page:0,pageSize:2)
        XCTAssertTrue(page.hasMore);XCTAssertTrue(page.files[0].isDirectory)
        XCTAssertEqual(page.files[1].id,"000042");XCTAssertEqual(page.files[1].size,9_000_000_000)
        XCTAssertFalse(try DrivePage.parse(Data(#"{"msg":"success","data":{}}"#.utf8),page:0,pageSize:100).hasMore)
    }
    func testSignedDownloadDoesNotInheritBearerAndRejectsUnsafeURL() throws {
        let ticket=try DownloadTicket.parse(Data(#"{"code":0,"data":{"signedURL":"https://storage.example/video?signature=x","headers":{"Referer":"https://www.guangyapan.com/"}}}"#.utf8))
        XCTAssertEqual(ticket.url.host,"storage.example");XCTAssertNil(ticket.headers["Authorization"])
        XCTAssertEqual(ticket.headers["Referer"],"https://www.guangyapan.com/")
        XCTAssertThrowsError(try DownloadTicket.parse(Data(#"{"data":{"signedURL":"http://storage.example/x"}}"#.utf8)))
        XCTAssertThrowsError(try DownloadTicket.parse(Data(#"{"data":{"signedURL":"https://name:password@storage.example/x"}}"#.utf8)))
    }
    func testRejectsFractionalServerPageRatherThanTruncatingIt() {
        XCTAssertThrowsError(try DrivePage.parse(Data(#"{"data":{"page":1.5,"list":[]}}"#.utf8),page:1,pageSize:100))
        for raw in ["nan","inf","1e100"] {
            let data=Data("{\"data\":{\"page\":\"\(raw)\",\"list\":[]}}".utf8)
            XCTAssertThrowsError(try DrivePage.parse(data,page:1,pageSize:100))
        }
    }
    func testPaginationUsesServerPageSizeWhenItCapsTheRequest() throws {
        let page=try DrivePage.parse(Data(#"{"data":{"page":1,"pageSize":2,"total":5,"list":[{"fileId":"3","fileName":"c","resType":1},{"fileId":"4","fileName":"d","resType":1}]}}"#.utf8),page:1,pageSize:100)
        XCTAssertTrue(page.hasMore,"服务端限制每页条数时，最后一页仍应可达")
    }
    func testNullTotalKeepsTheDocumentedListLengthFallback() throws {
        let data=Data(#"{"data":{"page":0,"pageSize":2,"total":null,"list":[{"fileId":"1","fileName":"a","resType":1}]}}"#.utf8)
        XCTAssertFalse(try DrivePage.parse(data,page:0,pageSize:100).hasMore)
    }
}
