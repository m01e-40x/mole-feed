import AppKit
import DiskArbitration
import Network

/// 定时刷新，以及唤醒和恢复联网后的补抓。窗口关闭后照常运行。
@MainActor
final class BackgroundRefresh {
    private let model: AppModel
    private var scheduler: NSBackgroundActivityScheduler?
    private let monitor = NWPathMonitor()
    private var online = true
    private var last = Date.distantPast

    init(model: AppModel) {
        self.model = model
        schedule()
        NotificationCenter.default.addObserver(forName: .refreshIntervalChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.schedule() } }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.soon(10) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.soon(0) } }
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.model.dayChanged() } }
        monitor.pathUpdateHandler = { [weak self] p in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = p.status == .satisfied
                if now && !self.online { self.soon(5) }
                self.online = now
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.molefeed.network"))
    }

    private func schedule() {
        scheduler?.invalidate()
        scheduler = nil
        guard Settings.refreshMinutes > 0 else { return }
        let s = NSBackgroundActivityScheduler(identifier: "io.molefeed.app.refresh")
        s.repeats = true
        // 每 5 分钟检查一次是否有源到期。如果按抓取间隔来检查，差一点没到期的源就要多等一整轮。
        s.interval = 300
        s.tolerance = 60
        s.qualityOfService = .utility
        s.schedule { [weak self] done in
            Task { @MainActor [weak self] in
                await self?.model.refreshDue()
                // 无论成功与否都必须回报，否则系统不会安排下一次。
                done(.finished)
            }
        }
        scheduler = s
    }

    /// 只抓取已到期的源，因此可以频繁调用。
    private func soon(_ delay: Double) {
        guard Settings.refreshMinutes > 0 else { return }
        Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard -last.timeIntervalSinceNow > 60 else { return }
            last = Date()
            await model.refreshDue()
        }
    }
}

/// 资料库所在磁盘的接入与推出。
@MainActor
final class VolumeMonitor {
    private let model: AppModel
    private let session: DASession?
    private let queue = DispatchQueue(label: "io.molefeed.volume")

    init(model: AppModel) {
        self.model = model
        session = DASessionCreate(nil)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.retry() } }
        // 直接拔掉磁盘时不会先询问，只有这个通知。
        center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] n in
            let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated { self?.unmounted(url) }
        }
        guard let session else { return }
        DASessionSetDispatchQueue(session, queue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        // 系统准备推出磁盘时先询问；关闭文件之后再放行，Finder 就不会提示“磁盘正在使用”。
        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in
            guard let context, let info = DADiskCopyDescription(disk) as? [CFString: Any], let url = info[kDADiskDescriptionVolumePathKey] as? URL else { return nil }
            let monitor = Unmanaged<VolumeMonitor>.fromOpaque(context).takeUnretainedValue()
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in await monitor.willUnmount(url); done.signal() }
            _ = done.wait(timeout: .now() + 8)
            return nil
        }, context)
    }

    private func isOurs(_ url: URL?) -> Bool {
        guard let url, let root = model.library?.root else { return false }
        let volume = url.standardizedFileURL.path, path = root.resolvingSymlinksInPath().path
        return volume != "/" && (path == volume || path.hasPrefix(volume.hasSuffix("/") ? volume : volume + "/"))
    }

    private func willUnmount(_ url: URL) async {
        guard isOurs(url) else { return }
        await model.libraryBecameUnavailable(unexpected: false)
        // 其他程序可能阻止推出；磁盘仍在时重新打开。
        Task { try? await Task.sleep(for: .seconds(12)); retry() }
    }

    private func unmounted(_ url: URL?) { if isOurs(url) { Task { await model.libraryBecameUnavailable(unexpected: true) } } }

    private func retry() {
        switch model.phase {
        case .unavailable, .failed: break
        default: return
        }
        guard case .available = model.location.resolve() else { return }
        Task { await model.start(); await model.autoRefresh() }
    }
}
