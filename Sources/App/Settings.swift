import Foundation

/// UserDefaults stores only these preferences and the library location. All other data lives in the library.
enum Settings {
    private static var d: UserDefaults { .standard }

    /// The library drive disconnected without ejecting. Check the library the next time it opens.
    static var checkLibrary: Bool { get { d.bool(forKey: "CheckLibrary") } set { d.set(newValue, forKey: "CheckLibrary") } }
    static func register() {
        d.register(defaults: ["RefreshMinutes": 30, "AutoReadOld": true, "ReaderFontSize": 16, "ReaderSerif": true, "SidebarWidth": 270.0])
    }

    /// Zero selects manual refresh only.
    static var refreshMinutes: Int { get { d.integer(forKey: "RefreshMinutes") } set { d.set(newValue, forKey: "RefreshMinutes") } }
    static var autoReadOld: Bool { get { d.bool(forKey: "AutoReadOld") } set { d.set(newValue, forKey: "AutoReadOld") } }
    static var fontSize: Int { get { d.integer(forKey: "ReaderFontSize") } set { d.set(min(max(newValue, 13), 24), forKey: "ReaderFontSize") } }
    static var serif: Bool { get { d.bool(forKey: "ReaderSerif") } set { d.set(newValue, forKey: "ReaderSerif") } }
    static var sidebarWidth: Double { get { d.double(forKey: "SidebarWidth") } set { d.set(newValue, forKey: "SidebarWidth") } }
    static var sidebarHidden: Bool { get { d.bool(forKey: "SidebarHidden") } set { d.set(newValue, forKey: "SidebarHidden") } }
    static var lastScope: String? { get { d.string(forKey: "LastScope") } set { d.set(newValue, forKey: "LastScope") } }

    static var interval: Timestamp { Timestamp(max(refreshMinutes, 15) * 60) }
}
