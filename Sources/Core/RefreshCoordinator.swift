import CryptoKit
import Foundation

struct RefreshProgress: Sendable, Equatable {
    var done = 0
    var total = 0
    var running: Bool { done < total }
}

struct RefreshSummary: Sendable {
    var inserted = 0
    var succeeded = 0
    var failed: [Int64: String] = [:]
    var offline = false
}

/// 安排全部抓取：全局并发、每主机一个、失败退避、限流暂停。
actor RefreshCoordinator {
    private let store: Store
    private let http: HTTPClient
    private var interval: Timestamp
    private let onChange: @Sendable (RefreshProgress) -> Void

    private var queue: [String: [Store.FetchTarget]] = [:]
    private var busyHosts: Set<String> = []
    private var inFlight: Set<Int64> = []
    private var hostFailures: [String: Int] = [:]
    private var unreachable: Set<String> = []
    private var reachedAny = false
    private var active = 0
    private var progress = RefreshProgress()
    private var summary = RefreshSummary()
    private var waiters: [CheckedContinuation<RefreshSummary, Never>] = []
    private var closed = false

    init(store: Store, interval: Timestamp, http: HTTPClient = HTTPClient(), onChange: @escaping @Sendable (RefreshProgress) -> Void) {
        self.store = store
        self.interval = interval
        self.http = http
        self.onChange = onChange
    }

    func setInterval(_ seconds: Timestamp) async {
        interval = seconds
        try? await store.reschedule(interval: seconds)
    }

    /// 自动刷新：只抓取到期的源。提前 5 分钟内到期的也一起处理，避免多等一整轮。
    func refreshDue() async -> RefreshSummary { await run(await due(), manual: false) }

    /// 是否有源需要抓取。定时检查时先问一次，没有就什么都不做。
    func isDue() async -> Bool { await !due().isEmpty }

    private func due() async -> [Store.FetchTarget] {
        (try? await store.fetchTargets(due: Date().timestamp + min(300, interval / 5))) ?? []
    }

    /// 手动刷新：忽略间隔，但不越过服务器要求的等待期。
    func refresh(_ ids: [Int64]) async -> RefreshSummary {
        await run((try? await store.fetchTargets(ids: ids, now: Date().timestamp)) ?? [], manual: true)
    }

    func close() {
        closed = true
        queue.removeAll()
        http.shutdown()
        finishIfIdle()
    }

    /// 等正在写入的任务结束，之后才能安全关闭数据库。
    func drain() async {
        while active > 0 { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func cancel() {
        progress.total -= queue.values.reduce(0) { $0 + $1.count }
        for t in queue.values.joined() { inFlight.remove(t.id) }
        queue.removeAll()
        onChange(progress)
        finishIfIdle()
    }

    private func run(_ targets: [Store.FetchTarget], manual: Bool) async -> RefreshSummary {
        let now = Date().timestamp
        let paused = (try? await store.hostPauses(now: now)) ?? [:]
        guard !closed else { return RefreshSummary() }
        var added = 0
        for t in targets where !inFlight.contains(t.id) {
            // 一分钟内已抓取过的源不重复请求。
            if manual, t.errorCount == 0, let last = t.lastAttempt, now - last < 60 { continue }
            let host = URL(string: t.url)?.host()?.lowercased() ?? ""
            if let until = paused[host] {
                try? await store.postpone([t.id], until: until)
                continue
            }
            inFlight.insert(t.id)
            queue[host, default: []].append(t)
            added += 1
        }
        guard added > 0 else { return progress.running ? await join() : RefreshSummary() }
        if active == 0 && !progress.running {
            progress = RefreshProgress()
            summary = RefreshSummary()
            hostFailures = [:]; unreachable = []; reachedAny = false
        }
        progress.total += added
        onChange(progress)
        return await join()
    }

    private func join() async -> RefreshSummary {
        await withCheckedContinuation { c in
            waiters.append(c)
            pump()
            finishIfIdle()
        }
    }

    private func pump() {
        while active < Tuning.maxConcurrentFetches, let host = queue.keys.filter({ !busyHosts.contains($0) }).max(by: { queue[$0]!.count < queue[$1]!.count }) {
            let target = queue[host]!.removeFirst()
            if queue[host]!.isEmpty { queue[host] = nil }
            busyHosts.insert(host)
            active += 1
            Task {
                await self.fetch(target, host: host)
                await self.finished(target, host: host)
            }
        }
    }

    private func finished(_ t: Store.FetchTarget, host: String) async {
        inFlight.remove(t.id)
        progress.done += 1
        if queue[host] != nil { try? await Task.sleep(for: Tuning.hostGap) }
        active -= 1
        busyHosts.remove(host)
        onChange(progress)
        pump()
        finishIfIdle()
    }

    private func finishIfIdle() {
        guard active == 0, queue.isEmpty else { return }
        progress.done = progress.total
        let s = summary
        let w = waiters
        waiters = []
        w.forEach { $0.resume(returning: s) }
        if !w.isEmpty { onChange(progress) }
    }

    /// 把同一主机还没开始的源推迟，不计为错误。
    private func skipHost(_ host: String, until: Timestamp) async {
        let rest = queue.removeValue(forKey: host) ?? []
        guard !rest.isEmpty else { return }
        rest.forEach { inFlight.remove($0.id) }
        progress.total -= rest.count
        try? await store.postpone(rest.map(\.id), until: until)
    }

    private func fetch(_ t: Store.FetchTarget, host: String) async {
        var headers = ["Accept": "application/rss+xml, application/atom+xml, application/feed+json, application/rdf+xml, application/xml;q=0.9, text/xml;q=0.9, */*;q=0.5"]
        headers["If-None-Match"] = t.etag
        headers["If-Modified-Since"] = t.lastModified
        do {
            let reply = try await http.get(t.url, headers: headers, limit: Tuning.feedSizeLimit)
            guard !closed else { return }
            reachedAny = true
            hostFailures[host] = 0
            try await handle(reply, t, host)
        } catch {
            guard !closed, !(error is CancellationError) else { return }
            await networkFailure(error, t, host)
        }
    }

    private func handle(_ r: HTTPReply, _ t: Store.FetchTarget, _ host: String) async throws {
        let now = Date().timestamp
        switch r.status {
        case 304:
            try await store.markUnchanged(t.id, now: now, nextFetch: now + interval)
            summary.succeeded += 1
        case 200..<300:
            let hash = Data(SHA256.hash(data: r.data))
            if let old = t.bodyHash, old == hash {
                try await store.markUnchanged(t.id, now: now, nextFetch: now + interval)
                summary.succeeded += 1
            } else {
                let parsed: ParsedFeed
                do { parsed = try FeedParser.parse(r.data, charset: r.charset) } catch {
                    await fail(t, error.localizedDescription, retry: backoff(t))
                    return
                }
                let meta = FetchMetadata(etag: r.header("etag"), lastModified: r.header("last-modified"), bodyHash: hash, finalURL: r.finalURL.absoluteString)
                let result = try await store.ingest(feedID: t.id, feed: parsed, meta: meta, now: now, nextFetch: now + interval)
                summary.inserted += result.inserted
                summary.succeeded += 1
            }
            try await followPermanentRedirect(r, t)
        case 410:
            await fail(t, "This feed is gone (410). It is no longer refreshed automatically.", retry: now + Tuning.day, stop: true)
        case 429,
             503 where r.header("retry-after") != nil:
            let wait = min(max(retryAfter(r, now) ?? 1800 << min(t.errorCount, 5), 60), Tuning.day)
            try await store.pauseHost(host, until: now + wait)
            await skipHost(host, until: now + wait)
            await fail(t, "The server asked to slow down (\(r.status)).", retry: now + wait)
        default:
            await fail(t, "The server returned an error (\(r.status)).", retry: backoff(t))
        }
    }

    private func fail(_ t: Store.FetchTarget, _ message: String, retry: Timestamp, stop: Bool = false) async {
        summary.failed[t.id] = message
        try? await store.markFailed(t.id, message: message, now: Date().timestamp, nextFetch: retry, stop: stop)
    }

    private func networkFailure(_ error: Error, _ t: Store.FetchTarget, _ host: String) async {
        let now = Date().timestamp
        // 数据库错误不是源的错误，交给上层处理。
        if error is SQLiteError { summary.failed[t.id] = error.localizedDescription; return }
        let code = (error as? URLError)?.code
        if code == .notConnectedToInternet || code == .dataNotAllowed {
            summary.offline = true
            await postponeEverything(t, now)
            return
        }
        unreachable.insert(host)
        // 多个主机全部连不上、没有一个成功：多半是本机网络或代理的问题，不归咎于源。
        if !reachedAny && unreachable.count >= 5 {
            summary.offline = true
            await postponeEverything(t, now)
            return
        }
        await fail(t, error.localizedDescription, retry: backoff(t))
        hostFailures[host, default: 0] += 1
        if hostFailures[host]! >= Tuning.hostFailuresBeforeSkip { await skipHost(host, until: now + 600) }
    }

    private func postponeEverything(_ t: Store.FetchTarget, _ now: Timestamp) async {
        var ids = [t.id]
        for h in Array(queue.keys) {
            let rest = queue.removeValue(forKey: h) ?? []
            rest.forEach { inFlight.remove($0.id) }
            progress.total -= rest.count
            ids += rest.map(\.id)
        }
        try? await store.postpone(ids, until: now + 60)
    }

    private func backoff(_ t: Store.FetchTarget) -> Timestamp {
        Date().timestamp + min(1800 << min(t.errorCount, 6), Tuning.day)
    }

    private func retryAfter(_ r: HTTPReply, _ now: Timestamp) -> Timestamp? {
        guard let v = r.header("retry-after")?.trimmed else { return nil }
        return Timestamp(v) ?? FeedDate.parse(v).map { $0 - now }
    }

    /// 连续两次都是永久跳转到同一地址才更新订阅地址，防止公共 WiFi 的登录页改坏地址。
    private func followPermanentRedirect(_ r: HTTPReply, _ t: Store.FetchTarget) async throws {
        let final = r.finalURL.absoluteString
        guard !r.redirects.isEmpty, r.redirects.allSatisfy({ $0 == 301 || $0 == 308 }), final != t.url,
              !(t.url.lowercased().hasPrefix("https:") && final.lowercased().hasPrefix("http:")) else {
            if t.pendingRedirect != nil { try await store.setPendingRedirect(t.id, nil) }
            return
        }
        if t.pendingRedirect == final { try await store.replaceURL(t.id, final) } else { try await store.setPendingRedirect(t.id, final) }
    }
}
