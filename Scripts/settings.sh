#!/bin/bash
# SPDX-License-Identifier: MIT
# OpenWRT-CI-X86 编译配置生成脚本
#
# 流程：合并目标配置片段 → 追加默认设置（语言/主题/手动插件） → 交给 make defconfig
# 依赖环境变量：WRT_CONFIG / WRT_THEME / WRT_PACKAGE / GITHUB_WORKSPACE
set -e

# ---------- 1. 合并目标配置片段 ----------
cat "$GITHUB_WORKSPACE/Config/$WRT_CONFIG.txt" >> ./.config

# ---------- 2. 基础 LuCI 与中文语言 ----------
echo "CONFIG_PACKAGE_luci=y" >> ./.config
echo "CONFIG_LUCI_LANG_zh_Hans=y" >> ./.config

# ---------- 3. 默认主题 ----------
echo "CONFIG_PACKAGE_luci-theme-$WRT_THEME=y" >> ./.config
echo "CONFIG_PACKAGE_luci-app-$WRT_THEME-config=y" >> ./.config

# ---------- 4. 手动追加的额外插件（可选） ----------
if [ -n "$WRT_PACKAGE" ]; then
	echo ">> 追加手动插件配置:"
	echo -e "$WRT_PACKAGE" | tee -a ./.config
fi

echo ">> .config 已生成"

# ---------- 5. defconfig 终局断言（2026-12-31 审计） ----------
# Config 里 =y 的包被上游改名/删除时，defconfig 会静默丢弃、构建全绿、
# 刷机才发现缺应用（turboacc 已实证）。在此先跑 defconfig（core.yml 随后
# 再跑一次，幂等），逐个核对想要的包是否还在最终 .config 里，缺任一即
# 失败并打印清单，让问题在配置阶段响亮暴露。
WANT=$(grep -oP '^CONFIG_PACKAGE_[A-Za-z0-9_-]+(?==y)' ./.config | sort -u)
make defconfig -j"$(nproc)" > /tmp/defconfig.log 2>&1 || {
	echo "!! make defconfig 失败，日志尾部："
	tail -30 /tmp/defconfig.log
	exit 1
}
MISSING=""
for pkg in $WANT; do
	grep -qx "${pkg}=y" ./.config || MISSING="$MISSING $pkg"
done
if [ -n "$MISSING" ]; then
	echo "!! 以下 Config 选中的包在 defconfig 后消失（上游改名/删除/依赖不满足）："
	for pkg in $MISSING; do echo "!!   $pkg"; done
	exit 1
fi
echo ">> defconfig 断言通过：Config 选中的 $(printf '%s' "$WANT" | wc -l) 个包全部在位"
