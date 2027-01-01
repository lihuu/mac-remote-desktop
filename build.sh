#!/bin/bash
# 固定身份构建脚本：优先使用显式指定的证书或本机第一张有效的 Apple Development 证书签名，
# 这样 TCC（屏幕录制/辅助功能）与登录项（SMAppService）授权不会因为重新编译而失效。
set -euo pipefail
cd "$(dirname "$0")"

if [ -f .build.local ]; then
  # shellcheck disable=SC1091
  source .build.local
fi

# 只接受未过期的证书：过期的 Apple Development 证书会让 TCC 校验 designated requirement
# 失败（授权后 CGPreflightScreenCaptureAccess 仍返回 false），必须跳过。
valid_identity() {
  security find-certificate -c "$1" -p 2>/dev/null | openssl x509 -noout -checkend 0 >/dev/null 2>&1
}
IDENTITY="${MRD_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  while IFS= read -r cand; do
    [ -z "$cand" ] && continue
    if valid_identity "$cand"; then IDENTITY="$cand"; break; fi
  done < <(security find-identity -v -p codesigning 2>/dev/null \
    | sed -nE 's/.*"((Apple Development|Developer ID Application): [^"]+)".*/\1/p')
fi
if [ -z "$IDENTITY" ]; then
  # 无付费账号时退到本机自签证书（CN 固定，DR = certificate root = H"<sha1>"，跨重编译稳定）
  while IFS= read -r cand; do
    [ -z "$cand" ] && continue
    if valid_identity "$cand"; then IDENTITY="$cand"; break; fi
  done < <(security find-identity -v -p codesigning 2>/dev/null \
    | sed -nE 's/.*"([^"]+)".*/\1/p')
fi
if [ -z "$IDENTITY" ]; then
  IDENTITY="-"
  echo "⚠️ 未检测到未过期的签名证书，回退到 ad-hoc 签名 (-)"
fi

xcodebuild -project Hatch.xcodeproj -scheme Hatch \
  -configuration Release -derivedDataPath build ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build

APP="build/Build/Products/Release/Hatch.app"
codesign --force --sign "$IDENTITY" "$APP"
if [ "$IDENTITY" != "-" ]; then
  echo "已签名： $(codesign -dvv "$APP" 2>&1 | grep TeamIdentifier)"
else
  echo "已使用 ad-hoc 签名（重编后可能需重新授权 TCC 权限）"
fi

if [ -e /Applications/MacRemoteDesktop.app ]; then
  /usr/bin/trash /Applications/MacRemoteDesktop.app
fi
if [ -e /Applications/Hatch.app ]; then
  /usr/bin/trash /Applications/Hatch.app
fi
ditto "$APP" /Applications/Hatch.app
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
  "$LSREGISTER" -f /Applications/Hatch.app >/dev/null 2>&1 || true
fi
echo "已安装到 /Applications/Hatch.app"
