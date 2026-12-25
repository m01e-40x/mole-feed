# MoleFeed

只供个人使用的 macOS RSS 阅读器。本机直接抓取订阅源，数据保存在本地，不需要账号，订阅数量不设上限。界面参照 Feedly 网页端。

- 系统要求：Apple 芯片，macOS 14.4 或更高版本。
- 使用 Swift、AppKit 和系统自带的 SQLite、libxml2、WebKit，没有第三方依赖。

## 构建

只需要 Xcode 命令行工具，不需要安装 Xcode。

```bash
Scripts/build.sh          # 生成 build/MoleFeed.app
Scripts/test.sh           # 离线检查，约 10 秒
Scripts/test.sh --bench   # 另外用 20 万篇文章测量查询耗时
Scripts/measure.sh        # 测量体积、启动时间、内存和空闲 CPU，约 1 分钟
```

把 `build/MoleFeed.app` 拖到“应用程序”文件夹即可使用。

## 开始使用

1. 在 Feedly 中打开 Organize Sources，导出 OPML 文件。
2. 在 MoleFeed 中选择 File → Import OPML…，或直接把文件拖进窗口。

OPML 只包含订阅源和文件夹，不包含已读状态、Read later 和历史文章。首次抓取时，7 天内的文章为未读，更早的为已读。

关闭窗口后应用继续在后台刷新，Dock 图标显示未读数；按 Cmd+Q 才会退出。

## 数据保存位置

默认位置是 `~/Library/Application Support/io.molefeed.app/MoleFeed Library/`，其中 `Database` 是订阅、文章和已读状态，`Cache` 是图片和图标。

在 Settings → Storage 中可以改到其他目录，包括外置硬盘：

- 先复制并核对，成功后才切换；中途失败则继续使用原位置。旧数据默认保留。
- 目标已有 MoleFeed 的数据时，只能选择改用它或取消，不会覆盖或合并。
- 硬盘未连接时，应用会提示并等待，接上后自动继续，不会另建空的资料库。
- 不支持网络磁盘，也不支持多台电脑同时使用同一份数据。

备份时，请退出应用后复制整个 `MoleFeed Library` 文件夹。

## 查找

| 目的 | 方法 |
|---|---|
| 在侧栏中筛选订阅源 | Option+Cmd+F，支持名称、域名、文件夹、拼音全拼和首字母 |
| 直接跳到某个源或文件夹 | Cmd+K |
| 搜索文章 | `/` 或 Cmd+F；加引号可搜索完整短语 |

其他快捷键在应用中按 `?` 查看。

## 保留规则

- 超过 30 天的未读文章自动标为已读，可在设置中关闭。
- 已读且未存入 Read later 的文章在 90 天后删除。Read later 中的文章一直保留。

## 已知限制

- Mac 睡眠、关机或退出应用期间不会抓取，更新频繁的源可能漏掉文章。
- 源只提供摘要时，应用也只显示摘要，需要打开原网页阅读全文。
- 英文搜索只匹配单词开头，例如搜 `ware` 找不到 `malware`。
- 应用使用临时签名。重新构建后，系统可能再次询问外置硬盘的访问权限。

## 目录

| 目录 | 内容 |
|---|---|
| `Sources/Core` | 数据库、抓取、解析、清洗、图片、保存位置；不依赖界面 |
| `Sources/App` | 界面 |
| `Sources/CLI` | 命令行工具，用于导入、刷新和测量 |
| `Tests` | 检查程序和样本 |
