#!/usr/bin/env bash
# 组装独立身份的测试 .app，供签名公证之前验收。默认 debug，可传 --configuration release 测性能。
# 「只认 .app 的功能」——登录项 SMAppService、系统通知、Dock/LaunchServices 行为等。
# 这类功能 debug 裸可执行文件测不出（v0.3.28 开机自启踩过：公证烧完才第一次真实验证）。
#
# ⚠️ 默认 ad-hoc 临时签名，只许本机验收。要拿到自己的另一台电脑上验收：
#    --sign "Developer ID Application: …" --source-home "~" --allow-network --version 0.3.51-test1
#    （仍未公证，对方首次打开要到系统设置点「仍要打开」）。任何情况都严禁当 dist 产物上传、严禁对外发布。
# ⚠️ 独立 bundle id；测试根目录必须由 --test-root 嵌入或启动时给 USAGEBAR_TEST_ROOT。
#    所有用量/偏好隔离，默认不联网或注册登录项；不改 launchctl 等全局启动环境。
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

CONFIGURATION=debug
BUNDLE_ID=com.yuanchenyu.usageBar.testing
APP_NAME="usageBar Test"
TEST_ROOT=""
SOURCE_HOME=""
ALLOW_NETWORK=0
SIGN_ID="-"
VERSION=""
while (($#)); do
    case "$1" in
        --configuration) CONFIGURATION="${2:?Missing configuration}"; shift 2 ;;
        --bundle-id) BUNDLE_ID="${2:?Missing bundle id}"; shift 2 ;;
        --name) APP_NAME="${2:?Missing app name}"; shift 2 ;;
        --test-root) TEST_ROOT="${2:?Missing test root}"; shift 2 ;;
        --source-home) SOURCE_HOME="${2:?Missing source home}"; shift 2 ;;
        --sign) SIGN_ID="${2:?Missing signing identity}"; shift 2 ;;
        --version) VERSION="${2:?Missing version}"; shift 2 ;;
        --allow-network) ALLOW_NETWORK=1; shift ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done
[[ "$CONFIGURATION" == debug || "$CONFIGURATION" == release ]] || { echo "Configuration must be debug or release" >&2; exit 2; }
[[ "$BUNDLE_ID" =~ ^[A-Za-z0-9.-]+$ && "$BUNDLE_ID" != com.yuanchenyu.usageBar ]] || { echo "Use a separate test bundle id" >&2; exit 2; }
[[ "$APP_NAME" =~ ^[A-Za-z0-9\ _-]+$ && "$APP_NAME" != usageBar ]] || { echo "Use a separate, simple test app name" >&2; exit 2; }
if [[ -n "$TEST_ROOT" ]]; then
    [[ "$TEST_ROOT" == /* && "$TEST_ROOT" != / && "$TEST_ROOT" != "$HOME" ]] || { echo "Use an absolute, separate test root" >&2; exit 2; }
    case "$TEST_ROOT" in "$HOME/Library/Application Support/usageBar"*) echo "Test data must not use the production data directory" >&2; exit 2 ;; esac
fi
if [[ -n "$SOURCE_HOME" ]]; then
    [[ -n "$TEST_ROOT" && ( "$SOURCE_HOME" == /* || "$SOURCE_HOME" == "~" ) ]] || { echo "--source-home requires --test-root and an absolute path (or a literal ~ for the running user)" >&2; exit 2; }
fi

swift build -c "$CONFIGURATION"
BIN="$PROJECT_DIR/.build/$CONFIGURATION/usageBar"
APP="$PROJECT_DIR/.build/dev-app/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/usageBar"
cp "$PROJECT_DIR/Sources/usageBar/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :UsageBarIsolatedBuild bool true" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :UsageBarAutoLoginEnabled bool false" "$APP/Contents/Info.plist"
if [[ -n "$TEST_ROOT" ]]; then
    /usr/bin/plutil -insert UsageBarTestRoot -string "$TEST_ROOT" "$APP/Contents/Info.plist"
fi
if [[ -n "$SOURCE_HOME" ]]; then
    /usr/bin/plutil -insert UsageBarSourceHome -string "$SOURCE_HOME" "$APP/Contents/Info.plist"
fi
if [[ -n "$VERSION" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
fi
if ((ALLOW_NETWORK)); then
    /usr/libexec/PlistBuddy -c "Add :UsageBarAllowNetwork bool true" "$APP/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Set :SUEnableAutomaticChecks false" "$APP/Contents/Info.plist"
# 和正式包使用同一资源位置；应用的 BundleIconLoader 从 Contents/Resources 查找。
# 缺资源必须中止，不再用空图标和缺价目伪装成可验收包。
RESOURCE_SOURCE="$PROJECT_DIR/.build/$CONFIGURATION/usageBar_usageBar.bundle"
[[ -d "$RESOURCE_SOURCE" ]] || { echo "Missing usageBar resource bundle" >&2; exit 1; }
ditto "$RESOURCE_SOURCE" "$APP/Contents/Resources/usageBar_usageBar.bundle"
cp "$PROJECT_DIR/../icon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# 与正式包一样嵌入动态依赖。SwiftPM 产物只有 @loader_path；把可执行文件
# 单独搬进 .app 会找不到 Sparkle、在创建窗口前崩溃，codesign 验证也查不出这一点。
SPARKLE_SOURCE="$PROJECT_DIR/.build/$CONFIGURATION/Sparkle.framework"
[[ -f "$SPARKLE_SOURCE/Versions/B/Sparkle" ]] || { echo "Missing Sparkle runtime dependency" >&2; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_SOURCE" "$APP/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/usageBar"

CS=(codesign --force -s "$SIGN_ID")
[[ "$SIGN_ID" == "-" ]] || CS+=(--options runtime --timestamp)
# ad-hoc 签名（SMAppService 等系统接口要求 app 有有效签名，临时签名即可）
SPK="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for NESTED in "$SPK/XPCServices/Downloader.xpc" "$SPK/XPCServices/Installer.xpc" \
              "$SPK/Updater.app" "$SPK/Autoupdate"; do
    "${CS[@]}" "$NESTED"
done
"${CS[@]}" "$APP/Contents/Frameworks/Sparkle.framework"
for RESOURCE_BUNDLE in "$APP/Contents/Resources/"*.bundle; do
    [[ -d "$RESOURCE_BUNDLE" ]] || continue
    "${CS[@]}" "$RESOURCE_BUNDLE"
done
"${CS[@]}" "$APP/Contents/MacOS/usageBar"
"${CS[@]}" "$APP"
codesign --verify --deep --strict "$APP"

echo "✓ dev-app 壳已组装: $APP"
if [[ -n "$TEST_ROOT" ]]; then
    echo "  已嵌入独立测试路径，可通过 Finder / Computer Use 直接打开；不需要全局环境变量。"
else
    echo "  USAGEBAR_TEST_ROOT=/absolute/test/workspace \"$APP/Contents/MacOS/usageBar\""
fi
echo "  来源只读，结果写独立测试目录；默认不联网、不自动注册登录项（--allow-network 时会联网查价目和额度）。"
