# MoleFeed

MoleFeed is a personal RSS reader for macOS with an interface inspired by Feedly’s web app. It fetches feeds directly from your Mac and stores your data locally. You don’t need an account, and there’s no limit on subscriptions.

- **Requirements** — A Mac with Apple silicon running macOS 14.4 or later.
- **Dependencies** — MoleFeed uses Swift, AppKit, and the versions of SQLite, libxml2, and WebKit included with macOS. It has no third-party dependencies.

## Build and test

You only need the Xcode Command Line Tools. The full Xcode app is optional.

```bash
Scripts/build.sh          # Build the app at build/MoleFeed.app
Scripts/test.sh           # Run offline checks (about 10 seconds)
Scripts/test.sh --bench   # Also benchmark queries against 200,000 articles
Scripts/measure.sh        # Measure app size, launch time, memory, and idle CPU usage (about 1 minute)
```

Drag `build/MoleFeed.app` into your Applications folder to install it.

## Getting started

1. In Feedly, open **Organize Sources** and export your subscriptions as an OPML file.
2. In MoleFeed, choose **File → Import OPML…** or drag the file into the window.

OPML transfers feeds and folders only. It leaves out read status, articles saved to **Read later**, and article history. On the first fetch, MoleFeed marks articles from the past seven days as unread and older articles as read.

MoleFeed keeps refreshing feeds in the background after you close the window. The Dock icon shows the unread count. Press **Cmd+Q** to quit.

## Library storage and backups

By default, MoleFeed stores your library in `~/Library/Application Support/io.molefeed.app/MoleFeed Library/`. The `Database` folder holds subscriptions, articles, and read status. The `Cache` folder holds images and icons.

To move the library to another folder or an external drive, open **Settings → Storage**.

- MoleFeed copies and verifies the library before switching locations. If the move fails, it keeps using the original library. By default, it keeps the original copy even after a successful move.
- If the destination already contains a MoleFeed library, you can switch to it or cancel. MoleFeed never overwrites or merges libraries.
- If the drive is disconnected, MoleFeed prompts you and waits. It resumes automatically when you reconnect the drive, without creating an empty library elsewhere.
- Network drives and simultaneous access to the same library from multiple computers are unsupported.

To back up your library, quit MoleFeed and copy the entire `MoleFeed Library` folder.

## Search and navigation

| Action | Shortcut | Details |
|---|---|---|
| Filter feeds in the sidebar | Option+Cmd+F | Match feed names, domains, folders, full pinyin, or pinyin initials. |
| Jump to a feed or folder | Cmd+K | Type a name to find a destination. |
| Search articles | `/` or Cmd+F | Put a phrase in double quotes to search for an exact match. |

Press `?` in the app to see more shortcuts.

## Article retention

- MoleFeed automatically marks unread articles older than 30 days as read. You can turn this off in Settings.
- MoleFeed deletes read articles after 90 days unless you save them to **Read later**. Saved articles are kept indefinitely.

## Known limitations

- MoleFeed can’t fetch updates while your Mac is asleep or shut down, or after you quit the app. You may miss articles from frequently updated feeds.
- If a feed provides only summaries, open the original web page to read the full article.
- English search matches the beginnings of words. For example, `ware` won’t match `malware`.
- The app uses ad hoc code signing. After a rebuild, macOS may ask again for permission to access external drives.

## Project structure

| Directory | Contents |
|---|---|
| `Sources/Core` | Database access, feed fetching and parsing, HTML sanitization, image handling, and library storage. Independent of the UI. |
| `Sources/App` | The macOS user interface |
| `Sources/CLI` | Command-line tools for importing feeds, refreshing subscriptions, and measuring performance |
| `Tests` | Test suites and sample data |
