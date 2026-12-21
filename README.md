# iStoreOS 自定义云编译 (ESXi 主路由 + 群晖 VMM 旁路由)

基于官方 [istoreos/istoreos](https://github.com/istoreos/istoreos) `istoreos-24.10` 分支和官方 x86_64_efi 配置种子，用 GitHub Actions 在云端编译，本机不需要搭建编译环境。

## 产物

| 文件 | 用途 | 默认参数 |
|---|---|---|
| `iStoreOS-ESXi-Main-80G.ova` | ESXi 主路由，直接部署 OVF 模板 | 80GB 精简置备、512MB 内存、2 vCPU、2 张 VMXNET3 网卡、后台 `192.168.2.1`、开启 DHCP |
| `iStoreOS-Synology-Side-80G.vmdk` | 群晖 VMM 旁路由 | 80GB、单网卡、后台 `192.168.2.3`、网关 `192.168.2.1`、关闭 DHCP/RA、开启 LAN 动态伪装 |
| `*-compact-efi.img.gz` | 原始精简镜像（物理机写盘/备用） | — |

默认账号 `root` / 密码 `password`，登录后请立即修改。

## 内置插件

- **代理**：HomeProxy（原生 sing-box，ImmortalWrt 维护）
- **DNS**：MosDNS v5（国内外分流、防污染、缓存）
- **远程访问**：Lucky（DDNS、反向代理、自动 SSL 证书、端口转发、网络唤醒）
- **网络优化**：软件流量分载（Flow Offloading 默认开启）、SQM（cake，降低高负载延迟）、BBR + FQ、TCP Fast Open、irqbalance、UPnP、针对 512MB 调整的 conntrack 参数
- **未内置**：OpenAppFilter、EQoSPlus（已移除以获得更高转发速度）
- **虚拟化**：open-vm-tools（ESXi）、qemu-ga（群晖 VMM）、VMXNET3 / PVSCSI / VirtIO 驱动
- **系统**：ZRAM 内存压缩、DiskMan、Ksmbd 轻量 SMB 共享、iStore 软件中心
- 默认**不内置 Docker**（512MB 内存不够用）；内存加到 1GB 以上可在构建时勾选 `enable_docker`

## 使用方法

1. 在 GitHub 新建一个仓库（公开仓库的 Actions 免费），把本目录全部内容推上去。
2. 打开仓库的 **Actions** → **Build Custom iStoreOS** → **Run workflow**，按需修改 IP、磁盘大小等参数后运行。
3. 大约 1.5～3 小时后，在 **Releases**（或本次运行的 Artifacts）里下载产物。

## ESXi 部署（主路由）

1. ESXi 网页端 → 创建/注册虚拟机 → **从 OVF 或 OVA 文件部署虚拟机** → 选择 `iStoreOS-ESXi-Main-80G.ova`。
2. 网络映射：**网卡 1 = WAN**（接光猫所在的端口组），**网卡 2 = LAN**（接内网端口组）。
3. 磁盘选择**精简置备**。如需 UEFI，在"虚拟机选项 → 引导选项"中把固件改为 EFI（镜像同时支持 BIOS 和 UEFI）。
4. 开机后访问 http://192.168.2.1。

## 群晖 VMM 部署（旁路由）

1. VMM → **映像** → **硬盘映像** → **新增** → 从电脑上传 `iStoreOS-Synology-Side-80G.vmdk`。
2. **虚拟机** → **新增 ▾ → 导入** → **从硬盘映像导入**，选择刚才上传的映像；CPU 1 核，内存 512MB～1GB，网络选 `Default VM Network`，打开"开机自动启动"。
3. 开机后访问 http://192.168.2.3。在需要使用代理的设备上，把**网关和 DNS**改成 `192.168.2.3`，或者在主路由 DHCP 里下发这个网关。

> 两个固件分别用于不同的独立网络环境（均默认使用 `192.168.2.x` 网段）；若以后放进同一网络，注意不要让主路由和旁路由同时对同一批设备开启透明代理。

## 以后扩容

在 ESXi / VMM 里调大虚拟磁盘后，SSH 登录执行 `istoreos-auto-expand`，最后一个分区（/overlay）会扩展到整块磁盘。

## 目录结构

```
.github/workflows/build-istoreos.yml   云编译工作流
config/custom-packages.config          插件清单（叠加在官方 config.seed 之上）
scripts/01-setup-feeds-and-pkgs.sh     软件源与第三方插件
scripts/02-generate-config.sh          生成 .config（裁剪不需要的物理机固件，处理 Docker/OAF 开关）
scripts/03-prepare-rootfs-files.sh     首次开机初始化（IP、DHCP、时区、BBR 等），区分主路由/旁路由
scripts/04-package-vm-images.sh        扩容并封装 OVA / VMDK
```
