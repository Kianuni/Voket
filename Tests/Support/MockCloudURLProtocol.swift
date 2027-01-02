import Foundation
import os
import XCTest

/// URLProtocol is constructed by URLSession. Tag each ephemeral session so concurrent
/// fixtures can change their own responses without intercepting another test's traffic.
final class MockCloudURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let header = "X-Voket-Test-Session"
    private static let handlers = OSAllocatedUnfairLock(initialState: [String: Handler]())

    static func makeSession(id: String) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCloudURLProtocol.self]
        config.httpAdditionalHeaders = [header: id]
        return URLSession(configuration: config)
    }

    static func setHandler(_ handler: Handler?, for id: String) {
        handlers.withLock { $0[id] = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: Self.header),
              let handler = Self.handlers.withLock({ $0[id] }) else {
            // Unstubbed requests always fail offline, even for production-looking URLs.
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

extension URLRequest {
    func mockSuccess(_ data: Data, headers: [String: String]? = nil) throws -> (HTTPURLResponse, Data) {
        let url = try XCTUnwrap(url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers))
        return (response, data)
    }

    /// An intercepted multipart POST can expose either a body or a one-shot stream.
    func readTestBody() throws -> Data {
        if let httpBody, !httpBody.isEmpty { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { break }
            bytes.append(buffer, count: count)
        }
        return bytes
    }
}
