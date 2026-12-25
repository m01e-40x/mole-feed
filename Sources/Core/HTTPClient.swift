import Foundation

struct HTTPReply: Sendable {
    var status: Int
    var headers: [String: String]
    var data: Data
    var finalURL: URL
    /// Redirect status codes in encounter order.
    var redirects: [Int]

    func header(_ name: String) -> String? { headers[name.lowercased()] }
    var charset: String? { header("content-type")?.firstMatch(#"charset\s*=\s*["']?([\w\-:]+)"#, group: 1) }
}

enum HTTPError: Error, LocalizedError {
    case tooLarge, badURL, tooManyRedirects
    var errorDescription: String? {
        switch self {
        case .tooLarge: "The response is too large."
        case .badURL: "The address is not valid."
        case .tooManyRedirects: "Too many redirects."
        }
    }
}

/// Wrap URLSession to limit response size, track redirects, and keep caches and cookies off disk.
/// Use the system proxy settings.
final class HTTPClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Job {
        var data = Data()
        var limit: Int
        var allowRedirect: (@Sendable (URL) -> Bool)?
        var redirects: [Int] = []
        var failure: Error?
        var done: CheckedContinuation<HTTPReply, Error>
    }

    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private var session: URLSession!
    private var closed = false

    private final class Handle: @unchecked Sendable { var task: URLSessionDataTask?; var cancelled = false }

    init(perHost: Int = 6) {
        super.init()
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 60
        c.waitsForConnectivity = false
        c.httpMaximumConnectionsPerHost = perHost
        session = URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }

    func get(_ url: String, headers: [String: String] = [:], limit: Int, timeout: TimeInterval? = nil,
             allowRedirect: (@Sendable (URL) -> Bool)? = nil) async throws -> HTTPReply {
        guard let u = URL(string: url), ["http", "https"].contains(u.scheme?.lowercased()) else { throw HTTPError.badURL }
        var request = URLRequest(url: u)
        if let timeout { request.timeoutInterval = timeout }
        request.setValue(Tuning.userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let handle = Handle(), ready = request
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                // Serialize task creation with shutdown because creating a task on a closed session raises an uncatchable exception.
                let started = lock.withLock { () -> Bool in
                    guard !closed, !handle.cancelled else { return false }
                    let task = session.dataTask(with: ready)
                    handle.task = task
                    jobs[task.taskIdentifier] = Job(limit: limit, allowRedirect: allowRedirect, done: c)
                    task.resume()
                    return true
                }
                if !started { c.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            lock.withLock { () -> URLSessionDataTask? in handle.cancelled = true; return handle.task }?.cancel()
        }
    }

    /// Cancel all requests and reject future requests immediately.
    func shutdown() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            session.invalidateAndCancel()
        }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let limit = lock.withLock { jobs[dataTask.taskIdentifier]?.limit ?? 0 }
        if response.expectedContentLength > Int64(limit) {
            lock.withLock { jobs[dataTask.taskIdentifier]?.failure = HTTPError.tooLarge }
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let over = lock.withLock { () -> Bool in
            guard var job = jobs[dataTask.taskIdentifier] else { return true }
            jobs[dataTask.taskIdentifier] = nil
            job.data.append(data)
            let over = job.data.count > job.limit
            if over { job.failure = HTTPError.tooLarge; job.data = Data() }
            jobs[dataTask.taskIdentifier] = job
            return over
        }
        if over { dataTask.cancel() }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let allowRedirect = lock.withLock { jobs[task.taskIdentifier]?.allowRedirect }
        guard let destination = newRequest.url, allowRedirect?(destination) != false else {
            completionHandler(nil)
            return
        }
        let ok = lock.withLock { () -> Bool in
            jobs[task.taskIdentifier]?.redirects.append(r.statusCode)
            let ok = (jobs[task.taskIdentifier]?.redirects.count ?? 0) <= 10 && ["http", "https"].contains(newRequest.url?.scheme?.lowercased())
            if !ok { jobs[task.taskIdentifier]?.failure = HTTPError.tooManyRedirects }
            return ok
        }
        completionHandler(ok ? newRequest : nil)
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let job = lock.withLock({ jobs.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let e = job.failure ?? error { job.done.resume(throwing: e); return }
        guard let r = task.response as? HTTPURLResponse, let url = r.url else { job.done.resume(throwing: URLError(.badServerResponse)); return }
        var headers: [String: String] = [:]
        for (k, v) in r.allHeaderFields { if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v } }
        job.done.resume(returning: HTTPReply(status: r.statusCode, headers: headers, data: job.data, finalURL: url, redirects: job.redirects))
    }
}
