<!-- doco:lifecycle v=1 created-at=2026-12-01T07:54:47Z completed-at=- archived-at=- -->
# volumetric-src

## Purpose
`addons/split_radiance_cascades/` 已在四级稀疏方向探针的区间合并阶段存储局部透射率（`local.a`）并按 `local.rgb + local.a * far_light` 从远到近合并，但当前仅处理静态不透明表面的二值可见性（命中为 `0`、穿过为 `1`），不支持参与介质的连续透射率衰减、体积内散射以及体积多次散射渲染。

本变更将参与介质（均匀雾与指数高度雾）直接接入 Split Radiance Cascades 的区间透射率与切分管线，在保留原有表面 GI 与 ReSTIR DI 零回归的前提下，实现支持硬件光追（Vulkan RD Raytracing Pipeline）与软件光追（BVH + `point_shadow_tiles`）双后端的实时体积渲染，并量化两后端在 Sponza 场景下的逐阶段 GPU 性能开销。

## Scope and acceptance

### Deliverables
1. **SRC 级联内连续透射率与局部体积内散射**：
   - 将方向桶透射率定点累加精度提升至 14 位（`T_SCALE = 64u`，不改变 `Bin` 64 字节结构且保持 `uint32` 无溢出），在不开启体积时与原二值行为完全等价。
   - 在 `TRACE`（软/硬双后端）与 `DEPOSIT` 中引入解析参与介质（均匀或指数高度衰减），沿每条追踪射线在各级联区间精确写入局部透射率 $T_c = e^{-\tau_c}$ 与无偏对数分层局部内散射，杜绝跨级联重复衰减。
2. **3D 体积探针银行（`tag = 8..11`）**：
   - 复用现有稀疏哈希表与 `tag` 高位，新增与表面主/次缓存解耦的 3D 体积探针银行（比主缓存粗两级、全向球面采样），参与原有 `GATHER` / `PARENTS` / `DEPOSIT` / `MERGE` 管线，为任意空间点提供带方向性的多次散射 / 间接体积光照场。
   - 实现表面与体积的双向 GI 耦合：体积衰减并散射表面 GI，表面自发光与反弹光照亮体积。
3. **相机主视线 Froxel 体积散射与合成管线（软/硬双后端）**：
   - 新增独立体积着色与合成管线：`VOLUMETRIC_LIGHT`（`64 × 36 × 32` 视锥 Froxel，支持深度剔除、1 随机光源阴影求交、Henyey-Greenstein 单次散射、SRC 体积探针多次散射与时域重投影混合，提供软件计算与 Vulkan 硬件 Raygen 双实现）、`VOLUMETRIC_INTEGRATE`（沿 Z 轴解析积分）与 `VOLUMETRIC_APPLY`（全分辨率合成，背景采用精确解析表面透射率）。
   - 在 `SplitRadianceCascades` 暴露 `Volumetric` 参数组（默认 `volumetric_enabled = false`），新增 `View.VOLUMETRIC_ONLY`，在 `StageProfiler` / `timing_panel.gd` 报告 `Vol light` 与 `Vol apply` 耗时，并在 `preview_controls.gd` 增加 `M` 键开关。
4. **GPU 功能测试与双后端性能基准**：
   - 更新 `interval_bins_test.gd` 覆盖连续透射率 $T_c \in (0, 1)$ 级联验证；新增 `volumetric_test.gd` 在软件 BVH 与 Vulkan 硬件光追双路径下验证纯吸收衰减、纯自发光 SRC 体积间接光、体积遮挡阴影、高度衰减、开关零回归与多反弹共存。
   - 扩展 `tools/profile_sponza_src.gd` 支持 `--volumetric` 参数，实测并记录 Sponza Arcade 在 720p 与 1080p 下，硬件加速（代理与可见几何）及软件光追关闭/开启体积时的逐阶段 GPU 毫秒数据。

### Non-goals
- 不与 `addons/heightfield_fog/` 的 SWE / Stable Fluids 雾盒耦合，保持 `addons/split_radiance_cascades/` 为独立 addon。
- 不扩展为三通道彩色吸收（RGB 透射率），首版保持标量消光透射率与 `vec3` 散射反照率。
- 不做自定义体素网格导入、3D 噪波体积贴图烘焙或透明物体排序混合。
- 不修改主场景 `scenes/fog_playground.tscn` 与全局输入映射。

### Observable acceptance
- `volumetric_enabled = false` 时，既有测试（`interval_bins_test.gd`、`render_test.gd`、`sponza_src_preview_test.gd`）在软/硬后端全部通过且无额外体积 Pass 开销。
- `volumetric_enabled = true` 时，`volumetric_test.gd` 在软件后端与 Vulkan 硬件光追后端均全部通过，明确验证 SRC 连续透射率衰减、无原生灯纯自发光 SRC 体积散射、硬遮挡物投射体积阴影、高度衰减与关闭还原。
- `tools/profile_sponza_src.gd` 输出 Sponza Arcade 720p / 1080p 下软件光追（Vulkan/D3D12）与硬件加速（proxy / visible）开启与关闭体积的完整 GPU 耗时对比（含 `Trace`、`Vol light`、`Vol apply`、`SRC total` 与 `Viewport` 中位数/P95）。

### Intentional contract changes
- `SplitRadianceCascades` 新增 `@export_group("Volumetric")` 导出属性（默认关闭）与 `View.VOLUMETRIC_ONLY = 6`；原 `View` 枚举 `0..5` 与原有属性语义不变。
- `StageProfiler` 与 `timings_updated` 在开启体积时追加 `Vol light`、`Vol apply` 两个阶段键；未开启时字典键集合不变。

## Result
Pending — not completed.
