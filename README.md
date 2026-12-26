# MoleFeed

MoleFeed is a personal RSS reader for macOS with an interface inspired by Feedly’s web app. It fetches feeds directly from your Mac and stores your data locally. You don’t need an account, and there’s no limit on subscriptions.

- **Requirements** — A Mac with Apple silicon running macOS 14.4 or later.
- **Dependencies** — MoleFeed uses Swift, AppKit, and the versions of SQLite, libxml2, and WebKit included with macOS. It has no third-party dependencies.

## Build and test

You only need the Xcode Command Line Tools. The full Xcode app is optional.

```bash
Scripts/build.sh          # Build the app at build/MoleFeed.app
Scripts/build.sh --install  # Build, install to /Applications, and remove build products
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

## Finding feeds

In **Follow Sources**, paste a website address or a direct RSS, Atom, or JSON Feed URL and click **Find**. For a blog or topic, start with that section’s URL.

MoleFeed checks the page and its HTTP headers for feed links, including RSS buttons that point to other domains. If none work, it tries common feed paths in the current directory and then at the site root. It verifies each result before showing it. Check the title and recent articles before following a feed, since a site-wide feed may cover more than the topic you entered.

If those checks fail, MoleFeed can search [Feedly’s public feed directory](https://developers-internal.feedly.com/v3/search/). This fallback is on by default. Uncheck **If needed, search Feedly using only the site’s hostname** before clicking **Find** to disable it. MoleFeed remembers your choice.

The search query contains only the hostname after redirects. The path, query parameters, and fragment stay out of the search request. MoleFeed skips IP addresses, single-label hosts, common local suffixes, credentials, and nonstandard ports. It checks the website address in the listing and in the downloaded feed against the page’s hostname and path. Matching results show **Found via Feedly**. Regular refreshes go directly to the feed.

If the directory has no matching entry or is unavailable, paste the direct feed URL.

## WeChat Official Accounts

MoleFeed can follow WeChat Official Accounts as feeds. In **Follow Sources**, paste a public WeChat article link or an account ID such as `MP_WXS_3906419952`, click **Find**, then **Follow**.

- A long article link containing `__biz` identifies the publisher directly. For a short `/s/…` link, MoleFeed first checks your active WeChat subscriptions; if there is no local match, it reads the public article page. If WeChat requests verification, try a long link or an account ID.
- Click **Sign in to WeRead** and sign in on Tencent’s page in the window that opens. WebKit keeps the session; MoleFeed does not store your password or send account queries to any third party. Never paste a cookie, token, or password into the address field.
- Each default check reads the newest post from WeRead and, when the account links one, up to 20 recent articles from a public WeChat collection (合集). Use **Check Collection** for an existing subscription found by link, or **Sync Collection** to add older collection posts to an existing feed and remember it for future refreshes.
- Accounts without a public collection only have the newest post by default. Check **WeRead history** before **Find** to read the account’s article list from WeRead instead; accounts with a public collection still get up to 20 recent collection articles without it. WeRead may ask you to complete a verification in the WeRead window; finish it there and click **Try Again**. For an existing latest-only subscription, the result offers **Use WeRead History** to switch that feed in place.
- The title and **Visit Website** open the original WeChat URL in the default browser. Previews contain up to 280 characters of summary and may include a cover from `mmbiz.qpic.cn`. If a short link and a collection entry share a title, MoleFeed may fetch the public page to compare message IDs. It does not save the article body.
- WeChat subscriptions use an internal `wechat://weread.qq.com/latest/MP_WXS_…` identifier (history subscriptions omit `latest/`). These identifiers survive OPML round trips in MoleFeed but will not refresh in other readers. The linked collection is stored in the local library and must be linked again after importing into a new library.

Limits:

- MoleFeed uses WeRead’s internal web interface, whose availability and response format can change. When a signed-in session is unavailable, the feed shows an error until you sign in again.
- **WeRead history** uses WeRead’s article-list interface, which may require verification again from time to time (error −2041). When that happens, MoleFeed opens the WeRead window on the account’s reader page; complete the check there and try again. Newer WeRead article IDs have no public link, so the first import reads each article’s page header to find its link; importing 20 posts can take about a minute. Subsequent refreshes and lookups reuse the stored links. Authentication errors, verification requests and rate limits stop the current fetch, and an incomplete fetch fails without committing partial results.
- A collection may cover only one topic. Without a collection, or when a collection does not include every item from a push, only the newest post is available. Posts published between checks can be missed. WeRead may omit publication dates and summaries; **First seen** in the reader refers to the time MoleFeed first discovered a post.
- Some WeRead records supply only a short-link identifier, so different URL forms for one article may produce duplicate rows.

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
- MoleFeed deletes read articles after 180 days (about six months) unless you save them to **Read later**. Saved articles are kept indefinitely.

## Known limitations

- MoleFeed can’t fetch updates while your Mac is asleep or shut down, or after you quit the app. You may miss articles from frequently updated feeds.
- If a feed provides only summaries, open the original web page to read the full article.
- English search matches the beginnings of words. For example, `ware` won’t match `malware`.
- The app uses ad hoc code signing. After a rebuild, macOS may ask again for permission to access external drives.

## Project structure

| Directory | Contents |
|---|---|
| `Sources/Core` | Database access, feed fetching and parsing, HTML sanitization, image handling, and library storage. Independent of the UI. |
| `Sources/WeChat` | WeChat Official Account subscriptions, WeRead web session, and public collections |
| `Sources/App` | The macOS user interface |
| `Sources/CLI` | Command-line tools for importing feeds, refreshing subscriptions, and measuring performance |
| `Tests` | Test suites and sample data |
