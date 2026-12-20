#!/usr/bin/env bash
# violet DroidSpace 内核 CI 构建脚本
# 基线：LineageOS/android_kernel_xiaomi_sm6150 (lineage-20)
set -euo pipefail

echo "===== 环境依赖 ====="
sudo apt-get update -qq
sudo apt-get install -y -qq bc bison flex libssl-dev libelf-dev cpio kmod \
  device-tree-compiler binutils-aarch64-linux-gnu binutils-arm-linux-gnueabi \
  build-essential > /dev/null

echo "===== 拉取工具链（clang r530567）====="
git clone --depth=1 \
  https://gitlab.com/itsshashanksp/android_prebuilts_clang_host_linux-x86_clang-r530567.git \
  "$GITHUB_WORKSPACE/clang"
export PATH="$GITHUB_WORKSPACE/clang/bin:$PATH"
clang --version | head -1

echo "===== 拉取内核源码（LOS sm6150, lineage-20）====="
git clone --depth=1 -b lineage-20 \
  https://github.com/LineageOS/android_kernel_xiaomi_sm6150.git \
  "$GITHUB_WORKSPACE/kernel"
cd "$GITHUB_WORKSPACE/kernel"

MAKEARGS="ARCH=arm64 CC=clang LD=ld.lld \
  CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
  HOSTCFLAGS=-fcommon"

echo "===== 配置：基座 + violet.config + droidspace.config ====="
make O=out $MAKEARGS vendor/sdmsteppe-perf_defconfig
# 片段直接追加进 out/.config 再 olddefconfig（与 LOS 构建等价）
# 注意：不能用 merge_config.sh 不带 -O —— 它会把结果写进源码根目录的 .config，
# 导致 prepare3 报 "is not clean" 且片段丢失
rm -f .config
cat arch/arm64/configs/vendor/violet.config \
    "$GITHUB_WORKSPACE/droidspace.config" >> out/.config
make O=out $MAKEARGS olddefconfig

echo "===== 校验 DroidSpace 必需选项（信息性，不阻断）====="
REQUIRED="CONFIG_NAMESPACES CONFIG_PID_NS CONFIG_UTS_NS CONFIG_IPC_NS \
CONFIG_USER_NS CONFIG_NET_NS CONFIG_SYSVIPC CONFIG_POSIX_MQUEUE \
CONFIG_DEVTMPFS CONFIG_CGROUP_PIDS CONFIG_CFS_BANDWIDTH \
CONFIG_CGROUP_DEVICE CONFIG_CGROUP_NET_PRIO CONFIG_NF_TABLES \
CONFIG_MACVLAN CONFIG_VETH"
MISSING=""
for opt in $REQUIRED; do
  if grep -q "^${opt}=y$" out/.config; then
    echo "  [OK]  $opt=y"
  else
    echo "  [MISS] $opt"
    MISSING="$MISSING $opt"
  fi
done
if [ -n "$MISSING" ]; then
  echo "NOTE_FIRST_RUN: 未生效:$MISSING（后续按 4.14 Kconfig 补依赖）"
fi
cp out/.config "$GITHUB_WORKSPACE/"  # 供 artifact 上传核对

echo "===== 编译 ====="
set -o pipefail
make O=out $MAKEARGS -j"$(nproc)" Image.gz 2>&1 | tail -n 60
echo "===== dtb/dtbo ====="
# 高通树用 dtbs 目标构建设备树；dtbo.img 有无规则不确定，均不阻断
make O=out $MAKEARGS dtbs     2>&1 | tail -n 8 || echo "rc=$? (dtbs)"
make O=out $MAKEARGS dtbo.img 2>&1 | tail -n 8 || echo "rc=$? (dtbo.img)"
OUTDIR="out/arch/arm64/boot"
if [ ! -f "$OUTDIR/dtb.img" ]; then
  echo "dtb.img 无 make 目标，收集全部 .dtb 拼接"
  find "$OUTDIR/dts" -name "*.dtb" | sort | tee /tmp/dtblist.txt
  N=$(wc -l < /tmp/dtblist.txt)
  echo "dtb count: $N"
  [ "$N" -gt 0 ] && cat $(cat /tmp/dtblist.txt) > "$OUTDIR/dtb.img"
fi
ls -l "$OUTDIR"/Image.gz "$OUTDIR"/dtb.img "$OUTDIR"/dtbo.img 2>/dev/null || true

echo "===== violet overlay dtbo 打包 ====="
# CONFIG_BUILD_ARM64_DT_OVERLAY=y 时 make dtbs 会同时产出 .dtbo
DTBO_DIR="out/arch/arm64/boot/dts/qcom"
VIOLET_DTBO="$DTBO_DIR/violet-sm6150-overlay.dtbo"
if [ ! -f "$OUTDIR/dtbo.img" ] && [ -f "$VIOLET_DTBO" ]; then
  find "$OUTDIR/dts" -name "*.dtbo" | sort
  python3 - "$VIOLET_DTBO" "$OUTDIR/dtbo.img" <<'PYEOF'
import struct, sys
blob = open(sys.argv[1], "rb").read()
PAGE = 2048
entry_off = 64                      # header(32)+entry(32)
dt_off = PAGE                       # 条目按 page 对齐
hdr = struct.pack(">8I", 0xd7b7ab1e, PAGE + len(blob), 32, 32, 1, 32, PAGE, 0)
ent = struct.pack(">6I", len(blob), dt_off, 0, 0, 0, 0)  # dt_size, dt_offset, id, rev, custom[2]
img = bytearray(PAGE + len(blob))
img[:32] = hdr; img[32:64] = ent; img[dt_off:dt_off+len(blob)] = blob
open(sys.argv[2], "wb").write(img)
print(f"packed dtbo.img: {len(blob)} bytes overlay, total {PAGE+len(blob)}")
PYEOF
fi

echo "===== 收集产物 ====="
mkdir -p "$GITHUB_WORKSPACE/kernel-out"
cp "$OUTDIR/Image.gz" "$GITHUB_WORKSPACE/kernel-out/"
cp "$OUTDIR/dtb.img"  "$GITHUB_WORKSPACE/kernel-out/" 2>/dev/null || true
cp "$OUTDIR/dtbo.img" "$GITHUB_WORKSPACE/kernel-out/" 2>/dev/null || true
cp out/.config "$GITHUB_WORKSPACE/kernel-out/kernel.config"

echo "===== 完成 ====="
ls -l "$GITHUB_WORKSPACE/kernel-out/"
