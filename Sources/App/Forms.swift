import SwiftUI

private let accent = Color(nsColor: Theme.accent)

private struct CloseSheetKey: EnvironmentKey { static let defaultValue: @MainActor () -> Void = {} }
extension EnvironmentValues {
    var closeSheet: @MainActor () -> Void { get { self[CloseSheetKey.self] } set { self[CloseSheetKey.self] = newValue } }
}

/// Shared layout for all dialogs.
struct SheetFrame<Content: View, Footer: View>: View {
    let title: String
    var width: CGFloat = 480
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.weight(.semibold))
            content
            HStack { footer }
        }
        .padding(20)
        .frame(width: width)
        .tint(accent)
    }
}

// MARK: Following a new feed

@MainActor
struct FollowView: View {
    let model: AppModel
    @State var address: String
    @AppStorage("SearchFeedDirectory") private var useDirectory = true
    @State private var found: [DiscoveredFeed] = []
    @State private var error: String?
    @State private var searching = false
    @State private var includeHistory = false
    @State private var folder: Int64 = 0
    @State private var newFolder = ""
    @State private var task: Task<Void, Never>?
    @FocusState private var focused: Bool
    @Environment(\.closeSheet) private var dismiss

    var body: some View {
        SheetFrame(title: "Follow Sources", width: 540) {
            HStack {
                TextField("Paste a website or feed URL", text: $address).textFieldStyle(.roundedBorder).focused($focused).onSubmit(find)
                Button("Find", action: find).disabled(address.trimmed.isEmpty || searching)
            }
            if WeReadAccount.matches(address) {
                HStack {
                    Button("Sign in to WeRead") { WeReadBrowser.shared.showLogin() }
                    if !address.trimmed.hasPrefix(WeReadAccount.prefix) {
                        Toggle("WeRead history", isOn: $includeHistory)
                            .disabled(searching)
                            .onChange(of: includeHistory) { found = []; error = nil }
                    }
                }
                Text((address.trimmed.hasPrefix(WeReadAccount.prefix) ? !address.trimmed.hasPrefix(WeReadAccount.latestPrefix) : includeHistory)
                     ? "Reads the account’s article list from WeRead. WeRead may ask you to verify in its window; the first import can take about a minute."
                     : "Latest post and linked collection only. Other articles in the same push may be missed.")
                    .font(.caption).foregroundStyle(.secondary)
            } else { directoryToggle }
            if searching { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for feeds…").foregroundStyle(.secondary) } }
            if let error {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Try Again", action: find)
                }
            }
            if !found.isEmpty {
                HStack {
                    Picker("Folder", selection: $folder) {
                        Text("None").tag(Int64(0))
                        ForEach(model.subs.folders) { Text($0.name).tag($0.id) }
                        Divider()
                        Text("New Folder…").tag(Int64(-1))
                    }.frame(maxWidth: 260)
                    if folder == -1 { TextField("Folder name", text: $newFolder).textFieldStyle(.roundedBorder) }
                }
                let list = VStack(spacing: 10) { ForEach(found, content: row) }
                if found.count <= 2 { list } else { ScrollView { list }.frame(height: 320) }
            }
        } footer: {
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .onAppear {
            focused = true
            // Prefill the field with a URL from the clipboard, but wait for the user before sending a request.
            if address.isEmpty, let s = NSPasteboard.general.string(forType: .string)?.trimmed, s.count < 500, FeedParser.isHTTP(s) { address = s }
        }
        .onChange(of: address) {
            task?.cancel()
            searching = false
            found = []
            error = nil
        }
        .onDisappear { task?.cancel() }
    }

    private var directoryToggle: some View {
        Toggle("If needed, search Feedly using only the site’s hostname", isOn: $useDirectory)
            .toggleStyle(.checkbox).font(.callout).disabled(searching)
    }

    private func existing(_ f: DiscoveredFeed) -> Feed? {
        if let account = try? WeReadAccount(key: f.url) {
            return model.subs.feeds.values.first { (try? WeReadAccount(key: $0.url)) == account }
        }
        return model.subs.feeds.values.first { FeedURL.key($0.url) == FeedURL.key(f.url) }
    }

    private func row(_ f: DiscoveredFeed) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(f.title).font(.headline).lineLimit(1)
                if f.foundViaDirectory { Text("Found via Feedly").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if let e = existing(f) {
                    Text("Following").foregroundStyle(.secondary)
                    let isHistory = f.url.hasPrefix(WeReadAccount.prefix) && !f.url.hasPrefix(WeReadAccount.latestPrefix)
                    if isHistory, let preview = f.weChatPreview {
                        Button(e.url == f.url ? "Sync History" : "Use WeRead History") {
                            Task {
                                if await model.syncWeChat(preview, feed: e, url: f.url) {
                                    dismiss()
                                    model.go(.scope(.feed(e.id)))
                                }
                            }
                        }.buttonStyle(.borderedProminent)
                    } else if let preview = f.weChatPreview, e.url == f.url {
                        Button("Sync Collection") {
                            Task {
                                if await model.syncWeChat(preview, feed: e, url: f.url) {
                                    dismiss()
                                    model.go(.scope(.feed(e.id)))
                                }
                            }
                        }.buttonStyle(.borderedProminent)
                    } else if f.localWeChatMatch && e.url.hasPrefix(WeReadAccount.latestPrefix) && !includeHistory {
                        Button("Check Collection") { find(checkCollection: true) }
                    }
                    Button("Open") { dismiss(); model.go(.scope(.feed(e.id))) }
                } else {
                    Button("Follow") { follow(f) }.buttonStyle(.borderedProminent).disabled(folder == -1 && newFolder.trimmed.isEmpty)
                }
            }
            Text(f.url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            ForEach(Array(f.latest.enumerated()), id: \.offset) { Text("• \($0.element)").font(.callout).foregroundStyle(.secondary).lineLimit(1) }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func find() { find(checkCollection: false) }

    private func find(checkCollection: Bool) {
        guard !address.trimmed.isEmpty else { return }
        task?.cancel()
        error = nil
        found = []
        searching = true
        task = Task { [address, useDirectory] in
            do {
                let results = try await discover(address, useDirectory: useDirectory, checkCollection: checkCollection)
                if !Task.isCancelled { found = results }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            if !Task.isCancelled { searching = false }
        }
    }

    private func discover(_ input: String, useDirectory: Bool, checkCollection: Bool) async throws -> [DiscoveredFeed] {
        if WeReadAccount.matches(input) {
            return [try await WeReadClient.live.discover(input, http: model.http, history: includeHistory,
                                                         reader: checkCollection ? nil : model.library?.reader)]
        }
        return try await FeedDiscovery(http: model.http).find(input, useDirectory: useDirectory)
    }

    private func follow(_ f: DiscoveredFeed) {
        Task {
            var target: Int64? = folder > 0 ? folder : nil
            if folder == -1, let id = try? await model.library?.store.folder(named: newFolder.trimmed) { target = id }
            guard let r = await model.follow(f, folder: target) else { return }
            if let target { folder = target }
            if found.count == 1 { dismiss(); model.go(.scope(.feed(r.id))) }
        }
    }
}

// MARK: Import

@MainActor
struct ImportView: View {
    let model: AppModel
    let opml: OPMLResult
    @Environment(\.closeSheet) private var dismiss
    @State private var working = false

    private var existing: Int {
        let keys = Set(model.subs.feeds.values.map { FeedURL.key($0.url) })
        return opml.feeds.filter { keys.contains(FeedURL.key($0.url)) }.count
    }

    var body: some View {
        let new = opml.feeds.count - existing
        SheetFrame(title: "Import Subscriptions") {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(opml.feeds.count) sources in \(opml.folderNames.count) folders")
                if existing > 0 { Text("\(existing) already followed. These stay unchanged.").foregroundStyle(.secondary) }
                if !opml.invalid.isEmpty { Text("\(opml.invalid.count) skipped because the address isn't valid: \(opml.invalid.prefix(5).joined(separator: ", "))").foregroundStyle(.secondary) }
            }
            Text("Articles from the last 7 days are added as unread and older ones as read. An OPML file doesn't contain read state, saved articles or history.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } footer: {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Import \(new) Source\(new == 1 ? "" : "s")") {
                working = true
                Task { _ = await model.importOPML(opml); dismiss() }
            }.keyboardShortcut(.defaultAction).disabled(new == 0 || working)
        }
    }
}

// MARK: Organization

@MainActor
struct OrganizeView: View {
    let model: AppModel
    let actions: Actions
    @State private var query = ""
    @State private var errorsOnly = false
    @State private var selection: Set<Int64> = []
    @Environment(\.closeSheet) private var dismiss

    private var feeds: [Feed] {
        let list = query.trimmed.isEmpty ? model.subs.feeds.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            : model.index.matchingFeeds(query).compactMap { model.subs.feeds[$0] }
        return errorsOnly ? list.filter { $0.lastError != nil } : list
    }

    var body: some View {
        SheetFrame(title: "Organize Sources", width: 760) {
            HStack {
                TextField("Filter", text: $query).textFieldStyle(.roundedBorder).frame(width: 240)
                Toggle("With errors", isOn: $errorsOnly)
                Spacer()
                Text("\(feeds.count) of \(model.subs.feeds.count)").foregroundStyle(.secondary)
            }
            Table(feeds, selection: $selection) {
                TableColumn("Name") { Text($0.name).lineLimit(1).help($0.url) }.width(min: 180, ideal: 230)
                TableColumn("Folders") { f in Text(model.subs.folders(of: f.id).map(\.name).joined(separator: ", ")).foregroundStyle(.secondary) }.width(min: 90, ideal: 120)
                TableColumn("Updated") { Text($0.lastSuccessAt.map { TimeText.relative($0) } ?? "Never").foregroundStyle(.secondary) }.width(70)
                TableColumn("Status") { f in Text(f.lastError ?? "OK").foregroundStyle(f.lastError == nil ? .secondary : Color.orange).lineLimit(1).help(f.lastError ?? "") }
            }.frame(height: 380)
        } footer: {
            Menu("Move to Folder") {
                ForEach(model.subs.folders) { f in Button(f.name) { move([f.id]) } }
                Divider()
                Button("No Folder") { move([]) }
            }.frame(width: 150).disabled(selection.isEmpty)
            Button("Refresh") { model.refresh(Array(selection)) }.disabled(selection.isEmpty)
            Button("Unfollow", role: .destructive) { model.unfollow(Array(selection)); selection = [] }.disabled(selection.isEmpty)
            Spacer()
            Button("Import OPML…") { dismiss(); DispatchQueue.main.async { actions.importOPML() } }
            Button("Export OPML…") { dismiss(); DispatchQueue.main.async { actions.exportOPML() } }
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }

    private func move(_ folders: [Int64]) {
        let ids = selection
        model.edit { store in for id in ids { try await store.setFolders(id, folders) } }
    }
}

// MARK: Keyboard shortcuts

@MainActor
struct ShortcutsView: View {
    @Environment(\.closeSheet) private var dismiss
    private static let groups: [(String, [(String, String)])] = [
        ("Reading", [("J / K", "Next / previous article"), ("N / P", "Select next / previous"), ("O or Return", "Open or close"), ("Space / ⇧Space", "Page down / up"),
                     ("V", "Open in browser"), ("B", "Open in background"), ("Esc", "Close")]),
        ("Articles", [("M", "Mark as read or unread"), ("X", "Mark as read and hide"), ("S", "Read later"), ("⇧A", "Mark all as read"), ("⌘Z", "Undo")]),
        ("Navigation", [("⇧J / ⇧K", "Next / previous source"), ("⌘K", "Go to…"), ("⌥⌘F", "Filter feeds"), ("/", "Search articles"), ("G then T, A, L, R", "Today, All, Read later, Recently read"),
                        ("G then O, P", "Organize, Settings"), ("[", "Show or hide sidebar"), ("⌘[ / ⌘]", "Back / forward")]),
        ("Other", [("R", "Refresh this page"), ("⌘R", "Refresh all"), ("⌘N", "Follow sources"), ("⌘1 / ⌘2", "Title Only / Magazine"), ("⌘+ / ⌘− / ⌘0", "Text size"), ("?", "This list")]),
    ]

    var body: some View {
        SheetFrame(title: "Keyboard Shortcuts", width: 720) {
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)], alignment: .leading, spacing: 18) {
                ForEach(Self.groups, id: \.0) { g in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(g.0).font(.headline)
                        ForEach(g.1, id: \.0) { k in
                            HStack(alignment: .firstTextBaseline) {
                                Text(k.0).font(.callout.monospaced()).frame(width: 140, alignment: .leading)
                                Text(k.1).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } footer: { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
    }
}

// MARK: Settings

@MainActor
struct SettingsView: View {
    let model: AppModel
    let actions: Actions
    @State private var minutes = Settings.refreshMinutes
    @State private var autoRead = Settings.autoReadOld
    @State private var serif = Settings.serif
    @State private var size = Settings.fontSize
    @State private var usage: (data: Int64, cache: Int64)?

    var body: some View {
        TabView {
            Form {
                Picker("Refresh:", selection: $minutes) {
                    Text("Every 15 minutes").tag(15); Text("Every 30 minutes").tag(30); Text("Every hour").tag(60); Text("Manually").tag(0)
                }
                Toggle("Mark unread articles as read after 30 days", isOn: $autoRead)
                Divider()
                Picker("Article font:", selection: $serif) { Text("Serif").tag(true); Text("Sans-serif").tag(false) }
                Stepper("Text size: \(size)", value: $size, in: 13...24)
            }
            .padding(24)
            .frame(maxHeight: .infinity, alignment: .top)
            .tabItem { Label("General", systemImage: "gearshape") }
            storage.padding(24).tabItem { Label("Storage", systemImage: "externaldrive") }
        }
        .frame(width: 540, height: 280)
        .tint(accent)
        .onChange(of: minutes) { Settings.refreshMinutes = minutes; model.applyInterval(); NotificationCenter.default.post(name: .refreshIntervalChanged, object: nil) }
        .onChange(of: autoRead) { Settings.autoReadOld = autoRead }
        .onChange(of: serif) { Settings.serif = serif; actions.window?.reader.rerender() }
        .onChange(of: size) { Settings.fontSize = size; actions.window?.reader.rerender() }
    }

    private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    private var storage: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Library location").font(.headline)
            if let root = model.library?.root {
                Text(root.path).textSelection(.enabled).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    Text("Data: \(usage.map { bytes($0.data) } ?? "…")")
                    Text("Cache: \(usage.map { bytes($0.cache) } ?? "…")")
                    Button("Clear Cache") { Task { await model.clearCache(); usage = await model.storageUsage() } }.controlSize(.small)
                }.foregroundStyle(.secondary)
            } else { Text(model.phase == .moving ? "Moving the library…" : "The library isn't available.").foregroundStyle(.secondary) }
            HStack {
                Button("Change…") { actions.chooseLocation() }
                Button("Show in Finder") { if let u = model.library?.root { NSWorkspace.shared.activateFileViewerSelecting([u]) } }.disabled(model.library == nil)
                Button("Move Back to Default") { actions.moveToDefault() }.disabled(model.library == nil || model.library?.root.path == model.location.defaultRoot.path)
            }.disabled(model.phase == .moving)
            Text("Articles, read state, images and icons are all stored here. If you choose an external drive, keep it connected while MoleFeed is running.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: model.phase) { usage = await model.storageUsage() }
    }
}

extension Notification.Name { static let refreshIntervalChanged = Notification.Name("RefreshIntervalChanged") }
