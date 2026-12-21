#!/usr/bin/env bash
set -euo pipefail

# =====================================================================
# 02-generate-config.sh
# 功能：基于 iStoreOS 官方 x86_64_efi/config.seed 生成针对虚拟机优化的 .config
# 环境变量：
#   CUSTOM_CONFIG_FILE : 自定义包配置文件路径 (默认 ../config/custom-packages.config)
#   ENABLE_DOCKER      : 是否内置 Docker (默认 false，针对 512MB 内存深度减负)
#   ENABLE_OAF         : 是否内置 OpenAppFilter 上网应用过滤 (默认 true)
# =====================================================================

CUSTOM_CONFIG_FILE="${CUSTOM_CONFIG_FILE:-../config/custom-packages.config}"
ENABLE_DOCKER="${ENABLE_DOCKER:-false}"
ENABLE_OAF="${ENABLE_OAF:-true}"

echo ">>> [1/5] 获取 iStoreOS 官方 x86_64_efi 配置种子..."
if curl -fsSL --retry 3 --connect-timeout 15 "https://fw0.koolcenter.com/iStoreOS/x86_64_efi/config.seed" -o .config; then
  echo "    已成功下载官方 config.seed。"
else
  echo "    [提示] 官方镜像站连接超时，使用内置等效 x86_64 基础种子..."
  cat > .config << 'EOF'
CONFIG_TARGET_x86=y
CONFIG_TARGET_x86_64=y
CONFIG_TARGET_x86_64_DEVICE_generic=y
CONFIG_DEVEL=y
CONFIG_CCACHE=y
CONFIG_BPF_TOOLCHAIN_NONE=y
CONFIG_KERNEL_BPF_EVENTS=y
CONFIG_KERNEL_CGROUP_DEVICE=y
CONFIG_KERNEL_CGROUP_FREEZER=y
CONFIG_KERNEL_PSI=y
CONFIG_KERNEL_XDP_SOCKETS=y
CONFIG_LIBCURL_OPENSSL=y
CONFIG_LIBCURL_ZSTD=y
# CONFIG_PACKAGE_dnsmasq is not set
CONFIG_PACKAGE_dnsmasq-full=y
CONFIG_PACKAGE_dnsmasq_full_auth=y
CONFIG_PACKAGE_dnsmasq_full_conntrack=y
CONFIG_PACKAGE_dnsmasq_full_dhcp=y
CONFIG_PACKAGE_dnsmasq_full_dhcpv6=y
CONFIG_PACKAGE_dnsmasq_full_dnssec=y
CONFIG_PACKAGE_dnsmasq_full_ipset=y
CONFIG_PACKAGE_dnsmasq_full_nftset=y
CONFIG_PACKAGE_luci=y
CONFIG_PACKAGE_luci-compat=y
CONFIG_PACKAGE_luci-ssl=y
CONFIG_PACKAGE_luci-app-argon-config=y
CONFIG_PACKAGE_luci-i18n-argon-config-zh-cn=y
CONFIG_PACKAGE_luci-app-firewall=y
CONFIG_PACKAGE_luci-i18n-firewall-zh-cn=y
CONFIG_PACKAGE_luci-app-ttyd=y
CONFIG_PACKAGE_luci-i18n-ttyd-zh-cn=y
CONFIG_PACKAGE_luci-app-filetransfer=y
CONFIG_PACKAGE_luci-i18n-filetransfer-zh-cn=y
CONFIG_PACKAGE_htop=y
CONFIG_PACKAGE_curl=y
CONFIG_PACKAGE_wget-ssl=y
CONFIG_PACKAGE_ca-certificates=y
CONFIG_PACKAGE_ca-bundle=y
CONFIG_PACKAGE_ip-full=y
CONFIG_PACKAGE_openssh-sftp-server=y
EOF
fi

echo ">>> [2/5] 针对 GitHub Actions 云编译与虚拟机场景精简无用物理硬件固件..."
# 关闭全量内核模块打包与独立 ImageBuilder，编译耗时从 2.5 小时缩短至 ~40 分钟
sed -i 's/^CONFIG_ALL_KMODS=y/# CONFIG_ALL_KMODS is not set/' .config
sed -i 's/^CONFIG_IB_STANDALONE=y/# CONFIG_IB_STANDALONE is not set/' .config

# 移除虚拟机完全用不到的独立显卡固件 (AMD/Radeon/Intel Xe) 与物理无线网卡大体积固件
for fw_pkg in \
  amdgpu-firmware radeon-firmware xe-firmware ivpu-firmware \
  bnx2x-firmware qed-firmware e100-firmware edgeport-firmware \
  iwlwifi-firmware-ax101 iwlwifi-firmware-ax200 iwlwifi-firmware-ax201 \
  iwlwifi-firmware-ax210 iwlwifi-firmware-ax211 iwlwifi-firmware-ax411 \
  iwlwifi-firmware-be200 iwlwifi-firmware-iwl8265 mwifiex-pcie-firmware \
  kmod-drm-amdgpu kmod-drm-radeon kmod-drm-xe-sriov kmod-drm-ivpu \
  nvtop; do
  sed -i "s/^CONFIG_PACKAGE_${fw_pkg}=y/# CONFIG_PACKAGE_${fw_pkg} is not set/" .config
done

echo ">>> [3/5] 根据内存策略处理 Docker 组件 (ENABLE_DOCKER=${ENABLE_DOCKER})..."
if [ "${ENABLE_DOCKER}" != "true" ]; then
  echo "    512MB 低内存纯净路由模式：移除 Docker 守护进程 (节省约 90MB 常驻内存)..."
  for dk_pkg in docker docker-compose dockerd containerd runc tini luci-app-dockerman luci-i18n-dockerman-zh-cn; do
    sed -i "s/^CONFIG_PACKAGE_${dk_pkg}=y/# CONFIG_PACKAGE_${dk_pkg} is not set/" .config
  done
fi

echo ">>> [4/5] 叠加定制插件配置 (${CUSTOM_CONFIG_FILE})..."
cat "${CUSTOM_CONFIG_FILE}" >> .config

if [ "${ENABLE_OAF}" != "true" ]; then
  echo "    用户选择关闭 OpenAppFilter 应用过滤..."
  for oaf_pkg in luci-app-oaf luci-i18n-oaf-zh-cn appfilter kmod-oaf; do
    sed -i "s/^CONFIG_PACKAGE_${oaf_pkg}=y/# CONFIG_PACKAGE_${oaf_pkg} is not set/" .config
  done
fi

echo ">>> [5/5] 执行 make defconfig 自动补全依赖并校验核心插件..."
make defconfig

echo ">>> 核心定制软件包启用状态核验："
grep -E "^CONFIG_PACKAGE_(luci-app-homeproxy|sing-box|luci-app-mosdns|luci-app-lucky|luci-app-oaf|luci-app-eqosplus|luci-app-sqm|open-vm-tools|qemu-ga|zram-swap|luci-app-ksmbd)=" .config || true
