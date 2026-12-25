import Foundation
import Network

final class Checks: @unchecked Sendable {
    static let shared = Checks()
    private let lock = NSLock()
    private(set) var passed = 0, failed = 0

    func record(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String) {
        lock.withLock {
            if ok { passed += 1 } else { failed += 1; print("  ✗ \(name) \(detail())") }
        }
    }
}

func check(_ ok: Bool, _ name: String) { Checks.shared.record(ok, name, "") }
func equal<T: Equatable>(_ a: T, _ b: T, _ name: String) { Checks.shared.record(a == b, name, "\n      got      \(a)\n      expected \(b)") }

func section(_ name: String, _ body: () async throws -> Void) async {
    print("• \(name)")
    do { try await body() } catch { Checks.shared.record(false, name, "threw \(error)") }
}

/// Keep all temporary files for this run here and remove the directory afterward.
let workspace = FileManager.default.temporaryDirectory.appending(path: "molefeed-checks-\(getpid())", directoryHint: .isDirectory)

func temporary() throws -> URL {
    let u = workspace.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

/// A small HTTP server listening only on the loopback interface.
final class LoopbackServer: @unchecked Sendable {
    struct Request { var path: String; var headers: [String: String] }
    struct Response { var status = 200; var headers: [String: String] = [:]; var body = Data(); var delay = 0.0 }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback", attributes: .concurrent)
    private let lock = NSLock()
    private var handler: (Request) -> Response = { _ in Response(status: 404) }
    private var log: [Request] = []
    private var active = 0
    private(set) var peak = 0
    var port: UInt16 { listener.port!.rawValue }
    var requests: [Request] { lock.withLock { log } }

    init() throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
    }

    func start(_ handler: @escaping (Request) -> Response) async {
        self.handler = handler
        listener.newConnectionHandler = { [weak self] c in c.start(queue: self!.queue); self?.read(c, Data()) }
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { k.resume() } }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }
    func reset() { lock.withLock { log = []; peak = 0 } }
    func url(_ path: String, host: String = "127.0.0.1") -> String { "http://\(host):\(port)\(path)" }

    private func read(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, _ in
            let all = buffer + (data ?? Data())
            // TLS is unsupported. Close the connection on handshake to avoid a client timeout.
            if all.first == 0x16 { c.forceCancel(); return }
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { if done { c.cancel() } else { self.read(c, all) }; return }
            let lines = String(decoding: all[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = String(l[l.index(after: i)...]).trimmed } }
            let request = Request(path: lines[0].components(separatedBy: " ")[1], headers: headers)
            self.lock.withLock { self.log.append(request); self.active += 1; self.peak = max(self.peak, self.active) }
            let r = self.handler(request)
            self.queue.asyncAfter(deadline: .now() + r.delay) {
                self.lock.withLock { self.active -= 1 }
                var head = "HTTP/1.1 \(r.status) X\r\nContent-Length: \(r.body.count)\r\nConnection: close\r\n"
                for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
                c.send(content: Data((head + "\r\n").utf8) + r.body, completion: .contentProcessed { _ in c.cancel() })
            }
        }
    }
}
