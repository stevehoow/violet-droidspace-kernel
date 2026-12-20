#!/usr/bin/env bash
# violet DroidSpace 内核 CI 构建脚本 v3（run34：LOS 基线）
# 根因链（run31~33 实证）：MiCode violet-q-oss 停更于 2021-02（MIUI 12.0/12.1 时代），
# 而手机固件是 MIUI 12.5.4（内核 2021-11，g288905b 不在开源仓库）→ 内核与固件代差 9 个月
# → 无论 config 如何都进 recovery。改用 LineageOS android_kernel_xiaomi_sm6150 lineage-20：
#   基于 MIUI 12.5 内核源码、社区实测可开机、含 violet-sm6150.dts 配套 dtb 家族。
# 产物：LOS Image.gz + LOS 配套 dtb（本地与 MIUI ramdisk repack）。
# run38：手机已刷 LOS 23.2（Android 16，running kernel = 4.14.357-openela-perf-ge03e5ba22586），
#   lineage-23.2 分支 HEAD commit 恰为 e03e5ba22586 —— 与 ROM 内核同源，基线切到该分支；
#   DTB 改用 ROM boot.img 内提取的官方 dtb（los232.dtb），不再依赖编译树 dtb。
set -euo pipefail

echo "===== 环境依赖 ====="
sudo apt-get update -qq
sudo apt-get install -y -qq bc bison flex libssl-dev libelf-dev cpio kmod \
  device-tree-compiler binutils-aarch64-linux-gnu binutils-arm-linux-gnueabi \
  gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi \
  build-essential > /dev/null
aarch64-linux-gnu-gcc --version | head -1

echo "===== 拉取内核源码（LineageOS sm6150 lineage-23.2，与 ROM 内核同源）====="
git clone --depth=1 -b lineage-23.2 \
  https://github.com/LineageOS/android_kernel_xiaomi_sm6150.git \
  "$GITHUB_WORKSPACE/kernel"
cd "$GITHUB_WORKSPACE/kernel"

echo "===== GCC 构建：全补丁（带容错，LOS 树文件可能略有出入）====="
# 补丁2：统一 FP 隔离参数
sed -i 's/-mno-implicit-float/-mgeneral-regs-only/' arch/arm64/Makefile
grep -n "mgeneral-regs-only" arch/arm64/Makefile || echo "WARN: no -mno-implicit-float in LOS Makefile"

# 补丁5：dsi_display 浮点整数化（路径/内容容错）
python3 - <<'PYEOF'
import glob
cands = (glob.glob("drivers/gpu/drm/msm/dsi-staging/dsi_display.c") +
         glob.glob("drivers/gpu/drm/msm/*/dsi_display.c"))
done = False
for p in cands:
    s = open(p).read()
    old = "\tfloat bl_dcycle_level;\n\tfloat bl_dcycle = 0.7;\n"
    if old not in s:
        continue
    s = s.replace(old, "")
    old2 = "                bl_dcycle_level = bl_temp * bl_dcycle;\n                bl_temp = (u32)(bl_dcycle_level + 0.5);\n"
    if old2 in s:
        new2 = "                /* integer equivalent of round(bl_temp * 0.7) */\n                bl_temp = (bl_temp * 7 + 5) / 10;\n"
        s = s.replace(old2, new2)
    else:
        # 行首空白可能不同，退化用正则
        import re
        s = re.sub(r"bl_dcycle_level = bl_temp \* bl_dcycle;\s*bl_temp = \(u32\)\(bl_dcycle_level \+ 0\.5\);",
                   "bl_temp = (bl_temp * 7 + 5) / 10;", s)
    open(p, "w").write(s)
    print(f"patched dsi_display.c: {p}")
    done = True
if not done:
    print("WARN: dsi_display float pattern not found (LOS tree may differ)")
PYEOF

# 补丁6：gsi.c 全部 EXPORT_SYMBOL 清除（genksyms 缺陷与编译器无关，LOS 树同款）
python3 - <<'PYEOF'
import re, glob
cands = (glob.glob("drivers/platform/msm/gsi/gsi.c") +
         glob.glob("drivers/*/gsi/gsi.c") + glob.glob("drivers/**/gsi.c", recursive=True))
done = False
for p in set(cands):
    s = open(p).read()
    n = len(re.findall(r'^EXPORT_SYMBOL\(\w+\);', s, flags=re.M))
    if n < 10:
        continue
    s = re.sub(r'^EXPORT_SYMBOL\((\w+)\);',
               r'/* EXPORT_SYMBOL(\1) removed: genksyms CRC failure; built-in only */',
               s, flags=re.M)
    open(p, "w").write(s)
    print(f"patched gsi.c: removed {n} EXPORT_SYMBOL ({p})")
    done = True
if not done:
    print("WARN: gsi.c not patched (path/pattern differs)")
PYEOF

# 补丁7：gcc-wrapper py3 透传（LOS 树可能不带 wrapper；存在才换）
if [ -f scripts/gcc-wrapper.py ]; then
cat > scripts/gcc-wrapper.py <<'PYEOF'
#! /usr/bin/env python3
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
echo "patched gcc-wrapper.py: py3 pass-through"
else
  echo "skip gcc-wrapper.py (not present in LOS tree)"
fi

# 补丁8：size_t 溢出守卫清理（全树，容错）
grep -rl --include='*.c' --include='*.h' 'sizeof(dbg_buff) < count + 1' drivers/ | while read -r f; do
  sed -i 's/sizeof(dbg_buff) < count + 1/count >= sizeof(dbg_buff)/g' "$f"
  echo "  fixed guard: $f"
done || true

# 补丁9：__rticdata 掏空（存在才改）
python3 - <<'PYEOF'
p = "include/linux/init.h"
s = open(p).read()
old = '#define __rticdata  __attribute__((section(".bss.rtic")))'
if old in s:
    s = s.replace(old,
      '/* __rticdata disabled: .bss.rtic orphan placement breaks ADRP range */\n#define __rticdata')
    open(p, "w").write(s)
    print("patched init.h: __rticdata neutered")
else:
    print("WARN: __rticdata not found in LOS tree init.h")
PYEOF

# 补丁10+12：kallsyms —— percpu 区间提前记录 + 剔除 .bss.rtic 空段边界符号
python3 - <<'PYEOF'
p = "scripts/kallsyms.c"
s = open(p).read()
if "check_symbol_range(sym, s->addr, &percpu_range, 1);\n\treturn 0;" in s and \
   "check_symbol_range(sym, s->addr, &percpu_range, 1);\n\n\treturn 0;" not in s:
    s = s.replace("check_symbol_range(sym, s->addr, &percpu_range, 1);\n\treturn 0;",
                  "check_symbol_range(sym, s->addr, &percpu_range, 1);\n\n\treturn 0;")
needle = "\t/* exclude debugging symbols */"
add = ('\telse if (strcmp(sym, "__bss_rtic_start") == 0 ||\n'
       '\t            strcmp(sym, "__bss_rtic_end") == 0)\n'
       '\t\treturn -1;\n')
if "__bss_rtic_start" not in s and needle in s:
    s = s.replace(needle, add + needle)
    print("patched kallsyms.c: drop .bss.rtic boundary symbols")
open(p, "w").write(s)
print("patched kallsyms.c done")
PYEOF

# 补丁11：link-vmlinux.sh 保留失败现场（存在才改）
python3 - <<'PYEOF'
p = "scripts/link-vmlinux.sh"
try:
    s = open(p).read()
except FileNotFoundError:
    print("WARN: link-vmlinux.sh not found")
else:
    changed = False
    for old in ["\trm -f .tmp_kallsyms*\n", "\trm -f .tmp_vmlinux*\n"]:
        if old in s:
            s = s.replace(old, "\t# kept for post-mortem diagnostics (CI build)\n")
            changed = True
    if changed:
        open(p, "w").write(s)
        print("patched link-vmlinux.sh: cleanup keeps .tmp_* files")
    else:
        print("link-vmlinux.sh: no rm pattern found (skip)")
PYEOF

# 补丁13（run45 实证）：GCC 预处理器在汇编/lds 预处理（-x assembler-with-cpp，
# libcpp CLK_ASM）时会隐藏 __has_attribute 内建宏（Linus 2021-09 LKML 确认的
# GCC 特殊行为）。lineage-23.2 的 include/linux/compiler_types.h:331 在
# __ASSEMBLY__ 保护块外写了 #if __has_attribute(__fallthrough__)，vdso 的
# .S/.lds 一进来就报 "missing binary operator before token '('"。
# fallthrough 是纯 C 设施、语句属性检查本构建未启用，do-nothing 定义行为完全
# 等价；全树仅此一处 __has_attribute，改完即覆盖所有 .S/.lds。
python3 - <<'PYEOF'
p = "include/linux/compiler_types.h"
s = open(p).read()
lines = s.splitlines(keepends=True)
idx = [i for i, l in enumerate(lines) if "#if __has_attribute(__fallthrough__)" in l]
assert idx, "fallthrough probe line not found in compiler_types.h"
i = idx[0]
assert "#endif" in lines[i + 4], "unexpected block layout at fallthrough probe"
lines[i:i + 5] = [
    "/* GCC cpp omits __has_attribute when preprocessing asm/lds (libcpp CLK_ASM);\n",
    " * probing it there is a syntax error. fallthrough is C-only and the\n",
    " * do-nothing definition is behaviorally identical, so use it unconditionally. */\n",
    "# define fallthrough                    do {} while (0)  /* fallthrough */\n",
]
open(p, "w").write("".join(lines))
print("patched compiler_types.h: fallthrough probe removed (CLK_ASM safe)")
PYEOF

# run34 教训：LOS 官方用 clang 构建，GCC11 的两个新检查在 -Werror 下炸：
#   -Wenum-int-mismatch（wlan_hdd_cfg80211）、maybe-uninitialized（wcd9xxx-core，误报）。
# KCFLAGS 追加在 KBUILD_CFLAGS 末尾，GCC 后者覆盖前者，降级为警告。
MAKEARGS="ARCH=arm64 \
  CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
  HOSTCFLAGS=-fcommon"
# KCFLAGS 用环境变量传递（run35 教训：放进 MAKEARGS 会被 shell 拆词，
# 引号字面量进入 make 命令造成 Unterminated quoted string）
# run36 教训：逐类降级打地鼠（address/format/misleading-indentation...）无底洞，
# 改全量 -Wno-error：所有 -Werror= 类降为警告（KCFLAGS 在 cflags 末尾，后者覆盖前者），
# 真正的语法/链接错误不受影响。LOS 官方 clang 构建本就不开这些 GCC 严格检查。
export KCFLAGS="-Wno-error"

echo "===== 配置：LOS sdmsteppe-perf_defconfig + violet.config + droidspace.config ====="
make O=out $MAKEARGS vendor/sdmsteppe-perf_defconfig
# LOS 树自带的 violet 设备覆盖（含 LOS 必需项）
if [ -f arch/arm64/configs/vendor/violet.config ]; then
  cat arch/arm64/configs/vendor/violet.config >> out/.config
  echo "applied LOS violet.config"
fi
# DroidSpace 16 项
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
  echo "NOTE: 未生效:$MISSING"
fi
cp out/.config "$GITHUB_WORKSPACE/"

echo "===== 编译 Image.gz + 配套 dtbs ====="
set -o pipefail
make O=out $MAKEARGS -j"$(nproc)" \
  Image.gz dtbs > "$GITHUB_WORKSPACE/build-full.log" 2>&1 || BUILD_FAIL=1
tail -n 60 "$GITHUB_WORKSPACE/build-full.log" || true
echo "===== 错误行汇总 ====="
grep -n -E "error:|Error 1|undefined reference|unrecognized|undeclared|implicit declaration of function|version generation failed" \
  "$GITHUB_WORKSPACE/build-full.log" | grep -v -E "unknown argument|unused during compilation|unknown target ABI|Wunknown-warning-option|Wignored-optimization-argument" | head -n 40 || true
mkdir -p "$GITHUB_WORKSPACE/kernel-out"
cp "$GITHUB_WORKSPACE/build-full.log" "$GITHUB_WORKSPACE/kernel-out/"
if [ "${BUILD_FAIL:-0}" = "1" ]; then
  echo "BUILD FAILED"
  if grep -q "kallsyms failure" "$GITHUB_WORKSPACE/build-full.log"; then
    for f in out/.tmp_vmlinux1 out/.tmp_vmlinux2; do
      if [ -f "$f" ]; then
        echo "--- $f 符号表前 20 行 ---"
        aarch64-linux-gnu-nm -n "$f" 2>&1 | head -n 20
      fi
    done
  fi
  exit 1
fi

echo "===== 收集产物（Image.gz + violet 配套 dtb）====="
mkdir -p "$GITHUB_WORKSPACE/kernel-out"
OUTDIR="out/arch/arm64/boot"
cp "$OUTDIR/Image.gz" "$GITHUB_WORKSPACE/kernel-out/"
cp out/.config       "$GITHUB_WORKSPACE/kernel-out/kernel.config"
cp out/System.map    "$GITHUB_WORKSPACE/kernel-out/System.map" 2>/dev/null || true
for dtb in "$OUTDIR"/dts/qcom/violet-sm6150.dtb \
           "$OUTDIR"/dts/qcom/violet-sm6150-overlay.dtb \
           "$OUTDIR"/dts/vendor/qcom/violet-sm6150.dtb \
           "$OUTDIR"/dts/vendor/qcom/violet-sm6150-overlay.dtb; do
  [ -f "$dtb" ] && cp "$dtb" "$GITHUB_WORKSPACE/kernel-out/" && echo "dtb collected: $dtb"
done
# 兜底：把所有 dtb 打包成一份集合（按地址序拼接的格式不适合作 dtbo；这里逐个上传）
find "$OUTDIR/dts" -name "violet-sm6150*.dtb" -exec cp {} "$GITHUB_WORKSPACE/kernel-out/" \; 2>/dev/null || true
ls -l "$GITHUB_WORKSPACE/kernel-out/"
echo "===== 完成 ====="
