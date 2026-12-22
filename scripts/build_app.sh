#!/usr/bin/env bash
# Builds "WeChat Vault.app" (native macOS full-export desktop app + wechat-vault-cli).
# Public builds MUST use ad-hoc signing (default SIGN_IDENTITY="-").
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_NAME="WeChat Vault"
EXECUTABLE_NAME="WeChatVault"
CLI_NAME="wechat-vault-cli"
BUNDLE_ID="${WECHAT_VAULT_BUNDLE_ID:-app.rawcontext.wechat-vault}"
VERSION="${WECHAT_VAULT_VERSION:-0.1.0}"
BUILD_NUM="${WECHAT_VAULT_BUILD:-100}"
OUT_DIR="${WECHAT_VAULT_OUT_DIR:-${REPO_ROOT}/dist}"
APP_ENTITLEMENTS="${REPO_ROOT}/Resources/WeChatVault.entitlements"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
MAKE_DMG=0
INSTALL_LOCAL=0

log() { echo "[WeChat Vault] $*"; }
die() { echo "[WeChat Vault] ERROR: $*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --dmg) MAKE_DMG=1 ;;
    --install) INSTALL_LOCAL=1 ;;
    --out-dir=*) OUT_DIR="${arg#*=}" ;;
    -h|--help)
      echo "Usage: SIGN_IDENTITY=\"-\" $0 [--install] [--dmg] [--out-dir=<dir>]"
      exit 0
      ;;
    *)
      die "unknown argument: ${arg}"
      ;;
  esac
done

[[ -f "${APP_ENTITLEMENTS}" ]] || die "missing entitlements: ${APP_ENTITLEMENTS}"
[[ -n "${OUT_DIR}" ]] || die "OUT_DIR must not be empty"
[[ "${BUNDLE_ID}" =~ ^[A-Za-z0-9.-]+$ ]] || die "invalid BUNDLE_ID: ${BUNDLE_ID}"
[[ "${VERSION}" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "invalid VERSION: ${VERSION}"
[[ "${BUILD_NUM}" =~ ^[0-9]+$ ]] || die "invalid BUILD_NUM: ${BUILD_NUM}"

TMP_CLEANUP_DIRS=()
cleanup_tmps() {
  for d in "${TMP_CLEANUP_DIRS[@]:-}"; do
    if [[ -n "${d}" && -d "${d}" ]]; then
      rm -rf "${d}"
    fi
  done
}
trap cleanup_tmps EXIT

log "Building release binaries (${EXECUTABLE_NAME} + ${CLI_NAME}) v${VERSION} (${BUILD_NUM})..."
(cd "${REPO_ROOT}" && swift build -c release -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors)
BIN_DIR="$(cd "${REPO_ROOT}" && swift build -c release --show-bin-path)"

for exe in "${EXECUTABLE_NAME}" "${CLI_NAME}"; do
  [[ -x "${BIN_DIR}/${exe}" ]] || die "executable not found at ${BIN_DIR}/${exe}"
done

APP_BUNDLE="${OUT_DIR}/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RES_DIR="${CONTENTS}/Resources"

if [[ -d "${APP_BUNDLE}" && -x "${LSREGISTER}" ]]; then
  "${LSREGISTER}" -u "${APP_BUNDLE}" >/dev/null 2>&1 || true
fi
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RES_DIR}"

for exe in "${EXECUTABLE_NAME}" "${CLI_NAME}"; do
  cp "${BIN_DIR}/${exe}" "${MACOS_DIR}/${exe}"
  chmod 755 "${MACOS_DIR}/${exe}"
done

# Generate bespoke AppIcon.icns
ICON_PNG="${REPO_ROOT}/assets/AppIcon-1024.png"
if [[ ! -f "${ICON_PNG}" && -f "${SCRIPT_DIR}/generate_icon.swift" ]]; then
  log "Generating AppIcon..."
  swift "${SCRIPT_DIR}/generate_icon.swift" "${ICON_PNG}"
fi
if [[ -f "${ICON_PNG}" ]]; then
  ICONSET_PARENT="$(mktemp -d)"
  TMP_CLEANUP_DIRS+=("${ICONSET_PARENT}")
  ICONSET_TMP="${ICONSET_PARENT}/AppIcon.iconset"
  mkdir -p "${ICONSET_TMP}"
  for sz in 16 32 128 256 512; do
    sips -z "${sz}" "${sz}" "${ICON_PNG}" --out "${ICONSET_TMP}/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "${sz2}" "${sz2}" "${ICON_PNG}" --out "${ICONSET_TMP}/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "${ICONSET_TMP}" -o "${RES_DIR}/AppIcon.icns"
  rm -rf "${ICONSET_PARENT}"
fi

cat > "${CONTENTS}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>${EXECUTABLE_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUM}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <false/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>WeChat Vault 仅在您主动发起本地全量导出时，使用系统 ScreenCaptureKit 与 Apple Vision 纯内存识别微信可见聊天内容并按 0700/0600 私有权限归档至本地目录，绝不落盘整屏截图、绝不破解数据库、绝不上传云端。</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>CFBundleURLName</key>
      <string>${BUNDLE_ID}.link-receiver</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>http</string>
        <string>https</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
EOF
plutil -lint "${CONTENTS}/Info.plist" >/dev/null

IDENTITY="${SIGN_IDENTITY:--}"
log "Signing with identity: ${IDENTITY}"
SIGN_FLAGS=(--force --sign "${IDENTITY}")
if [[ "${IDENTITY}" != "-" ]]; then
  SIGN_FLAGS+=(--options runtime --timestamp)
fi

codesign "${SIGN_FLAGS[@]}" --identifier "${BUNDLE_ID}.${CLI_NAME}" "${MACOS_DIR}/${CLI_NAME}"
codesign "${SIGN_FLAGS[@]}" --entitlements "${APP_ENTITLEMENTS}" "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"

if [[ -x "${LSREGISTER}" ]]; then
  "${LSREGISTER}" -u "${APP_BUNDLE}" >/dev/null 2>&1 || true
fi

log "Built: ${APP_BUNDLE}"

if [[ "${MAKE_DMG}" -eq 1 ]]; then
  DMG_PATH="${OUT_DIR}/WeChat-Vault-v${VERSION}.dmg"
  STAGING="$(mktemp -d)"
  TMP_CLEANUP_DIRS+=("${STAGING}")
  ditto "${APP_BUNDLE}" "${STAGING}/${APP_NAME}.app"
  ln -s /Applications "${STAGING}/Applications"
  rm -f "${DMG_PATH}"
  hdiutil create -volname "${APP_NAME}" -srcfolder "${STAGING}" -ov -format UDZO "${DMG_PATH}" >/dev/null
  rm -rf "${STAGING}"
  log "Created DMG: ${DMG_PATH}"
fi

if [[ "${INSTALL_LOCAL}" -eq 1 ]]; then
  INSTALLED_APP="/Applications/${APP_NAME}.app"
  CLI_LINK_DIR="${HOME}/.local/bin"
  CLI_LINK="${CLI_LINK_DIR}/${CLI_NAME}"
  CLI_TARGET="${INSTALLED_APP}/Contents/MacOS/${CLI_NAME}"

  if [[ -d "${INSTALLED_APP}" && -x "${LSREGISTER}" ]]; then
    "${LSREGISTER}" -u "${INSTALLED_APP}" >/dev/null 2>&1 || true
  fi
  rm -rf "${INSTALLED_APP}"
  ditto "${APP_BUNDLE}" "${INSTALLED_APP}"
  codesign --verify --deep --strict "${INSTALLED_APP}"

  if [[ -x "${LSREGISTER}" ]]; then
    "${LSREGISTER}" -f "${INSTALLED_APP}" || log "WARN: lsregister -f failed (non-fatal)"
  fi

  mkdir -p "${CLI_LINK_DIR}"
  ln -sf "${CLI_TARGET}" "${CLI_LINK}"
  log "Installed app: ${INSTALLED_APP}"
  log "Linked CLI:    ${CLI_LINK} -> ${CLI_TARGET}"
fi
