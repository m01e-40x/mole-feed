#!/bin/bash
# 用 100 个源、5 万篇文章的临时资料库测量体积、启动时间、内存和空闲 CPU。约 1 分钟。
# 测试副本使用单独的 Bundle ID 和临时目录，不接触正式数据，结束后全部清除。
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/common.sh
[ -d build/MoleFeed.app ] || Scripts/build.sh
stage="$(cd "$(mktemp -d)" && pwd -P)"
id="io.molefeed.app.measure" pid=""
cleanup() { [ -z "$pid" ] || { kill "$pid"; wait "$pid"; } 2>/dev/null || true; defaults delete "$id" >/dev/null 2>&1 || true; rm -rf "$stage"; }
trap cleanup EXIT

app="$stage/MoleFeedMeasure.app" library="$stage/MoleFeed Library"
cp -R build/MoleFeed.app "$app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $id" -c "Delete :CFBundleURLTypes" -c "Delete :CFBundleDocumentTypes" "$app/Contents/Info.plist"
codesign --force --sign - "$app" 2>/dev/null

xcrun swiftc "${flags[@]}" -Onone -j8 -module-name MoleFeedCLI Sources/Core/*.swift Sources/CLI/main.swift -o "$stage/cli"
"$stage/cli" "$library" stats >/dev/null
sqlite3 "$library/Database/molefeed.sqlite" <<SQL
BEGIN;
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<100)
INSERT INTO feed(url,title,position,added_at,next_fetch_at,last_success_at) SELECT 'https://h'||i||'.invalid/feed','Feed '||i,i,unixepoch(),unixepoch()+864000,unixepoch() FROM n;
WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<50000)
INSERT INTO article(feed_id,identity_key,title,summary,fetched_at,last_seen,sort_date,is_read)
SELECT 1+(i*7919)%100,'g:'||i,'安全漏洞分析 article '||i,'摘要文字 summary text '||i,unixepoch(),unixepoch(),unixepoch()-i*50,i%5<>0 FROM n;
INSERT INTO article_content SELECT id,'<p>'||hex(randomblob(1500))||'</p>' FROM article;
COMMIT;
SQL
defaults write "$id" LibraryLocation -data "$(printf '{"path":"%s"}' "$library" | xxd -p | tr -d '\n')"

echo "应用体积      $(du -sk "$app" | awk '{printf "%.1f MB", $1/1024}')"
for run in 1 2 3; do
    MOLEFEED_TIMING=1 "$app/Contents/MacOS/MoleFeed" 2>"$stage/log" & pid=$!
    for _ in $(seq 100); do grep -q "first list" "$stage/log" && break; sleep 0.1; done
    echo "第 $run 次启动到显示列表  $(sed -n 's/first list: //p' "$stage/log")"
    [ $run = 3 ] || { kill "$pid"; wait "$pid" 2>/dev/null || true; }
done
sleep 6
echo "主进程内存    $(footprint -p "$pid" 2>/dev/null | sed -n 's/.*Footprint: \([0-9.]* [KMG]B\).*/\1/p' | head -1)"
sleep 20   # 等启动后的图标查找等一次性工作结束
seconds() { ps -o cputime= -p "$pid" | awk -F: '{print $(NF-1)*60+$NF}'; }
before=$(seconds); sleep 20; after=$(seconds)
echo "空闲 CPU      $(echo "$before $after" | awk '{printf "%.2f%%", ($2-$1)/20*100}')"
