// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// What a connection of the invalidation stream reports, in its order.
enum DataCoreStreamEvent: Sendable {
    /// The head of the answer: the status and the header fields that the
    /// core reads, one value for each field.
    case head(status: Int, contentType: [String], date: [String], retryAfter: [String])
    case data(Data)
    /// The body ended or failed after the head.
    case ended
    /// Nothing came back: no connection, a timeout before the head.
    case noResponse
}

/// An open connection of the stream.
protocol DataCoreStreamConnection: Sendable {
    func cancel()
}

/// Opens the stream's connection. The production transport keeps no cookies,
/// answers nothing from a cache and follows no redirect.
protocol DataCoreStreamTransport: Sendable {
    func open(_ request: URLRequest,
              events: @escaping @Sendable (DataCoreStreamEvent) -> Void) -> DataCoreStreamConnection
    /// The transport is not used again.
    func invalidate()
}

/// The stream's transport on `URLSession`, whose delegate reports a
/// connection's events one after another.
final class DataCoreURLSessionStreams: NSObject, DataCoreStreamTransport, URLSessionDataDelegate,
                                       @unchecked Sendable {
    private struct Connection: DataCoreStreamConnection {
        let task: URLSessionDataTask
        func cancel() {
            task.cancel()
        }
    }

    /// The connection of an open that came after `invalidate`.
    private struct Closed: DataCoreStreamConnection {
        func cancel() {}
    }

    private let lock = NSLock()
    private var handlers: [Int: @Sendable (DataCoreStreamEvent) -> Void] = [:]
    private var headed: Set<Int> = []
    private var invalidated = false
    private let queue: OperationQueue
    private var session: URLSession!

    init(configuration: URLSessionConfiguration = DataCoreURLSessionTransport.configuration()) {
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        super.init()
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// An open after `invalidate` (the core asked for a stream while the
    /// mount closed) answers "no response" instead of creating a task in the
    /// invalidated session, which raises an Objective-C exception.
    func open(_ request: URLRequest,
              events: @escaping @Sendable (DataCoreStreamEvent) -> Void) -> DataCoreStreamConnection {
        let task: URLSessionDataTask? = lock.withLock {
            guard !invalidated else { return nil }
            let task = session.dataTask(with: request)
            handlers[task.taskIdentifier] = events
            return task
        }
        guard let task else {
            queue.addOperation { events(.noResponse) }
            return Closed()
        }
        task.resume()
        return Connection(task: task)
    }

    func invalidate() {
        lock.withLock {
            invalidated = true
            session.invalidateAndCancel()
        }
    }

    private func handler(_ task: URLSessionTask) -> (@Sendable (DataCoreStreamEvent) -> Void)? {
        lock.withLock { handlers[task.taskIdentifier] }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.withLock { _ = headed.insert(dataTask.taskIdentifier) }
        let value = { (name: String) in http.value(forHTTPHeaderField: name).map { [$0] } ?? [] }
        handler(dataTask)?(.head(status: http.statusCode, contentType: value("Content-Type"),
                                 date: value("Date"), retryAfter: value("Retry-After")))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handler(dataTask)?(.data(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (events, hadHead) = lock.withLock {
            (handlers.removeValue(forKey: task.taskIdentifier), headed.remove(task.taskIdentifier) != nil)
        }
        events?(hadHead ? .ended : .noResponse)
    }
}

/// The invalidation stream of one session: at most one connection, opened
/// for the core's `openInvalidationStream` and closed when the core says so,
/// when a delivery is not taken, and when the session closes.
final class DataCoreStreams: @unchecked Sendable {
    /// The largest part of the body that one delivery hands over.
    static let maxPart = 65536

    private final class Run: @unchecked Sendable {
        let stream: Phi_Host_V1_EffectToken
        var connection: DataCoreStreamConnection?
        var cancelled = false
        /// The service answered 200 and the body has not ended.
        var isOpen = false
        init(stream: Phi_Host_V1_EffectToken) {
            self.stream = stream
        }
    }

    private weak var answers: DataCoreEffectAnswers?
    private let endpoint: DataCoreEndpoint
    private let transport: DataCoreStreamTransport
    private let lock = NSLock()
    private var current: Run?

    init(answers: DataCoreEffectAnswers, endpoint: DataCoreEndpoint, transport: DataCoreStreamTransport) {
        self.answers = answers
        self.endpoint = endpoint
        self.transport = transport
    }

    /// Whether the service keeps the stream open now.
    var isOpen: Bool {
        lock.withLock { current.map { $0.isOpen && !$0.cancelled } ?? false }
    }

    /// The request that opens the stream: a GET of the core's path and query
    /// with the bearer token, `Accept: text/event-stream`, no cookies, no
    /// cache, as the reviewed legacy client sends it.
    static func request(path: String, endpoint: DataCoreEndpoint, token: String) -> URLRequest? {
        guard let url = endpoint.url(path: path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = DataCoreHTTP.timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        return request
    }

    /// Opens the stream of this effect. A connection that is still open
    /// ends first: the core keeps one stream at most.
    func open(_ effect: Phi_Host_V1_Effect) {
        guard let answers else { return }
        let run = Run(stream: effect.token)
        let previous = lock.withLock { () -> Run? in
            let previous = current
            current = run
            return previous
        }
        cancel(previous)
        let endpoint = endpoint
        let transport = transport
        Task.detached { [self] in
            guard let token = await endpoint.token(), !token.isEmpty,
                  let request = Self.request(path: effect.openInvalidationStream.path,
                                             endpoint: endpoint, token: token)
            else {
                finish(run)
                try? answers.completeEffect(effect.streamNoResponse())
                return
            }
            let (events, continuation) = AsyncStream<DataCoreStreamEvent>.makeStream()
            let connection = transport.open(request) { event in
                continuation.yield(event)
                switch event {
                case .ended, .noResponse:
                    continuation.finish()
                case .head, .data:
                    break
                }
            }
            let cancelledBefore = lock.withLock { () -> Bool in
                run.connection = connection
                return run.cancelled
            }
            if cancelledBefore {
                connection.cancel()
            }
            await consume(events, effect: effect, run: run, answers: answers)
            finish(run)
        }
    }

    private func consume(_ events: AsyncStream<DataCoreStreamEvent>, effect: Phi_Host_V1_Effect,
                         run: Run, answers: DataCoreEffectAnswers) async {
        var open = false
        for await event in events {
            switch event {
            case .head(let status, let contentType, let date, let retryAfter):
                do {
                    try answers.completeEffect(effect.streamOpened(status: status, contentType: contentType,
                                                                   date: date, retryAfter: retryAfter))
                } catch {
                    cancel(run)
                    return
                }
                open = status == 200
                lock.withLock { run.isOpen = open }
                if !open {
                    // Only a 200 has a body that the core reads.
                    cancel(run)
                }
            case .data(let data):
                guard open else { continue }
                var offset = data.startIndex
                while offset < data.endIndex {
                    let end = data.index(offset, offsetBy: Self.maxPart, limitedBy: data.endIndex) ?? data.endIndex
                    let delivery = try? await answers.streamBytes(stream: run.stream, data: data.subdata(in: offset..<end))
                    guard delivery == .taken else {
                        // Not the core's current stream any more.
                        cancel(run)
                        return
                    }
                    offset = end
                }
            case .ended:
                if open {
                    _ = try? await answers.streamEnded(stream: run.stream)
                }
                return
            case .noResponse:
                try? answers.completeEffect(effect.streamNoResponse())
                return
            }
        }
    }

    /// The core closed this stream.
    func close(_ stream: Phi_Host_V1_EffectToken) {
        let run = lock.withLock { current?.stream == stream ? current : nil }
        cancel(run)
    }

    /// The session closes.
    func closeAll() {
        let run = lock.withLock { current }
        cancel(run)
        transport.invalidate()
    }

    private func cancel(_ run: Run?) {
        guard let run else { return }
        let connection = lock.withLock { () -> DataCoreStreamConnection? in
            run.cancelled = true
            if current === run {
                current = nil
            }
            return run.connection
        }
        connection?.cancel()
    }

    private func finish(_ run: Run) {
        lock.withLock {
            if current === run {
                current = nil
            }
        }
    }
}
