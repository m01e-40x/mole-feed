import AppKit
import DiskArbitration
import Network

/// Refresh on schedule and catch up after wake or reconnection, even with the window closed.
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
        // Check every five minutes so feeds just short of their due time don't wait another full refresh interval.
        s.interval = 300
        s.tolerance = 60
        s.qualityOfService = .utility
        s.schedule { [weak self] done in
            Task { @MainActor [weak self] in
                await self?.model.refreshDue()
                // Always report completion, even on failure, so the system schedules the next run.
                done(.finished)
            }
        }
        scheduler = s
    }

    /// Fetch only feeds due for refresh. Safe to call frequently.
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

/// Handle mounting and ejecting the drive that holds the library.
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
        // Unplugging a drive without ejecting it triggers only this notification.
        center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] n in
            let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated { self?.unmounted(url) }
        }
        guard let session else { return }
        DASessionSetDispatchQueue(session, queue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Close files before approving the system's eject request to avoid Finder's “disk in use” warning.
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
        // Another app may block ejection. Reopen the library if the drive is still mounted.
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
