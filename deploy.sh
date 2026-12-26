#!/bin/bash
# 构建、固定证书签名、安装到本机 /Applications，并同步部署到远端 Mac（默认 macmini）。
# 远端被控端会自动配置 LaunchAgent（开机/登录后自启 + KeepAlive 崩溃保活）。
set -euo pipefail
cd "$(dirname "$0")"

REMOTE_HOSTS="${*:-macmini}"
APP_PATH="/Applications/Hatch.app"
LEGACY_APP_PATH="/Applications/MacRemoteDesktop.app"
BUNDLE_ID="com.macrd.remotedesktop"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

quit_local_app() {
  if pgrep -x Hatch >/dev/null 2>&1 || pgrep -x MacRemoteDesktop >/dev/null 2>&1; then
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 15); do
      if ! pgrep -x Hatch >/dev/null 2>&1 && ! pgrep -x MacRemoteDesktop >/dev/null 2>&1; then
        return 0
      fi
      sleep 0.2
    done
    pkill -x Hatch >/dev/null 2>&1 || true
    pkill -x MacRemoteDesktop >/dev/null 2>&1 || true
    sleep 0.3
  fi
}

LOCAL_WAS_RUNNING=0
if pgrep -x Hatch >/dev/null 2>&1 || pgrep -x MacRemoteDesktop >/dev/null 2>&1; then
  LOCAL_WAS_RUNNING=1
fi

quit_local_app
./build.sh
codesign --verify --deep --strict "$APP_PATH"

if [ "$LOCAL_WAS_RUNNING" -eq 1 ]; then
  open -a "$APP_PATH"
  echo "已重启本机 Hatch"
fi

STAGE_DIR="$(mktemp -d /tmp/Hatch-deploy.XXXXXX)"
STAGE_ZIP="$STAGE_DIR/Hatch.zip"
trap '/usr/bin/trash "$STAGE_DIR" >/dev/null 2>&1 || true' EXIT
ditto -c -k --keepParent "$APP_PATH" "$STAGE_ZIP"

for host in $REMOTE_HOSTS; do
  echo "==> 部署到远端主机：$host"
  REMOTE_TMP_ZIP="/tmp/Hatch-deploy-$$.zip"
  REMOTE_STAGE_DIR="/tmp/Hatch-stage-$$"
  ssh "$host" "cat > '$REMOTE_TMP_ZIP'" < "$STAGE_ZIP"
  ssh "$host" bash -s -- "$REMOTE_TMP_ZIP" "$REMOTE_STAGE_DIR" "$APP_PATH" "$LEGACY_APP_PATH" "$BUNDLE_ID" "$LSREGISTER" <<'EOF'
set -euo pipefail
REMOTE_TMP_ZIP="$1"
REMOTE_STAGE_DIR="$2"
APP_PATH="$3"
LEGACY_APP_PATH="$4"
BUNDLE_ID="$5"
LSREGISTER="$6"

UID_NUM="$(id -u)"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$BUNDLE_ID.plist"
LOGS_DIR="$HOME/Library/Logs"

cleanup() {
  if [ -e "$REMOTE_TMP_ZIP" ]; then
    /usr/bin/trash "$REMOTE_TMP_ZIP" >/dev/null 2>&1 || true
  fi
  if [ -d "$REMOTE_STAGE_DIR" ]; then
    /usr/bin/trash "$REMOTE_STAGE_DIR" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

mkdir -p "$REMOTE_STAGE_DIR" "$LAUNCH_AGENTS_DIR" "$LOGS_DIR"
ditto -x -k "$REMOTE_TMP_ZIP" "$REMOTE_STAGE_DIR"
codesign --verify --deep --strict "$REMOTE_STAGE_DIR/Hatch.app"

# 若已存在 LaunchAgent，先 bootout，防止替换期间 KeepAlive 立刻拉起旧二进制
launchctl bootout "gui/$UID_NUM/$BUNDLE_ID" >/dev/null 2>&1 || true

if pgrep -x Hatch >/dev/null 2>&1 || pgrep -x MacRemoteDesktop >/dev/null 2>&1; then
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 15); do
    if ! pgrep -x Hatch >/dev/null 2>&1 && ! pgrep -x MacRemoteDesktop >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
  if pgrep -x Hatch >/dev/null 2>&1; then
    pkill -x Hatch >/dev/null 2>&1 || true
    sleep 0.3
  fi
  if pgrep -x MacRemoteDesktop >/dev/null 2>&1; then
    pkill -x MacRemoteDesktop >/dev/null 2>&1 || true
    sleep 0.3
  fi
fi

if [ -e "$LEGACY_APP_PATH" ]; then
  /usr/bin/trash "$LEGACY_APP_PATH"
fi
if [ -e "$APP_PATH" ]; then
  /usr/bin/trash "$APP_PATH"
fi
ditto "$REMOTE_STAGE_DIR/Hatch.app" "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"
if [ -x "$LSREGISTER" ]; then
  "$LSREGISTER" -f "$APP_PATH" >/dev/null 2>&1 || true
fi

# 确保新机或未配置过的被控端默认开启自动共享
if ! defaults read "$BUNDLE_ID" MRDStartup.autoStartHost >/dev/null 2>&1; then
  defaults write "$BUNDLE_ID" MRDStartup.autoStartHost -bool true
fi

# 写入 Aqua 会话级 LaunchAgent：开机登录后自启 + 退出/崩溃自动拉起保活
cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>KeepAlive</key>
	<true/>
	<key>Label</key>
	<string>$BUNDLE_ID</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>ProgramArguments</key>
	<array>
		<string>$APP_PATH/Contents/MacOS/Hatch</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>$LOGS_DIR/MacRemoteDesktop.launchd.err.log</string>
	<key>StandardOutPath</key>
	<string>$LOGS_DIR/MacRemoteDesktop.launchd.log</string>
	<key>ThrottleInterval</key>
	<integer>3</integer>
</dict>
</plist>
PLIST
chmod 644 "$PLIST_PATH"

launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
launchctl kickstart -k "gui/$UID_NUM/$BUNDLE_ID" >/dev/null 2>&1 || true
sleep 1
pgrep -x Hatch >/dev/null 2>&1
echo "远端已更新、启用自启与 KeepAlive 保活并启动：$APP_PATH"
EOF
done
