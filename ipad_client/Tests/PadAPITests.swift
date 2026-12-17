import CryptoKit
import XCTest
@testable import XingxunPad

final class PadAPITests: XCTestCase {
    private let key = String(repeating: "A7", count: 32)

    func testCertificateExceptionIsOptInAndSessionScoped() throws {
        let address = "https://Ops.Example:8443/prefix"
        let session = try PadAPI(address: address, key: key, allowInvalidCertificate: true)
        XCTAssertTrue(session.allowInvalidCertificate)
        XCTAssertFalse(try PadAPI(address: address, key: key).allowInvalidCertificate)
        XCTAssertFalse(try PadAPI(address: "http://localhost", key: key, allowInvalidCertificate: true)
            .allowInvalidCertificate)
        XCTAssertThrowsError(try PadAPI(address: "http://ops.example", key: key, allowInvalidCertificate: true))
        XCTAssertNil(ServerTrustException(base: session.base, enabled: false))
    }

    func testCertificateExceptionRequiresMatchingServerTrustChallenge() throws {
        func space(_ host: String, port: Int = 443, scheme: String = "https",
                   method: String = NSURLAuthenticationMethodServerTrust) -> URLProtectionSpace {
            URLProtectionSpace(host: host, port: port, protocol: scheme, realm: nil, authenticationMethod: method)
        }
        let base = try XCTUnwrap(URL(string: "https://Ops.Example:8443/prefix"))
        let exception = try XCTUnwrap(ServerTrustException(base: base, enabled: true))
        XCTAssertTrue(exception.matches(space("ops.example", port: 8443)))
        XCTAssertTrue(exception.matches(space("OPS.EXAMPLE", port: 8443)))
        XCTAssertFalse(exception.matches(space("ops.example")))
        XCTAssertFalse(exception.matches(space("ops.example.evil", port: 8443)))
        XCTAssertFalse(exception.matches(space("ops.example", port: 8443, scheme: "http")))
        XCTAssertFalse(exception.matches(space("ops.example", port: 8443, method: NSURLAuthenticationMethodHTTPBasic)))
        XCTAssertFalse(exception.matches(URLProtectionSpace(proxyHost: "ops.example", port: 8443,
            type: NSURLProtectionSpaceHTTPSProxy, realm: nil, authenticationMethod: NSURLAuthenticationMethodServerTrust)))
        let ipv6 = try XCTUnwrap(URL(string: "https://[::1]"))
        XCTAssertTrue(try XCTUnwrap(ServerTrustException(base: ipv6, enabled: true)).matches(space("::1")))
    }

    func testAddressesAndPrefixes() throws {
        for address in ["", "http://192.168.0.10", "http://127.0.0.1.example.org", "https://:9443",
                        "https://ops.example:70000", "https://acct@ops.example", "https://ops.example#anchor",
                        "https://ops.example?redirect=1", "ftp://localhost", "https://ops.example\\invalid"] {
            XCTAssertThrowsError(try PadAPI(address: address, key: key), address)
        }
        for address in ["http://localhost", "http://127.0.0.1:8010", "http://[::1]:8010"] {
            XCTAssertNoThrow(try PadAPI(address: address, key: key))
        }
        XCTAssertEqual(try PadAPI.serverURL("HTTPS://Ops.Example:443/Team///").absoluteString,
                       "https://ops.example/Team")
        XCTAssertEqual(try PadAPI.serverURL("http://[::1]:80").absoluteString, "http://[::1]")
        let api = try PadAPI(address: " https://ops.example:8443/proxy///\n", key: key + "\n")
        let url = try api.socketURL(path: "/v1/term", queryItems: [.init(name: "s", value: "ticket")])
        XCTAssertEqual(url.absoluteString, "wss://ops.example:8443/proxy/v1/term?s=ticket")
    }

    func testRequires32ByteKey() throws {
        XCTAssertEqual(try PadAPI.decodeKey(key), Data(repeating: 0xa7, count: 32))
        for input in ["", String(key.dropLast()), key + "0", String(repeating: "g", count: 64),
                      String(repeating: "０", count: 64), String(repeating: "+1", count: 32)] {
            XCTAssertThrowsError(try PadAPI.decodeKey(input))
        }
    }

    func testEncryptedFrameRejectsWrongChallengeSequenceAndTag() throws {
        let secret = SymmetricKey(size: .bits256)
        let nonce = Data(repeating: 0, count: 11) + [1]
        let text = Data("服务器".utf8)
        let box = try AES.GCM.seal(text, using: secret, nonce: AES.GCM.Nonce(data: nonce))
        let frame = Envelope(challenge: "abc", iv: nonce, data: box.ciphertext + box.tag)
        XCTAssertEqual(try frame.open(challenge: "abc", key: secret, sequence: 1), text)
        XCTAssertThrowsError(try frame.open(challenge: "def", key: secret))
        XCTAssertThrowsError(try frame.open(challenge: "abc", key: secret, sequence: 0))
        var corrupt = frame.data
        corrupt[corrupt.startIndex] ^= 1
        for data in [Data(), corrupt] {
            let frame = Envelope(challenge: "abc", iv: nonce, data: data)
            XCTAssertThrowsError(try frame.open(challenge: "abc", key: secret))
        }
    }

    func testDiagnosticsOnlySendsCompletePairsWithinBudget() throws {
        let history = (0..<51).map { ChatTurn(role: $0.isMultiple(of: 2) ? .user : .assistant, text: "\($0)") }
        let recent = try ChatTurn.context(history)
        XCTAssertEqual(recent.count, 23)
        XCTAssertEqual(recent.first?.text, "28")
        XCTAssertEqual(recent.last?.text, "50")
        let question = ChatTurn(role: .user, text: String(repeating: "问", count: 21845))
        XCTAssertEqual(try ChatTurn.context(Array(history.dropLast()) + [question]).count, 1)
        XCTAssertThrowsError(try ChatTurn.context([ChatTurn(role: .user, text: question.text + "问")]))
    }
}
