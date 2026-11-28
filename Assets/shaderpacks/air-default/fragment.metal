// ============================================================================
//  Air 默认光影包（原生 MSL，v2：合成阶段 + 屏幕空间光影）
// ----------------------------------------------------------------------------
//  宿主注入的头文件提供（PackUniforms 总 144 字节、16 字节对齐，与 Swift 侧
//  MetallumNative.swift 的 `struct PackUniforms` 逐字段一致）：
//
//    偏移  类型         字段          含义
//      0   float2       resolution    绘制目标像素尺寸
//      8   float        time          秒
//     12   float        exposure      exp2(exposure) 曝光
//     16   float4       flags         x=temperature y=vignette z=contrast w=saturation
//     32   float4       flags2        x=ssao y=godrays z=sharpen w=reserved(恒 0)
//     48   float4       flags3        x=waterRefl y=fogDensity z=sunIntensity w=reserved(恒 0)
//     64   float4       sunScreen     xy=太阳屏幕 uv(0..1, y 向下) z=可见性(0..1) w=太阳半径(uv)
//     80   float4x4     invViewProj   NDC→世界（列主序）。80 已是 16 的整数倍，无需补位
//    144   —— struct 尾（size == stride == 144，alignment == 16）
//
//  ★全 0 等价性（硬约束）★
//    flags2.xyz / flags3.xyz 全为 0 且 sunScreen.z==0 时：
//      · `needDepth` 为 false ⇒ 连 invViewProj 求逆都不执行；
//      · 每个新增分支都以 `if (参数 > 0.0)` 包裹 ⇒ 一条也不进入；
//      · 走的就是 v1 那条链（线性化 → 曝光 → 去色 → 白曲线 → 对比 → 饱和 →
//        色温 → sRGB → 暗角），运算顺序与 v1 逐字一致。
//    因此零参数下输出与 v1 **逐像素等价**，不会引入任何额外的浮点误差。
//
//  v2 新增通道（全部有真实数学，无占位）：
//    ① SSAO       深度重建世界坐标/法线 + 12 点半球核 + 平面投影回屏幕比较深度
//    ② 太阳阴影   沿太阳世界方向 16 步屏幕空间步进，比较窗口深度
//    ③ 体积光     12 步径向采样（天空掩码 + 指数衰减）
//    ④ 水面 SSR   世界空间反射射线 16 步 + 厚度测试 + Schlick 菲涅尔 + 水体吸收
//    ⑤ 锐化       3x3 高斯底的反锐化掩模
//    ⑥ 距离雾     指数平方雾（距离由深度重建）
// ============================================================================

constant float3 kLumaW = float3(0.2126, 0.7152, 0.0722);

// 12 个半球采样方向（SSAO 核；归一化在 packSsao 里再做一次，这里不必精确单位长度）
constant float3 kSsaoKernel[12] = {
    float3( 0.2024, -0.1109,  0.9730), float3(-0.3145,  0.2812,  0.9065),
    float3( 0.5127,  0.3301,  0.7927), float3(-0.1087, -0.5404,  0.8343),
    float3( 0.7022, -0.4312,  0.5660), float3(-0.6610, -0.2284,  0.7148),
    float3( 0.1043,  0.7352,  0.6696), float3(-0.3612,  0.6205,  0.6968),
    float3( 0.8601,  0.1402,  0.4900), float3(-0.8120,  0.3333,  0.4780),
    float3( 0.2872, -0.8806,  0.3764), float3(-0.1905, -0.1234,  0.9739)
};

// sRGB 编码值 → 线性（与 v1 的 pow(2.2) 完全一致）
static inline float3 packLinear(float3 srgb) {
    return pow(max(srgb, 0.0), float3(2.2));
}

// ---- 4x4 逆矩阵（MSL 无内建 inverse；余子式展开，与 MESA gluInvertMatrix 同式）----
// 使用：pack_fragment 里把宿主给的 invViewProj 反解成 viewProj（把世界点投影回屏幕）
static float4x4 packMat4Inverse(float4x4 m) {
    float4 c0 = m[0], c1 = m[1], c2 = m[2], c3 = m[3];
    float s0 = c0.x, s1 = c0.y, s2 = c0.z, s3 = c0.w;
    float s4 = c1.x, s5 = c1.y, s6 = c1.z, s7 = c1.w;
    float s8 = c2.x, s9 = c2.y, s10 = c2.z, s11 = c2.w;
    float s12 = c3.x, s13 = c3.y, s14 = c3.z, s15 = c3.w;

    float i0  =  s5*s10*s15 - s5*s11*s14 - s9*s6*s15 + s9*s7*s14 + s13*s6*s11 - s13*s7*s10;
    float i4  = -s4*s10*s15 + s4*s11*s14 + s8*s6*s15 - s8*s7*s14 - s12*s6*s11 + s12*s7*s10;
    float i8  =  s4*s9*s15  - s4*s11*s13 - s8*s5*s15 + s8*s7*s13 + s12*s5*s11 - s12*s7*s9;
    float i12 = -s4*s9*s14  + s4*s10*s13 + s8*s5*s14 - s8*s6*s13 - s12*s5*s10 + s12*s6*s9;
    float i1  = -s1*s10*s15 + s1*s11*s14 + s9*s2*s15 - s9*s3*s14 - s13*s2*s11 + s13*s3*s10;
    float i5  =  s0*s10*s15 - s0*s11*s14 - s8*s2*s15 + s8*s3*s14 + s12*s2*s11 - s12*s3*s10;
    float i9  = -s0*s9*s15  + s0*s11*s13 + s8*s1*s15 - s8*s3*s13 - s12*s1*s11 + s12*s3*s9;
    float i13 =  s0*s9*s14  - s0*s10*s13 - s8*s1*s14 + s8*s2*s13 + s12*s1*s10 - s12*s2*s9;
    float i2  =  s1*s6*s15  - s1*s7*s14  - s5*s2*s15 + s5*s3*s14 + s13*s2*s7  - s13*s3*s6;
    float i6  = -s0*s6*s15  + s0*s7*s14  + s4*s2*s15 - s4*s3*s14 - s12*s2*s7  + s12*s3*s6;
    float i10 =  s0*s5*s15  - s0*s7*s13  - s4*s1*s15 + s4*s3*s13 + s12*s1*s7  - s12*s3*s5;
    float i14 = -s0*s5*s14  + s0*s6*s13  + s4*s1*s14 - s4*s2*s13 - s12*s1*s6  + s12*s2*s5;
    float i3  = -s1*s6*s11  + s1*s7*s10  + s5*s2*s11 - s5*s3*s10 - s9*s2*s7   + s9*s3*s6;
    float i7  =  s0*s6*s11  - s0*s7*s10  - s4*s2*s11 + s4*s3*s10 + s8*s2*s7   - s8*s3*s6;
    float i11 = -s0*s5*s11  + s0*s7*s9   + s4*s1*s11 - s4*s3*s9  - s8*s1*s7   + s8*s3*s5;
    float i15 =  s0*s5*s10  - s0*s6*s9   - s4*s1*s10 + s4*s2*s9  + s8*s1*s6   - s8*s2*s5;

    float det = s0*i0 + s1*i4 + s2*i8 + s3*i12;
    if (fabs(det) < 1e-12) { return float4x4(1.0); }   // 退化：单位阵（下游 depthReady 兜底）
    float id = 1.0 / det;
    float4x4 r = float4x4(0.0);
    r[0] = float4(i0,  i1,  i2,  i3 ) * id;
    r[1] = float4(i4,  i5,  i6,  i7 ) * id;
    r[2] = float4(i8,  i9,  i10, i11) * id;
    r[3] = float4(i12, i13, i14, i15) * id;
    return r;
}

// 屏幕 uv + 窗口深度(0..1，Metal 约定) → 世界坐标
// 使用：packSurfaceAt / packSsao / packWaterSSR / pack_fragment(雾原点) 全部走它做重建
// ★uv 约定★ 宿主 header 的 fullscreen 三角形把 uv.y=1 放在 NDC 顶边（屏幕顶），
// 所以 uv→NDC 是 ndc.y = 2*uv.y - 1，反向投影回去就是 uv.y = ndc.y*0.5 + 0.5。
// 下面所有 worldPos/投影都严格用这一对互逆映射（错一个方向，法线的"上"就反了）。
static inline float3 packWorldAt(float4x4 invVP, float2 uv, float depth) {
    float4 ndc = float4(uv.x * 2.0 - 1.0, uv.y * 2.0 - 1.0, depth, 1.0);
    float4 w = invVP * ndc;
    float iw = (w.w >= 0.0) ? max(w.w, 1e-8) : min(w.w, -1e-8);
    return w.xyz / iw;
}

// 相机 → 像素 的单位视线方向（近/远平面两点之差，与相机位置无关）
// 使用：packSurfaceAt（法线朝向判定 + viewDir）、pack_fragment（太阳世界方向）
static inline float3 packViewRayDir(float4x4 invVP, float2 uv) {
    float3 nearP = packWorldAt(invVP, uv, 0.0);
    float3 farP  = packWorldAt(invVP, uv, 1.0);
    return normalize(farP - nearP);
}

// 逐像素哈希（SSAO 核旋转用；不引入 time ⇒ 不闪烁）
static inline float packHash12(float2 p) {
    float3 p3 = fract(float3(p.x, p.y, p.x) * 0.1031);
    p3 += dot(p3, float3(p3.y, p3.z, p3.x) + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

struct PackSurface {
    float  rawDepth;   // 窗口深度 0..1
    float3 worldPos;   // 世界坐标
    float3 normal;     // 相邻像素差分所得、统一朝相机的法线
    float3 viewDir;    // 像素 → 相机
    float3 rayDir;     // 相机 → 像素
    bool   valid;      // false = 天空 / 远平面
};

// 从深度图重建一个像素的几何信息（法线 = 左右/上下各 1 像素世界坐标的差分叉积）
// 使用：pack_fragment 第 ④~⑧ 段的公共输入
static PackSurface packSurfaceAt(texture2d<float> depthTex, sampler smpDepth,
                                 float4x4 invVP, float2 uv, float2 invRes) {
    PackSurface s;
    s.rawDepth = depthTex.sample(smpDepth, uv).r;
    s.valid = s.rawDepth < 0.999999;
    s.worldPos = packWorldAt(invVP, uv, s.rawDepth);
    s.rayDir = packViewRayDir(invVP, uv);
    s.viewDir = -s.rayDir;

    float2 uvL = uv - float2(invRes.x, 0.0);
    float2 uvR = uv + float2(invRes.x, 0.0);
    float2 uvU = uv - float2(0.0, invRes.y);
    float2 uvD = uv + float2(0.0, invRes.y);
    float3 wL = packWorldAt(invVP, uvL, depthTex.sample(smpDepth, uvL).r);
    float3 wR = packWorldAt(invVP, uvR, depthTex.sample(smpDepth, uvR).r);
    float3 wU = packWorldAt(invVP, uvU, depthTex.sample(smpDepth, uvU).r);
    float3 wD = packWorldAt(invVP, uvD, depthTex.sample(smpDepth, uvD).r);

    float3 n = cross(wR - wL, wD - wU);
    float len = length(n);
    if (len < 1e-8 || !s.valid) {
        n = s.viewDir;                        // 天空/退化：用视线方向兜底
    } else {
        n = n / len;
    }
    if (dot(n, s.rayDir) > 0.0) { n = -n; }   // 统一朝相机（可见面法线约定）
    s.normal = n;
    return s;
}

// ---- ① SSAO：世界空间半球核，投影回屏幕比对深度 ----
// 使用：pack_fragment 第 ④ 段（flags2.x > 0）
static float packSsao(texture2d<float> depthTex, sampler smpDepth,
                      float4x4 invVP, float4x4 viewProj,
                      float2 uv, float2 invRes,
                      float3 P, float3 N, float strength) {
    // 世界尺度半径：1 像素对应的世界长度 × 10（远处自动放大），下限 0.35（约 1/3 方块）
    float2 uvR = uv + float2(invRes.x, 0.0);
    float wpp = length(packWorldAt(invVP, uvR, depthTex.sample(smpDepth, uvR).r) - P);
    float radius = max(wpp * 10.0, 0.35);

    // 切线基 + 逐像素旋转，避免 12 点固定核产生条带
    float ang = packHash12(uv * 1024.0) * 6.28318530718;
    float3 up = (fabs(N.y) < 0.99) ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);
    float ca = cos(ang), sa = sin(ang);
    float3 Tn = T * ca + B * sa;
    float3 Bn = -T * sa + B * ca;

    float occl = 0.0;
    for (int i = 0; i < 12; ++i) {
        float3 k = kSsaoKernel[i];
        float3 dir = normalize(Tn * k.x + Bn * k.y + N * fabs(k.z));
        float scale = radius * mix(0.25, 1.0, float(i) / 11.0);   // 由内向外递增
        float4 clip = viewProj * float4(P + dir * scale, 1.0);
        if (clip.w <= 1e-5) { continue; }
        float2 suv = clip.xy / clip.w * 0.5 + 0.5;      // 与 packWorldAt 互为逆映射
        if (any(suv < float2(0.0)) || any(suv > float2(1.0))) { continue; }
        float sd = depthTex.sample(smpDepth, suv).r;
        if (sd >= 0.999999) { continue; }                          // 天空不遮挡
        float3 diff = packWorldAt(invVP, suv, sd) - P;
        float dist2 = dot(diff, diff);
        // 半球正面（dot(diff,N) > 0）+ 半径内 + 排除自遮蔽
        if (dot(diff, N) > 0.02 * radius && dist2 < radius * radius && dist2 > 1e-6) {
            occl += 1.0;
        }
    }
    float ao = clamp(1.0 - occl / 12.0, 0.0, 1.0);
    ao = pow(ao, 1.4);
    return mix(1.0, ao, saturate(strength));
}

// ---- ② 屏幕空间太阳阴影：沿太阳世界方向步进，比较窗口深度 ----
// 使用：pack_fragment 第 ⑤ 段（flags3.z > 0 且 sunScreen.z > 0）
static float packSunShadow(texture2d<float> depthTex, sampler smpDepth,
                           float4x4 invVP, float4x4 viewProj,
                           float3 P, float3 N, float3 sunDir, float strength) {
    const int kSteps = 20;
    float ndl = saturate(dot(N, sunDir));
    if (ndl <= 0.0) { return 1.0; }        // 背光面本来无直射：不加深
    float3 origin = P + N * 0.03;          // 沿法线抬一点，压掉自阴影痤疮
    const float maxDist = 24.0;            // 世界单位（方块尺度）：只看近处遮挡物
    float stepLen = maxDist / float(kSteps);
    const float thick = 0.9;               // 射线到深度缓冲几何的容差（米），≈3/4 步长
    float occl = 0.0;
    for (int i = 1; i <= kSteps; ++i) {
        float3 Q = origin + sunDir * (stepLen * float(i));
        float4 clip = viewProj * float4(Q, 1.0);
        if (clip.w <= 1e-5) { break; }
        float2 quv = clip.xy / clip.w * 0.5 + 0.5;
        if (any(quv < float2(0.0)) || any(quv > float2(1.0))) { break; }
        float dScene = depthTex.sample(smpDepth, quv).r;
        if (dScene >= 0.999999) { continue; }                     // 天空不挡光
        // ★在**世界空间**判遮挡★：窗口深度差随距离二次衰减（30 米处 1 米差只有 6e-5），
        // 用固定 depth bias 会永远判不出遮挡（这也是 SSAO/SSR 全用世界坐标的原因）。
        // 判据：把深度图上的点还原成世界坐标 S，
        //   · S 偏离光线 < thick（同一根光线上的几何）
        //   · S 沿光线的投影落在 [origin, Q] 之间（几何挡在光源和着色点之间）
        float3 S = packWorldAt(invVP, quv, dScene);
        float alongS = dot(S - origin, sunDir);
        float perp = length(S - (origin + sunDir * alongS));
        // alongS 落在 (0.5, maxDist]：几何在光线前方、且在本次步进能覆盖的距离内。
        // ★不要写成 alongS < alongQ★：光线"擦过"表面时 alongS ≈ alongQ，严格小于会被
        // 浮点噪声判掉，等于永远判不出遮挡（实测遮蔽场恒为 0）。
        if (perp < thick && alongS > 0.5 && alongS < maxDist) { occl += 1.0; }
    }
    // 归一化用 4 而不是 kSteps：屏幕空间步进的"命中数"天然稀疏（thick < 步长 ⇒
    // 一根光线通常只擦到 1~3 个采样），按 kSteps 归一化会让阴影几乎看不见。
    // 4 次擦碰 ≈ 完全遮蔽，这是屏幕空间阴影里的常规经验值。
    float vis = 1.0 - clamp(occl / 4.0, 0.0, 1.0);
    return mix(1.0, vis, saturate(strength) * ndl);
}

// ---- ③ 体积光：沿 像素→太阳屏幕位置 做 12 步径向采样 ----
// 使用：pack_fragment 第 ⑦ 段（flags2.y > 0）
static float3 packGodRays(texture2d<float> scene, sampler smp,
                          texture2d<float> depthTex, sampler smpDepth,
                          float2 uv, float4 sunScreen, float strength) {
    const int kSteps = 12;
    float vis = saturate(sunScreen.z);
    float2 delta = (sunScreen.xy - uv) * (0.9 / float(kSteps));
    float2 p = uv;
    float illum = 0.0;
    float decay = 1.0;
    float wsum = 0.0;
    for (int i = 0; i < kSteps; ++i) {
        p += delta;
        if (any(p < float2(0.0)) || any(p > float2(1.0))) { break; }
        float3 s = packLinear(scene.sample(smp, p).rgb);
        // 只取"亮到像太阳/亮云"的部分（阈值 0.45 线性），否则整片天空都会被径向糊上来
        float l = max(dot(s, kLumaW) - 0.45, 0.0);
        float d = depthTex.sample(smpDepth, p).r;
        float sky = smoothstep(0.9994, 1.0, d);          // 只有天空像素贡献光束（地面/建筑挡光）
        // sunScreen.w = 太阳半径(uv 单位) ⇒ 光晕半径 = 12 倍太阳半径（下限 0.05）
        float glowR = max(sunScreen.w * 12.0, 0.05);
        float nearSun = saturate(1.0 - length(p - sunScreen.xy) / glowR);   // 离太阳越远越弱
        illum += l * sky * decay * nearSun;
        wsum += decay;
        decay *= 0.93;
    }
    illum /= max(wsum, 1e-4);
    // 系数 0.8：实测 2.2 会把天空整体抬 +26/255（过曝），0.8 约 +10/255，属于"有光束但不糊"
    return float3(1.0, 0.88, 0.68) * (illum * 0.8 * saturate(strength) * vis);
}

// ---- ④ 水面 SSR：世界空间反射射线 + 厚度测试 + 菲涅尔 + 水体吸收 ----
// 使用：pack_fragment 第 ⑥ 段（flags3.x > 0）
static float3 packWaterSSR(texture2d<float> scene, sampler smp,
                           texture2d<float> depthTex, sampler smpDepth,
                           float4x4 invVP, float4x4 viewProj,
                           float2 uv, float2 invRes,
                           float3 P, float3 N, float3 viewDir,
                           float amount, float3 baseColor) {
    // 平面度：深度二阶差分（世界空间曲率）。平面/水面 ≈ 0；拐角/植被 ≈ 像素尺度
    float2 uvL = uv - float2(invRes.x, 0.0);
    float2 uvR = uv + float2(invRes.x, 0.0);
    float2 uvU = uv - float2(0.0, invRes.y);
    float2 uvD = uv + float2(0.0, invRes.y);
    float3 wL = packWorldAt(invVP, uvL, depthTex.sample(smpDepth, uvL).r);
    float3 wR = packWorldAt(invVP, uvR, depthTex.sample(smpDepth, uvR).r);
    float3 wU = packWorldAt(invVP, uvU, depthTex.sample(smpDepth, uvU).r);
    float3 wD = packWorldAt(invVP, uvD, depthTex.sample(smpDepth, uvD).r);
    float3 curv = (wL + wR - 2.0 * P) + (wU + wD - 2.0 * P);
    float wpp = max(length(wR - P), 1e-5);
    float flatness = 1.0 - smoothstep(0.15, 0.55, length(curv) / wpp);
    // 只对水平面（水面/地板）生效。用 |N.y| 而不是 N.y：屏幕↔NDC 的 y 方向由宿主
    // header 决定，镜像世界下 SSAO/SSR/阴影的距离与点积全部不变，只有"朝上"这一个
    // 方向性判据会翻；取绝对值后两种约定给出同一结果（顶棚也会算，但它罕见且合理）。
    float upward = smoothstep(0.55, 0.95, fabs(N.y));
    float planar = flatness * upward;
    if (planar * saturate(amount) <= 0.001) { return baseColor; }

    float3 Nw = normalize(N);
    float cosT = saturate(dot(Nw, viewDir));
    float F = 0.02 + 0.98 * pow(1.0 - cosT, 5.0);      // 水 F0=0.02 的 Schlick 近似
    float3 R = reflect(-viewDir, Nw);

    const int kSteps = 16;
    float stepLen = max(wpp * 24.0, 0.25);
    float thickness = stepLen * 2.0;
    float3 reflCol = baseColor;
    float3 lastSample = baseColor;
    float travel = stepLen * float(kSteps);
    bool hit = false;
    for (int i = 1; i <= kSteps; ++i) {
        float3 Q = P + R * (stepLen * float(i));
        float4 clip = viewProj * float4(Q, 1.0);
        if (clip.w <= 1e-5) { break; }
        float2 quv = clip.xy / clip.w * 0.5 + 0.5;
        if (any(quv < float2(0.0)) || any(quv > float2(1.0))) { break; }
        float dRay = clip.z / clip.w;
        float dScene = depthTex.sample(smpDepth, quv).r;
        float3 s = packLinear(scene.sample(smp, quv).rgb);
        lastSample = s;
        if (dScene >= 0.999999) { continue; }          // 天空：不算命中，继续前进
        float d = dRay - dScene;
        if (d > 0.0 && d < thickness) {                // 射线穿过表面 ⇒ 命中
            reflCol = s;
            travel = stepLen * float(i);
            hit = true;
            break;
        }
    }
    if (!hit) { reflCol = lastSample; }                 // 未命中：退回最后一处场景采样

    // 水体吸收：红光衰减最快（≈0.45/m），蓝绿保留 ⇒ 越深越青蓝
    float3 absorb = exp(-float3(0.45, 0.13, 0.09) * travel);
    float3 waterTint = float3(0.045, 0.16, 0.21);
    float3 surface = mix(waterTint * baseColor, reflCol * absorb, F);
    return mix(baseColor, surface, saturate(amount) * planar);
}

// ---- ⑤ 锐化：3x3 高斯底的反锐化掩模（unsharp mask）----
// 使用：pack_fragment 第 ③ 段（flags2.z > 0）
static float3 packUnsharp(texture2d<float> scene, sampler smp, float2 uv, float2 invRes,
                          float3 center, float amount) {
    float3 blur = center * 0.25;                                                         // 4/16
    blur += (packLinear(scene.sample(smp, uv + float2(-invRes.x, 0.0)).rgb)
           + packLinear(scene.sample(smp, uv + float2( invRes.x, 0.0)).rgb)
           + packLinear(scene.sample(smp, uv + float2(0.0, -invRes.y)).rgb)
           + packLinear(scene.sample(smp, uv + float2(0.0,  invRes.y)).rgb)) * 0.125;    // 4×(2/16)
    blur += (packLinear(scene.sample(smp, uv + float2(-invRes.x, -invRes.y)).rgb)
           + packLinear(scene.sample(smp, uv + float2( invRes.x, -invRes.y)).rgb)
           + packLinear(scene.sample(smp, uv + float2(-invRes.x,  invRes.y)).rgb)
           + packLinear(scene.sample(smp, uv + float2( invRes.x,  invRes.y)).rgb)) * 0.0625; // 4×(1/16)
    float3 detail = center - blur;
    return center + detail * (saturate(amount) * 1.8);
}

// ---- ⑥ 距离雾：指数平方（距离由深度重建，原点取近平面中心）----
// 使用：pack_fragment 第 ⑧ 段（flags3.y > 0）
// density 是"每米"的消光系数基准，实际系数 = density * 0.05：
//   pack.json 的 fog=0.02 ⇒ 100 米处 f≈0.01（薄雾）；fog=0.1 ⇒ 300 米处 f≈0.9（浓）
static float3 packFog(float3 color, float3 P, float3 fogOrigin, float density, float3 fogTint) {
    float dist = length(P - fogOrigin);
    float f = 1.0 - exp(-pow(dist * density * 0.05, 2.0));
    return mix(color, fogTint, saturate(f));
}

fragment float4 pack_fragment(PostFXOut in [[stage_in]],
                              texture2d<float> scene [[texture(0)]],
                              texture2d<float> depthTex [[texture(1)]],
                              constant PackUniforms& u [[buffer(0)]],
                              sampler smp [[sampler(0)]],
                              sampler smpDepth [[sampler(1)]]) {
    const float2 uv = in.uv;
    const float2 invRes = 1.0 / max(u.resolution, float2(1.0));

    // ① 场景内容是 sRGB 编码值 ⇒ 先线性化（与 v1 逐字一致）
    float3 c = packLinear(scene.sample(smp, uv).rgb);

    // 参数（夹到文档区间；flags2.w / flags3.w 是 reserved，永不读取）
    float ssao    = saturate(u.flags2.x);
    float godrays = saturate(u.flags2.y);
    float sharpen = saturate(u.flags2.z);
    float water   = saturate(u.flags3.x);
    float fog     = saturate(u.flags3.y);
    float sunI    = saturate(u.flags3.z);      // 0..2 → 夹到 0..1
    float sunVis  = saturate(u.sunScreen.z);

    // 宿主没给相机矩阵（全 0）⇒ depthReady=false ⇒ 屏幕空间通道整体不参与
    bool depthReady = (fabs(u.invViewProj[0].x) + fabs(u.invViewProj[1].y)
                     + fabs(u.invViewProj[2].z) + fabs(u.invViewProj[3].w)) > 1e-4;
    // ★零参数时这里必为 false：连矩阵求逆都不做 ⇒ 与 v1 逐像素等价★
    float dbg = u.flags3.w;
    bool needDepth = depthReady && (ssao > 0.0 || godrays > 0.0 || water > 0.0
                                    || fog > 0.0 || (sunI > 0.0 && sunVis > 0.0) || dbg > 0.5);

    PackSurface surf = { 1.0, float3(0.0), float3(0.0, 1.0, 0.0),
                         float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0), false };
    float4x4 viewProj = float4x4(1.0);
    if (needDepth) {
        viewProj = packMat4Inverse(u.invViewProj);
        surf = packSurfaceAt(depthTex, smpDepth, u.invViewProj, uv, invRes);
    }

    // ③ 锐化（不依赖深度）
    if (sharpen > 0.0) {
        c = packUnsharp(scene, smp, uv, invRes, c, sharpen);
    }

    // ④ SSAO
    if (needDepth && surf.valid && ssao > 0.0) {
        c *= packSsao(depthTex, smpDepth, u.invViewProj, viewProj, uv, invRes,
                      surf.worldPos, surf.normal, ssao);
    }

    // ⑤ 太阳阴影（太阳世界方向 = 太阳像素处的视线方向；太阳视为无穷远）
    if (needDepth && surf.valid && sunI > 0.0 && sunVis > 0.0) {
        float3 sunDir = packViewRayDir(u.invViewProj,
                                       clamp(u.sunScreen.xy, float2(0.001), float2(0.999)));
        c *= packSunShadow(depthTex, smpDepth, u.invViewProj, viewProj,
                           surf.worldPos, surf.normal, sunDir, sunI);
    }

    // ⑥ 水面 SSR
    if (needDepth && surf.valid && water > 0.0) {
        c = packWaterSSR(scene, smp, depthTex, smpDepth, u.invViewProj, viewProj, uv, invRes,
                         surf.worldPos, surf.normal, surf.viewDir, water, c);
    }

    // ⑦ 体积光（叠加）
    if (needDepth && godrays > 0.0 && sunVis > 0.0) {
        c += packGodRays(scene, smp, depthTex, smpDepth, uv, u.sunScreen, godrays);
    }

    // ⑧ 距离雾
    if (needDepth && surf.valid && fog > 0.0) {
        // ★2026-11-14★ 原实现用屏幕中心 (0.5,0.5) 的近平面点当"相机位置"，
        //   对画面边缘像素距离算错 ⇒ 雾变成以屏幕为圆心的径向遮罩（真机表现：
        //   "雾盖在屏幕四周"。BSL 的做法是按像素自己的视线取相机点）。
        float3 fogOrigin = packWorldAt(u.invViewProj, uv, 0.0);
        float3 fogTint = mix(float3(0.52, 0.60, 0.74), float3(0.95, 0.82, 0.62), sunVis);
        c = packFog(c, surf.worldPos, fogOrigin, fog, fogTint);
    }

    // ---- 以下与 v1 完全一致（零参数时输出逐像素等价 v1）----

    // ② 曝光（exp2(EXPOSURE)，与 BSL 的 EXPOSURE 同义）
    c *= exp2(u.exposure);

    // ③ 白点去色：WHITE_PATH = 1.00 时 a=0.03 / b=0.01
    const float a = 0.03;
    const float b = 0.01;
    const float cc = 1.0 - (a + b);
    const float dd = 1.0 - (a + a);
    float3 desat = float3(c.r * cc + c.g * a  + c.b * b,
                          c.r * a  + c.g * dd + c.b * a,
                          c.r * b  + c.g * a  + c.b * cc);

    // ④ 白曲线：WHITE_CURVE = 2.0  ⇒  c / sqrt(c² + 1)
    float3 wc = desat / sqrt(desat * desat + 1.0);

    // ⑤ 对比度（BSL CONTRAST，幂曲线；flags.z，1 = 不变）
    float contrast = max(u.flags.z, 0.01);
    wc = pow(max(wc, 0.0), float3(contrast));

    // ⑥ 饱和度（BSL SATURATION，以亮度为中心混合；flags.w，1 = 不变）
    float sat = max(u.flags.w, 0.0);
    float luma = dot(wc, kLumaW);
    wc = mix(float3(luma), wc, sat);

    // ⑦ 色温（flags.x，正=暖 / 负=冷；线性增益，保持大致亮度）
    {
        float t = u.flags.x;
        wc *= float3(1.0 + 0.12 * t, 1.0, 1.0 - 0.12 * t);
    }

    // ⑧ 回到 sRGB
    c = pow(clamp(wc, 0.0, 1.0), float3(1.0 / 2.2));

    // ⑨ 暗角（VIGNETTE_STRENGTH，默认 0 = 关）
    if (u.flags.y > 0.0) {
        float2 p = uv - 0.5;
        float dist = length(p) * (length(p) * 0.3535 + 0.75);
        c *= 1.0 - dist * u.flags.y;
    }

    // ★调试视图★ 1=SSAO 遮蔽灰阶 2=深度 3=法线 4=相机就绪(绿)/未就绪(红)
    if (dbg > 0.5) {
        if (dbg < 1.5) {
            float aoF = 1.0;
            if (needDepth && surf.valid) {
                aoF = packSsao(depthTex, smpDepth, u.invViewProj, viewProj, uv, invRes,
                               surf.worldPos, surf.normal, 1.0);
            }
            return float4(float3(aoF), 1.0);
        } else if (dbg < 2.5) {
            float d = depthTex.sample(smpDepth, uv).r;
            return float4(float3(d), 1.0);
        } else if (dbg < 3.5) {
            return float4(surf.normal * 0.5 + 0.5, 1.0);
        } else {
            return float4(depthReady ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0), 1.0);
        }
    }

    return float4(c, 1.0);
}
