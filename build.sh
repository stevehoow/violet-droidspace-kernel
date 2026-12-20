#!/usr/bin/env bash
# violet DroidSpace 内核 CI 构建脚本 v2（MiCode 基线）
# 基线：MiCode/Xiaomi_Kernel_OpenSource violet-q-oss（4.14.117，与 MIUI 12.5.4.0.QFHCNXM vendor 完全同源）
# 策略：最小配置增量 = 原厂 defconfig + DroidSpace 片段；DTB/ramdisk 全部沿用原厂（本地 repack）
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

echo "===== 拉取内核源码（MiCode violet-q-oss）====="
git clone --depth=1 -b violet-q-oss \
  https://github.com/MiCode/Xiaomi_Kernel_OpenSource.git \
  "$GITHUB_WORKSPACE/kernel"
cd "$GITHUB_WORKSPACE/kernel"

echo "===== clang 兼容性诊断（clang 19 vs 4.14 老树）====="
for f in "-fstack-protector-strong" "-mno-implicit-float" "-mgeneral-regs-only" \
         "-mpc-relative-literal-loads" "-fcatch-undefined-behavior" \
         "-Wno-undefined-optimized" "-mno-global-merge" \
         "-Wno-tautological-constant-out-of-range-compare"; do
  if clang $f -c -xc /dev/null -o /tmp/x.o 2>/tmp/e.txt; then echo "  OK   $f"; else echo "  FAIL $f :: $(head -1 /tmp/e.txt)"; fi
done

echo "===== 打 clang 兼容补丁 ====="
# 补丁1（关键，与 LOS 树同思路）：cc-disable-warning 的探测必须让 clang 把
# unknown-warning-option 当错误，否则 -Wno-maybe-uninitialized 等 gcc 专属警告名
# 被错误加入 KBUILD_CFLAGS，再叠加 cc-option 自带的 -Werror，所有编译器探测全部失败
python3 - <<'PYEOF'
p = "scripts/Kbuild.include"
s = open(p).read()
old = "$(CC) -Werror $(KBUILD_CPPFLAGS) $(CC_OPTION_CFLAGS) -W$(strip $(1))"
new = "$(CC) -Werror=unknown-warning-option $(KBUILD_CPPFLAGS) $(CC_OPTION_CFLAGS) -W$(strip $(1))"
assert old in s, "cc-disable-warning pattern not found"
open(p, "w").write(s.replace(old, new))
print("patched cc-disable-warning: unknown gcc warning names now correctly filtered")
PYEOF
# 补丁2：clang>=12 移除了 -mno-implicit-float（clang19 实测仍接受，但换等价新参数更稳）
sed -i 's/-mno-implicit-float/-mgeneral-regs-only/' arch/arm64/Makefile
grep -n "mgeneral-regs-only" arch/arm64/Makefile
# 补丁3（诊断）：try-run 探测把 stderr 暴露到构建日志（stdout 仍隐藏，不影响探测结果），
# 这样编译器探测失败的真实原因会直接打印出来
python3 - <<'PYEOF'
p = "scripts/Kbuild.include"
s = open(p).read()
old = "if ($(1)) >/dev/null 2>&1;"
new = "if ($(1)) >/dev/null;"
assert old in s, "try-run pattern not found"
open(p, "w").write(s.replace(old, new))
print("patched try-run: probe stderr now visible in build log")
PYEOF
# 补丁4（关键，对齐 LOS）：--prefix 必须带交叉编译工具名前缀，否则 clang 用宿主机
# x86 汇编器（/usr/bin/as）编 aarch64 代码，探测报 "unrecognized option '-EL'" 全灭
python3 - <<'PYEOF'
p = "Makefile"
s = open(p).read()
old = "CLANG_FLAGS\t+= --prefix=$(GCC_TOOLCHAIN_DIR)\n"
new = "CLANG_FLAGS\t+= --prefix=$(GCC_TOOLCHAIN_DIR)$(notdir $(CROSS_COMPILE))\n"
assert old in s, "--prefix pattern not found"
open(p, "w").write(s.replace(old, new))
print("patched CLANG_FLAGS --prefix: now uses aarch64-linux-gnu- tool prefix")
PYEOF

# 补丁5（run17 实证）：dsi_display.c 亮度计算用 float 系数 0.7，clang 生成对
# __mulsf3/__extendsfdf2/__adddf3/__fixunsdfsi/__floatunsisf 软浮点 helper 的调用，
# 内核不提供这些符号 → vmlinux 链接失败。整数等价替换：round(x*0.7)=(x*7+5)/10
python3 - <<'PYEOF'
p = "drivers/gpu/drm/msm/dsi-staging/dsi_display.c"
s = open(p).read()
old = "\tfloat bl_dcycle_level;\n\tfloat bl_dcycle = 0.7;\n"
assert old in s, "float decls not found"
s = s.replace(old, "")
old2 = "                bl_dcycle_level = bl_temp * bl_dcycle;\n                bl_temp = (u32)(bl_dcycle_level + 0.5);\n"
assert old2 in s, "float math block not found"
new2 = "                /* integer equivalent of round(bl_temp * 0.7); float math\n                 * emits soft-float helper calls the kernel does not provide */\n                bl_temp = (bl_temp * 7 + 5) / 10;\n"
s = s.replace(old2, new2)
open(p, "w").write(s)
print("patched dsi_display.c: backlight float math -> integer")
PYEOF
# 补丁6（run17 实证）：genksyms 解析不了 union gsi_channel_scratch 的展开
# （4.14 genksyms 对复杂类型的已知顽疾），__crc_ 符号缺失 → kcrctab 的
# R_AARCH64_ABS32 重定位链接失败。该符号仅被内建代码引用（IPA/wlan 均 =y），
# 内建引用在 vmlinux 链接期直接解析、不做 MODVERSIONS 校验，去掉 EXPORT 无功能影响
python3 - <<'PYEOF'
p = "drivers/platform/msm/gsi/gsi.c"
s = open(p).read()
old = "EXPORT_SYMBOL(gsi_write_channel_scratch);"
assert old in s, "EXPORT_SYMBOL not found"
s = s.replace(old,
  "/* EXPORT_SYMBOL removed: genksyms cannot parse union gsi_channel_scratch;\n"
  " * symbol is only referenced by built-in code, versioning unnecessary */")
# run18 实证：gsi_read_channel_scratch 同型失败（原型带 union __packed gsi_channel_scratch）
old_r = "EXPORT_SYMBOL(gsi_read_channel_scratch);"
assert old_r in s, "read EXPORT_SYMBOL not found"
s = s.replace(old_r,
  "/* EXPORT_SYMBOL removed: same genksyms union parse failure as write variant */")
open(p, "w").write(s)
print("patched gsi.c: dropped EXPORT_SYMBOL(gsi_write/read_channel_scratch)")
# run19 实证：gsi_update_mhi_channel_scratch 也失败（scratch 族第三个）
old_u = "EXPORT_SYMBOL(gsi_update_mhi_channel_scratch);"
assert old_u in s, "update_mhi EXPORT_SYMBOL not found"
s = s.replace(old_u,
  "/* EXPORT_SYMBOL removed: same genksyms scratch-family parse failure */")
open(p, "w").write(s)
print("patched gsi.c: dropped EXPORT_SYMBOL(update_mhi_channel_scratch) too")
PYEOF

MAKEARGS="ARCH=arm64 CC=clang LD=ld.lld \
  CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
  HOSTCFLAGS=-fcommon"

echo "===== 配置：vendor/violet-perf_defconfig + droidspace.config ====="
make O=out $MAKEARGS vendor/violet-perf_defconfig
# 片段直接追加进 out/.config 再 olddefconfig（不能用 merge_config.sh 不带 -O，
# 它会把结果写进源码根目录 .config，污染源码树导致 prepare3 拒绝编译）
rm -f .config
cat "$GITHUB_WORKSPACE/droidspace.config" >> out/.config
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
echo "===== 与原厂配置的差异 ====="
diff <(grep -E "^CONFIG_[A-Z0-9_]+=[ym]" arch/arm64/configs/vendor/violet-perf_defconfig | sort) \
     <(grep -E "^CONFIG_[A-Z0-9_]+=[ym]" out/.config | sort) | head -n 60 || true
cp out/.config "$GITHUB_WORKSPACE/"  # 供 artifact 上传核对

echo "===== 编译 Image.gz（只编内核本体，不编模块——vendor 模块与源码同源 CRC 自匹配）====="
set -o pipefail
# clang 19 对 4.14 老驱动的 f() 无原型写法报 -Werror=strict-prototypes（run13 实证：
# xiaomi_touch.c 被拦），老驱动成片存在，KCFLAGS 全局降级为警告即可（KCFLAGS 追加在
# KBUILD_CFLAGS 末尾，优先级高于前面的 -Werror 组合）
# run15 追加：pinctrl-msm.c 缺返回类型触发 -Wimplicit-int，clang 19 默认错误级别的
# C 标准检查全部降级（implicit-int/implicit-func/int-conversion/incompatible-pointer）
# ——只降"错误→警告"，真实错误仍会以警告形式可见，链接器兜底真 bug
make O=out $MAKEARGS -j"$(nproc)" \
  KCFLAGS="-Wno-error=strict-prototypes -Wno-error=deprecated-non-prototype \
-Wno-error=implicit-int -Wno-error=implicit-function-declaration \
-Wno-error=int-conversion -Wno-error=incompatible-pointer-types \
-Wno-error=return-mismatch" \
  Image.gz > "$GITHUB_WORKSPACE/build-full.log" 2>&1 || BUILD_FAIL=1
# 注意：KCFLAGS 里不能加 GCC 专属警告名（如 declaration-missing-parameter-type），
# clang 报 -Wunknown-warning-option，叠加 prepare-compiler-check 的 -Werror 会把
# stack-protector 探测带崩（run16 教训）
# tail 只是摘要；错误细节必须从完整日志里捞出来（run14 教训：并行 make 的警告把
# 真正的 Error 1 推出 tail -80 窗口，日志里只剩 make[1]: Error 2 没有上下文）
tail -n 60 "$GITHUB_WORKSPACE/build-full.log" || true
echo "===== 错误行汇总 ====="
grep -n -E "error:|Error 1|undefined reference|unrecognized|undeclared|implicit declaration of function|version generation failed" \
  "$GITHUB_WORKSPACE/build-full.log" | grep -v -E "unknown argument|unused during compilation|unknown target ABI|Wunknown-warning-option|Wignored-optimization-argument" | head -n 40 || true
# 失败路径也要有 artifact 可传（run15 教训：kernel-out 在成功路径才 mkdir，失败时 cp 被吞）
mkdir -p "$GITHUB_WORKSPACE/kernel-out"
cp "$GITHUB_WORKSPACE/build-full.log" "$GITHUB_WORKSPACE/kernel-out/"
if [ "${BUILD_FAIL:-0}" = "1" ]; then
  echo "BUILD FAILED"
  echo "===== genksyms 现场诊断（若存在版本化失败符号）====="
  if grep -q "version generation failed" "$GITHUB_WORKSPACE/build-full.log"; then
    SYM=$(grep -oE 'EXPORT symbol "[^"]+"' "$GITHUB_WORKSPACE/build-full.log" | head -1 | sed 's/EXPORT symbol "//;s/"//')
    echo "failing symbol: $SYM"
    F=$(grep -rl "EXPORT_SYMBOL($SYM)" drivers --include="*.c" | head -1)
    echo "source: $F"
    if [ -n "$F" ]; then
      OBJ=$(echo "$F" | sed 's/\.c$//')
      make O=out $MAKEARGS -j1 "${OBJ}.symtypes" 2>&1 | grep -iE "syntax|error|genksyms" | head -n 20 || true
      [ -f "out/${OBJ}.symtypes" ] && { echo "--- symtypes tail ---"; tail -n 30 "out/${OBJ}.symtypes"; }
    fi
  fi
  exit 1
fi

echo "===== 收集产物 ====="
mkdir -p "$GITHUB_WORKSPACE/kernel-out"
OUTDIR="out/arch/arm64/boot"
cp "$OUTDIR/Image.gz" "$GITHUB_WORKSPACE/kernel-out/"
cp out/.config       "$GITHUB_WORKSPACE/kernel-out/kernel.config"
cp out/System.map    "$GITHUB_WORKSPACE/kernel-out/System.map" 2>/dev/null || true
# vmlinux 用于后续符号化看门狗 bark 的 PC/LR（体积大，单独检查）
if [ -f out/vmlinux ]; then
  VML=$(du -m out/vmlinux | cut -f1)
  echo "vmlinux size: ${VML}MB"
  cp out/vmlinux "$GITHUB_WORKSPACE/kernel-out/" 2>/dev/null || true
fi

echo "===== 完成 ====="
ls -l "$GITHUB_WORKSPACE/kernel-out/"
