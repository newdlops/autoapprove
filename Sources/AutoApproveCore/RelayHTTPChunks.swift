import Foundation

/// Delegate callbacks are serialized by URLSession. Pause the local producer
/// until the relay has accepted the chunk under the worker's credit limit.
final class RelayHTTPChunks: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case headers(HTTPURLResponse)
        case body(Data)
    }

    private let continuation: AsyncThrowingStream<Event, Error>.Continuation
    let events: AsyncThrowingStream<Event, Error>

    override init() {
        (events, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(16))
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            continuation.finish(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        continuation.yield(.headers(response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        dataTask.suspend()
        if case .enqueued = continuation.yield(.body(data)) { return }
        continuation.finish(throwing: URLError(.dataLengthExceedsMaximum))
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        continuation.finish(throwing: error)
    }
}
