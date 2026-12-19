import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class CatalogueFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status = url.path == "/missing" ? 404 : 200
        let headers = url.path == "/advertised" ? ["Content-Length": "32"] : [:]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        switch url.path {
        case "/stalled": return
        case "/advertised": client?.urlProtocol(self, didLoad: Data([0x42]))
        case "/overflow":
            client?.urlProtocol(self, didLoad: Data(repeating: 0x42, count: 6))
            client?.urlProtocol(self, didLoad: Data(repeating: 0x43, count: 6))
        default: client?.urlProtocol(self, didLoad: Data([0x42, 0x43]))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
enum CatalogueTransferTests {
    static func main() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogueFixture.self]
        let transfer = CatalogueTransfer(configuration: configuration) { $0.host == "catalogue.example" }

        func request(_ path: String) -> URLRequest {
            URLRequest(url: URL(string: "https://catalogue.example" + path)!)
        }
        func tooLarge(_ route: String) async throws {
            do {
                _ = try await transfer.data(for: request(route), limit: 8)
                preconditionFailure("Oversized body was accepted")
            } catch CatalogueTransfer.Failure.tooLarge {}
        }

        let small = try await transfer.data(for: request("/small"), limit: 2)
        precondition(small.response.statusCode == 200 && small.data == Data([0x42, 0x43]))
        let missing = try await transfer.data(for: request("/missing"), limit: 8)
        precondition(missing.response.statusCode == 404 && missing.data.isEmpty)
        try await tooLarge("/advertised")
        try await tooLarge("/overflow")
        let cancelled = Task { try await transfer.data(for: request("/stalled"), limit: 8) }
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Cancelled transfer completed successfully")
        } catch let error as URLError { precondition(error.code == .cancelled) }
        do {
            _ = try await transfer.data(for: URLRequest(url: URL(string: "https://other.example/small")!), limit: 8)
            preconditionFailure("Unknown host was accepted")
        } catch CatalogueTransfer.Failure.invalidResponse {}
        print("Catalogue transfer reaches the size limit, reports server status, rejects unknown hosts, and cancels stalled work.")
        if let origin = CommandLine.arguments.dropFirst().first.flatMap(URL.init(string:)) {
            try await checkRedirects(at: origin)
        }
    }

    private static func checkRedirects(at origin: URL) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let port = origin.port
        let accepts: @Sendable (URL) -> Bool = { url in
            url.port == port && (url.host == "127.0.0.1" || url.host == "localhost")
        }
        let sameOrigin = CatalogueTransfer(configuration: configuration, accepts: accepts)
        let acceptedHosts = CatalogueTransfer(configuration: configuration, redirects: .acceptedHosts(limit: 2), accepts: accepts)

        func check(_ transfer: CatalogueTransfer, _ path: String, status: Int) async throws {
            let request = URLRequest(url: origin.appendingPathComponent(path))
            let response = try await transfer.data(for: request, limit: 8)
            precondition(response.response.statusCode == status)
            precondition(response.data == (status == 200 ? Data("ok".utf8) : Data()))
        }
        try await check(sameOrigin, "same", status: 200)
        try await check(sameOrigin, "cross", status: 302)
        try await check(acceptedHosts, "cross", status: 200)
        try await check(acceptedHosts, "outside", status: 302)
        do {
            let request = URLRequest(url: origin.appendingPathComponent("redirect-one"))
            _ = try await acceptedHosts.data(for: request, limit: 8)
            preconditionFailure("A third redirect was accepted")
        } catch CatalogueTransfer.Failure.tooManyRedirects {}
        try await check(acceptedHosts, "cross", status: 200)
        print("Transfer redirects preserve the default origin, respect opt-in hosts, and stop after the request limit.")
    }
}
