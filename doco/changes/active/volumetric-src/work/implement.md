# Implementation design

## 1. Baseline and goals

### Baseline
- Git HEAD：`c3481fb`（工作区另有与本变更无关的 `addons/cortao/`、`THIRD_PARTY.md` 与 `doco/architecture.md` 本地改动，本变更不触碰这些模块）。
- 受影响源码入口（全部位于 `addons/split_radiance_cascades/` 及性能脚本 `tools/profile_sponza_src.gd`）：
  - `addons/split_radiance_cascades/split_radiance_cascades.gd`（导出参数与生命周期同步）
  - `addons/split_radiance_cascades/cascade_effect.gd`（渲染线程调度、缓冲/纹理管理、Uniform Set）
  - `addons/split_radiance_cascades/hardware_trace.gd`（Vulkan RD Raytracing Pipeline 程序与 SBT 管理）
  - `addons/split_radiance_cascades/stage_profiler.gd` & `timing_panel.gd`（逐阶段 GPU/CPU 计时）
  - `addons/split_radiance_cascades/preview_controls.gd`（交互预览快捷键与 HUD 文案）
  - `addons/split_radiance_cascades/shaders/trace_bindings.inc`、`grid.inc`、`trace.inc`、`merge.inc`、`cascades.glsl`、`hardware_trace.glsl`
  - 新增：`addons/split_radiance_cascades/volumetric_pass.gd`、`shaders/volumetric_medium.inc`、`shaders/volumetric_light.inc`、`shaders/volumetric.glsl`、`shaders/volumetric_hardware.glsl`
  - 测试与基准：`addons/split_radiance_cascades/tests/interval_bins_test.gd`、`addons/split_radiance_cascades/tests/volumetric_test.gd`（新增）、`tools/profile_sponza_src.gd`

### Goals
实现目标合约 [volumetric-src.md](specs/volumetric-src.md)（R1–R5、S1–S7），把连续体积透射率、局部内散射、3D 体积探针银行与双后端 Froxel 体积散射/合成接入 `SplitRadianceCascades`。

## 2. Overall approach

### 模块职责与数据流
1. **介质数学与探针查询共享头（`shaders/volumetric_medium.inc`）**：
   - 被 `cascades.glsl`、`hardware_trace.glsl`、`volumetric.glsl`、`volumetric_hardware.glsl` 共同 `#include`，保证软硬双后端及级联/Froxel 间的介质密度、解析光学厚度、相函数、Froxel 深度映射和 3D 体积探针采样 100% 一致。
2. **SRC 级联管线扩展（`cascades.glsl` / `hardware_trace.glsl`）**：
   - 新增 `binding 16`：`VolRays` SSBO（每条射线 32 字节：`vec4 scatter_over_pdf_t` + `vec4 dir_pad`）。未开启体积时分配 32 字节占位缓冲。
   - `TRACE`（软件 `cascades.glsl` Stage 1 或硬件 `hardware_trace.glsl`）在体积开启时：
     - 对每条有效表面主射线（`bank 0`）与次级射线（`bank 1`）追加 1 次对数分层无偏体积散射采样并写入 `vol_rays`；
     - 为每瓦片额外追踪 1 条 3D 体积探针射线（`bank = 1 + p.options.x`，标签基址 `tag_base = 8`），起点沿瓦片相机射线随机取在 `(0, min(surface_dist, max_dist))` 的介质中，方向为全向均匀球面，同样写入 `rays` 与 `vol_rays`。
   - `GATHER`、`PARENTS`、`DEPOSIT`、`MERGE` 复用同一套四级稀疏哈希表（容量不变：`8192 / 2048 / 512 / 256`）：
     - `GATHER` 与 `DEPOSIT` 在体积开启时额外处理体积探针 `bank`（`tag = l + 8`）；
     - `DEPOSIT` 对每条射线在每个级联区间写入精确解析局部透射率（14 位定点，`T_SCALE = 64u`）和本区间局部体积内散射；
     - `MERGE` 仅将 `sum.w` 缩放因子改为 `float(LOD_ONE) * 64.0`，`local.rgb + local.a * far_light` 保持原样。
3. **独立体积 Froxel 与合成子系统（`volumetric_pass.gd` + `shaders/volumetric.glsl` + `shaders/volumetric_hardware.glsl`）**：
   - 避免在 `cascades.glsl` 内部对同一 3D 纹理同时绑定 `image3D` 与 `sampler3D`（防止 D3D12/Vulkan 读写屏障冲突）。
   - `VolumetricPass` 持有双缓冲 3D 散射纹理 `vol_scatter[2]`（`64 × 36 × 32`, `RGBA16F`）和积分纹理 `vol_integrated`（`64 × 36 × 32`, `RGBA16F`），以及线性夹边 3D 采样器与计算管线。
   - 每帧在 `APPLY`（及可选 `ReSTIR DI`）之后执行三个阶段（合并为两个计时段）：
     - **`Vol light`**：硬件模式调用 `HardwareTrace.dispatch_volumetric()`（`volumetric_hardware.glsl`），软件模式调用 `volumetric.glsl` Stage 0，输出写入 `vol_scatter[curr]`（读取 `vol_scatter[prev]` 做时域重投影）；
     - **`Vol apply`**：顺序执行 `volumetric.glsl` Stage 1（`VOLUMETRIC_INTEGRATE`，`64 × 36` 线程沿 `z = 0..31` 积分写入 `vol_integrated`）与 Stage 2（`VOLUMETRIC_APPLY`，全分辨率像素采样 `vol_integrated` 并用精确解析表面透射率合成到 `color_tex`）。

### 每帧执行顺序
```
PREPARE -> TRACE (SW/HW) -> GATHER -> PARENTS -> DEPOSIT -> MERGE
-> RECEIVER -> APPLY -> [ReSTIR DI (SW/HW)]
-> [VOLUMETRIC_LIGHT (SW/HW) -> VOLUMETRIC_INTEGRATE -> VOLUMETRIC_APPLY]
```

## 3. APIs and data model

### GDScript 公开接口（`split_radiance_cascades.gd`）
- `enum View { COMPOSITE, INDIRECT_ONLY, PROBE_CELLS, LOD_BLEND, LOCAL_INTERVAL, DIRECT_ONLY, VOLUMETRIC_ONLY }`
- `@export_group("Volumetric")` 新增属性及默认值见 [volumetric-src.md §R1](specs/volumetric-src.md#r1-节点接口与默认零开销)。
- 内部参数同步：扩展 `cascade_effect.gd` 的 `configure(...)` 或新增 `configure_volumetric(medium: Vector4, scatter: Vector4, scale: Vector4, reset_probes: bool)`：
  - `medium = Vector4(volumetric_density, volumetric_height_falloff, volumetric_base_height, volumetric_max_distance)`
  - `scatter = Vector4(lin.r, lin.g, lin.b, volumetric_anisotropy)`
  - `scale = Vector4(volumetric_direct_strength, volumetric_gi_strength, history_retention, 1.0 if volumetric_enabled and volumetric_density > 0.0 else 0.0)`
  - 变更开关、密度、反照率、高度衰减、基准高度或最大距离时 `reset_probes = true`（清空 SRC 历史与 Froxel 历史）；变更各向异性或直/间接强度时仅清空 Froxel 历史（不强制重置全部表面探针，除非开启/关闭体积）。

### 共享 `Params` UBO 布局（`PARAM_BYTES := 352`，`std140`）
保留前 `240` 字节完全不变，在末尾追加 `112` 字节：
- `0..63`: `mat4 inv_proj`
- `64..127`: `mat4 camera`
- `128..175`: `uvec4 capacity, slot_base, bin_base`
- `176..191`: `vec4 tuning`
- `192..207`: `ivec4 grid`（`width, height, stride, frame`）
- `208..223`: `ivec4 options`（`multi_bounce, view, debug_cascade, light_count`）
- `224..239`: `vec4 display`（`strength, travel, display_history, 0`）
- `240..255`: `vec4 vol_medium`（`density, height_falloff, base_height, max_distance`）
- `256..271`: `vec4 vol_scatter`（`albedo_lin.rgb, anisotropy`）
- `272..287`: `vec4 vol_scale`（`direct_strength, gi_strength, froxel_history, vol_enabled`）
- `288..351`: `mat4 prev_clip`（上一帧快照局部裁剪矩阵；无有效历史时传全零矩阵，着色器以 `p.prev_clip[3][3] != 0.0` 判定有效性）

### `VolRays` SSBO（`binding 16`）
```glsl
struct VolRay {
	vec4 scatter_t; // rgb = (sigma_s(p_v) * L_in(p_v)) / pdf(t_v), w = t_v (< 0.0 means no volume sample)
	vec4 dir_pad;   // xyz = ray unit direction, w = unused
};
layout(set=0,binding=16,std430) buffer VolRays { VolRay vol_rays[]; };
```
- 分配字节数：体积关闭时 `32` 字节占位；体积开启时 `tiles.x * tiles.y * 32 * (2 + multi_bounce)`（与 `rays` 同槽数）。
- `rays` 分配字节数：`tiles.x * tiles.y * 32 * (1 + multi_bounce + (1 if vol_active else 0))`。

### `volumetric.glsl` / `volumetric_hardware.glsl` Uniform 绑定（Set 0）
与 `trace_bindings.inc` 保持一致的共享只读绑定，加上体积专用纹理：
- `binding 0`: `Params` (UBO)
- `binding 1`: `Table` (readonly SSBO)
- `binding 4`: `Bins` (readonly SSBO)
- `binding 6`: `Nodes` (readonly SSBO, 仅软件模式使用)
- `binding 7`: `Triangles` (readonly SSBO, 仅软件模式使用)
- `binding 9`: `Lights` (readonly SSBO)
- `binding 10`: `depth_tex` (sampler2D)
- `binding 12`: `color_tex` (rgba16f image2D, 仅 `VOLUMETRIC_APPLY` 读写)
- `binding 15`: `PointShadowTiles` (readonly SSBO, 仅软件模式使用)
- `binding 17`: `vol_out` (rgba16f writeonly image3D：`VOLUMETRIC_LIGHT` 写 `vol_scatter[curr]`，`VOLUMETRIC_INTEGRATE` 写 `vol_integrated`)
- `binding 18`: `vol_in` (sampler3D：`VOLUMETRIC_LIGHT` 读 `vol_scatter[prev]`，`VOLUMETRIC_INTEGRATE` 读 `vol_scatter[curr]`，`VOLUMETRIC_APPLY` 读 `vol_integrated`)
- Set 1（仅 `volumetric_hardware.glsl`）：直接复用 `HardwareTrace._scene_set`（`binding 0` TLAS、`binding 1` normals、`binding 2` lookup）。
- 注意：三个阶段分别通过 `UniformSetCacheRD` 绑定各自独立的 `vol_out` / `vol_in`，绝不在同一 Uniform Set 中把同一纹理既作 `IMAGE` 又作 `SAMPLER_WITH_TEXTURE`。

### `HardwareTrace` 扩展（`hardware_trace.gd`）
- 新增 `_volumetric: Program`、方法 `volumetric_shader() -> RID`（按需编译 `shaders/volumetric_hardware.glsl`）与 `dispatch_volumetric(frame_set: RID, dims: Vector3i)`（调用 `raytracing_list_trace_rays(list, 0, program.sbt, dims.x, dims.y, dims.z)`）。
- Godot 4.7 `raytracing_list_trace_rays` 的 `depth` 参数支持 3D 启动维度 `(64, 36, 32)`（如驱动对 Z 维有限制可展平为 `(64, 36 * 32, 1)` 再取 `fy = launch.y % 36, fz = launch.y / 36` —— 为绝对兼容所有 Vulkan 驱动，**固定采用 2D 展平启动 `(64, 36 * 32, 1)`**，完全规避 `maxRayDispatchInvocationCount` / Z-dim 限制）。

### `StageProfiler` 与 `timing_panel.gd`
- `StageProfiler` 保留 `STAGES`（0..7）与 `DIRECT_STAGES`（8..9），新增 `VOLUMETRIC_STAGES := ["Vol light", "Vol apply"]`（marker 索引 10..11）。
- `StageProfiler.begin(rd, direct := false, volumetric := false)` 构建当前帧的活跃 marker 列表；`_read_completed` 按当前帧活跃 marker 顺序匹配，避免 `direct = false, volumetric = true` 时错位。

## 4. Algorithms and rules

### 4.1 介质密度与解析光学厚度（`volumetric_medium.inc`）
给定快照局部起点 `o`、单位方向 `d`、区间 `[s0, s1]`（`s1 > s0`）：
- `sigma0 = p.vol_medium.x`, `kh = p.vol_medium.y`, `y0 = p.vol_medium.z`
- 若 `kh <= 1e-6`：$\tau = \sigma_0 \cdot (s_1 - s_0)$。
- 若 `kh > 1e-6`：
  - `ya = o.y + d.y * s0`, `yb = o.y + d.y * s1`。
  - 若 `ya <= y0 && yb <= y0`：全段在基准高度下方，$\tau = \sigma_0 (s_1 - s_0)$。
  - 若跨过 `y0`（一端 $\le y_0$，另一端 $> y_0$）：求交点 $s_m = (y_0 - o.y) / d.y \in (s_0, s_1)$，拆成下方常量段与上方指数段求和。
  - 对于上方指数段 `[a, b]`（`ds = b - a`，起点高度 `y_start = o.y + d.y * a >= y0`）：
    - `rho_a = sigma0 * exp(-kh * (y_start - y0))`
    - `u = kh * d.y * ds`
    - 积分因子 `f = abs(u) < 1e-4 ? (1.0 - 0.5*u + u*u/6.0) : ((1.0 - exp(-u)) / u)`
    - $\tau = \rho_a \cdot ds \cdot f$。
- 性质：非负、连续、无奇点、$O(1)$。

### 4.2 相函数与能量守恒
- Henyey-Greenstein 相函数：
  $$p_{\text{HG}}(\mu, g) = \frac{1 - g^2}{4\pi \cdot \max(10^{-4}, 1 + g^2 - 2g\mu)^{3/2}}$$
  其中 $\mu = \text{dot}(\text{dir\_to\_light}, \text{view\_dir})$（前向散射时 $\mu = +1$）。
- SRC 体积探针方向积分（`volumetric_probe_eval(uint id, vec3 view_dir, float g_ms)`）：
  - 对 C0 的 8 个方向桶 `b = 0..7`，仅计入 `v.a > 0.0` 的有效桶；
  - 权重 `w = hg_phase(dot(base_direction(b), view_dir), g_ms)`，其中阻尼各向异性 `g_ms = clamp(p.vol_scatter.w * 0.5, -0.45, 0.45)`；
  - 返回 `result.w > 0.0 ? vec4(result.rgb / result.w, 1.0) : vec4(0)`；
  - `volumetric_radiance(vec3 pos, vec3 view_dir)` 对 `tag = 8 + int(lod)` 做 8 角三线性插值并在 LOD 过渡带按 `fract(lod)` 混合 `tag` 与 `tag + 1`。

### 4.3 `TRACE` 阶段的无偏体积内散射与体积探针射线
1. **单条射线的无偏体积散射采样（`sample_ray_volume(o, d, t_hit, seed)`）**：
   - `t_limit = min(t_hit, p.vol_medium.w)`；若 `t_limit <= 1e-4`，返回 `VolRay(vec4(0,0,0,-1), vec4(d, 0))`。
   - 对数分层采样参数 `r0 = max(0.25, p.tuning.y)`，`ratio = (t_limit + r0) / r0`：
     - `u = fract(hash_float(seed) + float(p.grid.w % 16384) * 0.6180339887)`（在 `[1e-4, 0.9999]` 内）
     - `t_v = r0 * (pow(ratio, u) - 1.0)`
     - `inv_pdf = (t_v + r0) * log(ratio)`
   - 在 `p_v = o + d * t_v` 计算 `sigma_t = medium_density(p_v)`；若 `sigma_t <= 1e-6` 返回无效。
   - 计算散射源辐射 `L_scatter`：
     - **直接光**：若 `p.options.w > 0 && p.vol_scale.x > 0.0`，用随机索引选 1 盏灯（乘 `float(p.options.w)`，若 `p.options.w <= 2` 则遍历全部以降低方差），用 `light_scale` 与 `light_visible` 计算遮挡后，乘以 `lamp.direct_falloff.rgb * hg_phase(dot(l, d), p.vol_scatter.w) * p.vol_scale.x`；
     - **多次散射（上一帧体积探针）**：若 `p.vol_scale.y > 0.0`，加上 `volumetric_radiance(p_v, d) * p.vol_scale.y`；
   - `scatter_over_pdf = p.vol_scatter.rgb * sigma_t * L_scatter * inv_pdf`。
   - 返回 `VolRay(vec4(scatter_over_pdf, t_v), vec4(d, 0))`。
2. **每瓦片 3D 体积探针射线（`bank = 1 + p.options.x`，`tag_base = 8`）**：
   - 构造瓦片相机射线 `(cam_pos, cam_dir)`，从深度缓冲重建 `surface_t`（天空时取 `p.vol_medium.w`），`max_t = min(surface_t, p.vol_medium.w)`。
   - 沿相机射线以指数/对数分布抖动选点 `t_probe`（覆盖近中远空间），`vol_pos = cam_pos + cam_dir * t_probe`；若 `medium_density(vol_pos) <= 1e-5` 则写无效射线跳过。
   - 生成全向均匀球面方向 `d_sphere = uniform_sphere(seed ^ 0x9e3779b9u)`（`cos_theta = 2.0 * u.y - 1.0`，`sin_theta = sqrt(max(0.0, 1.0 - cos_theta*cos_theta))`）。
   - 追踪 `intersect_scene(vol_pos, d_sphere, MISS, false)`，计算命中光 `hit_light`（如命中）与 `sample_ray_volume(vol_pos, d_sphere, dist, seed ^ 0x6c8e9cf5u)`，写入 `rays[vol_idx]` 与 `vol_rays[vol_idx]`。

### 4.4 `DEPOSIT` 与 `MERGE` 的精确透射率切分
- 定义 `const uint T_SCALE = 64u;`。
- 体积关闭时：
  - 命中：`sum.rgb += round(clamp(rgb, 0, 64) * mass)`，`sum.w += 0`，`break`。
  - 穿过：`sum.w += mass * T_SCALE`。
- 体积开启时，循环 `c = 0..3`：
  - `s0 = (c == 0) ? 0.0 : interval_end(tag, c - 1)`
  - `hit = ray.origin_t.w < MISS && (c == 3 || ray.origin_t.w < interval_end(tag, c))`
  - `s1 = hit ? ray.origin_t.w : (c == 3 ? min(ray.origin_t.w, p.vol_medium.w) : interval_end(tag, c))`
  - `tau_c = (s1 > s0) ? optical_depth(ray.origin_t.xyz, vray.dir_pad.xyz, s0, s1) : 0.0`
  - `T_c = exp(-tau_c)`
  - 局部内散射：若 `vray.scatter_t.w >= s0 && vray.scatter_t.w < s1`：
    - `tau_to_v = optical_depth(ray.origin_t.xyz, vray.dir_pad.xyz, s0, vray.scatter_t.w)`
    - `local_rgb = vray.scatter_t.rgb * exp(-tau_to_v)`
  - 若 `hit`：
    - `local_rgb += T_c * ray.rgb_bin.rgb`
    - 累加 `local_rgb` 到 `sum.rgb`，不增加 `sum.w`（不透明遮挡 `T = 0`），`break`。
  - 若未命中：
    - 若 `any(greaterThan(local_rgb, vec3(0)))` 累加 `local_rgb` 到 `sum.rgb`；
    - 累加 `uint(round(clamp(T_c, 0.0, 1.0) * float(mass) * float(T_SCALE)))` 到 `sum.w`。
- `MERGE` 中：
  - `vec4 sum = vec4(vec3(bins[b].sum.rgb) / float(LOD_ONE), float(bins[b].sum.w) / float(LOD_ONE * T_SCALE));`
  - 其余逻辑（历史衰减、空间 8 邻域混合、4 子方向合并、`local.rgb + local.a * far_light`）完全不变！
  - 注：在 `grid.inc` 的 `level_of(int tag)` 改为 `tag < 4 ? tag : (tag < 8 ? tag - 2 : tag - 6)`；`merge.inc` 中 `display_history` 仍仅作用于主缓存 `tag < 4`。

### 4.5 Froxel 深度映射、散射、时域重投影、积分与合成
- Froxel 常量：`FROXEL_W = 64`, `FROXEL_H = 36`, `FROXEL_D = 32`, `FROXEL_NEAR = 0.2`。
- 指数切片映射（`z_norm in [0, 1]`）：
  - `slice_depth(float u) = FROXEL_NEAR * pow(max(1.01, p.vol_medium.w / FROXEL_NEAR), u)`
  - 逆映射 `depth_to_slice(float d) = clamp(log(max(d, FROXEL_NEAR) / FROXEL_NEAR) / log(max(1.01, p.vol_medium.w / FROXEL_NEAR)), 0.0, 1.0)`
  - 注意：`d` 为沿**视图空间 -Z 深度**（而非欧氏距离），便于用 `p.prev_clip` 精确重投影，积分步长按 `dt = (z1 - z0) / max(0.1, abs(view_dir_vs.z))` 换算为真实世界路径长度！
- **`VOLUMETRIC_LIGHT`**：
  - 深度剔除：取 Froxel 对应屏幕区域内 5 点（中心 + 4 角）的最大视图深度 `max_scene_z`（任意一点为天空 `depth == 0` 则视为 `p.vol_medium.w`）；若 `z0 > max_scene_z + 0.5`，直接写入 `vec4(0)` 返回。
  - 在 `[z0, z1]` 内按 `(fx, fy, fz, frame)` 抖动取视图深度 `z_s`，重建世界点 `pos`（相对快照原点）和单位视线 `view_dir`（从相机指向 `pos`）。
  - 计算 `sigma_t = medium_density(pos)`；若 `sigma_t <= 1e-6`，写入 `vec4(0)`。
  - 计算 `in_scatter`（单位路径长度辐射度 $j = \sigma_s \cdot L$）：
    - **直接单次散射**：当 `p.options.w > 0 && p.vol_scale.x > 0` 时，按哈希挑 1 盏有效灯（若 `p.options.w == 1` 固定选第 0 盏，无需缩放方差；多灯时均匀随机挑 1 盏并乘以 `float(p.options.w)`），用 `light_scale` + `light_visible`（硬件 RT 或软件 BVH）+ `hg_phase(dot(l, view_dir), p.vol_scatter.w)` 计算；
    - **SRC 间接/多次散射**：当 `p.vol_scale.y > 0` 时，加上 `volumetric_radiance(pos, view_dir) * p.vol_scale.y`；
    - `vec3 current = p.vol_scatter.rgb * sigma_t * (direct_term + indirect_term)`。
  - **时域重投影**：
    - 使用未抖动切片中心点 `center_pos` 经 `p.prev_clip * vec4(center_pos, 1.0)` 投影到上一帧 NDC `(prev_uv, prev_w)`；
    - 若 `p.prev_clip[3][3] != 0.0` 且 `prev_uv` 在 `[0, 1]^2` 且 `prev_w > FROXEL_NEAR` 且 `prev_w <= p.vol_medium.w`：
      - 读取 `prev_val = texture(vol_in, vec3(prev_uv, depth_to_slice(prev_w)))`；
      - 按 `alpha = clamp(1.0 - p.vol_scale.z, 0.06, 1.0)` 混合 `mix(prev_val.rgb, current, alpha)`（若 `prev_val.a <= 0.0` 即上一帧无效/被剔除，则直接使用 `current`）；
    - 写入 `imageStore(vol_out, ivec3(fx, fy, fz), vec4(blended, sigma_t))`（`.a` 存 `sigma_t`，便于积分与有效性判断）。
- **`VOLUMETRIC_INTEGRATE`**：
  - 每线程处理 `(fx, fy)`，从 `fz = 0` 到 `31`：
    - 读 `texel = texelFetch(vol_in, ivec3(fx, fy, fz), 0)`（`j = texel.rgb`, `sigma_t = texel.a`）；
    - 用精确解析光学厚度或切片路径长度 `ds = (z1 - z0) / cos_view` 计算 `tau_step = optical_depth(cam, view_dir, s0, s1)`，`T_step = exp(-tau_step)`；
    - 能量守恒步进：`vec3 step_scatter = (sigma_t > 1e-6) ? (j / sigma_t) * (1.0 - T_step) : vec3(0.0);`
    - 累加：`accum_L += accum_T * step_scatter; accum_T *= T_step;`
    - 写入 `imageStore(vol_out, ivec3(fx, fy, fz), vec4(accum_L, accum_T))`。
- **`VOLUMETRIC_APPLY`**：
  - 全分辨率像素 `(px, py)`：
    - 若 `p.options.y != 0 && p.options.y != 6` 直接返回（不干扰 `INDIRECT_ONLY`、`PROBE_CELLS`、`LOD_BLEND`、`LOCAL_INTERVAL`、`DIRECT_ONLY` 等视图）。
    - 重建像素视图射线 `view_dir` 与视图深度 `view_z`（天空 `depth == 0` 时取 `p.vol_medium.w`），路径距离 `dist = min(view_z / cos_view, p.vol_medium.w)`。
    - 采样 `vol = texture(vol_in, vec3(uv, depth_to_slice(min(view_z, p.vol_medium.w))))`。
    - 为避免最近切片（`0..FROXEL_NEAR`）或极近表面（`< FROXEL_NEAR`）的硬跳变：对 `view_z < FROXEL_NEAR` 按 `view_z / FROXEL_NEAR` 线性淡入 `vol.rgb`。
    - 计算精确解析背景透射率 `T_exact = exp(-optical_depth(cam_pos, view_dir, 0.0, dist))`。
    - 若 `p.options.y == 6`（`VOLUMETRIC_ONLY`）：写入 `vec4(vol.rgb, original.a)`；
    - 若 `p.options.y == 0`（`COMPOSITE`）：写入 `vec4(original.rgb * T_exact + vol.rgb, original.a)`。

## 5. Fixed decisions and discretion

### Fixed decisions
- 必须使用 14 位定点透射率（`T_SCALE = 64u`）且保持 `Bin` 64 字节布局不变。
- 体积探针必须复用稀疏哈希表的独立标签 `tag = 8..11`，采用全向球面采样并走完整 4 级级联。
- `VOLUMETRIC_LIGHT` 必须同时提供软件计算路径与 Vulkan 硬件 Raygen 路径（2D 展平启动 `(64, 36 * 32, 1)`），且默认 `volumetric_enabled = false` 零回归。
- 体积合成必须位于 `APPLY` 与 `ReSTIR DI` 之后，背景使用解析 `T_exact`。

### Local discretion
- 辅助函数命名、哈希种子常数与 Froxel 深度剔除的具体采样模式（如 5 点或 4 点 min/max）可按着色器整洁度微调。
- `volumetric_test.gd` 的具体几何尺寸与收敛帧数可按稳定断言裕度调整，但必须覆盖 S2–S6 全部场景。

### Open questions
无阻塞性未决问题。

## 6. Verification and documentation impact

### Verification plan
1. 重新导入全部 GLSL 入口：`godot --path . --headless --import`。
2. 回归与单元测试（软件 D3D12 / Vulkan 与硬件 Vulkan）：
   - `godot --path . --rendering-driver vulkan --script res://addons/split_radiance_cascades/tests/interval_bins_test.gd`（S1）
   - `godot --path . --rendering-driver vulkan --script res://addons/split_radiance_cascades/tests/render_test.gd --max-fps 90`
   - `godot --path . --rendering-driver vulkan --script res://addons/split_radiance_cascades/tests/render_test.gd --max-fps 90 -- --prefer-hardware-trace`
   - `godot --path . --rendering-driver vulkan --script res://addons/split_radiance_cascades/tests/volumetric_test.gd --max-fps 90`（S2–S6 软件）
   - `godot --path . --rendering-driver vulkan --script res://addons/split_radiance_cascades/tests/volumetric_test.gd --max-fps 90 -- --prefer-hardware-trace`（S2–S6 硬件）
   - `godot --path . --rendering-driver d3d12 --script res://addons/split_radiance_cascades/tests/volumetric_test.gd --max-fps 90`（D3D12 兼容性）
   - `godot --path . --rendering-driver vulkan --script res://tests/sponza_src_preview_test.gd --max-fps 90`
3. 双后端性能基准（S7，Sponza Arcade 720p & 1080p，关闭垂直同步）：
   - `software`（基线 & `--volumetric`，Vulkan；另采 D3D12 `software --volumetric` 参考）
   - `hardware`（基线 & `--volumetric`，Vulkan 63k 代理）
   - `visible`（基线 & `--volumetric`，Vulkan 427k 可见不透明几何）

### Documentation impact
- 更新 `doco/architecture.md`（Split Radiance Cascades 节）与 `addons/split_radiance_cascades/USAGE.md`（Volumetric 参数、交互键与软/硬性能数据表）。
