#!/usr/bin/env bash
set -euo pipefail

# =====================================================================
# 03-prepare-rootfs-files.sh
# 功能：为固件注入首次启动预置脚本 (files/)
# 支持两种模式一键切换打包：
#   ROLE=main-esxi     -> ESXi 主路由模式 (默认后台 IP 192.168.2.1，开 DHCP，启用 open-vm-tools)
#   ROLE=side-synology -> 群晖 VMM 旁路由模式 (单网口静态 IP，关 DHCP/IPv6 RA，开 LAN 动态伪装，启用 qemu-ga)
# =====================================================================

ROLE="${ROLE:-main-esxi}"
MAIN_LAN_IP="${MAIN_LAN_IP:-192.168.2.1}"
MAIN_NETMASK="${MAIN_NETMASK:-255.255.255.0}"

SIDE_LAN_IP="${SIDE_LAN_IP:-192.168.2.3}"
SIDE_NETMASK="${SIDE_NETMASK:-255.255.255.0}"
SIDE_GATEWAY="${SIDE_GATEWAY:-192.168.2.1}"
SIDE_DNS="${SIDE_DNS:-192.168.2.1 223.5.5.5 119.29.29.29}"

echo ">>> 正在生成 [${ROLE}] 模式的固件预置配置 (files/)..."
rm -rf files
mkdir -p files/etc/sysctl.d files/etc/uci-defaults files/usr/bin

# ---------------------------------------------------------------------
# 1. 内核级网络优化 & 512MB 内存保护参数 (/etc/sysctl.d/99-custom-netopt.conf)
# ---------------------------------------------------------------------
cat > files/etc/sysctl.d/99-custom-netopt.conf << 'EOF'
# 开启 TCP BBR 拥塞控制算法与 FQ 队列，显著提升跨境 sing-box 吞吐与抗丢包能力
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 开启 TCP Fast Open (客户端+服务端)
net.ipv4.tcp_fastopen = 3

# 针对 512MB 内存精确调优连接追踪上限：兼顾 P2P/多设备并发且绝不撑爆内存
net.netfilter.nf_conntrack_max = 32768
net.netfilter.nf_conntrack_tcp_timeout_established = 7200
net.netfilter.nf_conntrack_udp_timeout = 60
net.netfilter.nf_conntrack_udp_timeout_stream = 180

# 适度提升网络收发缓冲区
net.core.rmem_max = 8388608
net.core.wmem_max = 8388608
net.core.netdev_max_backlog = 4096
net.core.somaxconn = 2048

# 配合 ZRAM 内存压缩交换分区，积极压缩冷数据防止 512MB 突发 OOM
vm.swappiness = 80
vm.vfs_cache_pressure = 120
EOF

# ---------------------------------------------------------------------
# 2. 在线无损扩容工具 (/usr/bin/istoreos-auto-expand)
#    说明：云编译生成的 80GB OVA/VMDK 已在构建期直接扩容好第 3 分区 (Overlay)，
#          此工具作为双保险：若用户日后在 ESXi / 群晖 VMM 后台继续调大虚拟硬盘，
#          执行 istoreos-auto-expand (或首次启动时) 可自动无损吃满新增空间。
# ---------------------------------------------------------------------
cat > files/usr/bin/istoreos-auto-expand << 'EOF'
#!/bin/sh
# 自动检测系统盘末尾未分配空间并无损扩展最后一个分区 (/overlay)

ROOT_DEV=""
for candidate in /dev/sda /dev/vda /dev/nvme0n1; do
  if [ -b "$candidate" ]; then
    ROOT_DEV="$candidate"
    break
  fi
done

[ -z "$ROOT_DEV" ] && exit 0
command -v parted >/dev/null 2>&1 || exit 0

# 修复可能存在的大盘 GPT 备份表偏移提示
if command -v sgdisk >/dev/null 2>&1; then
  sgdisk -e "$ROOT_DEV" >/dev/null 2>&1 || true
fi

LAST_PART_NUM=$(parted -s "$ROOT_DEV" print 2>/dev/null | awk '/^ [0-9]+/ {n=$1} END {print n}')
[ -z "$LAST_PART_NUM" ] && exit 0

case "$ROOT_DEV" in
  *nvme*) PART_DEV="${ROOT_DEV}p${LAST_PART_NUM}" ;;
  *)      PART_DEV="${ROOT_DEV}${LAST_PART_NUM}" ;;
esac

[ -b "$PART_DEV" ] || exit 0

# 拉伸最后一个分区到 100%
parted -s "$ROOT_DEV" resizepart "$LAST_PART_NUM" 100% >/dev/null 2>&1 || true

# 在线扩展文件系统 (兼容 ext4 与 f2fs)
FSTYPE=$(blkid -o value -s TYPE "$PART_DEV" 2>/dev/null || true)
case "$FSTYPE" in
  ext4)
    command -v resize2fs >/dev/null 2>&1 && resize2fs "$PART_DEV" >/dev/null 2>&1 || true
    ;;
  f2fs)
    command -v resize.f2fs >/dev/null 2>&1 && resize.f2fs "$PART_DEV" >/dev/null 2>&1 || true
    ;;
esac

exit 0
EOF
chmod +x files/usr/bin/istoreos-auto-expand

# ---------------------------------------------------------------------
# 3. 通用中国大陆环境初始化 (/etc/uci-defaults/95-common-china-opt)
# ---------------------------------------------------------------------
cat > files/etc/uci-defaults/95-common-china-opt << 'EOF'
#!/bin/sh

# 设置中国标准时间 (Asia/Shanghai) 与国内高可用 NTP 授时服务器
uci -q batch << 'EOT'
set system.@system[0].zonename='Asia/Shanghai'
set system.@system[0].timezone='CST-8'
delete system.ntp.server
add_list system.ntp.server='ntp.aliyun.com'
add_list system.ntp.server='ntp.tencent.com'
add_list system.ntp.server='cn.pool.ntp.org'
add_list system.ntp.server='time.apple.com'
EOT
uci -q commit system

# 启用多核网卡中断均衡 (irqbalance)
if [ -f /etc/config/irqbalance ]; then
  uci -q set irqbalance.irqbalance.enabled='1'
  uci -q commit irqbalance
fi

# 防火墙默认优化：开启 SYN-Flood 防护；默认关闭软件流量分载以确保 OpenAppFilter(应用过滤) DPI 与 sing-box TPROXY 精准生效
# (若不使用应用过滤且追求极限 NAT 吞吐，可在后台「网络 -> 防火墙」手动勾选软件流量分载)
uci -q set firewall.@defaults[0].synflood_protect='1'
uci -q set firewall.@defaults[0].flow_offloading='0'
uci -q set firewall.@defaults[0].flow_offloading_hw='0'
uci -q commit firewall

# 512MB 低内存优化：如果系统同时携带了传统 samba4，默认禁用其开机自启，优先推荐用更轻量的 Ksmbd
if [ -x /etc/init.d/samba4 ]; then
  /etc/init.d/samba4 disable >/dev/null 2>&1 || true
fi

# 首次开机尝试检查并吃满虚拟磁盘空间
/usr/bin/istoreos-auto-expand >/dev/null 2>&1 || true

exit 0
EOF
chmod +x files/etc/uci-defaults/95-common-china-opt

# ---------------------------------------------------------------------
# 4. 角色专属网络与虚拟化服务配置 (/etc/uci-defaults/zzz-99-router-role)
#    命名为 zzz-99-* 确保在系统默认 99-default_network 之后最后执行！
# ---------------------------------------------------------------------
if [ "${ROLE}" = "main-esxi" ]; then
  cat > files/etc/uci-defaults/zzz-99-router-role << EOF
#!/bin/sh
# === VMware ESXi 主路由模式初始化 ===
# 默认拓扑：eth0 = WAN (拨号/上级DHCP)，eth1+ = LAN (${MAIN_LAN_IP}，开启 DHCP 服务)

uci -q set system.@system[0].hostname='iStoreOS-Main'
uci -q commit system

# 若虚拟机分配了至少 2 张网卡，确保 eth0=WAN、其余网卡桥接为 br-lan；若仅 1 张网卡用于临时调试，则绑定到 LAN 以便访问后台
ETH_LIST=\$(ls /sys/class/net/ | grep '^eth' | sort)
ETH_COUNT=\$(echo "\$ETH_LIST" | wc -w)

if [ "\$ETH_COUNT" -ge 2 ]; then
  LAN_PORTS=\$(echo "\$ETH_LIST" | grep -v '^eth0$' | tr '\n' ' ' | sed 's/ *$//')
  uci -q set network.@device[0].ports="\$LAN_PORTS"
  uci -q set network.wan=interface
  uci -q set network.wan.device='eth0'
  uci -q set network.wan.proto='dhcp'
  uci -q set network.wan6=interface
  uci -q set network.wan6.device='eth0'
  uci -q set network.wan6.proto='dhcpv6'
fi

uci -q batch << 'EOT'
set network.lan.proto='static'
set network.lan.ipaddr='${MAIN_LAN_IP}'
set network.lan.netmask='${MAIN_NETMASK}'
delete network.lan.gateway
EOT
uci -q commit network

# 确保主路由 LAN 口开启 DHCP 服务 (分配 .100 ~ .249)
uci -q batch << 'EOT'
set dhcp.lan.ignore='0'
set dhcp.lan.start='100'
set dhcp.lan.limit='150'
set dhcp.lan.leasetime='12h'
set dhcp.lan.force='1'
EOT
uci -q commit dhcp

# 启用 ESXi open-vm-tools，关闭无需用到的 qemu-ga
[ -x /etc/init.d/open-vm-tools ] && /etc/init.d/open-vm-tools enable >/dev/null 2>&1 || true
[ -x /etc/init.d/vmtoolsd ] && /etc/init.d/vmtoolsd enable >/dev/null 2>&1 || true
[ -x /etc/init.d/qemu-ga ] && /etc/init.d/qemu-ga disable >/dev/null 2>&1 || true

exit 0
EOF

elif [ "${ROLE}" = "side-synology" ]; then
  cat > files/etc/uci-defaults/zzz-99-router-role << EOF
#!/bin/sh
# === 群晖 VMM (Virtual Machine Manager) 单臂旁路由模式初始化 ===
# 默认后台静态 IP : ${SIDE_LAN_IP}
# 上级主路由网关  : ${SIDE_GATEWAY}
# 核心保护        : 彻底关闭 LAN 口 DHCP 与 IPv6 RA 通告（绝不干扰主路由）、开启 LAN 动态伪装防丢包

uci -q set system.@system[0].hostname='iStoreOS-Side'
uci -q commit system

# 将单网口 eth0 固定桥接到 br-lan，并移除多余的 wan/wan6 接口
if uci -q get network.@device[0] >/dev/null 2>&1; then
  uci -q set network.@device[0].name='br-lan'
  uci -q set network.@device[0].type='bridge'
  uci -q delete network.@device[0].ports
  uci -q add_list network.@device[0].ports='eth0'
fi

uci -q delete network.wan
uci -q delete network.wan6

uci -q batch << 'EOT'
set network.lan=interface
set network.lan.device='br-lan'
set network.lan.proto='static'
set network.lan.ipaddr='${SIDE_LAN_IP}'
set network.lan.netmask='${SIDE_NETMASK}'
set network.lan.gateway='${SIDE_GATEWAY}'
delete network.lan.dns
EOT

for dns_ip in ${SIDE_DNS}; do
  uci -q add_list network.lan.dns="\$dns_ip"
done
uci -q commit network

# 【旁路由铁律】彻底禁用 LAN 口 DHCPv4 / DHCPv6 / IPv6 RA 服务，防止与主路由抢 DHCP 导致全家断网
uci -q batch << 'EOT'
set dhcp.lan.ignore='1'
set dhcp.lan.dhcpv6='disabled'
set dhcp.lan.ra='disabled'
set dhcp.lan.ndp='disabled'
EOT
uci -q commit dhcp

# 开启 LAN 防火墙区域的 IP 动态伪装 (Masquerade) 与 MSS 钳制，解决国内旁路由常见的非对称路由丢包问题
ZONE_IDX=0
while uci -q get firewall.@zone[\$ZONE_IDX] >/dev/null 2>&1; do
  if [ "\$(uci -q get firewall.@zone[\$ZONE_IDX].name)" = "lan" ]; then
    uci -q set firewall.@zone[\$ZONE_IDX].masq='1'
    uci -q set firewall.@zone[\$ZONE_IDX].mtu_fix='1'
  fi
  ZONE_IDX=\$((ZONE_IDX + 1))
done
uci -q commit firewall

# 启用群晖 VMM (QEMU/KVM) 专用 Guest Agent，在群晖 VMM 面板直接显示 IP 并支持软关机
[ -x /etc/init.d/qemu-ga ] && /etc/init.d/qemu-ga enable >/dev/null 2>&1 || true
[ -x /etc/init.d/open-vm-tools ] && /etc/init.d/open-vm-tools disable >/dev/null 2>&1 || true

exit 0
EOF
else
  echo "未知 ROLE: ${ROLE}" >&2
  exit 1
fi

chmod +x files/etc/uci-defaults/zzz-99-router-role
echo ">>> [${ROLE}] 模式预置文件生成完毕！"
