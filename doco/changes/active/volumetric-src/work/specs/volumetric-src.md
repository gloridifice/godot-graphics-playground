<!-- doco:managed template=v1 -->
# Volumetric Split Radiance Cascades 目标合约

## Scope and current contracts
本合约定义 `addons/split_radiance_cascades/` 中参与介质体积渲染（Volumetric SRC）的目标外部行为与验收场景，属于变更目标合约而非当前架构事实。
- 关联当前文档：`doco/architecture.md`（Split Radiance Cascades 间接光与 ReSTIR 直射节）、`addons/split_radiance_cascades/USAGE.md`。
- 既有约束保持不变：仅支持 Forward+、单目、关闭 MSAA 3D；不与 `addons/heightfield_fog/` 耦合；不依赖正常帧 GPU → CPU 读回；不改动 `View` 枚举 `0..5` 的含义。

## Requirements

### R1. 节点接口与默认零开销
1. `SplitRadianceCascades` 暴露 `@export_group("Volumetric")` 属性：
   - `volumetric_enabled: bool = false`
   - `volumetric_density: float = 0.06`（范围 `0.0 .. 2.0`，单位 $\text{m}^{-1}$）
   - `volumetric_albedo: Color = Color(0.88, 0.90, 0.94)`（线性转换后作为单次散射反照率 $\omega_0$）
   - `volumetric_anisotropy: float = 0.55`（范围 `-0.9 .. 0.9`，Henyey-Greenstein 参数 $g$）
   - `volumetric_height_falloff: float = 0.0`（范围 `0.0 .. 4.0`，单位 $\text{m}^{-1}$；`0` 表示均匀介质）
   - `volumetric_base_height: float = 0.0`（快照局部坐标系高度基准，单位 $\text{m}$）
   - `volumetric_max_distance: float = 48.0`（范围 `2.0 .. 256.0`，单位 $\text{m}$）
   - `volumetric_direct_strength: float = 1.0`（范围 `0.0 .. 4.0`）
   - `volumetric_gi_strength: float = 1.0`（范围 `0.0 .. 4.0`）
2. `SplitRadianceCascades.View` 追加 `VOLUMETRIC_ONLY = 6`。
3. 当 `volumetric_enabled == false` 或 `volumetric_density <= 0.0` 时：
   - 不调度 `VOLUMETRIC_LIGHT`、`VOLUMETRIC_INTEGRATE`、`VOLUMETRIC_APPLY`；
   - 不追踪体积探针射线（`bank 2`），不在 `TRACE`/`DEPOSIT` 中执行体积散射采样；
   - `StageProfiler` 不输出 `Vol light` / `Vol apply`。
4. 修改任何影响体积场形状/消光的参数（`volumetric_enabled`、`volumetric_density`、`volumetric_albedo`、`volumetric_height_falloff`、`volumetric_base_height`、`volumetric_max_distance`）时，刷新体积 Froxel 历史；修改影响 SRC 级联透射率或内散射的参数时重置 SRC 探针历史以防残留旧介质状态。

### R2. SRC 级联内连续透射率与区间局域性
1. 参与介质密度定义为（坐标相对于快照原点 `_origin`）：
   $$\sigma_t(p) = \begin{cases} \sigma_0, & k_h \le 0 \text{ 或 } p_y \le y_{\text{base}} \\ \sigma_0 \exp\big(-k_h (p_y - y_{\text{base}})\big), & k_h > 0 \text{ 且 } p_y > y_{\text{base}} \end{cases}$$
2. 任意射线段 $[s_0, s_1]$ 的光学厚度 $\tau(s_0, s_1) = \int_{s_0}^{s_1} \sigma_t(o + d \cdot s)\,ds$ 必须以闭式解析求解，并在 $|k_h d_y \Delta s| < 10^{-4}$ 时平滑退化到泰勒展开，不得产生除零或 NaN。
3. 在 `DEPOSIT` 阶段，对于每个级联区间 $c \in \{0, 1, 2, 3\}$ 对应段 $[s_0, s_1]$：
   - 区间透射率 $T_c = e^{-\tau(s_0, s_1)}$ 必须严格局限于当前区间，不得乘入前序级联透射率 $T_0 \cdots T_{c-1}$；
   - 未命中不透明表面时，向 `bins[b].sum.w` 累加高精度定点透射率（精度不低于 $1/16320$），并仅累加本区间内的局部体积内散射；
   - 命中不透明表面时，表面辐射仅乘以本区间透射率 $e^{-\tau(s_0, t_{\text{hit}})}$ 并与本区间内散射相加写入 `sum.rgb`，`sum.w` 记 `0` 并终止更远级联写入。
4. `MERGE` 保持 `local.rgb + local.a * far_light` 合并律不变，使合并结果在单条射线极限下满足解析等式 $L_{\text{vol}}(0, t_{\text{hit}}) + e^{-\tau(0, t_{\text{hit}})} L_{\text{hit}}$。

### R3. 3D 体积探针银行与双向 GI 耦合
1. 体积探针占用稀疏表独立高位标签 `tag = 8..11`（与主缓存 `0..3`、次级缓存 `4..7` 键空间严格不相交），空间与区间尺度比主缓存粗两级（`level_of(tag) = tag - 6`）。
2. 每瓦片在 `TRACE` 阶段沿相机主视线在 `(0, min(surface_dist, volumetric_max_distance))` 内采样一个位于介质中的 3D 点，沿均匀全向球面方向发射射线，经 `GATHER`/`PARENTS`/`DEPOSIT`/`MERGE` 构建四级合并方向辐射场。
3. 查询任意空间点体积间接光时，按 C0 8 个球面方向桶结合阻尼 Henyey-Greenstein 相函数做归一化加权平均（满足白炉守恒：均匀各向同性辐射场 $L_0$ 下返回值等于 $L_0$），并进行跨格三线性插值与 LOD 过渡混合。
4. 体积内散射采样支持读取上一帧体积探针（实现多次散射），同时表面 GI 射线自然受体积消光与体积内散射影响。

### R4. 相机主视线 Froxel 散射与合成（双后端一致）
1. 视锥 Froxel 体积固定分辨率为 `64 × 36 × 32`（`RGBA16F`），沿视距采用指数分层映射 `[near_z, volumetric_max_distance]`（`near_z = 0.2 m`）。
2. `VOLUMETRIC_LIGHT` 同时提供软件计算着色器（BVH + `point_shadow_tiles`）与 Vulkan 硬件 Raygen 着色器（共享 `HardwareTrace` BLAS/TLAS）：
   - 对位于屏幕瓦片不透明深度之后的 Froxel 执行深度剔除，跳过射线追踪；
   - 直接单次散射对 `lights[]` 执行每 Froxel 至多 1 条随机光源阴影求交（多灯时乘以有效灯数无偏估计）与全向性 Henyey-Greenstein 相函数，并乘以 `volumetric_direct_strength`；
   - 间接多次散射查询 SRC 体积探针并乘以 `volumetric_gi_strength`；
   - 通过上一帧快照局部裁剪矩阵 `prev_clip` 执行时域重投影混合（相机跃变、尺寸变化、重建或体积参数改变时清零历史）。
3. `VOLUMETRIC_INTEGRATE` 沿每条 Froxel 射线由近到远使用能量守恒步进积分 $S \cdot (1 - T_{\text{step}})$ 累加 `(in_scatter.rgb, T)`。
4. `VOLUMETRIC_APPLY` 在 `APPLY` 与可选 `ReSTIR DI` 之后执行：
   - 对全分辨率像素计算相机至表面（或天空 `volumetric_max_distance`）的精确解析透射率 $T_{\text{exact}}$；
   - 三线性读取已积分的 Froxel 散射 `vol_scatter`；
   - `View.COMPOSITE` 输出 `color.rgb * T_exact + vol_scatter`；`View.VOLUMETRIC_ONLY` 输出 `vol_scatter`；其余调试视图不被覆盖。

### R5. 性能统计与可观测性
1. `StageProfiler` 在开启体积时记录 `Vol light`（含 Froxel 散射/阴影求交）与 `Vol apply`（含积分与屏幕合成）两个 GPU/CPU 计时阶段，`timing_panel.gd` 自动显示。
2. `tools/profile_sponza_src.gd` 支持在现有 `software | hardware | visible | no-proxy` 模式下追加 `--volumetric` 参数，输出可对比的 720p / 1080p 逐阶段 GPU 毫秒数据。

## Boundaries, errors and compatibility
- **边界情况**：
  - 密度为 `0` 或 `volumetric_enabled = false` 时不得产生任何视觉变化或 NaN。
  - 天空像素（深度为 0）以 `volumetric_max_distance` 作为积分终点，不把天空背景压成无穷大距离。
  - 无任何 `Light3D` / `ReSTIRPointLight3D` 时（`p.options.w == 0`），直接散射为 `0`，仍可正常由 SRC 体积探针提供自发光间接体积散射。
  - 哈希槽位满载时按既有策略丢弃新槽位，不与其他银行别名冲突。
- **兼容性**：
  - 硬件光追不支持的设备（或 D3D12）自动沿用软件路径，`volumetric_hardware.glsl` 仅在启用硬件光追时按需构建。
  - 既有场景（`demo.tscn`、`sponza_src_preview.tscn`、`sponza_restir_di.tscn`、`sponza_torch_walk.tscn`）默认不开启体积，视觉和默认回归测试不受影响。
  - 需通过 `godot --path . --headless --import` 重新导入新增与修改的 GLSL 入口以刷新 SPIR-V 缓存。

## Acceptance scenarios
- **S1（连续区间透射率单元验证）**：在 `interval_bins_test.gd` 中构造受控射线，对已知 $T_c \in (0, 1)$ 与局部内散射执行 `GATHER` / `PARENTS` / `DEPOSIT` / `MERGE`，回读 `bins` 验证合并值符合 `local.rgb + local.a * far_light` 且误差 `< 0.01`，同时既有 0/1 场景全部保持通过。
- **S2（SRC 区间透射率衰减表面 GI）**：在 `volumetric_test.gd` 中关闭直接光，仅放置画面外红色自发光面照亮白色地面；开启纯吸收雾（`volumetric_density = 0.6`，`volumetric_albedo = BLACK`）后，地面接收到的红色间接光显著低于无雾基线（符合 Beer-Lambert 衰减）。
- **S3（无灯纯自发光 SRC 体积间接散射）**：在 `volumetric_test.gd` 中无任何 `Light3D`，仅由画面外红色自发光面照亮空间；相机看向黑色背景前的雾区（`volumetric_direct_strength = 0.0`，`volumetric_gi_strength = 1.0`，高反照率），经数十帧收敛后画面呈现明显红色体积辉光（证明 3D 体积探针 `tag = 8..11` 工作）。
- **S4（直接光体积阴影 / 丁达尔遮挡）**：在 `volumetric_test.gd` 中放置一盏光源照亮雾区并在中间放置不透明遮挡块，受光区雾亮度显著高于阴影区雾亮度（软件 BVH 与硬件 RT 均成立）。
- **S5（高度衰减与关闭还原）**：开启 `volumetric_height_falloff > 0` 后，高处雾区亮度/消光显著低于 `volumetric_base_height` 附近；将 `volumetric_enabled` 置回 `false` 后，画面还原至无雾基线。
- **S6（双后端回归与多反弹共存）**：`interval_bins_test.gd`、`render_test.gd`、`volumetric_test.gd` 在软件后端与 Vulkan `--prefer-hardware-trace` 后端全部通过；`sponza_src_preview_test.gd` 通过；`multi_bounce = true` 与体积同时开启无 NaN 或黑洞。
- **S7（软/硬性能对比采集）**：在 Sponza Arcade 720p 与 1080p 下完成 `software`（基线/体积）、`hardware`（基线/体积）与 `visible`（基线/体积）的完整 GPU 时间戳采集并记录数据。

## Current-document impact
变更交付并通过验证后，需同步更新：
- `doco/architecture.md`（Split Radiance Cascades 节补充体积渲染能力、双后端实现与测试说明）
- `addons/split_radiance_cascades/USAGE.md`（补充 Volumetric 参数、M 键切换、新调试视图与软/硬实测性能表）
- 暂不新增独立长期 spec 文件，待后续稳定后再决定是否提升。
