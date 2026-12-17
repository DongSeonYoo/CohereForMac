#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Cohere"
INSTALL_APP="/Applications/${APP_NAME}.app"
SUPPORT_DIR="${HOME}/Library/Application Support/${APP_NAME}"
BACKEND_DEST="${SUPPORT_DIR}/backend"

echo "==> 1/3 Installing permanent Python MLX backend to ${BACKEND_DEST}..."
mkdir -p "${BACKEND_DEST}"
cp "${ROOT_DIR}/backend/pyproject.toml" "${BACKEND_DEST}/pyproject.toml"
cp "${ROOT_DIR}/backend/uv.lock" "${BACKEND_DEST}/uv.lock"
cp "${ROOT_DIR}/backend/transcriber.py" "${BACKEND_DEST}/transcriber.py"
cp "${ROOT_DIR}/backend/server.py" "${BACKEND_DEST}/server.py"
cp "${ROOT_DIR}/backend/translate.py" "${BACKEND_DEST}/translate.py"
(cd "${BACKEND_DEST}" && uv sync --python 3.12 --frozen)
"${BACKEND_DEST}/.venv/bin/python" "${BACKEND_DEST}/translate.py" --install

echo "==> 2/3 Generating AppIcon.icns..."
ICON_TMP="$(mktemp -d)"
trap 'rm -rf "${ICON_TMP}"' EXIT
ICONSET_DIR="${ICON_TMP}/AppIcon.iconset"
swift "${ROOT_DIR}/app/generate_icon.swift" "${ICONSET_DIR}"
iconutil -c icns "${ICONSET_DIR}" -o "${ICON_TMP}/AppIcon.icns"

echo "==> 3/3 Building & installing ${INSTALL_APP}..."
CONTENTS_DIR="${INSTALL_APP}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

rm -rf "${INSTALL_APP}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

swiftc \
  -O \
  -target arm64-apple-macosx26.0 \
  -framework AppKit \
  -framework SwiftUI \
  -framework Combine \
  -framework CoreAudio \
  -framework AVFoundation \
  -framework NaturalLanguage \
  -o "${MACOS_DIR}/${APP_NAME}" \
  "${ROOT_DIR}/app/Sources/LocalTranslator.swift" \
  "${ROOT_DIR}/app/Sources/CaptionViewModel.swift" \
  "${ROOT_DIR}/app/Sources/ChromeAudioCapture.swift" \
  "${ROOT_DIR}/app/Sources/BackendManager.swift" \
  "${ROOT_DIR}/app/Sources/SubtitleOverlayView.swift" \
  "${ROOT_DIR}/app/Sources/AppDelegate.swift" \
  "${ROOT_DIR}/app/Sources/main.swift"

cp "${ICON_TMP}/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
sed "s|__BACKEND_DIR__|${BACKEND_DEST}|g" "${ROOT_DIR}/app/Info.plist" > "${CONTENTS_DIR}/Info.plist"

# Ad-hoc sign with stable identifier so macOS TCC remembers audio-capture permission
codesign --force --deep --sign - --identifier "com.local.cohere" "${INSTALL_APP}"

# Register with macOS LaunchServices so Spotlight / Launchpad see it immediately
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "${LSREGISTER}" ]]; then
  "${LSREGISTER}" -f "${INSTALL_APP}"
fi

# Clean up old workspace-local bundle if present
rm -rf "${ROOT_DIR}/CohereLiveCaption.app"

echo "==> Installed successfully: ${INSTALL_APP}"
echo "    Backend location: ${BACKEND_DEST}"
