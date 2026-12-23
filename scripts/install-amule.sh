#!/usr/bin/env bash
set -euo pipefail

ARCH="${1:-x64}"          # x64 或 arm64
TARGET_FILES="${2:-files}"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "开始获取 aMule 3.2.0+ 静态无头版 (${ARCH})..."

AMULE_URL=""
if [ -n "${GH_TOKEN:-}" ]; then
  AMULE_URL=$(curl -fsSL --retry 3 --retry-delay 2 \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/amule-org/amule/releases/latest" 2>/dev/null \
    | jq -r ".assets[]? | select(.name | test(\"aMule-.*-Linux-${ARCH}-static\\\\.tar\\\\.gz$\")) | .browser_download_url" \
    | head -n 1 || true)
fi

if [ -z "$AMULE_URL" ]; then
  AMULE_URL="https://downloads.sourceforge.net/project/amule/3.2.0/aMule-3.2.0-Linux-${ARCH}-static.tar.gz"
  echo "使用 SourceForge 官方 3.2.0 镜像: $AMULE_URL"
else
  echo "使用 GitHub 最新 Release: $AMULE_URL"
fi

curl -fSL --retry 3 --retry-delay 2 "$AMULE_URL" -o "${TMP_DIR}/amule.tar.gz"
tar -xzf "${TMP_DIR}/amule.tar.gz" -C "${TMP_DIR}"

mkdir -p "${TARGET_FILES}/usr/bin" "${TARGET_FILES}/usr/share/amule" \
         "${TARGET_FILES}/etc/config" "${TARGET_FILES}/etc/init.d"

INSTALLED_BINS=0
for bin in amuled amulecmd amuleapi amuleweb; do
  BIN_PATH=$(find "${TMP_DIR}" -type f -name "$bin" | head -n 1 || true)
  if [ -n "$BIN_PATH" ]; then
    install -m 0755 "$BIN_PATH" "${TARGET_FILES}/usr/bin/${bin}"
    echo "已打包二进制: /usr/bin/${bin}"
    INSTALLED_BINS=$((INSTALLED_BINS + 1))
  fi
done

if [ "$INSTALLED_BINS" -eq 0 ]; then
  echo "::error::未在 aMule 压缩包中找到可执行文件，请检查上游压缩包结构"
  exit 1
fi

# 如有前端资源/语言目录一并拷贝
SHARE_DIR=$(find "${TMP_DIR}" -type d -name "amule" -path "*/share/*" | head -n 1 || true)
if [ -n "$SHARE_DIR" ]; then
  cp -a "${SHARE_DIR}/." "${TARGET_FILES}/usr/share/amule/"
fi

# 写入默认 UCI 配置（首次开机默认关闭，防止在未挂载数据盘前写入系统盘）
cat << 'EOF' > "${TARGET_FILES}/etc/config/amule"
config amule 'main'
	option enabled '0'
	option config_dir '/etc/amule'
	option download_dir '/mnt'
	option api_port '4711'
EOF

# 写入 OpenWrt procd 守护脚本（兼容 3.2.0 权限校验与 allowed-remote-dirs.dat）
cat << 'EOF' > "${TARGET_FILES}/etc/init.d/amule"
#!/bin/sh /etc/rc.common

START=96
STOP=10
USE_PROCD=1

start_service() {
	local enabled config_dir download_dir api_port
	config_load amule
	config_get_bool enabled main enabled 0
	[ "$enabled" -eq 1 ] || return 0
	[ -x /usr/bin/amuled ] || return 0

	config_get config_dir main config_dir '/etc/amule'
	config_get download_dir main download_dir '/mnt'
	config_get api_port main api_port '4711'

	mkdir -p "$config_dir"
	chmod 700 "$config_dir"

	# aMule 3.2.0 强制要求 allowed-remote-dirs.dat 放行允许操作的目录
	if [ ! -s "$config_dir/allowed-remote-dirs.dat" ]; then
		echo "$download_dir" > "$config_dir/allowed-remote-dirs.dat"
	fi
	chmod 600 "$config_dir/allowed-remote-dirs.dat"
	[ -f "$config_dir/amule.conf" ] && chmod 600 "$config_dir/amule.conf"

	procd_open_instance amuled
	procd_set_param command /usr/bin/amuled -c "$config_dir"
	procd_set_param respawn 3600 5 5
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance

	if [ -x /usr/bin/amuleapi ]; then
		procd_open_instance amuleapi
		procd_set_param command /usr/bin/amuleapi -c "$config_dir" -p "$api_port"
		procd_set_param respawn 3600 5 5
		procd_set_param stdout 1
		procd_set_param stderr 1
		procd_close_instance
	fi
}

service_triggers() {
	procd_add_reload_trigger "amule"
}
EOF
chmod 0755 "${TARGET_FILES}/etc/init.d/amule"
echo "aMule 3.2.0 离线集成完成（首次开机默认关闭）。"
