#!/bin/sh
# 输出一个可供 codesign 使用的签名身份名称。
#
# 优先级：Developer ID Application > Apple Development > "-"（ad-hoc）。
#
# 为什么优先真证书：ad-hoc 签名每次编译出来的 cdhash 都不一样，macOS 的 TCC
# 只能靠 cdhash 认这个应用，于是重新编译后就出现「系统设置里开关是开的，
# 但应用仍然说没有权限」。固定的签名身份带 Team ID，TCC 按
# bundle id + Team ID 认人，重新编译不会让已授予的权限失效。
set -eu

identities=$(security find-identity -v -p codesigning 2>/dev/null || true)

# 从 `  1) ABCD... "Apple Development: 某人 (TEAMID)"` 这样的行里取出引号内的名称
pick() {
    printf '%s\n' "$identities" | grep -m1 "\"$1" | sed -E 's/^[^"]*"(.+)"[[:space:]]*$/\1/'
}

identity=$(pick 'Developer ID Application')
[ -n "$identity" ] || identity=$(pick 'Apple Development')
[ -n "$identity" ] || identity='-'

printf '%s' "$identity"
