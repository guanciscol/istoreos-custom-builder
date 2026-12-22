#!/usr/bin/env bash
set -euo pipefail

# =====================================================================
# 04-package-vm-images.sh
# 功能：将编译产出的 iStoreOS combined-efi.img.gz 扩容并封装为：
#       1) VMware ESXi 一键导入 .ova (默认 80GB 精简置备 + 512MB 内存 + 双 VMXNET3 网卡)
#       2) 群晖 VMM 一键导入 .vmdk / .ova / .img.gz (单臂旁路由)
#
# 参数环境变量：
#   SRC_IMG_GZ : 编译生成的 squashfs-combined-efi.img.gz 路径
#   OUT_DIR    : 输出目录
#   VM_NAME    : 导出的虚拟机与镜像前缀名称
#   DISK_GB    : 默认虚拟磁盘容量 GB (ESXi 主路由默认 80，群晖旁路由默认 20 或 80)
#   MEMORY_MB  : OVA 默认分配内存 MB (默认 512)
#   VCPU_COUNT : OVA 默认分配 CPU 核数 (默认 2)
#   PLATFORM   : "esxi-main" 或 "synology-side"
# =====================================================================

SRC_IMG_GZ="${1:?请传入 squashfs-combined-efi.img.gz 路径}"
OUT_DIR="${2:?请传入输出目录路径}"
VM_NAME="${VM_NAME:-iStoreOS-x86_64}"
DISK_GB="${DISK_GB:-80}"
MEMORY_MB="${MEMORY_MB:-512}"
VCPU_COUNT="${VCPU_COUNT:-2}"
PLATFORM="${PLATFORM:-esxi-main}"

mkdir -p "${OUT_DIR}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

echo ">>> [1/5] 备份原始精简版 .img.gz 并解压 RAW 镜像 (${VM_NAME})..."
cp -f "${SRC_IMG_GZ}" "${OUT_DIR}/${VM_NAME}-compact-efi.img.gz"
gzip -dc "${SRC_IMG_GZ}" > "${WORK_DIR}/work.img" || {
  RC=$?
  # OpenWrt/iStoreOS appends fwtool metadata to .img.gz, so gzip exits 2 ("trailing garbage ignored")
  if [ "${RC}" -ne 2 ] || [ ! -s "${WORK_DIR}/work.img" ]; then
    echo "    [错误] 解压 ${SRC_IMG_GZ} 失败 (exit=${RC})" >&2
    exit "${RC}"
  fi
  echo "    已忽略 OpenWrt 固件尾部元数据 (fwtool metadata)，解压正常。"
}

echo ">>> [2/5] 将虚拟磁盘稀疏扩容至 ${DISK_GB}GB，并无损拉伸 iStoreOS 第 3 分区 (/overlay)..."
qemu-img resize -f raw "${WORK_DIR}/work.img" "${DISK_GB}G"

# 迁移 GPT 备份分区表到 ${DISK_GB}GB 磁盘末尾，并在保留 PARTUUID 与 RESET000 初始化标记的前提下拉伸第 3 分区
sgdisk -e "${WORK_DIR}/work.img"
P3_INFO="$(sgdisk -i 3 "${WORK_DIR}/work.img" || true)"
if echo "${P3_INFO}" | grep -q "First sector:"; then
  P3_START="$(echo "${P3_INFO}" | awk '/First sector:/ {print $3}')"
  P3_GUID="$(echo "${P3_INFO}" | awk '/Partition unique GUID:/ {print $4}')"
  P3_TYPE="$(echo "${P3_INFO}" | awk '/Partition GUID code:/ {print $4}')"
  P3_NAME="$(echo "${P3_INFO}" | sed -n "s/.*Partition name: '\(.*\)'/\1/p")"
  [ -z "${P3_NAME}" ] && P3_NAME="userdata"

  echo "    检测到 iStoreOS Overlay 分区 (Part 3: 起始扇区=${P3_START}, GUID=${P3_GUID})，正在拉伸至 ${DISK_GB}GB..."
  sgdisk -d 3 \
         -n "3:${P3_START}:0" \
         -t "3:${P3_TYPE}" \
         -u "3:${P3_GUID}" \
         -c "3:${P3_NAME}" \
         "${WORK_DIR}/work.img"
  sgdisk -p "${WORK_DIR}/work.img"
else
  echo "    [提示] 未检测到独立第 3 分区，交由固件内置首次开机脚本自动扩容。"
fi

VMDK_FILENAME="${VM_NAME}-${DISK_GB}G-disk1.vmdk"
VMDK_PATH="${WORK_DIR}/${VMDK_FILENAME}"

echo ">>> [3/5] 转换为精简流优化 VMDK (streamOptimized，自动跳过空扇区，下载体积仅约 230MB)..."
qemu-img convert -f raw -O vmdk \
  -o adapter_type=lsilogic,subformat=streamOptimized \
  "${WORK_DIR}/work.img" \
  "${VMDK_PATH}"

# 同时单独导出一份 .vmdk (群晖 VMM「映像 -> 硬盘映像 -> 新增」可直接秒传该 VMDK！)
cp -f "${VMDK_PATH}" "${OUT_DIR}/${VM_NAME}-${DISK_GB}G.vmdk"

VMDK_SIZE_BYTES="$(stat -c '%s' "${VMDK_PATH}")"

if [ "${PLATFORM}" = "esxi-main" ]; then
  NIC_SUBTYPE="VmxNet3"
  EXTRA_NIC_XML=$(cat << 'EOF'
      <Item>
        <rasd:AddressOnParent>8</rasd:AddressOnParent>
        <rasd:AutomaticAllocation>true</rasd:AutomaticAllocation>
        <rasd:Connection>VM Network</rasd:Connection>
        <rasd:Description>LAN Network Adapter (eth1 -> br-lan)</rasd:Description>
        <rasd:ElementName>Network adapter 2 (LAN)</rasd:ElementName>
        <rasd:InstanceID>6</rasd:InstanceID>
        <rasd:ResourceSubType>VmxNet3</rasd:ResourceSubType>
        <rasd:ResourceType>10</rasd:ResourceType>
      </Item>
EOF
)
  NIC1_DESC="WAN Network Adapter (eth0 -> WAN)"
  NIC1_NAME="Network adapter 1 (WAN)"
else
  NIC_SUBTYPE="E1000"
  EXTRA_NIC_XML=""
  NIC1_DESC="Side Router LAN Adapter (eth0 -> br-lan)"
  NIC1_NAME="Network adapter 1 (LAN)"
fi

echo ">>> [4/5] 生成标准 OVF 1.0 描述文件与 SHA256 清单 (兼容 ESXi 6.7/7.0/8.0 & 群晖 VMM)..."
OVF_PATH="${WORK_DIR}/${VM_NAME}.ovf"
MF_PATH="${WORK_DIR}/${VM_NAME}.mf"

cat > "${OVF_PATH}" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<Envelope vmw:buildId="build-202612" xmlns="http://schemas.dmtf.org/ovf/envelope/1" xmlns:cim="http://schemas.dmtf.org/wbem/wscim/1/common" xmlns:ovf="http://schemas.dmtf.org/ovf/envelope/1" xmlns:rasd="http://schemas.dmtf.org/wbem/wscim/1/cim-schema/2/CIM_ResourceAllocationSettingData" xmlns:vmw="http://www.vmware.com/schema/ovf" xmlns:vssd="http://schemas.dmtf.org/wbem/wscim/1/cim-schema/2/CIM_VirtualSystemSettingData">
  <References>
    <File ovf:href="${VMDK_FILENAME}" ovf:id="file1" ovf:size="${VMDK_SIZE_BYTES}"/>
  </References>
  <DiskSection>
    <Info>Virtual disk information</Info>
    <Disk ovf:capacity="${DISK_GB}" ovf:capacityAllocationUnits="byte * 2^30" ovf:diskId="vmdisk1" ovf:fileRef="file1" ovf:format="http://www.vmware.com/interfaces/specifications/vmdk.html#streamOptimized"/>
  </DiskSection>
  <NetworkSection>
    <Info>The list of logical networks</Info>
    <Network ovf:name="VM Network">
      <Description>Default VM Network</Description>
    </Network>
  </NetworkSection>
  <VirtualSystem ovf:id="${VM_NAME}">
    <Info>Custom iStoreOS x86_64 Router (${PLATFORM})</Info>
    <Name>${VM_NAME}</Name>
    <OperatingSystemSection ovf:id="100" vmw:osType="other4xLinux64Guest">
      <Info>Linux 64-bit (iStoreOS / OpenWrt)</Info>
    </OperatingSystemSection>
    <VirtualHardwareSection>
      <Info>Virtual hardware requirements</Info>
      <System>
        <vssd:ElementName>Virtual Hardware Family</vssd:ElementName>
        <vssd:InstanceID>0</vssd:InstanceID>
        <vssd:VirtualSystemIdentifier>${VM_NAME}</vssd:VirtualSystemIdentifier>
        <vssd:VirtualSystemType>vmx-14</vssd:VirtualSystemType>
      </System>
      <Item>
        <rasd:AllocationUnits>hertz * 10^6</rasd:AllocationUnits>
        <rasd:Description>Number of Virtual CPUs</rasd:Description>
        <rasd:ElementName>${VCPU_COUNT} virtual CPU(s)</rasd:ElementName>
        <rasd:InstanceID>1</rasd:InstanceID>
        <rasd:ResourceType>3</rasd:ResourceType>
        <rasd:VirtualQuantity>${VCPU_COUNT}</rasd:VirtualQuantity>
      </Item>
      <Item>
        <rasd:AllocationUnits>byte * 2^20</rasd:AllocationUnits>
        <rasd:Description>Memory Size</rasd:Description>
        <rasd:ElementName>${MEMORY_MB}MB of memory</rasd:ElementName>
        <rasd:InstanceID>2</rasd:InstanceID>
        <rasd:ResourceType>4</rasd:ResourceType>
        <rasd:VirtualQuantity>${MEMORY_MB}</rasd:VirtualQuantity>
      </Item>
      <Item>
        <rasd:Address>0</rasd:Address>
        <rasd:Description>SCSI Controller (LSI Logic SAS)</rasd:Description>
        <rasd:ElementName>SCSI controller 0</rasd:ElementName>
        <rasd:InstanceID>3</rasd:InstanceID>
        <rasd:ResourceSubType>lsilogicsas</rasd:ResourceSubType>
        <rasd:ResourceType>6</rasd:ResourceType>
      </Item>
      <Item>
        <rasd:AddressOnParent>0</rasd:AddressOnParent>
        <rasd:ElementName>Hard disk 1 (${DISK_GB}GB Thin)</rasd:ElementName>
        <rasd:HostResource>ovf:/disk/vmdisk1</rasd:HostResource>
        <rasd:InstanceID>4</rasd:InstanceID>
        <rasd:Parent>3</rasd:Parent>
        <rasd:ResourceType>17</rasd:ResourceType>
      </Item>
      <Item>
        <rasd:AddressOnParent>7</rasd:AddressOnParent>
        <rasd:AutomaticAllocation>true</rasd:AutomaticAllocation>
        <rasd:Connection>VM Network</rasd:Connection>
        <rasd:Description>${NIC1_DESC}</rasd:Description>
        <rasd:ElementName>${NIC1_NAME}</rasd:ElementName>
        <rasd:InstanceID>5</rasd:InstanceID>
        <rasd:ResourceSubType>${NIC_SUBTYPE}</rasd:ResourceSubType>
        <rasd:ResourceType>10</rasd:ResourceType>
      </Item>
${EXTRA_NIC_XML}
    </VirtualHardwareSection>
  </VirtualSystem>
</Envelope>
EOF

(
  cd "${WORK_DIR}"
  OVF_SHA256="$(sha256sum "${VM_NAME}.ovf" | awk '{print $1}')"
  VMDK_SHA256="$(sha256sum "${VMDK_FILENAME}" | awk '{print $1}')"
  cat > "${MF_PATH}" << EOF
SHA256(${VM_NAME}.ovf)= ${OVF_SHA256}
SHA256(${VMDK_FILENAME})= ${VMDK_SHA256}
EOF

  echo ">>> [5/5] 封装 OVA 模板包 (严格遵循 OVF 规范以 .ovf 作为首个归档条目)..."
  tar --format=ustar -cf "${OUT_DIR}/${VM_NAME}-${DISK_GB}G.ova" \
    "${VM_NAME}.ovf" \
    "${VM_NAME}.mf" \
    "${VMDK_FILENAME}"
)

# 生成校验文件
(
  cd "${OUT_DIR}"
  rm -f SHA256SUMS.txt
  sha256sum *.ova *.vmdk *.img.gz > SHA256SUMS.txt
)

echo ">>> [${VM_NAME}] 虚拟机镜像封装全部完成！输出文件列表："
ls -lh "${OUT_DIR}"
