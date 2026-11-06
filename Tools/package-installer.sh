#!/bin/bash
# 打包 Yesir 的 macOS 图形安装器。
#
# 完整链路：编译 → 打包 dist/Yesir.app → 生成「安装 Yesir.app」→ 打成 dmg
#          →（可选）提交公证并装订票据。
#
# 常用：
#   Tools/package-installer.sh                      # 一路做到 dmg
#   Tools/package-installer.sh app                  # 只打包 dist/Yesir.app
#   Tools/package-installer.sh installer            # 只做到安装器
#   Tools/package-installer.sh --version 1.1.0      # 覆盖版本号
#   Tools/package-installer.sh --notarize yesir     # 打包并公证（要发给别人时用）
#
# Makefile 的 icon / bundle / installer / dmg 四个目标都转到这里执行，
# 打包逻辑只有这一份，两边不会漂移。

set -euo pipefail

# ---------------------------------------------------------------- 项目常量

APP="Yesir"
BUNDLE_ID="com.yesir.statusbar"
INSTALLER_PRODUCT="YesirInstaller"
INSTALLER_BASENAME="安装 Yesir"          # 产物名带空格和中文，所有引用必须加引号
INSTALLER_ID="$BUNDLE_ID.installer"
CONFIG="release"

# 部署目标。改这里要同步改 Package.swift 的 platforms 和 Info.plist 的
# LSMinimumSystemVersion，三处必须一致。
MIN_MACOS="14.0"

# 公开的发布仓库。源码仓库是私有的，而私有仓库的 Release 资产必须带 token 才能
# 下载，token 不能塞进客户端 —— 所以产物单独发到这个公开仓库，源码照旧不公开。
# 换仓库：RELEASE_REPO=别的/仓库 sh Tools/package-installer.sh publish
RELEASE_REPO="${RELEASE_REPO:-lemotd/Yesir-releases}"

# 脚本可以从任意目录调用，路径一律相对仓库根目录
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DIST="${DIST:-dist}"
APP_BUNDLE="$DIST/$APP.app"
INSTALLER_APP="$DIST/$INSTALLER_BASENAME.app"
ICNS="$DIST/AppIcon.icns"
APP_ENTITLEMENTS="Resources/Yesir.entitlements"
INSTALLER_ENTITLEMENTS="Resources/Installer.entitlements"

# ---------------------------------------------------------------- 输出

if [ -t 1 ]; then
    B=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'
    YELLOW=$'\033[33m'; GREEN=$'\033[32m'; R=$'\033[0m'
else
    B=''; DIM=''; RED=''; YELLOW=''; GREEN=''; R=''
fi

step() { printf '%s==>%s %s\n' "$B" "$R" "$*"; }
info() { printf '    %s%s%s\n' "$DIM" "$*" "$R"; }
ok()   { printf '    %s✓%s %s\n' "$GREEN" "$R" "$*"; }
warn() { printf '%s警告%s %s\n' "$YELLOW" "$R" "$*" >&2; }
die()  { printf '%s错误%s %s\n' "$RED" "$R" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
用法：Tools/package-installer.sh [阶段] [选项]

阶段（不写默认 dmg，也就是走完整条链路）：
  icon         只生成 dist/AppIcon.icns
  app          编译主程序，打包 dist/Yesir.app 和自升级用的 dist/Yesir-<版本>.zip
  installer    再生成图形安装器「安装 Yesir.app」
  dmg          再打成 dist/Yesir-<版本>.dmg（默认）
  publish      不重新编译，把 dist/ 里现成的 zip 和 dmg 发到 GitHub Release

选项：
  -i, --identity <身份>   代码签名身份，默认由 Tools/detect-signing-identity.sh 自动挑
      --adhoc             强制用 ad-hoc 签名（"-"），只适合本机临时验证
  -v, --version <版本>    覆盖 CFBundleShortVersionString，默认读 Resources/Info.plist
  -b, --build <构建号>    覆盖 CFBundleVersion
      --hardened          启用强化运行时（Hardened Runtime）+ 安全时间戳
  -n, --notarize <配置>   打完包提交公证并装订票据，参数是钥匙串里的 notarytool
                          配置名；自动启用 --hardened，要求 Developer ID 证书
      --setup-notary [名] 交互式把公证凭据存进钥匙串，只需做一次（默认名 yesir）
  -c, --clean             开工前先删掉 .build 和 dist
      --icon              强制重建图标（默认图标比脚本新就跳过）
      --no-verify         跳过打包后的签名校验
  -h, --help              显示本帮助

正式分发的完整流程：
  sh Tools/package-installer.sh --setup-notary       # 第一次，存凭据
  sh Tools/package-installer.sh dmg --notarize yesir # 每次发版，打包并公证
  sh Tools/package-installer.sh publish              # 再发到 GitHub Release
EOF
}

# ---------------------------------------------------------------- 参数

STAGE="dmg"
IDENTITY="${SIGN_IDENTITY:-}"
VERSION=""
BUILD=""
CLEAN=0
HARDENED=0
NOTARY_PROFILE=""
SETUP_NOTARY=0
SETUP_PROFILE="yesir"
VERIFY=1
FORCE_ICON=0

need_value() {
    [ -n "${2:-}" ] || die "$1 需要一个参数值"
}

while [ $# -gt 0 ]; do
    case "$1" in
        icon|app|installer|dmg|all|publish) STAGE="$1" ;;
        -i|--identity)  need_value "$1" "${2:-}"; IDENTITY="$2"; shift ;;
        --adhoc)        IDENTITY="-" ;;
        -v|--version)   need_value "$1" "${2:-}"; VERSION="$2"; shift ;;
        -b|--build)     need_value "$1" "${2:-}"; BUILD="$2"; shift ;;
        --hardened)     HARDENED=1 ;;
        -n|--notarize)  need_value "$1" "${2:-}"; NOTARY_PROFILE="$2"; HARDENED=1; shift ;;
        --setup-notary)
            SETUP_NOTARY=1
            # 配置名可省略，省略时用默认名
            case "${2:-}" in
                ""|-*) ;;
                *) SETUP_PROFILE="$2"; shift ;;
            esac
            ;;
        -c|--clean)     CLEAN=1 ;;
        --icon)         FORCE_ICON=1 ;;
        --no-verify)    VERIFY=0 ;;
        -h|--help)      usage; exit 0 ;;
        *)              die "未知参数：${1}（-h 看用法）" ;;
    esac
    shift
done

if [ "$STAGE" = "all" ]; then
    STAGE="dmg"
fi

# 公证只能在 dmg 上做，阶段不够就没有可提交的产物
if [ -n "$NOTARY_PROFILE" ] && [ "$STAGE" != "dmg" ]; then
    die "--notarize 需要走到 dmg 阶段，去掉阶段参数或显式写 dmg"
fi

stage_level() {
    case "$1" in
        icon) printf '0' ;; app) printf '1' ;;
        installer) printf '2' ;; dmg) printf '3' ;;
        # publish 不编译，只上传现成产物，不参与「做到第几步」的比较
        publish) printf '3' ;;
    esac
}
TARGET="$(stage_level "$STAGE")"

# ---------------------------------------------------------------- 环境检查

for tool in swift codesign iconutil hdiutil plutil ditto shasum; do
    command -v "$tool" >/dev/null 2>&1 || die "缺少命令：${tool}（先装好 Xcode 命令行工具）"
done
[ -x /usr/libexec/PlistBuddy ] || die "缺少 /usr/libexec/PlistBuddy"
[ -f Package.swift ] || die "在 $ROOT 里没找到 Package.swift"

plist_get() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

[ -n "$VERSION" ] || VERSION="$(plist_get Resources/Info.plist CFBundleShortVersionString)"
[ -n "$VERSION" ] || die "读不到版本号，用 --version 显式指定"
[ -n "$BUILD" ] || BUILD="$(plist_get Resources/Info.plist CFBundleVersion)"
[ -n "$BUILD" ] || BUILD="1"

DMG="$DIST/$APP-$VERSION.dmg"
# 自升级的载荷：Yesir.app 本体压成 zip。应用内更新下的是它，不是 dmg ——
# dmg 里套着图形安装器，要挂载、要用户点，没法静默替换。
UPDATE_ZIP="$DIST/$APP-$VERSION.zip"

if [ -z "$IDENTITY" ]; then
    IDENTITY="$(sh Tools/detect-signing-identity.sh)"
fi

# 公证的前提：Developer ID 证书 + 强化运行时 + 安全时间戳，缺一样都会被拒。
if [ -n "$NOTARY_PROFILE" ]; then
    xcrun --find notarytool >/dev/null 2>&1 || die "找不到 notarytool，需要完整的 Xcode"
    case "$IDENTITY" in
        "Developer ID Application"*) ;;
        *) die "公证要求用 Developer ID Application 证书，当前签名身份是：$IDENTITY" ;;
    esac
fi

if [ "$IDENTITY" = "-" ]; then
    warn "正在用 ad-hoc 签名。每次编译的 cdhash 都会变，TCC 会把它当成另一个应用，"
    warn "已授予的辅助功能／屏幕录制权限会失效，不要拿这个产物分发。"
fi

# ---------------------------------------------------------------- 公证凭据

# 从签名身份里抠出 Team ID：
#   "Developer ID Application: 某公司 (FC3AYUKWVF)" → FC3AYUKWVF
team_id_from_identity() {
    printf '%s' "$IDENTITY" | sed -n 's/.*(\([A-Z0-9]\{6,\}\))$/\1/p'
}

# 交互式存凭据。密码全程由 notarytool 自己安全提示，脚本不接触、不落盘。
do_setup_notary() {
    step "存储公证凭据（配置名：${SETUP_PROFILE}）"
    xcrun --find notarytool >/dev/null 2>&1 || die "找不到 notarytool，需要完整的 Xcode"

    local team
    team="$(team_id_from_identity)"
    if [ -n "$team" ]; then
        info "Team ID 取自当前签名身份：$team"
    else
        printf '    Team ID（10 位，开发者网站上能查到）：'
        read -r team
        [ -n "$team" ] || die "Team ID 不能为空"
    fi

    printf '    Apple ID（开发者账号邮箱）：'
    local apple_id
    read -r apple_id
    [ -n "$apple_id" ] || die "Apple ID 不能为空"

    info "接下来 notarytool 会提示输入 App 专用密码（输入时不显示）。"
    info "没有的话去 appleid.apple.com → 登录与安全 → App 专用密码 生成一个。"

    # 不传 --password：让 notarytool 自己弹安全提示，凭据直接进钥匙串
    xcrun notarytool store-credentials "$SETUP_PROFILE" \
        --apple-id "$apple_id" --team-id "$team"

    ok "凭据已存入钥匙串，以后发版直接用：--notarize $SETUP_PROFILE"
}

if [ "$SETUP_NOTARY" -eq 1 ]; then
    do_setup_notary
    exit 0
fi

# ---------------------------------------------------------------- 通用动作

TMPDIRS=()
cleanup() {
    for d in ${TMPDIRS+"${TMPDIRS[@]}"}; do rm -rf "$d"; done
}
trap cleanup EXIT

# 结果放在 MKTEMP_RESULT 里而不是 stdout：命令替换会开子 shell，
# 那样登记的临时目录退出时清不掉。
MKTEMP_RESULT=""
mktempdir() {
    MKTEMP_RESULT="$(mktemp -d)"
    TMPDIRS+=("$MKTEMP_RESULT")
}

# 签名。--force 允许覆盖已有签名；--identifier 固定 bundle id，
# 免得 codesign 从可执行文件名瞎猜。
sign_bundle() {
    local target="$1" identifier="$2" entitlements="${3:-}"
    local args=(--force --sign "$IDENTITY" --identifier "$identifier")
    if [ "$HARDENED" -eq 1 ]; then
        args+=(--options runtime)
        if [ "$IDENTITY" != "-" ]; then
            args+=(--timestamp)
        fi
        if [ -n "$entitlements" ]; then
            args+=(--entitlements "$entitlements")
        fi
    fi
    codesign "${args[@]}" "$target"
}

stamp_version() {
    plutil -replace CFBundleShortVersionString -string "$VERSION" "$1"
    plutil -replace CFBundleVersion -string "$BUILD" "$1"
}

# ---------------------------------------------------------------- 编译

sdk_version() { xcrun --sdk macosx --show-sdk-version; }

# 编译一个产物，并把「链接时用的 SDK 版本」如实写进二进制。
#
# SwiftPM 默认把 Package.swift 里的部署目标（macOS 14）同时填进
# LC_BUILD_VERSION 的 sdk 字段，于是二进制对系统宣称"我是拿 14.0 的 SDK 编的"。
# 而 macOS 26 之后，系统正是按这个字段决定给不给新设计（Liquid Glass）：
# 写着 14.0 就一路按旧版 Aqua 渲染，而编译链路一个字都不会提醒你。
#
# 这里只纠正 sdk 字段，部署目标仍然是 MIN_MACOS —— 新外观只在 26 以上的系统
# 出现，macOS 14 / 15 上该怎么画还是怎么画，装得上也跑得动。
build_product() {
    local product="$1"
    swift build -c "$CONFIG" --product "$product" \
        -Xlinker -platform_version \
        -Xlinker macos \
        -Xlinker "$MIN_MACOS" \
        -Xlinker "$(sdk_version)"
}

# 上面那件事做错了不会有编译错误，只会让界面悄悄退回旧样式 —— 只能打包时校验。
assert_sdk_stamp() {
    local bin="$1" want stamped
    want="$(sdk_version)"
    stamped="$(otool -l "$bin" | awk '/LC_BUILD_VERSION/ { f = 1 } f && $1 == "sdk" { print $2; exit }')"
    [ "$stamped" = "$want" ] \
        || die "二进制记录的 SDK 是 ${stamped:-空}，应为 $want —— 新版系统的界面样式不会生效"
    ok "SDK $stamped · 部署目标 macOS $MIN_MACOS"
}

# ---------------------------------------------------------------- 各阶段

do_clean() {
    step "清理旧产物"
    rm -rf .build "$DIST"
    ok "已删除 .build 和 $DIST"
}

do_icon() {
    if [ "$FORCE_ICON" -eq 0 ] && [ -f "$ICNS" ] && [ "$ICNS" -nt Tools/make-icon.swift ]; then
        info "图标已是最新，跳过（--icon 强制重建）"
        return
    fi
    step "生成图标"
    mkdir -p "$DIST"
    local iconset="$DIST/AppIcon.iconset"
    rm -rf "$iconset"
    swift Tools/make-icon.swift "$iconset" >/dev/null
    iconutil -c icns "$iconset" -o "$ICNS"
    rm -rf "$iconset"
    ok "$ICNS"
}

do_app() {
    step "编译 ${APP}（${CONFIG}）"
    build_product "$APP"
    local bin_dir bin
    bin_dir="$(swift build -c "$CONFIG" --show-bin-path)"
    bin="$bin_dir/$APP"
    [ -f "$bin" ] || die "没找到可执行文件：$bin"
    assert_sdk_stamp "$bin"

    do_icon

    step "打包 $APP_BUNDLE"
    rm -rf "$APP_BUNDLE"
    mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
    cp "$bin" "$APP_BUNDLE/Contents/MacOS/$APP"
    cp Resources/Info.plist "$APP_BUNDLE/Contents/Info.plist"
    cp "$ICNS" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
    # 设置「关于」页推广位用的其他产品图标
    cp Resources/FlixLogo.png "$APP_BUNDLE/Contents/Resources/FlixLogo.png"
    stamp_version "$APP_BUNDLE/Contents/Info.plist"

    # 自升级在目标目录不可写时会用 NSAppleScript 提权替换，强化运行时下那条路
    # 需要 com.apple.security.automation.apple-events 权限，否则被 TCC 直接拒掉。
    # 和安装器同理，非强化运行时用不着，所以只在 --hardened / --notarize 时带上。
    local ent=""
    if [ "$HARDENED" -eq 1 ] && [ -f "$APP_ENTITLEMENTS" ]; then
        ent="$APP_ENTITLEMENTS"
    fi
    sign_bundle "$APP_BUNDLE" "$BUNDLE_ID" "$ent"
    ok "${APP_BUNDLE}（${VERSION}，构建号 ${BUILD}）"
}

# 自升级的载荷。必须在主程序公证、装订票据之后再压，压出来的 zip 才自带票据，
# 用户升级后首次启动不用联网校验。
do_update_zip() {
    step "打自升级载荷 $UPDATE_ZIP"
    rm -f "$UPDATE_ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$UPDATE_ZIP"
    ok "$UPDATE_ZIP"
}

# 图形安装器：一个独立的 app，把 Yesir.app 压成 Payload.zip 内嵌在自己的
# Resources 里，运行时解开装到 /Applications 再自动启动。
#
# 为什么内嵌 zip 而不是直接放 Yesir.app：嵌套的 app bundle 会打乱外层的代码
# 签名结构（codesign 只认 Frameworks/ 之类的固定位置），而 zip 就是个普通资源。
# ditto 打包解包还能完整保留里面 Yesir.app 自己的签名，装出来的权限记录才不会失效。
#
# 顺序有讲究：先塞载荷，最后才签名，否则签名不覆盖 Payload.zip。
do_installer() {
    step "编译安装器 $INSTALLER_PRODUCT"
    build_product "$INSTALLER_PRODUCT"
    local bin_dir bin
    bin_dir="$(swift build -c "$CONFIG" --show-bin-path)"
    bin="$bin_dir/$INSTALLER_PRODUCT"
    [ -f "$bin" ] || die "没找到可执行文件：$bin"
    assert_sdk_stamp "$bin"

    step "打包 $INSTALLER_APP"
    rm -rf "$INSTALLER_APP"
    mkdir -p "$INSTALLER_APP/Contents/MacOS" "$INSTALLER_APP/Contents/Resources"
    cp "$bin" "$INSTALLER_APP/Contents/MacOS/$INSTALLER_PRODUCT"
    cp Resources/Installer-Info.plist "$INSTALLER_APP/Contents/Info.plist"
    cp "$ICNS" "$INSTALLER_APP/Contents/Resources/AppIcon.icns"
    stamp_version "$INSTALLER_APP/Contents/Info.plist"

    info "打载荷 Payload.zip"
    ditto -c -k --sequesterRsrc --keepParent \
        "$APP_BUNDLE" "$INSTALLER_APP/Contents/Resources/Payload.zip"

    # 安装器在权限不足时会用 NSAppleScript 跑「do shell script … with
    # administrator privileges」提权写 /Applications。强化运行时下这条路要有
    # com.apple.security.automation.apple-events 权限，否则被 TCC 直接拒掉，
    # 用户看到的就是安装失败。Info.plist 里的 NSAppleEventsUsageDescription
    # 只管弹窗上的说明文字，两者缺一不可。
    #
    # 注意 Resources/Installer.entitlements 里不能写 XML 注释：签名时用的
    # AMFI 解析器不认注释，会直接报 syntax error。
    #
    # 非强化运行时不需要这个文件，所以只在 --hardened / --notarize 时才带上。
    local ent=""
    if [ "$HARDENED" -eq 1 ] && [ -f "$INSTALLER_ENTITLEMENTS" ]; then
        ent="$INSTALLER_ENTITLEMENTS"
    fi
    sign_bundle "$INSTALLER_APP" "$INSTALLER_ID" "$ent"
    ok "$INSTALLER_APP"
}

do_dmg() {
    step "生成磁盘映像"
    rm -f "$DMG"
    local root="$DIST/dmg-root"
    rm -rf "$root"
    mkdir -p "$root"
    cp -R "$INSTALLER_APP" "$root/"
    hdiutil create -quiet -volname "$APP $VERSION" -srcfolder "$root" \
        -ov -format UDZO "$DMG"
    rm -rf "$root"

    # 分发用的 dmg 本身也要签名，Gatekeeper 才会认，也是公证的前提。
    if [ "$IDENTITY" != "-" ]; then
        local args=(--force --sign "$IDENTITY")
        if [ "$HARDENED" -eq 1 ]; then
            args+=(--timestamp)
        fi
        codesign "${args[@]}" "$DMG"
    fi
    ok "$DMG"
}

# ---------------------------------------------------------------- 校验

do_verify() {
    step "校验签名"
    codesign --verify --strict "$APP_BUNDLE"
    ok "$APP.app 签名有效"

    local outermost="$APP_BUNDLE"

    if [ "$TARGET" -ge 2 ]; then
        codesign --verify --strict "$INSTALLER_APP"
        ok "安装器签名有效"
        outermost="$INSTALLER_APP"

        # 关键一步：把载荷解开，确认打包／解包没有破坏里面 Yesir.app 的签名。
        # 装出来的 app 签名一坏，用户那边已经授权过的权限就会失效。
        mktempdir
        local probe="$MKTEMP_RESULT"
        ditto -x -k "$INSTALLER_APP/Contents/Resources/Payload.zip" "$probe"
        [ -d "$probe/$APP.app" ] || die "载荷里没有 $APP.app"
        codesign --verify --strict "$probe/$APP.app"
        ok "载荷里的 $APP.app 签名有效"
    fi

    if [ "$TARGET" -ge 3 ]; then
        if codesign --verify --strict "$DMG" 2>/dev/null; then
            ok "dmg 签名有效"
        else
            info "dmg 未签名（ad-hoc 身份下正常）"
        fi
    fi

    # 未公证的产物过不了 Gatekeeper 评估，这里只提示，不当失败。
    if spctl --assess --type exec "$outermost" >/dev/null 2>&1; then
        ok "Gatekeeper 评估通过"
    else
        info "Gatekeeper 评估未通过（没公证就是这样，本机自己运行不受影响）"
    fi
}

# ---------------------------------------------------------------- 公证

# 带 get-task-allow 的包一定过不了公证——那是调试用的权限。
# 在本地拦下来，省掉一次上传和几分钟等待。
assert_no_debug_entitlement() {
    local target="$1"
    if codesign -d --entitlements - --xml "$target" 2>/dev/null \
        | plutil -p - 2>/dev/null \
        | grep -q 'get-task-allow'; then
        die "$target 带着 get-task-allow 权限，公证一定被拒。检查是不是拿 debug 产物在打包。"
    fi
}

# 提交并等结果。
#
# 不能只看退出码：notarytool 在 status=Invalid 时也可能正常退出，
# 必须自己读 status。被拒时把 Apple 的详细原因拉下来打印，
# 否则只知道"失败了"，完全不知道该改什么。
submit_and_wait() {
    local payload="$1" label="$2"

    mktempdir
    local out="$MKTEMP_RESULT/notary.txt"

    info "提交 ${label}，Apple 那边通常要几分钟，别中断"
    local code=0
    xcrun notarytool submit "$payload" \
        --keychain-profile "$NOTARY_PROFILE" --wait >"$out" 2>&1 || code=$?
    sed 's/^/    /' "$out"

    local status submission
    status="$(sed -n 's/^[[:space:]]*status: *//p' "$out" | tail -1)"
    submission="$(sed -n 's/^[[:space:]]*id: *//p' "$out" | head -1)"

    if [ "$status" = "Accepted" ]; then
        return 0
    fi

    warn "公证未通过（status=${status:-未知}，notarytool 退出码 ${code}）"
    if [ -n "$submission" ]; then
        warn "Apple 给出的详细原因："
        xcrun notarytool log "$submission" \
            --keychain-profile "$NOTARY_PROFILE" 2>&1 | sed 's/^/    /' || true
    fi
    die "公证失败，这份产物不能分发。"
}

notarize_and_staple() {
    local target="$1" label="$2"
    local payload="$target"

    assert_no_debug_entitlement "$target"

    # app bundle 不能直接提交，得先压成 zip；dmg 可以直接交。
    if [ -d "$target" ]; then
        mktempdir
        payload="$MKTEMP_RESULT/upload.zip"
        ditto -c -k --sequesterRsrc --keepParent "$target" "$payload"
    fi

    submit_and_wait "$payload" "$label"

    xcrun stapler staple "$target"
    # 装订完立刻验一遍。票据没真正写进去的话，用户断网首次打开还是会被拦。
    xcrun stapler validate "$target" >/dev/null
    ok "$label 已公证，票据已装订并验证"
}

# 两次提交，各有各的用处，顺序不能换：
#   1) 先公证 dist/Yesir.app 并把票据装订进去，再打成载荷。用户装出来的
#      Yesir.app 自带票据，第一次打开不用联网校验。
#   2) 最后公证 dmg 并装订，这是 Apple 建议的做法：签名内层 → 装进外层容器
#      → 签名容器 → 公证最外层。
do_notarize_app() {
    step "公证 $APP.app"
    notarize_and_staple "$APP_BUNDLE" "$APP.app"
}

do_notarize_dmg() {
    step "公证 dmg"
    notarize_and_staple "$DMG" "dmg"
    # 顺手也给 dist 里的安装器装订，方便单独压包发出去。dmg 里的那份靠
    # 同一次提交在线查得到票据，这步失败不影响 dmg。
    if xcrun stapler staple "$INSTALLER_APP" >/dev/null 2>&1; then
        ok "安装器已装订票据"
    else
        info "安装器未能单独装订，dmg 不受影响"
    fi

    # 分发前最后一道：按「用户下载后双击」的方式实测 Gatekeeper 放不放行。
    step "分发前实测 Gatekeeper"
    if spctl -a -vv -t open --context context:primary-signature "$DMG" 2>&1 \
        | sed 's/^/    /'; then
        ok "dmg 可以直接分发了"
    else
        die "Gatekeeper 拒绝了这个 dmg，先别发出去。"
    fi
}

# ---------------------------------------------------------------- 发布

# 把 dist/ 里现成的产物发到公开的发布仓库，不重新编译也不重新公证：
# 公证要等 Apple 几分钟，仅仅因为上传失败就重跑一遍不值得。
#
# 发两个资产，各有各的用处：
#   Yesir-<版本>.zip   应用内自升级下载它
#   Yesir-<版本>.dmg   新用户首次安装下载它
do_publish() {
    command -v gh >/dev/null 2>&1 \
        || die "缺少 gh（brew install gh）。也可以自己去 GitHub 网页上传 dist/ 里的两个产物。"
    gh auth status >/dev/null 2>&1 || die "gh 还没登录，先跑一次：gh auth login"

    # 变量后面紧跟中文标点时一定要写 ${}：bash 会把标点的首字节当成变量名的一部分，
    # set -u 下直接报 unbound variable。
    [ -f "$UPDATE_ZIP" ] || die "找不到 ${UPDATE_ZIP}，先跑 make release"
    [ -f "$DMG" ] || die "找不到 ${DMG}，先跑 make release"

    # 自升级会校验下载回来的包有没有公证，没公证的发上去等于发了个装不上的更新。
    step "检查自升级载荷"
    mktempdir
    local probe="$MKTEMP_RESULT"
    ditto -x -k "$UPDATE_ZIP" "$probe"
    [ -d "$probe/$APP.app" ] || die "$UPDATE_ZIP 里没有 $APP.app"
    codesign --verify --strict "$probe/$APP.app" || die "载荷里的 $APP.app 签名无效"
    xcrun stapler validate "$probe/$APP.app" >/dev/null 2>&1 \
        || die "载荷里的 $APP.app 没有公证票据，自升级会拒绝安装它。先跑 make release。"
    spctl --assess --type exec "$probe/$APP.app" >/dev/null 2>&1 \
        || die "载荷里的 $APP.app 过不了 Gatekeeper 评估，先别发出去。"
    ok "签名、票据、Gatekeeper 都没问题"

    local tag="v$VERSION"
    local notes_file="Resources/ReleaseNotes/$VERSION.md"

    if gh release view "$tag" --repo "$RELEASE_REPO" >/dev/null 2>&1; then
        step "Release $tag 已存在，覆盖上传资产"
        gh release upload "$tag" "$UPDATE_ZIP" "$DMG" \
            --repo "$RELEASE_REPO" --clobber
    else
        step "创建 Release ${tag}（${RELEASE_REPO}）"
        local args=(--repo "$RELEASE_REPO" --title "$APP $VERSION")
        # Release 正文和 latest.json 里的 notes 是同一份文案，也就是用户在设置
        # 「关于」页里看到的更新说明，所以单独放一个文件，不临时现编。
        if [ -f "$notes_file" ]; then
            args+=(--notes-file "$notes_file")
            info "更新说明取自 $notes_file"
        else
            args+=(--notes "Yesir $VERSION")
            warn "没有 ${notes_file}，Release 正文只会写一行版本号。"
            warn "用户在设置「关于」页里看到的更新说明就是这段文案，建议补上。"
        fi
        gh release create "$tag" "$UPDATE_ZIP" "$DMG" "${args[@]}"
    fi

    publish_manifest "$tag" "$notes_file"

    ok "https://github.com/$RELEASE_REPO/releases/tag/$tag"
    info "老版本的用户看不到这次更新：自升级是从这一版开始才有的，"
    info "他们还得手动装一次带自升级的版本，之后才能在应用里升。"
}

# 写发布仓库根目录的 latest.json —— 应用里查的就是它，不是 GitHub 的 Release 接口。
#
# 为什么不让客户端查 api.github.com：匿名请求 60 次/小时且按出口 IP 算，办公网里
# 共用一个出口，额度被别的工具用光之后自升级就时灵时不灵。raw.githubusercontent.com
# 是 CDN，不受那个额度限制，代价是有大约 5 分钟缓存。
#
# 写文件走 gh api 的 contents 接口，不用把发布仓库 clone 下来。
publish_manifest() {
    local tag="$1" notes_file="$2"
    command -v python3 >/dev/null 2>&1 \
        || die "缺少 python3（用来生成 latest.json 的 JSON 转义）"

    step "更新 latest.json"

    # 从 Release 读回资产的真实地址和体积，而不是自己拼 URL：
    # 拼错了客户端那头就是下载 404，而这一步读回来的一定是实际传上去的那个。
    local asset_name="$APP-$VERSION.zip"
    local asset_json
    asset_json="$(gh release view "$tag" --repo "$RELEASE_REPO" \
        --json assets --jq ".assets[] | select(.name == \"$asset_name\")")"
    [ -n "$asset_json" ] || die "Release $tag 里找不到资产 $asset_name"

    local asset_url asset_size
    asset_url="$(printf '%s' "$asset_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["url"])')"
    asset_size="$(printf '%s' "$asset_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["size"])')"
    info "${asset_name}　$asset_size 字节"

    local notes=""
    [ -f "$notes_file" ] && notes="$(cat "$notes_file")"

    # 值全部走环境变量传给 python，不拼进代码里：文案里有引号、反斜杠都不会出事
    local manifest
    manifest="$(MF_VERSION="$VERSION" MF_URL="$asset_url" MF_SIZE="$asset_size" \
        MF_NOTES="$notes" python3 -c '
import json, os
print(json.dumps({
    "version": os.environ["MF_VERSION"],
    "url": os.environ["MF_URL"],
    "size": int(os.environ["MF_SIZE"]),
    "notes": os.environ["MF_NOTES"],
}, ensure_ascii=False, indent=2))
')"

    local encoded sha
    encoded="$(printf '%s\n' "$manifest" | base64 | tr -d '\n')"
    # 已存在就得带上旧 blob 的 sha，contents 接口才肯覆盖
    sha="$(gh api "repos/$RELEASE_REPO/contents/latest.json" --jq .sha 2>/dev/null || true)"

    local args=(--method PUT "repos/$RELEASE_REPO/contents/latest.json"
                -f "message=发布 $VERSION" -f "content=$encoded")
    if [ -n "$sha" ]; then
        args+=(-f "sha=$sha")
    fi
    gh api "${args[@]}" >/dev/null

    ok "https://raw.githubusercontent.com/$RELEASE_REPO/main/latest.json"
    info "CDN 有约 5 分钟缓存，刚发完客户端不会立刻看到新版本"
}

# ---------------------------------------------------------------- 报告

show() {
    local path="$1"
    [ -e "$path" ] || return 0
    local size
    size="$(du -sh "$path" 2>/dev/null | cut -f1 | tr -d ' ')"
    # 体积写在前面：printf 的宽度按字节算，中文路径放前面会对不齐
    printf '    %-6s %s\n' "$size" "$path"
}

report() {
    step "产物"
    show "$APP_BUNDLE"
    show "$UPDATE_ZIP"
    if [ "$TARGET" -ge 2 ]; then
        show "$INSTALLER_APP"
    fi
    if [ "$TARGET" -ge 3 ] && [ -f "$DMG" ]; then
        show "$DMG"
        info "SHA256 $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
    fi
    printf '\n'
    info "版本 ${VERSION}（构建号 ${BUILD}）　签名身份 ${IDENTITY}"
    if [ "$HARDENED" -eq 1 ]; then
        info "已启用强化运行时"
    fi
    if [ -n "$NOTARY_PROFILE" ]; then
        printf '\n'
        ok "已公证并装订票据，可以正式分发"
        info "发到 GitHub Release（老用户的应用内更新就看它）：make publish"
        info "首次分发建议实测一次：装完确认安装器的管理员授权、辅助功能授权都正常"
    elif [ "$TARGET" -ge 3 ] && [ -f "$DMG" ]; then
        printf '\n'
        warn "没有公证。别人下载后首次打开会被 Gatekeeper 拦，需要右键 → 打开。"
        warn "要正式分发就加上 --notarize <配置名>。"
    fi
    printf '\n'
    ok "用时 ${SECONDS}s"
}

# ---------------------------------------------------------------- 主流程

if [ "$CLEAN" -eq 1 ]; then
    do_clean
fi

mkdir -p "$DIST"

# publish 只上传现成产物，不走编译链路
if [ "$STAGE" = "publish" ]; then
    do_publish
    ok "用时 ${SECONDS}s"
    exit 0
fi

if [ "$TARGET" -eq 0 ]; then
    do_icon
    ok "用时 ${SECONDS}s"
    exit 0
fi

do_app

# 主程序的票据要在打进载荷之前装订好，所以公证插在这里
if [ -n "$NOTARY_PROFILE" ]; then
    do_notarize_app
fi

# 自升级载荷紧跟在装订票据之后压，顺序换了用户升级后会被 Gatekeeper 拦
do_update_zip

if [ "$TARGET" -ge 2 ]; then
    do_installer
fi

if [ "$TARGET" -ge 3 ]; then
    do_dmg
fi

if [ -n "$NOTARY_PROFILE" ]; then
    do_notarize_dmg
fi

if [ "$VERIFY" -eq 1 ]; then
    do_verify
fi

report
