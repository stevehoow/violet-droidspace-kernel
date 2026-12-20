#!/usr/bin/env bash
# violet DroidSpace 内核 CI 构建脚本 v2（MiCode 基线）
# 基线：MiCode/Xiaomi_Kernel_OpenSource violet-q-oss（4.14.117，与 MIUI 12.5.4.0.QFHCNXM vendor 完全同源）
# 策略：最小配置增量 = 原厂 defconfig + DroidSpace 片段；DTB/ramdisk 全部沿用原厂（本地 repack）
set -euo pipefail

echo "===== 环境依赖 ====="
sudo apt-get update -qq
sudo apt-get install -y -qq bc bison flex libssl-dev libelf-dev cpio kmod \
  device-tree-compiler binutils-aarch64-linux-gnu binutils-arm-linux-gnueabi \
  gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi \
  build-essential > /dev/null
aarch64-linux-gnu-gcc --version | head -1

echo "===== 拉取内核源码（MiCode violet-q-oss）====="
git clone --depth=1 -b violet-q-oss \
  https://github.com/MiCode/Xiaomi_Kernel_OpenSource.git \
  "$GITHUB_WORKSPACE/kernel"
cd "$GITHUB_WORKSPACE/kernel"

echo "===== GCC 构建（run23）：还原小米官方编译方式 ====="
# 二分结论（run22）：纯净 perf_defconfig 也卡 logo → clang19 代码生成是死因主嫌。
# MiCode 官方即 GCC 构建（stock 内核 = GCC 产物），本脚本切回 GCC，编译器变量归零。
# clang 专属补丁 1/4 移除；保留补丁 2（GCC11 认 -mgeneral-regs-only）、3（诊断无害）、
# 5（dsi_display 整数化，GCC 下同样避免软浮点风险）、6（gsi EXPORT，genksyms 与编译器无关）
# 补丁2：统一 FP 隔离参数（GCC 11 不认老参数 -mno-implicit-float，等价新参数 GCC 认）
sed -i 's/-mno-implicit-float/-mgeneral-regs-only/' arch/arm64/Makefile
grep -n "mgeneral-regs-only" arch/arm64/Makefile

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
# 补丁6（run17~run20 实证）：genksyms 对 gsi.c 的导出符号版本化接力式失败
# （write/read/update_mhi/query_channel_db_addr 四连，且后者在 symtypes 里明明解析成功
# 却仍失败——genksyms 4.14 对该文件类型网络的 CRC 生成有深层缺陷，逐个删无底洞）。
# 终局方案：gsi.c 全部 EXPORT_SYMBOL 一次清除。
# 安全性：GSI 只服务内建 IPA 驱动（CONFIG_IPA=y、wlan=y），内建引用在 vmlinux
# 链接期直接解析、不做 MODVERSIONS 校验；万一某 vendor ko 引用，仅该模块加载失败。
python3 - <<'PYEOF'
import re
p = "drivers/platform/msm/gsi/gsi.c"
s = open(p).read()
n = len(re.findall(r'^EXPORT_SYMBOL\(\w+\);', s, flags=re.M))
s = re.sub(r'^EXPORT_SYMBOL\((\w+)\);',
           r'/* EXPORT_SYMBOL(\1) removed: genksyms CRC generation fails on gsi types; built-in only */',
           s, flags=re.M)
assert n >= 40, f"unexpected EXPORT count {n}"
open(p, "w").write(s)
print(f"patched gsi.c: removed all {n} EXPORT_SYMBOL")
PYEOF
# 补丁7（run23 实证）：MiCode 的 GCC 构建走 scripts/gcc-wrapper.py 包装器，该脚本
# 是 Python 2 写法（print >> sys.stderr），Ubuntu runner 的 python3 直接语法崩溃；
# 且它把"任何未白名单警告"判为致命（allowed_warnings 为空），GCC11 编 4.14 老树
# 的警告量会把构建淹死。整体替换为 py3 透传版：保留 -o 参数捕获与错误码转发，
# 警告照常打印到 stderr 但不再拦截。
cat > scripts/gcc-wrapper.py <<'PYEOF'
#! /usr/bin/env python3
# py3 pass-through replacement for Qualcomm gcc-wrapper.py (py2, warning-fatal).
# Keeps invocation contract: argv[0]=compiler, argv[1:]=compiler args.
import errno, subprocess, sys

ofile = None

def run_gcc():
    global ofile
    args = sys.argv[1:]
    try:
        i = args.index('-o')
        ofile = args[i + 1]
    except (ValueError, IndexError):
        pass
    try:
        proc = subprocess.Popen(args, stderr=subprocess.PIPE)
        for raw in proc.stderr:
            sys.stderr.write(raw.decode(errors='replace'))
        result = proc.wait()
    except OSError as e:
        result = e.errno
        if result == errno.ENOENT:
            sys.stderr.write(args[0] + ': ' + e.strerror + '\n')
        else:
            sys.stderr.write(' '.join(args) + ' ' + str(e) + '\n')
    return result

if __name__ == '__main__':
    sys.exit(run_gcc())
PYEOF
chmod +x scripts/gcc-wrapper.py
echo "patched gcc-wrapper.py: py3 pass-through (warnings no longer fatal)"

# 补丁8（run24 实证）：GCC11 hardened-usercopy 编译期检查抓出真实边界 bug——
# debugfs write 惯用守卫 `if (sizeof(dbg_buff) < count + 1) return -EFAULT;`
# 中 count 是 size_t，count==SIZE_MAX 时 count+1 溢出回 0，守卫被绕过，
# copy_from_user(32字节缓冲区, count=SIZE_MAX) → __bad_copy_to 属性错误。
# 等价无溢出写法：count >= sizeof(dbg_buff)。该惯用写法在 msm 驱动成片出现，
# 全树一次清理（含 ipa/ipa_v3/ipa.c:5934 run24 报的这处）。
echo "===== 补丁8：清理 size_t 溢出的 copy 守卫惯用写法 ====="
grep -rl --include='*.c' --include='*.h' 'sizeof(dbg_buff) < count + 1' drivers/ | while read -r f; do
  sed -i 's/sizeof(dbg_buff) < count + 1/count >= sizeof(dbg_buff)/g' "$f"
  echo "  fixed guard: $f"
done
# 注意：grep 无匹配时退出码为 1，pipefail 会传导；必须 || true 否则 set -e 误杀脚本（run25 教训）
N=$(grep -rl --include='*.c' --include='*.h' 'sizeof(dbg_buff) < count + 1' drivers/ | wc -l || true)
echo "remaining after fix: $N (expect 0)"

# 补丁9（run26 实证）：vmlinux 链接报 R_AARCH64_ADR_PREL_PG_HI21 溢出，目标是
# .bss.rtic 段（高通 RTIC 运行时插桩：selinux_enforcing/ss_initialized 两个变量
# 经 include/linux/init.h:292 的 __rticdata 宏放入该段）。新 binutils 将该段
# 孤儿化放到 >4GB 远处，ADRP ±4GB 窗口装不下。RTIC 为 SELinux 调试设施，与
# 启动/DroidSpace 无关；掏空宏让变量回普通 .bss，问题类整体消除。
python3 - <<'PYEOF'
p = "include/linux/init.h"
s = open(p).read()
old = '#define __rticdata  __attribute__((section(".bss.rtic")))'
assert old in s, "__rticdata define not found"
s = s.replace(old,
  '/* __rticdata disabled: .bss.rtic orphan placement breaks ADRP range on new\n'
  ' * binutils; RTIC is a SELinux debug-only facility, vars go to normal .bss */\n'
  '#define __rticdata')
open(p, "w").write(s)
print("patched init.h: __rticdata neutered")
PYEOF
# 补丁10（run27 实证）：kallsyms "relative symbol value 0xffffff8008080000 out
# of range"。机制：kallsyms 靠遇到 __per_cpu_start/end 符号划定 percpu 绝对地址
# 区间，但 read_symbol 在记录区间之前就把 'A' 类型符号过滤掉了——新 binutils
# 恰好把链接脚本符号 __per_cpu_start 输出为 'A'。区间丢失 → percpu 符号（地址≈0）
# 被当相对符号 → relative_base≈0 → _text 偏移溢出。修法：类型过滤前先记录区间
# （对任何类型生效；原位置的重复调用结果相同，无害）。
python3 - <<'PYEOF'
p = "scripts/kallsyms.c"
s = open(p).read()
old = """	/* Ignore most absolute/undefined (?) symbols. */
	if (strcmp(sym, "_text") == 0)
		_text = s->addr;"""
assert old in s, "read_symbol exclusion chain not found"
new = """	/* Record percpu range markers regardless of symbol type: newer binutils
	 * may emit linker-script symbols (__per_cpu_start/end) as 'A' (absolute),
	 * which the original code filtered out BEFORE recording the range,
	 * leaving percpu symbols misclassified as relative -> kallsyms failure
	 * ("relative symbol value out of range in relative mode"). */
	check_symbol_range(sym, s->addr, &percpu_range, 1);
	/* Ignore most absolute/undefined (?) symbols. */
	if (strcmp(sym, "_text") == 0)
		_text = s->addr;"""
s = s.replace(old, new)
open(p, "w").write(s)
print("patched kallsyms.c: percpu range recorded before type filter")
PYEOF
# 补丁11（run29 实证）：link-vmlinux.sh 的 cleanup() 在失败时删除 .tmp_vmlinux*/.tmp_kallsyms*，
# 导致 kallsyms 失败后 nm 诊断无物可查。注释掉关键 rm 行，保留现场供取证
# （CI 一次性环境，残留临时文件无副作用）。
python3 - <<'PYEOF'
p = "scripts/link-vmlinux.sh"
s = open(p).read()
for old in ["\trm -f .tmp_kallsyms*\n", "\trm -f .tmp_vmlinux*\n"]:
    assert old in s, f"cleanup line not found: {old!r}"
    s = s.replace(old, "\t# kept for post-mortem diagnostics (CI build)\n")
open(p, "w").write(s)
print("patched link-vmlinux.sh: cleanup keeps .tmp_* files for diagnostics")
PYEOF

# 补丁12（run30 实证）：补丁9 掏空 __rticdata 宏后 .bss.rtic 段为空，链接器将
# __bss_rtic_start/end 孤儿化到低地址 0x1000（nm 取证实锤）。这两个 B 类符号漏过
# kallsyms 的 'A' 白名单过滤，混入符号表后把 relative_base 从 _text 拉低到 0x1000，
# offset = _text - relative_base 超 32 位 -> "relative symbol value 0xffffff8008080000
# out of range in relative mode"。这两个符号仅为调试边界，从 kallsyms 收集中剔除
# 无任何功能影响（clang run21 能通过正是因为当时 .bss.rtic 尚有真实变量）。
python3 - <<'PYEOF'
p = "scripts/kallsyms.c"
s = open(p).read()
if "__bss_rtic_start" not in s:
    needle = "\t/* exclude debugging symbols */"
    assert needle in s, "filter chain anchor not found"
    add = ('\telse if (strcmp(sym, "__bss_rtic_start") == 0 ||\n'
           '\t            strcmp(sym, "__bss_rtic_end") == 0)\n'
           '\t\treturn -1;\n')
    s = s.replace(needle, add + needle)
    open(p, "w").write(s)
print("patched kallsyms.c: drop empty .bss.rtic boundary symbols from kallsyms")
PYEOF

MAKEARGS="ARCH=arm64 \
  CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
  HOSTCFLAGS=-fcommon"

echo "===== 配置：vendor/violet-perf_defconfig + droidspace.config ====="
make O=out $MAKEARGS vendor/violet-perf_defconfig
# run31 判定完成：GCC 纯净版跑到 init 回落 recovery（缺 DEVTMPFS 所致），
# 同配置 clang 纯净版 1s 内卡 logo → clang19 代码生成实锤。
# run32（GCC+16项）也进 recovery，且原厂 config 对比显示原厂未开 DEVTMPFS——失败原因不在
# devtmpfs，锁定 5 项 config 缺差（RTMM/KTRACE/DEBUG_INFO/MMC_FFU/TASK_DELAY_ACCT）或内核基线。
# run33 决定性二分：直接用原厂 /proc/config.gz 复刻配置（无 droidspace 增量）。
#   能开机 -> 问题在 config 差异，run34 加回 droidspace 复测
#   仍进 recovery -> 问题在 MiCode q-oss 基线代码或 GCC11 代码生成
cat "$GITHUB_WORKSPACE/stock_config.txt" > out/.config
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
# GCC 构建：无需 clang 的警告降级（MiCode 树为 GCC 编写，官方同款构建）
make O=out $MAKEARGS -j"$(nproc)" \
  Image.gz > "$GITHUB_WORKSPACE/build-full.log" 2>&1 || BUILD_FAIL=1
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
  # kallsyms 失败现场：nm 输出头部与 percpu 符号的类型（run27 教训：定位 percpu 区间丢失）
  # 注意 4.14 在链接 vmlinux 前先对 .tmp_vmlinux1 跑 kallsyms，此时 out/vmlinux 不存在（run28 教训）
  if grep -q "kallsyms failure" "$GITHUB_WORKSPACE/build-full.log"; then
    echo "===== kallsyms 诊断：tmp 镜像符号表 ====="
    for f in out/.tmp_vmlinux1 out/.tmp_vmlinux2; do
      if [ -f "$f" ]; then
        echo "--- $f 符号表前 20 行（按地址升序，头部=最低地址符号）---"
        aarch64-linux-gnu-nm -n "$f" 2>&1 | head -n 20
        echo "--- $f per_cpu/_text 相关符号 ---"
        aarch64-linux-gnu-nm "$f" 2>&1 | grep -E "per_cpu| _text$| _stext$| _sdata$" | head -n 10
      fi
    done
    echo "--- kallsyms 调用与 kallsymopt ---"
    grep -n "kallsymopt" Makefile | head -n 5
    grep -n "tmp_kallsyms\|cmd,kallsyms\|KSYMS" "$GITHUB_WORKSPACE/build-full.log" | head -n 10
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
