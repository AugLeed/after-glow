#!/usr/bin/env bash
# 隐私红线静态审计：源码里绝不允许出现任何取字符 / 联网 / 上传路径。
# 退出码非 0 视为审计失败，禁止打包。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Sources"

FORBIDDEN=(
  "CGEventKeyboardGetUnicodeString"
  "kAXValueCFStringAttribute"
  "kAXSelectedTextAttribute"
  "kAXValueAttribute"
  "toString()"
  "URLSession"
  "NSURLSession"
  "URLRequest"
  "socket("
  "CFSocket"
  "multipart/form-data"
  "uploadTask"
  "dataTask"
)

status=0
for pattern in "${FORBIDDEN[@]}"; do
  # 只审计真实代码行；跳过 /// 与 // 注释（注释里会说明禁用项是什么）
  if grep -R -F --include='*.swift' -n "$pattern" "$SRC" 2>/dev/null \
      | grep -v -E ':[0-9]+:[[:space:]]*(///|//)' >/tmp/afterglow_audit_hit; then
    echo "❌ 隐私审计失败：命中禁用 API [$pattern]"
    cat /tmp/afterglow_audit_hit
    status=1
  fi
done

if [ "$status" -eq 0 ]; then
  echo "✅ 隐私审计通过：无取字符、无联网、无上传代码路径"
fi
exit "$status"
