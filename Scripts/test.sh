#!/bin/bash
# Usage: test.sh [--bench]. Run all checks offline. Add --bench to time queries over 200,000 articles.
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/common.sh
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

groups=(parser store network wechat)
optimize=(-Onone)
if [ "${1:-}" = "--bench" ]; then groups+=(bench); optimize=(-O -wmo -num-threads 8); fi
xcrun swiftc "${flags[@]}" "${optimize[@]}" -j8 -D CHECKS -module-name MoleFeedChecks \
    Sources/Core/*.swift Sources/WeChat/*.swift Sources/App/{ReaderTemplate,Settings,Theme}.swift Tests/*.swift -o "$stage/checks"

# Run independent groups in parallel and print results by group.
pids=()
for g in "${groups[@]}"; do "$stage/checks" "$g" >"$stage/$g.log" 2>&1 & pids+=($!); done
status=0
for i in "${!groups[@]}"; do
    wait "${pids[$i]}" || status=1
    echo "== ${groups[$i]}"; cat "$stage/${groups[$i]}.log"
done
exit $status
