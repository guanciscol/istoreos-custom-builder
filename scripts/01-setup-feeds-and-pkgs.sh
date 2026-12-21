#!/usr/bin/env bash
set -euo pipefail

# =====================================================================
# 01-setup-feeds-and-pkgs.sh
# 功能：配置 iStoreOS 官方软件源 + 集成原生 sing-box (HomeProxy)、
#       MosDNS v5、Lucky、EQoSPlus (单IP限速) 等精选大陆优化插件
# 用法：在 iStoreOS 源码根目录下执行 bash ../scripts/01-setup-feeds-and-pkgs.sh
# =====================================================================

echo ">>> [1/4] 写入 iStoreOS 官方扩展 feeds.conf (含 DiskMan、OpenAppFilter 应用过滤、iStore 商店)..."
cat > feeds.conf << 'EOF'
src-include defaults feeds.conf.default
src-git third_party https://github.com/linkease/istore-packages.git;main
src-git diskman https://github.com/jjm2473/luci-app-diskman.git;dev
src-git oaf https://github.com/jjm2473/OpenAppFilter.git;dev8
src-git linkease_nas https://github.com/linkease/nas-packages.git;master
src-git linkease_nas_luci https://github.com/linkease/nas-packages-luci.git;main
src-git jjm2473_apps https://github.com/jjm2473/openwrt-apps.git;main
EOF

echo ">>> [2/4] 更新并安装所有官方 Feeds..."
./scripts/feeds update -a
./scripts/feeds install -a

echo ">>> [3/4] 升级 Golang 编译工具链至 1.26.x (满足新版 sing-box 与 MosDNS v5 编译要求)..."
rm -rf feeds/packages/lang/golang
git clone --depth=1 -b 26.x https://github.com/sbwml/packages_lang_golang.git feeds/packages/lang/golang

echo ">>> [4/4] 清理重复旧包并拉取最新精选第三方插件到 package/custom ..."
# 移除 feeds 中可能存在的同名旧版包，确保使用最新上游版本避免冲突
find ./feeds -name "Makefile" | grep -E "(v2ray-geodata|mosdns|luci-app-lucky|/lucky/Makefile|luci-app-homeproxy|luci-app-eqosplus)" | xargs -r dirname | xargs -r rm -rf

rm -rf package/custom
mkdir -p package/custom

# 1. HomeProxy (ImmortalWrt 官方维护的原生 sing-box 代理面板，适配 Firewall4/nftables)
#    版本需与固件自带 sing-box 匹配：24.10 分支自带 sing-box 1.12.x -> 使用 ImmortalWrt openwrt-24.10 分支版 HomeProxy
#                                    25.12 分支 -> 使用上游 master 版 HomeProxy
ISTOREOS_BRANCH="${ISTOREOS_BRANCH:-istoreos-24.10}"
if [ "${ISTOREOS_BRANCH}" = "istoreos-24.10" ]; then
  TMP_LUCI="$(mktemp -d)"
  git clone --depth=1 --filter=blob:none --sparse -b openwrt-24.10 https://github.com/immortalwrt/luci.git "${TMP_LUCI}"
  git -C "${TMP_LUCI}" sparse-checkout set applications/luci-app-homeproxy
  cp -r "${TMP_LUCI}/applications/luci-app-homeproxy" package/custom/luci-app-homeproxy
  rm -rf "${TMP_LUCI}"
  sed -i 's#include ../../luci.mk#include $(TOPDIR)/feeds/luci/luci.mk#' package/custom/luci-app-homeproxy/Makefile
else
  git clone --depth=1 -b master https://github.com/immortalwrt/homeproxy.git package/custom/luci-app-homeproxy
fi

# 2. MosDNS v5 + v2ray-geodata (国内外 DNS 精准分流防污染 + 乐观缓存 + 广告域名过滤)
git clone --depth=1 -b v5 https://github.com/sbwml/luci-app-mosdns.git package/custom/mosdns
git clone --depth=1 https://github.com/sbwml/v2ray-geodata.git package/custom/v2ray-geodata

# 3. Lucky (国产极低内存全能工具：DDNS + 反向代理 + 自动免费 SSL 证书 + 端口转发 + 网络唤醒)
git clone --depth=1 -b main https://github.com/gdy666/luci-app-lucky.git package/custom/luci-app-lucky

# 4. EQoSPlus (适配 Firewall4/nftables 的局域网单设备 IP/MAC 定时限速控制)
git clone --depth=1 -b main https://github.com/sirpdboy/luci-app-eqosplus.git package/custom/luci-app-eqosplus

echo ">>> 插件源码准备完成！当前 package/custom 目录列表："
ls -la package/custom
