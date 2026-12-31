#!/bin/bash
# SPDX-License-Identifier: MIT
# OpenWRT-CI-X86 插件源码安装脚本
#
# 插件来源优先级：
#   1. 用户提供的仓库清单
#   2. lede / luci feed 自带（无需克隆，直接写 CONFIG 即可）
#   3. 用户清单缺失时自行检索补充
#
# 依赖说明：
#   - PassWall / PassWall2 依赖 openwrt-passwall-packages（已一并安装）
#   - iStore 商店依赖 luci-lib-taskd / taskd / luci-lib-xterm（istore 仓库自带）
#   - 易有云依赖 linkease 二进制 + luci-lib-linkeasefile（nas-packages 系列仓库）
set -e

PACKAGE_DIR="./package"
mkdir -p "$PACKAGE_DIR"

# ---------- 清除构建缓存恢复出的 host ruby ----------
# 缓存（staging_dir/host*）会把上一轮装进 hostpkg 的 ruby 一并恢复。本轮 ruby [host]
# 在全新 build_dir 里 configure 时会把这份缓存 ruby 选作 BASERUBY；若其状态异常
# （如仓库改名后跨路径恢复），它加载不了自带标准库 optparse，构建必死在
# .revision.time 步（2026-11-02 两轮构建同签名失败：
# tool/file2lastrev.rb: cannot load such file -- optparse (LoadError)）。
# 本地已验证：无现成 ruby 时 configure 回退 miniruby 自举、构建正常。
# 故在编译前删掉缓存中的 ruby 本体与库，强制本轮重编一份干净的；
# 本步在缓存恢复之后、编译开始之前运行，时机正好。
rm -f ./staging_dir/hostpkg/bin/ruby ./staging_dir/hostpkg/bin/rake \
      ./staging_dir/hostpkg/bin/gem ./staging_dir/hostpkg/bin/irb \
      ./staging_dir/hostpkg/bin/erb ./staging_dir/hostpkg/bin/rdoc \
      ./staging_dir/hostpkg/bin/ri ./staging_dir/hostpkg/bin/bundle \
      ./staging_dir/hostpkg/bin/bundler ./staging_dir/hostpkg/bin/racc \
      ./staging_dir/hostpkg/bin/rbs ./staging_dir/hostpkg/bin/rdbg
rm -rf ./staging_dir/hostpkg/lib/ruby ./staging_dir/hostpkg/lib/libruby* \
       ./staging_dir/hostpkg/include/ruby-* ./staging_dir/hostpkg/share/ri
rm -f ./staging_dir/hostpkg/lib/pkgconfig/ruby*.pc
echo ">> 已清除缓存中的 host ruby（避免 BASERUBY 加载 optparse 失败）"

# ---------- 按 lede 锁定版本重装缓存中的 tools/gnulib ----------
# 缓存（staging_dir/host*）会把旧版 gnulib 工具树一并恢复，而 tools 的
# 总 stamp（staging_dir/host/stamp/.tools_compile_*）在缓存恢复后被统一
# touch，timestamp.pl 判定已最新，make 从不按当前 lede 源码重编 tools。
# 2026-11-13 lede 把 tools/gnulib 换回 stable-202507（2026.07.04~b22f5a30）
# 后，缓存里 2024 年 stable-202401 旧树一直被一轮轮带下来；2026-11-17
# lede 又把 gettext-full 升 0.24.2 对齐新 gnulib，其自带
# gnulib-local/lib/exitfail.h.diff 只认新版 exitfail.h、打旧版必 FAILED，
# #131 三次 attempt 同签名全灭（本地 dry-run 复现：打新版通过、打旧版
# FAILED）。2026-11-17 的第一版修复只删 staging 里的 gnulib 树和
# .gnulib_* stamp，但 tools 根本没有单包 stamp（只有总 stamp），树删了
# 却没人重编，#132 改死在「GNULIB_SRCDIR is set but does not point to
# an existing directory」——删而不装，是第一版的错。
# 本版改为照 lede tools/gnulib/Makefile 的 Host/Install 原地重装：解析
# 其 PKG_VERSION 与 PKG_MIRROR_HASH，从 OpenWrt 官方源镜像下载同一源码
# 包并校验 sha256（与构建系统同源同哈希），整树装进
# staging_dir/host/share/gnulib、m4 装进 share/aclocal、重建
# bin/gnulib-tool 软链；版本随 lede 锁定值走，以后换版自动跟上。任一步
# 失败则退回慢办法：删 tools 总 stamp，让 make 编译阶段整段重编 tools
# 兜底。本步在缓存恢复之后、编译开始之前运行，时机正好。
refresh_gnulib() {
	local mk="./tools/gnulib/Makefile" ver="" hash="" src="" tmp=""
	ver=$(sed -n 's/^PKG_VERSION:=//p' "$mk" | head -1)
	hash=$(sed -n 's/^PKG_MIRROR_HASH:=//p' "$mk" | head -1)
	src="gnulib-${ver}.tar.zst"
	if [ -z "$ver" ] || [ -z "$hash" ]; then
		echo ">> gnulib 重装：无法解析 tools/gnulib 版本，改走删 stamp 重编 tools"
		rm -f ./staging_dir/host/stamp/.tools_compile*
		return 0
	fi
	if [ ! -f "./dl/$src" ]; then
		curl -fsSL --connect-timeout 20 --max-time 300 \
			-o "./dl/$src" "https://sources.openwrt.org/$src" \
			|| curl -fsSL --connect-timeout 20 --max-time 300 \
				-o "./dl/$src" "https://mirror2.openwrt.org/sources/$src" \
			|| true
	fi
	if [ ! -f "./dl/$src" ] \
		|| [ "$(sha256sum "./dl/$src" 2>/dev/null | cut -d' ' -f1)" != "$hash" ]; then
		echo ">> gnulib 重装：源码包下载/校验失败，改走删 stamp 重编 tools"
		rm -f "./dl/$src"
		rm -f ./staging_dir/host/stamp/.tools_compile*
		return 0
	fi
	tmp="./tmp/.gnulib-refresh"
	rm -rf "$tmp"
	mkdir -p "$tmp"
	if ! tar --zstd -xf "./dl/$src" -C "$tmp" --strip-components 1; then
		echo ">> gnulib 重装：解包失败，改走删 stamp 重编 tools"
		rm -rf "$tmp"
		rm -f ./staging_dir/host/stamp/.tools_compile*
		return 0
	fi
	# 与 lede Host/Uninstall + Host/Install 等价的原地重装
	rm -rf ./staging_dir/host/share/gnulib ./staging_dir/host/bin/gnulib-tool
	rm -f ./staging_dir/host/share/aclocal/gl_*.m4
	mkdir -p ./staging_dir/host/share/aclocal ./staging_dir/host/share/gnulib \
		./staging_dir/host/bin
	cp "$tmp"/m4/*.m4 ./staging_dir/host/share/aclocal/ || {
		echo ">> gnulib 重装：拷贝 m4 失败，改走删 stamp 重编 tools"
		rm -rf "$tmp"
		rm -f ./staging_dir/host/stamp/.tools_compile*
		return 0
	}
	cp -r "$tmp"/. ./staging_dir/host/share/gnulib/ || {
		echo ">> gnulib 重装：拷贝源码树失败，改走删 stamp 重编 tools"
		rm -rf "$tmp"
		rm -f ./staging_dir/host/stamp/.tools_compile*
		return 0
	}
	ln -sf ../share/gnulib/gnulib-tool ./staging_dir/host/bin/gnulib-tool || {
		echo ">> gnulib 重装：建软链失败，改走删 stamp 重编 tools"
		rm -rf "$tmp"
		rm -f ./staging_dir/host/stamp/.tools_compile*
		return 0
	}
	rm -rf "$tmp"
	echo ">> 已按 lede 锁定版本重装 gnulib 工具（$ver）"
}
refresh_gnulib

# 克隆完整仓库到 ./package/<name>，自动清理旧目录
clone_pkg() {
	local name="$1" repo="$2" branch="$3" nomk="${4:-}" attempt=""
	echo "=================================================="
	echo ">> 安装插件源码: $name"
	echo ">> 仓库: https://github.com/$repo.git (分支: $branch)"
	rm -rf "$PACKAGE_DIR/$name"
	for attempt in 1 2 3; do
		if timeout 300 git clone -q --depth=1 --single-branch --branch "$branch" \
			"https://github.com/$repo.git" "$PACKAGE_DIR/$name"; then
			break
		fi
		rm -rf "$PACKAGE_DIR/$name"
		[ "$attempt" = "3" ] && { echo "!! 克隆失败（三次）: $name"; exit 1; }
		echo ">> 克隆失败重试（第 ${attempt} 次）: $name"
		sleep 10
	done
	echo ">> $name 上游 HEAD: $(git -C "$PACKAGE_DIR/$name" rev-parse --short HEAD 2>/dev/null || echo 未知)"
	# 终局校验（2026-12-31 审计）：上游改结构时包会静默消失、构建全绿。
	# 单包仓库根目录必须有 Makefile；多包仓库（nomk）至少要有子包 Makefile。
	if [ "$nomk" = "nomk" ]; then
		if [ -z "$(find "$PACKAGE_DIR/$name" -maxdepth 3 -name Makefile -print -quit 2>/dev/null)" ]; then
			echo "!! $name 克隆后找不到任何 Makefile，上游结构可能已变，终止构建"
			exit 1
		fi
	elif [ ! -f "$PACKAGE_DIR/$name/Makefile" ]; then
		echo "!! $name 根目录无 Makefile，上游结构可能已变，终止构建"
		exit 1
	fi
}

# 从大仓库中提取指定子目录到 ./package/<name>
extract_dir() {
	local src="$1" dest="$2"
	if [ ! -d "$src" ]; then
		echo "!! 提取失败，源目录不存在: $src"
		exit 1
	fi
	rm -rf "$PACKAGE_DIR/$dest"
	cp -rf "$src" "$PACKAGE_DIR/$dest"
	if [ ! -f "$PACKAGE_DIR/$dest/Makefile" ]; then
		echo "!! 提取后无 Makefile: $dest（源 $src），上游结构可能已变，终止构建"
		exit 1
	fi
	echo ">> 提取: $src -> $PACKAGE_DIR/$dest"
}

# ---------- 科学上网：PassWall / PassWall2 / OpenClash ----------
# openwrt-passwall 仓库根无 Makefile（多包仓库），需提取子目录到 package/<包名>，
# 目录名与包名一致时才会覆盖 lede feed 自带旧版（lucky 已验证此机制）。
# 依赖包 monorepo：全部子目录提取，确保 passwall 全家桶均为 Openwrt-Passwall 官方最新。
clone_pkg openwrt-passwall-src Openwrt-Passwall/openwrt-passwall main nomk
extract_dir "$PACKAGE_DIR/openwrt-passwall-src/luci-app-passwall" luci-app-passwall
rm -rf "$PACKAGE_DIR/openwrt-passwall-src"

clone_pkg openwrt-passwall2-src Openwrt-Passwall/openwrt-passwall2 main nomk
extract_dir "$PACKAGE_DIR/openwrt-passwall2-src/luci-app-passwall2" luci-app-passwall2
rm -rf "$PACKAGE_DIR/openwrt-passwall2-src"

clone_pkg openwrt-passwall-packages-src Openwrt-Passwall/openwrt-passwall-packages main nomk
for sub in "$PACKAGE_DIR/openwrt-passwall-packages-src"/*/; do
	name=$(basename "$sub")
	[ -f "$sub/Makefile" ] || continue
	extract_dir "${sub%/}" "$name"
	# 自动清理 feed 同名包（2026-12-31 审计：手写清单漏了 smartdns，
	# 同名重复定义靠 OVERRIDE 蒙对；上游新增同名包时同理自动清）
	rm -rf "./package/feeds/packages/net/$name" "./feeds/packages/net/$name"
done
rm -rf "$PACKAGE_DIR/openwrt-passwall-packages-src"

# 移除 lede feed 自带旧版 passwall 全家桶（界面 + 依赖），
# 避免同名包覆盖官方最新版（xray-core 26.6.1 -> 26.9.9 等）
rm -rf ./package/feeds/luci/applications/luci-app-passwall \
	./feeds/luci/applications/luci-app-passwall \
	./package/feeds/packages/net/xray-core ./feeds/packages/net/xray-core \
	./package/feeds/packages/net/sing-box ./feeds/packages/net/sing-box \
	./package/feeds/packages/net/hysteria ./feeds/packages/net/hysteria \
	./package/feeds/packages/net/chinadns-ng ./feeds/packages/net/chinadns-ng \
	./package/feeds/packages/net/dns2socks ./feeds/packages/net/dns2socks \
	./package/feeds/packages/net/geoview ./feeds/packages/net/geoview \
	./package/feeds/packages/net/ipt2socks ./feeds/packages/net/ipt2socks \
	./package/feeds/packages/net/microsocks ./feeds/packages/net/microsocks \
	./package/feeds/packages/net/naiveproxy ./feeds/packages/net/naiveproxy \
	./package/feeds/packages/net/shadow-tls ./feeds/packages/net/shadow-tls \
	./package/feeds/packages/net/shadowsocks-rust ./feeds/packages/net/shadowsocks-rust \
	./package/feeds/packages/net/shadowsocksr-libev ./feeds/packages/net/shadowsocksr-libev \
	./package/feeds/packages/net/smartdns ./feeds/packages/net/smartdns \
	./package/feeds/packages/net/simple-obfs ./feeds/packages/net/simple-obfs \
	./package/feeds/packages/net/tcping ./feeds/packages/net/tcping \
	./package/feeds/packages/net/v2ray-geodata ./feeds/packages/net/v2ray-geodata \
	./package/feeds/packages/net/v2ray-plugin ./feeds/packages/net/v2ray-plugin \
	./package/feeds/packages/net/xray-plugin ./feeds/packages/net/xray-plugin \
	2>/dev/null || true
echo ">> 已用 Openwrt-Passwall 官方最新全家桶，并移除 lede feed 同名旧版"

# ---------- OpenClash（vernesong 官方源） ----------
# 仓库根无 Makefile，提取 luci-app-openclash 子目录到 package/<包名>，
# 并移除 lede feed 自带旧版，保证用官方 master 最新（0.47.156+）。
# 注：clash / clash-meta 内核不在固件内，首次运行在 OpenClash 界面「内核下载」获取
# （可先用 PassWall 代理保证能下载）。
clone_pkg openclash-src vernesong/OpenClash master nomk
extract_dir "$PACKAGE_DIR/openclash-src/luci-app-openclash" luci-app-openclash
rm -rf "$PACKAGE_DIR/openclash-src"
rm -rf ./package/feeds/luci/applications/luci-app-openclash \
	./feeds/luci/applications/luci-app-openclash \
	2>/dev/null || true
echo ">> 已用 OpenClash 官方最新版，并移除 lede feed 自带旧版"

# ---------- Argon 主题与主题设置 ----------
clone_pkg luci-theme-argon jerrykuku/luci-theme-argon master
clone_pkg luci-app-argon-config jerrykuku/luci-app-argon-config master
# 注意：这两个包【不要】删 lede feed 同名版（经 2026-10-15 发布固件的 rootfs 实测）：
# jerrykuku 的 luci-app-argon-config 仓库没有 po 目录，其简体中文目录
# argon-config.zh-cn.lmo 来自 feed 版定义的 luci-i18n-argon-config-zh-cn 包；
# 应用本体由构建系统的 OVERRIDE 机制自动用克隆版覆盖 feed 版（发布 .config 的
# CONFIG_OVERRIDE_PKGS 已含 luci-app-argon-config / luci-theme-argon）。
# 此前一版曾加过删除 feed 的两行，会导致主题设置页失去中文，已撤销。
# 只保留 Argon 的兜底（2026-11-09）：design 主题不在 Config 配置内、由其它
# 组件带入，其首启脚本 30_luci-theme-design 会在配置里没登记过它时把默认
# 主题抢成 design（全新配置首启即中招，2026-11-09 用户实机遇到）。这里摘
# 掉该脚本抢默认的一行（主题登记行保留）；默认主题另由
# Files/etc/uci-defaults/99z-force-argon 在首启最后钉死为 Argon。
DESIGN_DEF=./feeds/luci/themes/luci-theme-design/root/etc/uci-defaults/30_luci-theme-design
if [ -f "$DESIGN_DEF" ]; then
	sed -i '/set luci\.main\.mediaurlbase=\/luci-static\/design/d' "$DESIGN_DEF"
	if grep -q "mediaurlbase=/luci-static/design" "$DESIGN_DEF"; then
		echo "!! design 首启脚本的抢默认行未摘除干净，终止构建"
		exit 1
	else
		echo ">> design 主题首启抢默认已摘除（默认主题钉死 Argon）"
	fi
fi

# ---------- 消息推送 ----------
# 全能推送
clone_pkg luci-app-pushbot zzsj0928/luci-app-pushbot master
rm -rf ./package/feeds/luci/applications/luci-app-pushbot ./feeds/luci/applications/luci-app-pushbot
# 微信推送（原 ServerChan，仓库已更名）
clone_pkg luci-app-wechatpush tty228/luci-app-wechatpush master
# lede luci feed 自带旧版 luci-app-wechatpush（及旧名 luci-app-serverchan），
# 不移除会与 tty228 官方版同名重复定义，此前未清理，导致可能仍用 feed 旧版。
rm -rf ./package/feeds/luci/applications/luci-app-wechatpush ./feeds/luci/applications/luci-app-wechatpush
rm -rf ./package/feeds/luci/applications/luci-app-serverchan ./feeds/luci/applications/luci-app-serverchan
echo ">> 已用 tty228 官方版 wechatpush，并移除 lede feed 同名旧版"

# ---------- 网络工具 ----------
# ddns-go：sirpdboy 仓库根无 Makefile（根目录下是 ddns-go/ 与 luci-app-ddns-go/ 两个子包），
# 此前整仓克隆到 package/luci-app-ddns-go 且未提取子目录、未移除 feed 同名版，
# 实际生效的是 lede feed 版。改为与 passwall/lucky 相同的 extract_dir 方式落地，
# 并移除 feed 的 luci 界面包与 packages 的 ddns-go 核心包，保证用克隆版。
clone_pkg luci-app-ddns-go-src sirpdboy/luci-app-ddns-go main nomk
extract_dir "$PACKAGE_DIR/luci-app-ddns-go-src/ddns-go" ddns-go
extract_dir "$PACKAGE_DIR/luci-app-ddns-go-src/luci-app-ddns-go" luci-app-ddns-go
rm -rf "$PACKAGE_DIR/luci-app-ddns-go-src"
rm -rf ./package/feeds/luci/applications/luci-app-ddns-go ./feeds/luci/applications/luci-app-ddns-go
rm -rf ./package/feeds/packages/net/ddns-go ./feeds/packages/net/ddns-go
echo ">> 已用 sirpdboy 官方版 ddns-go（子目录提取），并移除 lede feed 同名旧版"
# sirpdboy 核心包两处上游瑕疵，就地修正：
# 1) 其 Makefile 把版本注入写成 GO_PKG_LDFLAGS_X:=main.Version（大写 V），而
#    ddns-go 源码里变量是小写 main.version（默认 "DEV"），-X 注入落空，
#    二进制版本恒为 DEV：界面显示 vDEV、检查更新也无从比对。feed 版为小写，改回。
# 2) 自带默认配置 enabled '0'，但界面表单默认显示已启用，首次开机不点
#    「保存并应用」服务永不启动（界面恒显示未运行）。默认改为启用；
#    已保存过配置者升级时 conffiles 保留其配置，不受影响。
sed -i 's/GO_PKG_LDFLAGS_X:=main\.Version=/GO_PKG_LDFLAGS_X:=main.version=/' "$PACKAGE_DIR/ddns-go/Makefile"
grep -q '^GO_PKG_LDFLAGS_X:=main\.version=' "$PACKAGE_DIR/ddns-go/Makefile" || { echo "!! ddns-go 版本注入修正未命中，终止构建"; exit 1; }
# 3) 同一 Makefile 还多了一行 GO_PKG_LDFLAGS:=$(GO_PKG_LDFLAGS_X)（feed 版没有）：
#    golang-package.mk 拼的是「$(GO_PKG_LDFLAGS) + patsubst(-X, GO_PKG_LDFLAGS_X)」，
#    结果变成 -ldflags "main.version=6.17.7 -X main.version=6.17.7"，带头的裸 token
#    让链接器停在那里、后面的 -X 被丢弃——这就是只改大小写仍恒 DEV 的原因
#    （26.11.02 / 26.11.03 固件二进制均实证无版本号）。整行删掉，与 feed 版一致；
#    本地已按 golang-package.mk 公式模拟：删后 -ldflags 为干净的 "-X main.version=…"。
sed -i '/^GO_PKG_LDFLAGS:=$(GO_PKG_LDFLAGS_X)$/d' "$PACKAGE_DIR/ddns-go/Makefile"
if grep -q '^GO_PKG_LDFLAGS:=$(GO_PKG_LDFLAGS_X)$' "$PACKAGE_DIR/ddns-go/Makefile"; then
	echo "!! ddns-go 多余 GO_PKG_LDFLAGS 行未删掉，终止构建"; exit 1
fi
# 4) 界面包「重置账户密码」按钮第一步要以 LuCI 会话执行 /usr/bin/ddns-go
#    -resetPassword，但其 rpcd ACL 只给了 init.d 等几个路径的 exec、漏了本体，
#    点了必报「没有权限」（2026-11-03 用户实机复现）。给 ACL 补上本体 exec；
#    本地已验证补后 JSON 合法。
DDNS_ACL="$PACKAGE_DIR/luci-app-ddns-go/root/usr/share/rpcd/acl.d/luci-app-ddns-go.json"
if ! grep -q '"/usr/bin/ddns-go"' "$DDNS_ACL"; then
	sed -i 's#"/etc/init.d/ddns-go": \[ "exec" \],#&\n\t\t\t\t"/usr/bin/ddns-go": [ "exec" ],#' "$DDNS_ACL"
fi
grep -q '"/usr/bin/ddns-go": \[ "exec" \]' "$DDNS_ACL" || { echo "!! ddns-go ACL 补 exec 未命中，终止构建"; exit 1; }
sed -i "s/option enabled '0'/option enabled '1'/" "$PACKAGE_DIR/ddns-go/files/ddns-go.conf"
grep -q "option enabled '1'" "$PACKAGE_DIR/ddns-go/files/ddns-go.conf" || { echo "!! ddns-go 默认启用修正未命中，终止构建"; exit 1; }
echo ">> 已修正 ddns-go 版本注入（main.version）与默认启用"
# lucky：官方 gdy666 仓库（程序 + 界面两个子包，均取 main 最新；
# 程序本体版本构建时由文末 bump_latest 按 gdy666/lucky 最新 Release 自动追新）
# 程序包 lucky/（装 /etc/init.d/lucky）
# 界面包 luci-app-lucky/（仅装 luckyarch，不装 init.d，避免文件冲突）
clone_pkg luci-app-lucky-src gdy666/luci-app-lucky main nomk
extract_dir "$PACKAGE_DIR/luci-app-lucky-src/lucky" lucky
extract_dir "$PACKAGE_DIR/luci-app-lucky-src/luci-app-lucky" luci-app-lucky
rm -rf "$PACKAGE_DIR/luci-app-lucky-src"
# 移除 lede feed 同名源，避免与 gdy666 最新版冲突：
#   feeds/packages/net/lucky  （旧版 2.17.8，同名包覆盖导致用不上最新版）
#   feeds/luci/applications/luci-app-lucky  （界面包也安装 /etc/init.d/lucky，
#     与 lucky 程序包重复安装同一文件 -> opkg check_data_file_clashes 冲突）
rm -rf ./package/feeds/packages/net/lucky ./feeds/packages/net/lucky
rm -rf ./package/feeds/luci/applications/luci-app-lucky ./feeds/luci/applications/luci-app-lucky
echo ">> 已用 gdy666 官方版 lucky（版本构建时自动追新），并移除 lede feed 同名旧源"
# IP 限速（x86 专用）
clone_pkg luci-app-eqosplus sirpdboy/luci-app-eqosplus main
rm -rf ./package/feeds/luci/applications/luci-app-eqosplus ./feeds/luci/applications/luci-app-eqosplus
# 按 IP 分流量统计 BandwidthD（2026-11-08 用户要求加入）：界面包用作者
# AlexZhuo 官方仓库（单包仓库、根目录即包目录，同 luci-theme-argon 接法；
# bleachwrt 等第三方固件内置的就是这个包）；守护包 bandwidthd 2.0.1-35
# 在 packages feed 内（依赖 libgd/libpcap1 由构建自动拉），只在
# Config/X86.txt 启用，不在此克隆。luci feed 无同名界面包，无需删同名源。
# 上游默认子网 192.168.1.0/24 与本机 LAN 不符，默认配置改经
# Files/etc/config/bandwidthd 注入为 10.0.1.0/24。
clone_pkg luci-app-bandwidthd AlexZhuo/luci-app-bandwidthd master
# 数据持久化（2026-11-08 用户要求：固定位置、重启不清零、保留 13 个月）：
# feed 的 init 把数据目录写死在 /tmp/bandwidthd（tmpfs，重启全丢），改到
# 数据盘 /mnt/sdb2/tongji（init 内共 3 处引用：建目录/拷图、/htdocs 与
# /www/bandwidthd 两条软链，一并替换）。落盘与恢复靠 Files 配置里开启的
# output_cdf/recover_cdf；每晚 HUP 轮转与 13 个月超期清理见
# Files/etc/crontabs/root 与 Files/etc/bandwidthd-prune.sh。
sed -i 's|/tmp/bandwidthd|/mnt/sdb2/tongji|g' ./feeds/packages/utils/bandwidthd/files/bandwidthd.init
if grep -q "/mnt/sdb2/tongji" ./feeds/packages/utils/bandwidthd/files/bandwidthd.init \
	&& ! grep -q "/tmp/bandwidthd" ./feeds/packages/utils/bandwidthd/files/bandwidthd.init; then
	echo ">> bandwidthd 数据目录已改为 /mnt/sdb2/tongji（持久化）"
else
	echo "!! bandwidthd init 数据目录替换未完全命中，终止构建"
	exit 1
fi
# 工作目录补丁（2026-11-09 实机定位）：守护进程写图走 ./htdocs/ 前缀（靠
# /htdocs 软链进数据目录），但写 CDF 用无前缀相对文件名、按进程工作目录
# 落盘；procd 的工作目录是 /，CDF 会掉进根目录（刷机即失、清理脚本也够
# 不着，实机 find 已证）。给启动命令包一层：先 cd 进数据目录再 exec，
# 并建 htdocs 自链接保住画图路径（图仍经 ./htdocs/ 落回数据目录）。
# 实机同补丁验证通过：进程 cwd 为 /mnt/sdb2/tongji、CDF 在目录内持续增长。
sed -i 's#procd_set_param command /usr/sbin/bandwidthd#procd_set_param command /bin/sh -c "cd /mnt/sdb2/tongji || exit 1; [ -e htdocs ] || ln -s . htdocs; exec /usr/sbin/bandwidthd"#' ./feeds/packages/utils/bandwidthd/files/bandwidthd.init
if grep -q 'cd /mnt/sdb2/tongji' ./feeds/packages/utils/bandwidthd/files/bandwidthd.init; then
	echo ">> bandwidthd 启动工作目录已钉到 /mnt/sdb2/tongji（CDF 落盘位置修正）"
else
	echo "!! bandwidthd 启动命令包装未命中，终止构建"
	exit 1
fi
# WAN 每日/每月总流量统计 wanstats（2026-11-09 用户要求，与上面原版
# luci-app-bandwidthd 并存、互不依赖）：独立子包 luci-app-wanstats 在
# 自有仓库 qjt0409/luci-app-bandwidthd 的子目录里，照 ddns-go 的接法
# 克隆整仓后只提取子包、删源目录（整仓根目录是含 bandwidthd 配置页
# 的整包 luci-app-bandwidthd 2.1.0，与原版同名，不能进 package 树）。
# 按 Padavan rstats 方式统计 WAN 口每日/每月总量，统计接口可选
# （默认 auto 跟随 wan）；默认数据目录经 Files/etc/config/wanstats
# 注入为 /mnt/sdb2/tongji-wan，保存 13 个月、超期自动删除。
clone_pkg luci-app-bandwidthd-src qjt0409/luci-app-bandwidthd main nomk
extract_dir "$PACKAGE_DIR/luci-app-bandwidthd-src/luci-app-wanstats" luci-app-wanstats
rm -rf "$PACKAGE_DIR/luci-app-bandwidthd-src"

# ---------- 文件列表：Alist（已按用户要求移除，不编译） ----------

# ---------- iStore 应用商店（大仓库按需提取） ----------
clone_pkg istore-src linkease/istore main nomk
for d in luci-app-store luci-lib-taskd luci-lib-xterm taskd; do
	extract_dir "$PACKAGE_DIR/istore-src/luci/$d" "$d"
done
# iStore 前端语言由 i18n.translate("istore_vue_lang") 决定，
# 未翻译时默认 en。注入 po 翻译让前端使用中文。
mkdir -p "$PACKAGE_DIR/luci-app-store/po/zh-cn"
if [ ! -f "$PACKAGE_DIR/luci-app-store/po/zh-cn/app.po" ]; then
cat > "$PACKAGE_DIR/luci-app-store/po/zh-cn/app.po" <<'PO'
msgid ""
msgstr ""
"Content-Type: text/plain; charset=UTF-8\n"
"Language: zh-cn\n"

msgid "istore_vue_lang"
msgstr "zh-cn"
PO
fi
# 修复 iStore 本体中文目录缺失（实测发布固件里只有 iStore.zh-tw.lmo、无 zh-cn）：
# luci-app-store 的正式翻译在 src/po/zh-cn/iStore.po，但其 src/Makefile 的
# 安装循环直接用语言代码当目录名（zh_Hans），不走 luci.mk 的 zh-cn 别名映射，
# 导致简体目录永远生成不了。把该 po 复制一份到根 po/zh-cn/，让标准
# luci-i18n-store-zh-cn 包按 luci.mk 规则生成正确的 iStore.zh-cn.lmo。
if [ -f "$PACKAGE_DIR/luci-app-store/src/po/zh-cn/iStore.po" ]; then
	cp "$PACKAGE_DIR/luci-app-store/src/po/zh-cn/iStore.po" \
		"$PACKAGE_DIR/luci-app-store/po/zh-cn/iStore.po"
	echo ">> 已补入 iStore.po 到根 po/zh-cn（生成 iStore.zh-cn.lmo）"
fi
rm -rf "$PACKAGE_DIR/istore-src"

# ---------- 容器：Dockerman 中文前端 + Docker Engine API 库（参照 qjt0409/openwrt 方案） ----------
# - luci-app-dockerman：lisaac/luci-app-dockerman（dockerman 原作者维护，中文界面；
#   仓库根无 Makefile，需提取 applications/luci-app-dockerman 子目录；
#   Makefile 已自动依赖 luci-lib-docker / docker / dockerd / luci-compat / luci-lib-ip / ttyd；
#   controller 原生注册顶级 admin/docker 菜单 order 40）
# - luci-lib-docker：lisaac/luci-lib-docker（Docker Engine API 库，dockerman 运行必需；
#   仓库结构 collections/luci-lib-docker，需提取）
# 先移除 lede feed 自带同名旧版（luci-app-dockerman / luci-lib-docker），避免同名包重复定义。
rm -rf ./package/feeds/luci/applications/luci-app-dockerman ./feeds/luci/applications/luci-app-dockerman
rm -rf ./package/feeds/luci/applications/luci-lib-docker ./feeds/luci/applications/luci-lib-docker
clone_pkg luci-app-dockerman-src lisaac/luci-app-dockerman master nomk
extract_dir "$PACKAGE_DIR/luci-app-dockerman-src/applications/luci-app-dockerman" luci-app-dockerman
rm -rf "$PACKAGE_DIR/luci-app-dockerman-src"
clone_pkg luci-lib-docker-src lisaac/luci-lib-docker master nomk
extract_dir "$PACKAGE_DIR/luci-lib-docker-src/collections/luci-lib-docker" luci-lib-docker
rm -rf "$PACKAGE_DIR/luci-lib-docker-src"

# ---------- 磁盘管理 Diskman（lisaac 官方源，原走 lede luci feed 旧版） ----------
# 与 dockerman 同为 lisaac 仓库群：根无 Makefile，提取 applications/luci-app-diskman；
# 依赖 parted/e2fsprogs/smartmontools/blkid 均由 lede packages feed 提供，无需额外处理。
rm -rf ./package/feeds/luci/applications/luci-app-diskman ./feeds/luci/applications/luci-app-diskman
clone_pkg luci-app-diskman-src lisaac/luci-app-diskman master nomk
extract_dir "$PACKAGE_DIR/luci-app-diskman-src/applications/luci-app-diskman" luci-app-diskman
rm -rf "$PACKAGE_DIR/luci-app-diskman-src"
echo ">> 已用 lisaac 官方版 luci-app-diskman，并移除 lede feed 同名旧版"

# ---------- 易有云 LinkEase（大仓库按需提取） ----------
clone_pkg nas-packages linkease/nas-packages master nomk
for d in linkease linkease-common-bin; do
	extract_dir "$PACKAGE_DIR/nas-packages/network/services/$d" "$d"
done
rm -rf "$PACKAGE_DIR/nas-packages"

clone_pkg nas-packages-luci linkease/nas-packages-luci main nomk
for d in luci-app-linkease luci-lib-linkeasefile; do
	extract_dir "$PACKAGE_DIR/nas-packages-luci/luci/$d" "$d"
done
rm -rf "$PACKAGE_DIR/nas-packages-luci"

# ---------- OAF 行为管理（appfilter 用户态 + oaf 内核模块 + luci 界面） ----------
clone_pkg OpenAppFilter destan19/OpenAppFilter master nomk

# 安全校验：lede 自带 OAF 残留会导致 kconfig 重复符号（递归依赖错误）
CONFLICT=$(find ./feeds ./package/feeds -maxdepth 4 -type d \( -name "open-app-filter" -o -name "luci-app-appfilter" \) 2>/dev/null)
if [ -n "$CONFLICT" ]; then
	echo "!! 检测到 lede 自带 OAF 残留，请确认 core.yml 已移除 feeds/packages/net/open-app-filter 与 feeds/luci/applications/luci-app-appfilter"
	echo "!! 残留目录: $CONFLICT"
	exit 1
fi

# ---------- 构建时自动追新（解决“包装仓库 PKG_VERSION 写死”问题） ----------
# 背景：clone_pkg 拉的只是“包装仓库”的最新代码，应用本体版本由各包装仓库
# Makefile 里的 PKG_VERSION 写死，并按该版本下载 tarball / 预编译二进制。
# 上游发新版后，包装维护者不改版本就不会变新（lede feed 的包同理）。
# 处理：构建时查询上游 GitHub 最新 Release，自动升版本并把 hash 置 skip
# （lucky 上游本来就用 skip；hash 校验让位于版本自动跟随）。
# 原则：查询失败 / 限流 / tag 格式异常 / 联动数据缺失时，一律保留原版本
# 继续构建——追新失败绝不让构建失败（本脚本 set -e，函数全程防退出）。
# 已核实无需追新的包（2026-11-01 逐个查过 Makefile 与上游）：
#   dns2socks / shadowsocksr-libev：源码直接内嵌在包装仓库 src/ 里，构建不
#     下载，且上游已停发新版（2.1 / 2.5.6 即最终版）；
#   tcping / simple-obfs：git 包，其 PKG_SOURCE_VERSION 经 ls-remote 核对
#     就是上游 master 的 HEAD，上游已归档，本就是最新；
#   dockerd 之外的 feed 系统包（samba4/ttyd/mwan3 等）：上游就是 OpenWrt
#     本身，只能随 lede 更新，单独升版与系统库必然冲突，不做。

# 取某仓库最新 Release 的 tag；失败输出空
latest_tag() {
	local repo="$1" tag=""
	if [ -n "${GITHUB_TOKEN:-}" ]; then
		tag=$(curl -fsSL --connect-timeout 15 --max-time 60 -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
			"https://api.github.com/repos/$repo/releases/latest" 2>/dev/null \
			| sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 || true)
	else
		tag=$(curl -fsSL --connect-timeout 15 --max-time 60 -H "Accept: application/vnd.github+json" \
			"https://api.github.com/repos/$repo/releases/latest" 2>/dev/null \
			| sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 || true)
	fi
	printf '%s' "$tag"
}

# 把文件里所有 64 位十六进制 hash（PKG_HASH / HASH / PKG_MIRROR_HASH）置 skip
skip_hashes() {
	sed -i -E 's/^([[:space:]]*(PKG_HASH|HASH|PKG_MIRROR_HASH):=)[0-9a-f]{64}/\1skip/' "$1"
}

# 版本比较：$1 是否严格大于 $2（sort -V 语义；日期版/时间戳版同样适用）
ver_newer() {
	[ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -1)" = "$1" ]
}

# 把 Makefile 里 $(VAR) 形式的引用按字面量定义展开一轮；仍含 $ 返回空
expand_mk_vars() {
	local mk="$1" str="$2" var="" val="" i=0
	while [ $i -lt 5 ]; do
		var=$(printf '%s' "$str" | grep -oP '\$\(\K[A-Za-z0-9_]+(?=\))' | head -1 || true)
		[ -n "$var" ] || break
		val=$(grep -m1 -oP "^${var}:=\K.+" "$mk" 2>/dev/null || true)
		# lucky 的 LUCKY_ARCH 是条件赋值、首行留空，本机目标固定 x86_64
		[ "$var" = "LUCKY_ARCH" ] && val="x86_64"
		[ -n "$val" ] || return 0
		str=$(printf '%s' "$str" | sed "s#\$($var)#$val#g")
		i=$((i+1))
	done
	case "$str" in *'$'*) return 0 ;; esac
	printf '%s' "$str"
}

# 通用追新：bump_latest <Makefile> <上游仓库> [tag 前缀，默认 v]
# 覆盖单 PKG_VERSION 型包（含多 hash 的 chinadns-ng、hysteria 的 app/v 前缀）。
# 若 Makefile 带 FRONTEND_VERSION（OpenList），同步升到同一版本。
# 2026-12-31 审计加固：只升不降；升版后验下载地址存在、Go 包验 go.mod
# 的 module 路径与 go/toolchain 指令不超 feed 工具链，任一不过整组回退旧版
# （追新失败绝不让构建失败的原原则不变）。
bump_latest() {
	local mk="$1" upstream="$2" prefix="${3-v}"
	local tag="" ver="" old="" bak="" url="" src="" name="" gomod="" mod="" gopkg="" need="" feedgo=""
	if [ ! -f "$mk" ]; then
		echo ">> 追新跳过（Makefile 不存在）: $mk"
		return 0
	fi
	old=$(grep -m1 -oP '^PKG_VERSION:=\K.+' "$mk" 2>/dev/null || true)
	tag=$(latest_tag "$upstream")
	ver="$tag"
	if [ -n "$prefix" ] && [ "${ver#$prefix}" != "$ver" ]; then
		ver="${ver#$prefix}"
	elif [ "${ver#v}" != "$ver" ]; then
		ver="${ver#v}"
	fi
	if [ -z "$ver" ] || ! printf '%s' "$ver" | grep -qE '^[0-9][0-9A-Za-z._-]*$'; then
		echo ">> 追新跳过（未取到有效最新版，保留 $old）: $upstream"
		return 0
	fi
	if [ "$ver" = "$old" ]; then
		echo ">> 已是最新: $upstream $old"
		return 0
	fi
	if ! ver_newer "$ver" "$old"; then
		echo ">> 追新跳过（上游 $ver 不比包装 $old 新，不降级）: $upstream"
		return 0
	fi
	bak=$(mktemp)
	cp "$mk" "$bak"
	sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$ver/" "$mk"
	skip_hashes "$mk"
	if grep -q '^FRONTEND_VERSION:=' "$mk"; then
		sed -i "s/^FRONTEND_VERSION:=.*/FRONTEND_VERSION:=$ver/" "$mk"
	fi
	if ! grep -qx "PKG_VERSION:=$ver" "$mk"; then
		echo ">> 追新跳过（PKG_VERSION 行未改动成功，保留 $old）: $upstream"
		cp "$bak" "$mk"; rm -f "$bak"; return 0
	fi
	# 下载地址预检：拼 PKG_SOURCE_URL + PKG_SOURCE 并展开变量，HEAD 不通回退
	url=$(grep -m1 -oP '^PKG_SOURCE_URL:=\K.+' "$mk" 2>/dev/null || true)
	src=$(grep -m1 -oP '^PKG_SOURCE:=\K.+' "$mk" 2>/dev/null || true)
	name=$(grep -m1 -oP '^PKG_NAME:=\K.+' "$mk" 2>/dev/null || true)
	[ -n "$src" ] || src="\$(PKG_NAME)-\$(PKG_VERSION).tar.gz"
	if [ -n "$url" ]; then
		url=$(expand_mk_vars "$mk" "$url")
		src=$(expand_mk_vars "$mk" "$src")
		if [ -n "$url" ] && [ -n "$src" ]; then
			case "$url" in */) url="$url$src" ;; *) url="$url/$src" ;; esac
			if ! curl -fsSIL --connect-timeout 15 --max-time 60 -o /dev/null "$url"; then
				echo ">> 追新跳过（新版下载地址不存在: $url，保留 $old）: $upstream"
				cp "$bak" "$mk"; rm -f "$bak"; return 0
			fi
		fi
	fi
	# Go 包预检：module 路径与 GO_PKG 对得上（忽略 /vN 后缀差异，同步块随后
	# 修正）、go/toolchain 指令不超 feed Go 版本
	gopkg=$(grep -m1 -oP '^GO_PKG:=\K.+' "$mk" 2>/dev/null || true)
	if [ -n "$gopkg" ]; then
		gomod=$(curl -fsSL --connect-timeout 15 --max-time 60 \
			"https://raw.githubusercontent.com/$upstream/$tag/go.mod" 2>/dev/null || true)
		if [ -z "$gomod" ]; then
			gomod=$(curl -fsSL --connect-timeout 15 --max-time 60 \
				"https://raw.githubusercontent.com/$upstream/$tag/app/go.mod" 2>/dev/null || true)
		fi
		if [ -n "$gomod" ]; then
			mod=$(printf '%s' "$gomod" | sed -n 's/^module[[:space:]]*//p' | head -1)
			case "$(printf '%s' "$mod" | sed 's#/v[0-9]*$##')" in
				"$(printf '%s' "$gopkg" | sed 's#/v[0-9]*$##')"*) ;;
				*)
					echo ">> 追新跳过（module 路径 $mod 与 GO_PKG $gopkg 对不上，保留 $old）: $upstream"
					cp "$bak" "$mk"; rm -f "$bak"; return 0 ;;
			esac
			need=$(printf '%s' "$gomod" | sed -n 's/^toolchain go//p; s/^go[[:space:]]*//p' | sort -V | tail -1)
			feedgo=$(grep -m1 -oP '^GO_VERSION_MAJOR_MINOR:=\K.+' ./feeds/packages/lang/golang/golang/Makefile 2>/dev/null || true)
			if [ -n "$need" ] && [ -n "$feedgo" ] && ver_newer "$need" "$feedgo.99"; then
				echo ">> 追新跳过（新版需 Go $need，feed 只有 $feedgo.x，保留 $old）: $upstream"
				cp "$bak" "$mk"; rm -f "$bak"; return 0
			fi
		fi
	fi
	rm -f "$bak"
	echo ">> 已追新: $upstream $old -> $ver"
	return 0
}

# v2ray-geodata：GEOIP_VER / GEOSITE_VER 本身就是上游 release 的时间戳 tag
bump_geodata() {
	local mk="$PACKAGE_DIR/v2ray-geodata/Makefile" pair="" var="" repo="" tag="" old="" changed=0
	[ -f "$mk" ] || { echo ">> 追新跳过（geodata Makefile 不存在）"; return 0; }
	for pair in "GEOIP_VER Loyalsoldier/geoip" "GEOSITE_VER Loyalsoldier/v2ray-rules-dat"; do
		var="${pair%% *}"
		repo="${pair##* }"
		tag=$(latest_tag "$repo")
		old=$(grep -m1 -oP "^${var}:=\\K.+" "$mk" 2>/dev/null || true)
		if [ -z "$tag" ] || ! printf '%s' "$tag" | grep -qE '^[0-9]{12}$'; then
			echo ">> 追新跳过（未取到有效最新版，保留 $old）: $repo"
			continue
		fi
		if [ "$tag" = "$old" ]; then
			echo ">> 已是最新: $repo $old"
			continue
		fi
		if ! ver_newer "$tag" "$old"; then
			echo ">> 追新跳过（上游 $tag 不比包装 $old 新，不降级）: $repo"
			continue
		fi
		sed -i "s/^${var}:=.*/${var}:=$tag/" "$mk"
		changed=1
		echo ">> 已追新: $repo $old -> $tag"
	done
	if [ "$changed" = "1" ]; then
		skip_hashes "$mk"
	fi
	return 0
}

# v2ray-geodata 预下载：geoip.dat / geosite.dat 只在该包 Build/Prepare 里经
# download.pl 现场下载（两个 Download 定义写在 Prepare 内部、未在顶层注册，
# make download 步根本不取这两个文件），而 dl/ 不在工作流缓存内、每轮全新。
# 一旦编译期 runner 到 GitHub Release 的连接假死，download.pl 的 curl 没有
# 速度下限会无限等——2026-11-05 定时构建就这样无声卡满 6 小时、被 GitHub
# 作业上限取消（run 41945159713）。故在源码安装阶段先按 Makefile 里的
# 版本/哈希把两个文件下进 dl/（连接超时 + 速度下限 + 单次总时长上限 +
# 重试）：prepare 时 download.pl 见文件在位且哈希对得上即跳过网络。
# 与其余追新函数不同，本函数在彻底失败时是刻意 exit 1 的——让故障在
# 开跑几分钟内显形，而不是无声吃满 6 小时；网络恢复后重跑即可。
predownload_geodata() {
	local mk="$PACKAGE_DIR/v2ray-geodata/Makefile" dl="./dl"
	local spec="" var="" repo="" blk="" ver="" urlfile="" hash="" file="" tmp="" attempt="" ok=""
	[ -f "$mk" ] || { echo ">> 预下载跳过（geodata Makefile 不存在）"; return 0; }
	mkdir -p "$dl"
	for spec in "GEOIP_VER Loyalsoldier/geoip geoip" "GEOSITE_VER Loyalsoldier/v2ray-rules-dat geosite"; do
		var="${spec%% *}"
		repo="$(printf '%s' "$spec" | cut -d' ' -f2)"
		blk="${spec##* }"
		ver=$(grep -m1 -oP "^${var}:=\K.+" "$mk" 2>/dev/null || true)
		urlfile=$(sed -n "/^define Download\/${blk}\$/,/^endef/p" "$mk" | grep -m1 -oP 'URL_FILE:=\K[^ \t]+' 2>/dev/null || true)
		hash=$(sed -n "/^define Download\/${blk}\$/,/^endef/p" "$mk" | grep -m1 -oP 'HASH:=\K[^ \t]+' 2>/dev/null || true)
		if [ -z "$ver" ] || [ -z "$urlfile" ]; then
			echo ">> 预下载跳过（${blk} 参数解析失败，保留编译期下载的原行为）"
			continue
		fi
		file="${urlfile}.${ver}"
		if [ -f "$dl/$file" ] && { [ -z "$hash" ] || [ "$hash" = "skip" ] || [ "$(sha256sum "$dl/$file" 2>/dev/null | cut -d' ' -f1)" = "$hash" ]; }; then
			echo ">> 已预下载（dl 在位）: $file"
			continue
		fi
		tmp="$dl/.${file}.tmp"
		ok=""
		for attempt in 1 2 3; do
			rm -f "$tmp"
			if curl -fL --connect-timeout 20 --speed-limit 10240 --speed-time 60 --max-time 240 \
				-o "$tmp" "https://github.com/${repo}/releases/download/${ver}/${urlfile}"; then
				if [ -z "$hash" ] || [ "$hash" = "skip" ] || [ "$(sha256sum "$tmp" 2>/dev/null | cut -d' ' -f1)" = "$hash" ]; then
					mv "$tmp" "$dl/$file"
					ok=1
					break
				fi
				echo ">> 预下载哈希不符（第 ${attempt} 次）: $file"
			else
				echo ">> 预下载失败（第 ${attempt} 次）: $file"
			fi
			sleep 5
		done
		rm -f "$tmp"
		if [ -z "$ok" ]; then
			echo ">> 预下载最终失败: $file（https://github.com/${repo}/releases/download/${ver}/${urlfile}）"
			echo ">> 立即终止构建，避免编译期 download.pl 无声卡满 6 小时；网络恢复后重跑即可。"
			exit 1
		fi
		echo ">> 已预下载: $file"
	done
	return 0
}

# 1Panel 烤入固件：iStore 应用 app-meta-istorepanel 本体是 4 个架构无关
# ipk（元数据包 + luci-app-istorepanel 界面包 + 中文包 + docker-deps 空包），
# 依赖除 zoneinfo-asia（Config/X86.txt 已编入固件）外都已在固件内。它原本
# 只能经 iStore 在线安装，刷机不保留、每次升级固件都要重装（2026-11-07
# 用户要求免重装）。故构建时按 iStore 官方 feed 索引下载 ipk 并校验
# sha256，把 data.tar.gz 直接解进构建目录 files/ overlay，应用文件随固件
# 一体发布、开机即在，全程不依赖在线源（2026-11-03 曾被腾讯系统源故障
# 卡住装不上）。原方案是 ipk 放 /usr/share/istorepanel-offline、首启
# uci-defaults 本地 opkg 安装；2026-12 lede 主线包管理器换成 apk 且 apk
# 不能装 ipk 格式（v2 package format error），首启安装永远失败，改现方案。
# 镜像内带包内默认配置（端口 10086）；保留配置升级时用户配置在首启前
# 还原覆盖，不受影响。应用不登记进 apk 包数据库，iStore 元数据 json 仍在。
# 烤入失败直接终止构建（2026-12-13 教训：原「失败跳过」让一轮构建
# 静默缺了两个应用、刷机才发现；宁可构建失败等看门狗重跑）。
bake_istorepanel() {
	local stage="./.bake-stage-istorepanel" dl="./dl"
	local meta_base="https://istore.istoreos.com/repo/all/meta"
	local luci_base="https://istore.istoreos.com/repo/all/nas_luci"
	local feed="" pkg="" base="" idx="" fh="" fname="" fhash="" got="" attempt=""
	mkdir -p "$dl"
	rm -rf "$stage"
	mkdir -p "$stage"
	for feed in meta luci; do
		[ "$feed" = "meta" ] && base="$meta_base" || base="$luci_base"
		got=""
		for attempt in 1 2 3; do
			if curl -fsSL --connect-timeout 20 --max-time 120 \
				-o "$dl/.istorepanel-$feed.gz" "$base/Packages.gz"; then
				got=1
				break
			fi
			echo ">> 1Panel feed 索引下载失败（第 ${attempt} 次）: $feed"
			sleep 10
		done
		if [ -z "$got" ]; then
			echo ">> 1Panel 烤入失败（$feed 索引三次均下载失败），终止构建"
			rm -rf "$stage"
			return 1
		fi
	done
	for feed in "meta app-meta-istorepanel" "meta docker-deps" \
		"luci luci-app-istorepanel" "luci luci-i18n-istorepanel-zh-cn"; do
		pkg="${feed##* }"
		feed="${feed%% *}"
		[ "$feed" = "meta" ] && base="$meta_base" || base="$luci_base"
		idx="$dl/.istorepanel-$feed.gz"
		fh=$(zcat "$idx" | awk -v p="$pkg" 'BEGIN{RS="";FS="\n"} $1=="Package: " p {f="";h="";for(i=2;i<=NF;i++){if($i~/^Filename: /){sub(/^Filename: /,"",$i);f=$i}if($i~/^SHA256sum: /){sub(/^SHA256sum: /,"",$i);h=$i}}print f" "h}' | head -1)
		fname="${fh%% *}"
		fhash="${fh##* }"
		if [ -z "$fname" ] || [ -z "$fhash" ] || [ "$fname" = "$fhash" ]; then
			echo ">> 1Panel 烤入失败（索引中找不到 $pkg），终止构建"
			rm -rf "$stage"
			return 1
		fi
		got=""
		for attempt in 1 2 3; do
			rm -f "$dl/$fname" "$dl/.istorepanel-data.tar.gz"
			if curl -fsSL --connect-timeout 20 --max-time 120 \
				-o "$dl/$fname" "$base/$fname" \
				&& [ "$(sha256sum "$dl/$fname" 2>/dev/null | cut -d' ' -f1)" = "$fhash" ] \
				&& tar -xzOf "$dl/$fname" ./data.tar.gz > "$dl/.istorepanel-data.tar.gz" \
				&& tar -xzpf "$dl/.istorepanel-data.tar.gz" -C "$stage"; then
				got=1
				break
			fi
			echo ">> 1Panel ipk 下载/校验/解包失败（第 ${attempt} 次）: $pkg"
			sleep 5
		done
		rm -f "$dl/$fname" "$dl/.istorepanel-data.tar.gz"
		if [ -z "$got" ]; then
			echo ">> 1Panel 烤入失败（$pkg 三次均失败），终止构建"
			rm -rf "$stage"
			return 1
		fi
		echo ">> 已烤入 1Panel: $fname"
	done
	# 哨兵校验：ipk 内容形态变化（拆包/改名/变空）时在此响亮失败，
	# 不发布缺应用的固件（2026-12-31 审计）
	for sentinel in usr/lib/lua/luci/controller/istorepanel.lua etc/config/istorepanel; do
		if [ ! -f "$stage/$sentinel" ]; then
			echo ">> 1Panel 烤入失败（哨兵文件缺失: $sentinel），终止构建"
			rm -rf "$stage"
			return 1
		fi
	done
	mkdir -p files
	cp -a "$stage"/. files/
	rm -rf "$stage"
	rm -f "$dl/.istorepanel-meta.gz" "$dl/.istorepanel-luci.gz"
	return 0
}

# 访问AP/光猫烤入固件（2026-11-10 用户要求，与 1Panel 同法）：iStore 应用
# app-meta-ap-modem 全套 4 个 ipk 均为架构无关（元数据包 + luci-app-ap-modem
# 界面包 + 中文包 + luci-js-deps 空包，合计约 21KB），其余依赖只有 libc 与
# luci-base、均已在固件内，无需改 Config。在线安装要先拉系统源索引、屡被
# 源故障卡住，故同 bake_istorepanel：构建时按 iStore 官方 feed 索引下载
# ipk 并校验 sha256，data.tar.gz 直接解进 files/ overlay（2026-12 lede
# 换 apk 后首启 opkg 安装方案已失效，见 bake_istorepanel 注释）；另补
# /etc/rc.d/S20ap_modem 链接（原 opkg postinst 的 enable 动作，init 脚本
# START=20）。镜像内带包内默认配置（enabled '0'）；保留配置升级时用户
# 配置还原覆盖。烤入失败终止构建，同 bake_istorepanel。
bake_apmodem() {
	local stage="./.bake-stage-apmodem" dl="./dl"
	local meta_base="https://istore.istoreos.com/repo/all/meta"
	local luci_base="https://istore.istoreos.com/repo/all/nas_luci"
	local feed="" pkg="" base="" idx="" fh="" fname="" fhash="" got="" attempt=""
	mkdir -p "$dl"
	rm -rf "$stage"
	mkdir -p "$stage"
	for feed in meta luci; do
		[ "$feed" = "meta" ] && base="$meta_base" || base="$luci_base"
		got=""
		for attempt in 1 2 3; do
			if curl -fsSL --connect-timeout 20 --max-time 120 \
				-o "$dl/.apmodem-$feed.gz" "$base/Packages.gz"; then
				got=1
				break
			fi
			echo ">> AP/光猫 feed 索引下载失败（第 ${attempt} 次）: $feed"
			sleep 10
		done
		if [ -z "$got" ]; then
			echo ">> AP/光猫 烤入失败（$feed 索引三次均下载失败），终止构建"
			rm -rf "$stage"
			return 1
		fi
	done
	for feed in "meta app-meta-ap-modem" "meta luci-js-deps" \
		"luci luci-app-ap-modem" "luci luci-i18n-ap-modem-zh-cn"; do
		pkg="${feed##* }"
		feed="${feed%% *}"
		[ "$feed" = "meta" ] && base="$meta_base" || base="$luci_base"
		idx="$dl/.apmodem-$feed.gz"
		fh=$(zcat "$idx" | awk -v p="$pkg" 'BEGIN{RS="";FS="\n"} $1=="Package: " p {f="";h="";for(i=2;i<=NF;i++){if($i~/^Filename: /){sub(/^Filename: /,"",$i);f=$i}if($i~/^SHA256sum: /){sub(/^SHA256sum: /,"",$i);h=$i}}print f" "h}' | head -1)
		fname="${fh%% *}"
		fhash="${fh##* }"
		if [ -z "$fname" ] || [ -z "$fhash" ] || [ "$fname" = "$fhash" ]; then
			echo ">> AP/光猫烤入失败（索引中找不到 $pkg），终止构建"
			rm -rf "$stage"
			return 1
		fi
		got=""
		for attempt in 1 2 3; do
			rm -f "$dl/$fname" "$dl/.apmodem-data.tar.gz"
			if curl -fsSL --connect-timeout 20 --max-time 120 \
				-o "$dl/$fname" "$base/$fname" \
				&& [ "$(sha256sum "$dl/$fname" 2>/dev/null | cut -d' ' -f1)" = "$fhash" ] \
				&& tar -xzOf "$dl/$fname" ./data.tar.gz > "$dl/.apmodem-data.tar.gz" \
				&& tar -xzpf "$dl/.apmodem-data.tar.gz" -C "$stage"; then
				got=1
				break
			fi
			echo ">> AP/光猫 ipk 下载/校验/解包失败（第 ${attempt} 次）: $pkg"
			sleep 5
		done
		rm -f "$dl/$fname" "$dl/.apmodem-data.tar.gz"
		if [ -z "$got" ]; then
			echo ">> AP/光猫烤入失败（$pkg 三次均失败），终止构建"
			rm -rf "$stage"
			return 1
		fi
		echo ">> 已烤入 AP/光猫: $fname"
	done
	# 哨兵校验：ipk 内容形态变化（拆包/改名/变空）时在此响亮失败，
	# 不发布缺应用的固件（2026-12-31 审计）
	for sentinel in etc/init.d/ap_modem etc/config/ap_modem; do
		if [ ! -f "$stage/$sentinel" ]; then
			echo ">> AP/光猫烤入失败（哨兵文件缺失: $sentinel），终止构建"
			rm -rf "$stage"
			return 1
		fi
	done
	mkdir -p files/etc/rc.d
	cp -a "$stage"/. files/
	ln -sf ../init.d/ap_modem files/etc/rc.d/S20ap_modem
	rm -rf "$stage"
	rm -f "$dl/.apmodem-meta.gz" "$dl/.apmodem-luci.gz"
	return 0
}

# naiveproxy：tag 形如 v154.0.8037.49-5，版本与 PKG_RELEASE 联动
bump_naiveproxy() {
	local mk="$PACKAGE_DIR/naiveproxy/Makefile" tag="" body="" rel="" old="" oldrel=""
	[ -f "$mk" ] || { echo ">> 追新跳过（naiveproxy Makefile 不存在）"; return 0; }
	old=$(grep -m1 -oP '^PKG_VERSION:=\K.+' "$mk" 2>/dev/null || true)
	tag=$(latest_tag klzgrad/naiveproxy)
	if ! printf '%s' "$tag" | grep -qE '^v[0-9.]+-[0-9]+$'; then
		echo ">> 追新跳过（未取到有效最新版，保留 $old）: klzgrad/naiveproxy"
		return 0
	fi
	body="${tag#v}"
	rel="${body##*-}"
	body="${body%-*}"
	oldrel=$(grep -m1 -oP '^PKG_RELEASE:=\K.+' "$mk" 2>/dev/null || true)
	if [ "$body" = "$old" ] && [ "$rel" = "$oldrel" ]; then
		echo ">> 已是最新: klzgrad/naiveproxy $old-$oldrel"
		return 0
	fi
	if ! ver_newer "$body-$rel" "$old-$oldrel"; then
		echo ">> 追新跳过（上游 $body-$rel 不比包装 $old-$oldrel 新，不降级）: klzgrad/naiveproxy"
		return 0
	fi
	sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$body/" "$mk"
	sed -i "s/^PKG_RELEASE:=.*/PKG_RELEASE:=$rel/" "$mk"
	skip_hashes "$mk"
	echo ">> 已追新: klzgrad/naiveproxy $old -> $body-$rel"
	return 0
}

# smartdns：源码按 commit 打包，tag 形如 Release48.4，需把 tag 解析成 commit sha
bump_smartdns() {
	local mk="$PACKAGE_DIR/smartdns/Makefile" tag="" ver="" sha="" old=""
	[ -f "$mk" ] || { echo ">> 追新跳过（smartdns Makefile 不存在）"; return 0; }
	old=$(grep -m1 -oP '^PKG_VERSION:=\K.+' "$mk" 2>/dev/null || true)
	tag=$(latest_tag pymumu/smartdns)
	ver="${tag#Release}"
	if [ -z "$ver" ] || ! printf '%s' "$ver" | grep -qE '^[0-9][0-9.]*$'; then
		echo ">> 追新跳过（未取到有效最新版，保留 $old）: pymumu/smartdns"
		return 0
	fi
	if [ "$ver" = "$old" ]; then
		echo ">> 已是最新: pymumu/smartdns $old"
		return 0
	fi
	sha=$(git ls-remote https://github.com/pymumu/smartdns.git "refs/tags/$tag" "refs/tags/$tag^{}" 2>/dev/null | tail -1 | cut -f1 || true)
	if ! printf '%s' "$sha" | grep -qE '^[0-9a-f]{40}$'; then
		echo ">> 追新跳过（未取到 tag 对应 commit，保留 $old）: pymumu/smartdns"
		return 0
	fi
	sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$ver/" "$mk"
	sed -i "s/^PKG_SOURCE_VERSION:=.*/PKG_SOURCE_VERSION:=$sha/" "$mk"
	skip_hashes "$mk"
	echo ">> 已追新: pymumu/smartdns $old -> $ver"
	return 0
}

# linkease / linkease-common-bin：版本写在 PKG_SOURCE_DATE，源码包来自
# istoreos/istoreos-app-hub 的 linkease-runtime-v<版本> 系列 tag（该仓库混发
# 多个应用，不能用 releases/latest，改用 ls-remote 按前缀取最大版本）
bump_linkease() {
	local ver="" f="" old=""
	ver=$(timeout 60 git ls-remote --tags --refs https://github.com/istoreos/istoreos-app-hub.git 2>/dev/null \
		| sed -n 's|.*refs/tags/linkease-runtime-v\([0-9][0-9.]*\)$|\1|p' | sort -Vu | tail -1 || true)
	if [ -z "$ver" ]; then
		echo ">> 追新跳过（未取到 linkease-runtime 最新版）"
		return 0
	fi
	# 只看 tag 升版有个坑：上游 1.7.7 的 Release 起不再附带
	# linkease-common-bin 包（只剩 linkease-bin 本体），而 nas-packages 的
	# Makefile 仍按新版本号拼 common-bin 的文件名去下载，GitHub 与三个
	# OpenWrt 镜像全 404、构建必死（2026-11-25、11-26 两轮各 3 次 attempt
	# 同签名全灭）。故升版前先验新版两个资产都真实存在，缺任一整组不升、
	# 保留旧版（与追新框架「数据不齐整组不动」的原则一致）；上游哪天把
	# 包补回来，自动恢复追新。
	for asset in "linkease-bin-${ver}-linux-x86_64.tar.gz" "linkease-common-bin-${ver}-linux-x86_64.tar.gz"; do
		if ! curl -fsSIL --connect-timeout 20 --max-time 60 -o /dev/null \
			"https://github.com/istoreos/istoreos-app-hub/releases/download/linkease-runtime-v${ver}/${asset}"; then
			echo ">> 追新跳过（linkease-runtime $ver 未发布 $asset，整组保留旧版）"
			return 0
		fi
	done
	for f in "$PACKAGE_DIR/linkease/Makefile" "$PACKAGE_DIR/linkease-common-bin/Makefile"; do
		[ -f "$f" ] || continue
		old=$(grep -m1 -oP '^PKG_SOURCE_DATE:=\K.+' "$f" 2>/dev/null || true)
		if [ -n "$old" ] && ! ver_newer "$ver" "$old"; then
			echo ">> 已是最新或包装更新: linkease-runtime $old"
			continue
		fi
		if [ "$ver" = "$old" ]; then
			echo ">> 已是最新: linkease-runtime $old"
			continue
		fi
		sed -i "s/^PKG_SOURCE_DATE:=.*/PKG_SOURCE_DATE:=$ver/" "$f"
		skip_hashes "$f"
		echo ">> 已追新: linkease-runtime $old -> $ver（${f##*/}）"
	done
	return 0
}

# Docker 全家桶联动追新（lede packages feed）：
# dockerd 构建时会自检——docker(CLI) 版本必须与 dockerd 相同、containerd /
# runc / tini 版本必须等于 moby 源码 Dockerfile 里 vendored 的版本、且两个
# 包的 PKG_GIT_SHORT_COMMIT 必须等于对应 tag 的短 commit。任一项单独升都会
# 被自检拦下报错，故整组一起升：先集齐全部数据并校验，缺任何一项整组不动。
bump_docker_stack() {
	local base="./feeds/packages/utils"
	local dockerd_mk="$base/dockerd/Makefile" docker_mk="$base/docker/Makefile"
	local containerd_mk="$base/containerd/Makefile" runc_mk="$base/runc/Makefile" tini_mk="$base/tini/Makefile"
	local tag="" ver="" old="" dfile="" cver="" rver="" tver="" dshort="" clishort="" told="" tsha=""
	[ -f "$dockerd_mk" ] || { echo ">> 追新跳过（dockerd Makefile 不存在）"; return 0; }
	old=$(grep -m1 -oP '^PKG_VERSION:=\K.+' "$dockerd_mk" 2>/dev/null || true)
	tag=$(latest_tag moby/moby)
	ver="${tag#docker-v}"
	if [ -z "$ver" ] || ! printf '%s' "$ver" | grep -qE '^[0-9][0-9.]*$'; then
		echo ">> 追新跳过（未取到 moby 最新版，保留 $old）"
		return 0
	fi
	if [ "$ver" = "$old" ]; then
		echo ">> 已是最新: moby/moby $old"
		return 0
	fi
	dfile=$(curl -fsSL "https://raw.githubusercontent.com/moby/moby/docker-v$ver/Dockerfile" 2>/dev/null || true)
	cver=$(printf '%s' "$dfile" | grep -m1 -oP 'CONTAINERD_VERSION=v\K[0-9.]+' || true)
	rver=$(printf '%s' "$dfile" | grep -m1 -oP 'RUNC_VERSION=v\K[0-9.]+' || true)
	tver=$(printf '%s' "$dfile" | grep -m1 -oP 'TINI_VERSION=v\K[0-9.]+' || true)
	dshort=$(git ls-remote https://github.com/moby/moby.git "refs/tags/docker-v$ver" "refs/tags/docker-v$ver^{}" 2>/dev/null | tail -1 | cut -f1 | cut -c1-7 || true)
	clishort=$(git ls-remote https://github.com/docker/cli.git "refs/tags/v$ver" "refs/tags/v$ver^{}" 2>/dev/null | tail -1 | cut -f1 | cut -c1-7 || true)
	told=$(grep -m1 -oP '^PKG_VERSION:=\K.+' "$tini_mk" 2>/dev/null || true)
	if [ "$tver" != "$told" ]; then
		tsha=$(git ls-remote https://github.com/krallin/tini.git "refs/tags/v$tver" "refs/tags/v$tver^{}" 2>/dev/null | tail -1 | cut -f1 || true)
	fi
	if [ -z "$cver" ] || [ -z "$rver" ] || [ -z "$tver" ] \
		|| ! printf '%s' "$dshort" | grep -qE '^[0-9a-f]{7}$' \
		|| ! printf '%s' "$clishort" | grep -qE '^[0-9a-f]{7}$' \
		|| { [ "$tver" != "$told" ] && ! printf '%s' "$tsha" | grep -qE '^[0-9a-f]{40}$'; }; then
		echo ">> 追新跳过（联动数据不齐：containerd=$cver runc=$rver tini=$tver，整组保留 $old）"
		return 0
	fi
	sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$ver/" "$dockerd_mk"
	sed -i "s/^PKG_GIT_SHORT_COMMIT:=.*/PKG_GIT_SHORT_COMMIT:=$dshort/" "$dockerd_mk"
	skip_hashes "$dockerd_mk"
	sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$ver/" "$docker_mk"
	sed -i "s/^PKG_GIT_SHORT_COMMIT:=.*/PKG_GIT_SHORT_COMMIT:=$clishort/" "$docker_mk"
	skip_hashes "$docker_mk"
	sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$cver/" "$containerd_mk"
	skip_hashes "$containerd_mk"
	sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$rver/" "$runc_mk"
	skip_hashes "$runc_mk"
	if [ "$tver" != "$told" ]; then
		sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$tver/" "$tini_mk"
		sed -i "s/^PKG_SOURCE_VERSION:=.*/PKG_SOURCE_VERSION:=$tsha/" "$tini_mk"
		skip_hashes "$tini_mk"
	fi
	echo ">> 已追新: Docker 全家桶 dockerd/docker $old -> $ver（containerd $cver / runc $rver / tini $tver）"
	return 0
}

# ---------- 追新执行 ----------
bump_latest "$PACKAGE_DIR/lucky/Makefile" gdy666/lucky
bump_latest "$PACKAGE_DIR/ddns-go/Makefile" jeessy2/ddns-go
# ddns-go 的 Go module 路径带大版本后缀（…/ddns-go/v6、/v7），bump_latest 只改
# PKG_VERSION 不改 GO_PKG：2026-12-29 上游升 7.0.x 后 GO_PKG 仍指 /v6，
# 编译报 matched no packages / no Go files，12-30、12-31 两轮构建全挂。
# 追新后按 PKG_VERSION 大版本同步 GO_PKG，并 grep 验证，同步不上就让构建早失败。
ddns_major=$(sed -n 's/^PKG_VERSION:=//p' "$PACKAGE_DIR/ddns-go/Makefile" | cut -d. -f1)
sed -i "s#^GO_PKG:=github.com/jeessy2/ddns-go/v[0-9]*#GO_PKG:=github.com/jeessy2/ddns-go/v$ddns_major#" "$PACKAGE_DIR/ddns-go/Makefile"
grep -qx "GO_PKG:=github.com/jeessy2/ddns-go/v$ddns_major" "$PACKAGE_DIR/ddns-go/Makefile" || { echo ">> ddns-go GO_PKG 同步失败（大版本 $ddns_major）"; exit 1; }
echo ">> ddns-go GO_PKG 已同步为 /v$ddns_major"
bump_latest "$PACKAGE_DIR/xray-core/Makefile" XTLS/Xray-core
bump_latest "$PACKAGE_DIR/sing-box/Makefile" SagerNet/sing-box
bump_latest "$PACKAGE_DIR/hysteria/Makefile" apernet/hysteria "app/v"
# hysteria 同类隐患：module 在 app/v2 子目录，GO_PKG_BUILD_PKG 写死 app/v2，
# 将来升 3.x 时按大版本同步（与 ddns-go 同法）。
hysteria_major=$(sed -n 's/^PKG_VERSION:=//p' "$PACKAGE_DIR/hysteria/Makefile" | cut -d. -f1)
sed -i "s#^GO_PKG_BUILD_PKG:=\$(GO_PKG)/app/v[0-9]*#GO_PKG_BUILD_PKG:=\$(GO_PKG)/app/v$hysteria_major#" "$PACKAGE_DIR/hysteria/Makefile"
grep -qxF "GO_PKG_BUILD_PKG:=\$(GO_PKG)/app/v$hysteria_major" "$PACKAGE_DIR/hysteria/Makefile" || { echo ">> hysteria GO_PKG_BUILD_PKG 同步失败（大版本 $hysteria_major）"; exit 1; }
sed -i "s#app/v[0-9]*/cmd#app/v$hysteria_major/cmd#g" "$PACKAGE_DIR/hysteria/Makefile"
echo ">> hysteria GO_PKG_BUILD_PKG 已同步为 app/v$hysteria_major"
bump_latest "$PACKAGE_DIR/chinadns-ng/Makefile" zfl9/chinadns-ng ""
bump_latest "$PACKAGE_DIR/shadowsocks-rust/Makefile" shadowsocks/shadowsocks-rust
# shadow-tls 移出追新（2026-12-31 审计）：包装带 3 个补丁对应上游已合并
# 的 PR，上游自 2023 年 v0.2.25 后未发版，下次发版补丁几乎必打不上、
# bump 每轮抢跑整轮挂。随包装维护者适配节奏走，不自动追。
# bump_latest "$PACKAGE_DIR/shadow-tls/Makefile" ihciah/shadow-tls
bump_latest "$PACKAGE_DIR/geoview/Makefile" snowie2000/geoview ""
bump_latest "$PACKAGE_DIR/v2ray-plugin/Makefile" teddysun/v2ray-plugin
bump_latest "$PACKAGE_DIR/xray-plugin/Makefile" teddysun/xray-plugin
bump_latest "$PACKAGE_DIR/microsocks/Makefile" rofl0r/microsocks
bump_latest "$PACKAGE_DIR/ipt2socks/Makefile" zfl9/ipt2socks
bump_geodata
bump_naiveproxy
# smartdns 不再追新（2026-12-31 审计）：passwall 包装已跟 Release48.5
# 之后的快照（48.5.20261230）且源码迁到 smartdns 组织，bump_smartdns
# 查旧仓 pymumu 的 Release48.5，每轮把包装版静默降级约 40 天。
# bump_smartdnsbump_linkease
# OpenList 本体走 lede packages feed，直接对 feed 的 Makefile 追新（FRONTEND_VERSION 由 bump_latest 同步）
bump_latest "./feeds/packages/net/openlist/Makefile" OpenListTeam/OpenList
# OpenList 同类隐患：GO_PKG 带大版本后缀（…/OpenList/v4），将来升 5.x 时同步。
openlist_major=$(sed -n 's/^PKG_VERSION:=//p' "./feeds/packages/net/openlist/Makefile" | cut -d. -f1)
sed -i "s#^GO_PKG:=github.com/OpenListTeam/OpenList/v[0-9]*#GO_PKG:=github.com/OpenListTeam/OpenList/v$openlist_major#" "./feeds/packages/net/openlist/Makefile"
grep -qx "GO_PKG:=github.com/OpenListTeam/OpenList/v$openlist_major" "./feeds/packages/net/openlist/Makefile" || { echo ">> OpenList GO_PKG 同步失败（大版本 $openlist_major）"; exit 1; }
echo ">> OpenList GO_PKG 已同步为 /v$openlist_major"
# Docker 全家桶联动追新暂时停用（2026-11-01）：验证构建 run 41226023294 中
# containerd 升到 2.4.2 后编译失败（go:embed 资源文件缺失：
# pattern autocomplete / markdown.md.gotmpl: no matching files found），
# 故 Docker 暂随 feed 版本（29.6.1 全家桶）。函数保留，待适配后再启用。
# bump_docker_stack

# v2ray-geodata 的 geoip.dat / geosite.dat 预下载进 dl/（须在 bump_geodata
# 之后执行，读到的才是最终版本/哈希；失败会立即终止构建，见函数注释）
predownload_geodata

# 1Panel（iStore 应用）构建时解包烤入 files/ overlay（见函数注释）
bake_istorepanel

# 访问AP/光猫（iStore 应用 app-meta-ap-modem）构建时解包烤入 files/ overlay
bake_apmodem

echo "=================================================="
echo ">> 全部插件源码安装完成"
