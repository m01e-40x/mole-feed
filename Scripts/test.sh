#!/bin/bash
# 用法：test.sh [--bench]   离线运行全部检查；--bench 另外用 20 万篇文章测量查询耗时。
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/common.sh
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

groups=(parser store network)
optimize=(-Onone)
if [ "${1:-}" = "--bench" ]; then groups+=(bench); optimize=(-O -wmo -num-threads 8); fi
xcrun swiftc "${flags[@]}" "${optimize[@]}" -j8 -module-name MoleFeedChecks Sources/Core/*.swift Tests/*.swift -o "$stage/checks"

# 各组互不依赖，同时运行；输出按组显示。
pids=()
for g in "${groups[@]}"; do "$stage/checks" "$g" >"$stage/$g.log" 2>&1 & pids+=($!); done
status=0
for i in "${!groups[@]}"; do
    wait "${pids[$i]}" || status=1
    echo "== ${groups[$i]}"; cat "$stage/${groups[$i]}.log"
done
exit $status
