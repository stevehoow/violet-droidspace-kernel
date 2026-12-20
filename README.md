# violet-droidspace-kernel (CI)

Redmi Note 7 Pro (violet) 内核 CI 构建：LineageOS sm6150 (lineage-20) 基线 +
`droidspace.config` 片段（补齐 DroidSpace 容器所需 namespace/cgroup/nftables/veth/macvlan）。

- Workflow: `.github/workflows/kernel.yml`（push 到 main 或手动 dispatch 触发）
- 产物（Actions artifact）：
  - `kernel-out/Image.gz` — 内核
  - `kernel-out/dtb.img` / `dtbo.img` — 设备树
  - `kernel-out/kernel.config` — 最终 `.config`（核对 15 项必需选项）
- 刷入：用本地已验证的 `repack_boot.py`（Image.gz + dtb.img 按原厂格式拼 boot.img）→ `autotest.bat`
