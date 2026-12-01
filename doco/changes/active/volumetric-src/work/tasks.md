# Execution tasks

- [x] 1.1 扩展共享 ABI、解析介质数学与 14 位连续区间透射率管线
  - Design: [implementation](implement.md) §3–§4.4
  - Acceptance: `Params` 扩展为 352 字节并新增 `binding 16` (`VolRays`)；新增 `shaders/volumetric_medium.inc`；`grid.inc`/`trace.inc`/`merge.inc`/`cascades.glsl`/`hardware_trace.glsl` 升级 `T_SCALE = 64u`、支持 `tag = 8..11` 3D 体积探针及精确区间透射率写入（体积关闭零额外开销）；`interval_bins_test.gd` 通过且新增连续 $T_c \in (0, 1)$ 断言，满足 [volumetric-src.md S1](specs/volumetric-src.md#acceptance-scenarios)。

- [x] 1.2 实现双后端 Froxel 体积散射、积分与全分辨率合成管线
  - Dependencies: 1.1
  - Design: [implementation](implement.md) §2–§3, §4.5
  - Acceptance: 新增 `shaders/volumetric_light.inc`、`shaders/volumetric.glsl`、`shaders/volumetric_hardware.glsl` 与 `volumetric_pass.gd`；`hardware_trace.gd` 支持按需构建与 2D 展平调度体积 Raygen；`cascade_effect.gd`、`split_radiance_cascades.gd`、`stage_profiler.gd`、`timing_panel.gd`、`preview_controls.gd` 完成 Volumetric 参数组、`View.VOLUMETRIC_ONLY`、M 键切换及 `Vol light`/`Vol apply` 计时接入，满足 [volumetric-src.md R1, R4, R5](specs/volumetric-src.md#requirements)。

- [x] 2.1 编写体积 SRC GPU 测试并验证软/硬全量回归
  - Dependencies: 1.2
  - Design: [implementation](implement.md) §6
  - Acceptance: 运行 `godot --path . --headless --import` 刷新全部 GLSL SPIR-V；新增 `volumetric_test.gd` 覆盖 [volumetric-src.md S2–S6](specs/volumetric-src.md#acceptance-scenarios)；`interval_bins_test.gd`、`render_test.gd`、`volumetric_test.gd` 在 Vulkan 软件、Vulkan 硬件光追及 D3D12 软件后端均通过，`sponza_src_preview_test.gd` 通过。

- [x] 2.2 扩展基准脚本并实测软/硬光追体积渲染性能数据，更新当前文档
  - Dependencies: 2.1
  - Design: [implementation](implement.md) §6
  - Acceptance: `tools/profile_sponza_src.gd` 支持 `--volumetric` 并输出含 `Vol light`/`Vol apply` 的完整阶段数据；在 Sponza Arcade 720p 与 1080p 采集 `software`/`hardware`/`visible` 基线与开启体积的真实 GPU 时间戳（满足 [volumetric-src.md S7](specs/volumetric-src.md#acceptance-scenarios)）；同步更新 `doco/architecture.md` 与 `addons/split_radiance_cascades/USAGE.md`，并在 Verification 节记录命令与数据。

## Verification
Godot 4.7.2 / Forward+ / NVIDIA RTX 3070。所有运行时测试均使用真实 GPU，未传入 `--headless`。在最后一次共享 `.inc` 修改后清除四个入口的本地缓存，再运行 `godot --path . --headless --import`，确认四个 GLSL 均重新导入。此命令仅验证导入，不计作 GPU 通过。

```bash
base=res://addons/split_radiance_cascades/tests
godot --path . --rendering-driver vulkan --script "$base/interval_bins_test.gd"
godot --path . --rendering-driver d3d12 --script "$base/interval_bins_test.gd"
for test in render_test volumetric_test; do
    godot --path . --rendering-driver vulkan --script "$base/$test.gd" --max-fps 90
    godot --path . --rendering-driver vulkan --script "$base/$test.gd" --max-fps 90 -- --prefer-hardware-trace
    godot --path . --rendering-driver d3d12 --script "$base/$test.gd" --max-fps 90
done
godot --path . --rendering-driver vulkan --script res://tests/sponza_src_preview_test.gd --max-fps 90
```

- S1：两种驱动均通过，原有 0/1 方向桶不变。C0 两级 LOD 测得 T 分别为 0.5 和 0.25，带内散射的合并红通道分别为 1.707 和 1.200，均在解析预期 0.01 内；C1 本段透射分别为 0.125 和 0.01563，未乘入 C0。区间测试直接跑共享 Compute 级联，硬件 Trace 另由画面测试验证。
- S2–S6：以上九次 GPU 运行全部退出 `0`；Vulkan 体积硬件测试的 verbose 输出确认构建并执行了 BLAS/TLAS 路径。各后端验证吸收、零密度还原、仅自发光探针贡献、多反弹共存、遮挡和解析高度消光。Vulkan RT 进程另有 Godot `OpTypeAccelerationStructureKHR is not supported yet.` 诊断，不影响实际硬件运行结果或时间戳采集。
- 历史无效化按 R1：各向异性和直／间接强度也参与 Trace 的局部内散射，变更后清除旧区间，不只清除 Froxel。
- S7：按 [USAGE 的复现命令和完整 GPU 中位数/P95 表](../../../../../addons/split_radiance_cascades/USAGE.md#sponza-arcade体积开关逐阶段实测) 执行八次 Sponza Arcade 基准，包含 `--disable-vsync --max-fps 0`，每次采集 720p/1080p；每个配置/分辨率有 28 个完整 SRC 帧样本。四组基线均未采到体积阶段，四组开启体积均采到两项体积阶段。下表单位 GPU ms，为 `SRC total` 中位数/P95（关 → 开）。

| 后端 | 720p | 1080p |
| --- | ---: | ---: |
| Vulkan software | 2.066/2.674 → 3.603/4.779 | 3.777/5.757 → 6.008/8.424 |
| Vulkan hardware | 0.641/1.009 → 1.649/3.167 | 1.221/2.110 → 3.114/5.071 |
| Vulkan visible | 0.644/2.299 → 1.657/2.574 | 1.271/2.235 → 3.143/4.569 |
| D3D12 software | 2.755/3.424 → 4.425/5.570 | 5.242/6.751 → 8.929/10.529 |
