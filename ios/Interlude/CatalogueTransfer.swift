import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Reads a bounded response without building an unbounded URLSession data buffer.
final class CatalogueTransfer: @unchecked Sendable {
    enum Failure: Error, Equatable { case invalidResponse, tooLarge, tooManyRedirects }
    enum RedirectPolicy: Sendable { case sameOrigin, acceptedHosts(limit: Int) }
    typealias Response = (data: Data, response: HTTPURLResponse)

    private let receiver: Receiver
    private let session: URLSession
    private let accepts: @Sendable (URL) -> Bool

    init(configuration: URLSessionConfiguration, redirects: RedirectPolicy = .sameOrigin,
         accepts: @escaping @Sendable (URL) -> Bool) {
        self.accepts = accepts
        receiver = Receiver(accepts: accepts, redirects: redirects)
        session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func data(for request: URLRequest, limit: Int) async throws -> Response {
        guard let url = request.url, accepts(url), limit > 0 else { throw Failure.invalidResponse }
        let cancellation = TransferCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                receiver.register(task, limit: limit, continuation: continuation)
                cancellation.start(task)
            }
        } onCancel: { cancellation.cancel() }
    }

    private final class TransferCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var cancelled = false

        func start(_ task: URLSessionDataTask) {
            let shouldStart = lock.withLock {
                self.task = task
                return !cancelled
            }
            if shouldStart { task.resume() } else { task.cancel() }
        }

        func cancel() {
            let previous = lock.withLock {
                cancelled = true
                return task
            }
            previous?.cancel()
        }
    }

    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private struct Pending {
            let limit: Int
            let continuation: CheckedContinuation<Response, Error>
            var redirects = 0
            var response: HTTPURLResponse?
            var data = Data()
        }

        private let lock = NSLock()
        private var pending: [Int: Pending] = [:]
        private let accepts: @Sendable (URL) -> Bool
        private let redirects: RedirectPolicy

        init(accepts: @escaping @Sendable (URL) -> Bool, redirects: RedirectPolicy) {
            self.accepts = accepts
            self.redirects = redirects
        }

        func register(_ task: URLSessionDataTask, limit: Int, continuation: CheckedContinuation<Response, Error>) {
            lock.withLock {
                pending[task.taskIdentifier] = Pending(limit: limit, continuation: continuation)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let source = task.originalRequest?.url, let target = request.url, accepts(target) else {
                completionHandler(nil)
                return
            }
            switch redirects {
            case .sameOrigin:
                guard source.scheme == target.scheme, source.host == target.host, source.port == target.port else {
                    completionHandler(nil)
                    return
                }
            case let .acceptedHosts(limit):
                let id = task.taskIdentifier
                let allowed = lock.withLock {
                    guard let count = pending[id]?.redirects, count < limit else { return false }
                    pending[id]?.redirects = count + 1
                    return true
                }
                guard allowed else {
                    finish(task, with: .failure(Failure.tooManyRedirects))
                    completionHandler(nil)
                    return
                }
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let response = response as? HTTPURLResponse, let url = response.url, accepts(url) else {
                finish(dataTask, with: .failure(Failure.invalidResponse))
                completionHandler(.cancel)
                return
            }
            let limit = lock.withLock { pending[dataTask.taskIdentifier]?.limit }
            guard let limit else { completionHandler(.cancel); return }
            guard (200..<300).contains(response.statusCode) else {
                finish(dataTask, with: .success((Data(), response)))
                completionHandler(.cancel)
                return
            }
            guard response.expectedContentLength <= Int64(limit) else {
                finish(dataTask, with: .failure(Failure.tooLarge))
                completionHandler(.cancel)
                return
            }
            lock.withLock { pending[dataTask.taskIdentifier]?.response = response }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let id = dataTask.taskIdentifier
            let overflow = lock.withLock {
                guard let buffered = pending[id]?.data.count, let limit = pending[id]?.limit else { return false }
                guard data.count <= limit - buffered else { return true }
                pending[id]?.data.append(data)
                return false
            }
            if overflow {
                finish(dataTask, with: .failure(Failure.tooLarge))
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let transfer = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
            if let error { transfer.continuation.resume(throwing: error) }
            else if let response = transfer.response { transfer.continuation.resume(returning: (transfer.data, response)) }
            else { transfer.continuation.resume(throwing: Failure.invalidResponse) }
        }

        private func finish(_ task: URLSessionTask, with result: Result<Response, Error>) {
            let transfer = lock.withLock { pending.removeValue(forKey: task.taskIdentifier) }
            transfer?.continuation.resume(with: result)
        }
    }
}
