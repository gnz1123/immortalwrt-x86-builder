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

mkdir -p "${TARGET_FILES}/usr/bin" \
         "${TARGET_FILES}/usr/share/amule" \
         "${TARGET_FILES}/etc/config" \
         "${TARGET_FILES}/etc/init.d" \
         "${TARGET_FILES}/usr/share/luci/menu.d" \
         "${TARGET_FILES}/usr/share/rpcd/acl.d" \
         "${TARGET_FILES}/www/luci-static/resources/view/amule"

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

SHARE_DIR=$(find "${TMP_DIR}" -type d -name "amule" -path "*/share/*" | head -n 1 || true)
if [ -n "$SHARE_DIR" ]; then
  cp -a "${SHARE_DIR}/." "${TARGET_FILES}/usr/share/amule/"
fi

# 1. 默认 UCI 配置（首次开机默认关闭）
cat << 'EOF' > "${TARGET_FILES}/etc/config/amule"
config amule 'main'
	option enabled '0'
	option config_dir '/etc/amule'
	option download_dir '/mnt'
	option api_port '4711'
EOF

# 2. OpenWrt procd 守护脚本（支持 LuCI 保存并应用时自动重启/停止）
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
	if [ ! -s "$config_dir/allowed-remote-dirs.dat" ] || ! grep -qxF "$download_dir" "$config_dir/allowed-remote-dirs.dat" 2>/dev/null; then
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

reload_service() {
	stop
	start
}

service_triggers() {
	procd_add_reload_trigger "amule"
}
EOF
chmod 0755 "${TARGET_FILES}/etc/init.d/amule"

# 3. LuCI 菜单注册（挂载到 服务 -> aMule）
cat << 'EOF' > "${TARGET_FILES}/usr/share/luci/menu.d/luci-app-amule.json"
{
	"admin/services/amule": {
		"title": "aMule",
		"order": 60,
		"action": {
			"type": "view",
			"path": "amule/config"
		},
		"depends": {
			"acl": [ "luci-app-amule" ],
			"uci": { "amule": true }
		}
	}
}
EOF

# 4. rpcd ACL 权限声明
cat << 'EOF' > "${TARGET_FILES}/usr/share/rpcd/acl.d/luci-app-amule.json"
{
	"luci-app-amule": {
		"description": "Grant access to aMule configuration and status",
		"read": {
			"ubus": {
				"service": [ "list" ]
			},
			"uci": [ "amule" ]
		},
		"write": {
			"uci": [ "amule" ]
		}
	}
}
EOF

# 5. LuCI 原生 JS 视图页
cat << 'EOF' > "${TARGET_FILES}/www/luci-static/resources/view/amule/config.js"
'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require poll';

var callServiceList = rpc.declare({
	object: 'service',
	method: 'list',
	params: ['name'],
	expect: { '': {} }
});

function getStatus() {
	return callServiceList('amule').then(function(res) {
		var inst = (res && res.amule && res.amule.instances) ? res.amule.instances : {};
		return {
			amuled: !!(inst.amuled && inst.amuled.running),
			amuleapi: !!(inst.amuleapi && inst.amuleapi.running)
		};
	}).catch(function() {
		return { amuled: false, amuleapi: false };
	});
}

function renderStatus(status, port) {
	var badge = function(name, running) {
		return E('span', {
			'style': 'display:inline-block;margin-right:12px;font-weight:bold;color:' + (running ? '#2e7d32' : '#c62828')
		}, name + ': ' + (running ? '运行中' : '未运行'));
	};

	var nodes = [
		badge('amuled 核心', status.amuled),
		badge('amuleapi Web', status.amuleapi)
	];

	if (status.amuleapi) {
		nodes.push(E('a', {
			'class': 'btn cbi-button cbi-button-apply',
			'href': 'http://' + window.location.hostname + ':' + (port || '4711'),
			'target': '_blank',
			'rel': 'noopener noreferrer',
			'style': 'margin-left:8px;'
		}, '打开 aMule Web UI (:' + (port || '4711') + ')'));
	}

	return E('div', { 'style': 'padding:8px 0;' }, nodes);
}

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('amule'),
			getStatus()
		]);
	},

	render: function(data) {
		var status = data[1];
		var port = uci.get('amule', 'main', 'api_port') || '4711';

		var m = new form.Map('amule', 'aMule 3.2.0',
			'静态无头版 eD2k / Kad 下载器。建议将配置与下载目录指向外置数据盘（如 /mnt/sdb1），避免占用系统盘空间。');

		var s = m.section(form.TypedSection);
		s.anonymous = true;
		s.render = function() {
			poll.add(function() {
				return getStatus().then(function(st) {
					var el = document.getElementById('amule_status_box');
					var curPort = uci.get('amule', 'main', 'api_port') || '4711';
					if (el) {
						el.innerHTML = '';
						el.appendChild(renderStatus(st, curPort));
					}
				});
			});
			return E('div', { 'class': 'cbi-section', 'id': 'amule_status_box' }, renderStatus(status, port));
		};

		s = m.section(form.NamedSection, 'main', 'amule', '基础设置');
		s.addremove = false;

		var o = s.option(form.Flag, 'enabled', '启用 aMule');
		o.rmempty = false;

		o = s.option(form.Value, 'config_dir', '配置目录', '存放 amule.conf 与权限文件，建议放数据盘（如 /mnt/sdb1/amule_cfg）');
		o.default = '/etc/amule';
		o.rmempty = false;

		o = s.option(form.Value, 'download_dir', '允许下载/共享目录', '自动写入 3.2.0 必需的 allowed-remote-dirs.dat');
		o.default = '/mnt';
		o.rmempty = false;

		o = s.option(form.Value, 'api_port', 'Web UI / API 端口', '默认 4711，保存并应用后可通过上方按钮直接访问');
		o.datatype = 'port';
		o.default = '4711';
		o.rmempty = false;

		return m.render();
	}
});
EOF

echo "aMule 3.2.0 与 LuCI 网页设置页集成完成（首次开机默认关闭）。"
