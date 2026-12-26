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

/// Schedule fetches with a global concurrency limit, one request per host, failure backoff, and rate-limit pauses.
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

    /// Automatic refresh includes feeds due within five minutes so they don't wait another cycle.
    func refreshDue() async -> RefreshSummary { await run(await due(), manual: false) }

    /// Check whether any feeds are due before starting a scheduled refresh.
    func isDue() async -> Bool { await !due().isEmpty }

    private func due() async -> [Store.FetchTarget] {
        (try? await store.fetchTargets(due: Date().timestamp + min(300, interval / 5))) ?? []
    }

    /// Manual refresh skips the interval but honors server-requested delays.
    func refresh(_ ids: [Int64]) async -> RefreshSummary {
        await run((try? await store.fetchTargets(ids: ids, now: Date().timestamp)) ?? [], manual: true)
    }

    func close() {
        closed = true
        queue.removeAll()
        http.shutdown()
        finishIfIdle()
    }

    /// Wait for active writes to finish before closing the database.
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
            // Skip feeds fetched within the last minute.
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

    /// Defer pending feeds on the same host without counting failures.
    private func skipHost(_ host: String, until: Timestamp) async {
        let rest = queue.removeValue(forKey: host) ?? []
        guard !rest.isEmpty else { return }
        rest.forEach { inFlight.remove($0.id) }
        progress.total -= rest.count
        try? await store.postpone(rest.map(\.id), until: until)
    }

    private func fetch(_ t: Store.FetchTarget, host: String) async {
        if t.url.hasPrefix(WeReadAccount.prefix) {
            await fetchWeChat(t, host: host)
            return
        }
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

    private var weRead = WeReadClient.live
#if CHECKS
    func useTestClient(_ client: WeReadClient) { weRead = client }
#endif
    private func fetchWeChat(_ t: Store.FetchTarget, host: String) async {
        do {
            let account = try WeReadAccount(key: t.url)
            let feed: ParsedFeed
            if t.url == account.latestKey {
                let latest = try await weRead.latest(account)
                if let collection = try await store.collection(for: t.id, account: account) {
                    let alias = try await store.collectionAlias(t.id, cover: latest.items.first?.guid)
                    feed = try await collection.supplement(latest, http: http, equivalent: alias)
                } else {
                    feed = latest
                }
            } else {
                let known = try await store.recentWeChatArticles(t.id)
                feed = try await weRead.fetch(account, known: known)
            }
            guard !closed else { return }
            reachedAny = true
            let now = Date().timestamp
            let result = try await store.ingest(feedID: t.id, feed: feed, meta: FetchMetadata(), now: now, nextFetch: now + interval)
            summary.inserted += result.inserted
            summary.succeeded += 1
        } catch {
            guard !closed else { return }
            let failure = error as? WeReadFailure
            if failure == .limited || failure == .login || failure == .verification {
                let until = Date().timestamp + (failure == .limited ? 3600 : 1800)
                if failure == .limited { try? await store.pauseHost(host, until: until) }
                await skipHost(host, until: until)
            }
            await fail(t, error.localizedDescription, retry: backoff(t))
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
        // Propagate database errors to the caller without penalizing the feed.
        if error is SQLiteError { summary.failed[t.id] = error.localizedDescription; return }
        let code = (error as? URLError)?.code
        if code == .notConnectedToInternet || code == .dataNotAllowed {
            summary.offline = true
            await postponeEverything(t, now)
            return
        }
        unreachable.insert(host)
        // If several hosts are unreachable and none succeed, suspect a local network or proxy problem and spare the feeds a failure count.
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

    /// Require two consecutive permanent redirects to the same URL to prevent public Wi-Fi login pages from replacing feed URLs.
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
