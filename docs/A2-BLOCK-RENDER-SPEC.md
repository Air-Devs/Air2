# A2-BLOCK-RENDER-SPEC · MC 26.2 方块渲染结构 + PBR 材质规范

> 一句话：**26.2 的地形已经没有「按方块挑 RenderType」这回事了。** 每个 quad 在**烘焙期**
> 按贴图 alpha 自动落到 3 个 `ChunkSectionLayer`（SOLID / CUTOUT / TRANSLUCENT）之一；
> 顶点格式只有一种 28B（`Position / Color / UV0 / UV2`），**AO 烤进 Color、光照烤进 UV2，
> 没有 normal 属性**，几何位置是 **section 局部坐标**（0..16），世界偏移由 uniform `ChunkPosition` 补。
>
> 这三条决定了我们自己 Metal 管线怎么写 PBR：能把「顶点色」当 AO/方向光已算好的漫反射，
> 材质（粗糙度/金属度）只能从 Java 侧按 (方块, 层, 精灵) 导出的表里取，别指望顶点里再有什么。

- 适用版本：MC 26.2（`client.jar`，class major 69 / Java 25）
- 证据对象：构建机 `192.168.3.172:~/agent_build/client-26.2.jar`（82127535 B，31709 项）
- 反编译工具：`~/bootjdk/jdk-25.0.4.1+1/Contents/Home/bin/javap`（JDK 25）+ CFR 0.152
  （`/tmp/cfr.jar`，临时下载，未装系统包）
- 本文所有结论都标了证据来源；标「**启发式**」的是我们自己的估计，不是游戏事实。

---

## 1. 地形 draw 的分层（a）

### 1.1 只有三层，且层名就是管线名

`net/minecraft/client/renderer/chunk/ChunkSectionLayer` 是 `enum`，`static {}` 里只 new 了 3 个：

| 枚举 | pipeline | bufferSize | translucent | 证据 |
|---|---|---|---|---|
| `SOLID` | `RenderPipelines.SOLID_TERRAIN` | 4194304 (4 MiB) | false | `ChunkSectionLayer.javap -c static{}` off 7 / 10 / 12 |
| `CUTOUT` | `RenderPipelines.CUTOUT_TERRAIN` | 4194304 | false | 同上 off 26 / 29 / 31 |
| `TRANSLUCENT` | `RenderPipelines.TRANSLUCENT_TERRAIN` | 786432 (768 KiB) | true | 同上 off 45 / 48 / 50 |

```text
  7: getstatic  RenderPipelines.SOLID_TERRAIN:Lcom/mojang/blaze3d/pipeline/RenderPipeline;
 10: ldc        int 4194304
 12: iconst_0
 13: invokespecial ChunkSectionLayer.<init>:(Ljava/lang/String;ILcom/mojang/blaze3d/pipeline/RenderPipeline;IZ)V
 26: getstatic  RenderPipelines.CUTOUT_TERRAIN
 45: getstatic  RenderPipelines.TRANSLUCENT_TERRAIN
 48: ldc        int 786432
 50: iconst_1                       ← translucent
```

> **没有 `EMISSIVE` 层，也没有 `SOLID/CUTOUT_TRANSLUCENT` 之外的变体。** 自发光不是层（见 §1.4）。
> 老版本 `RenderTypes.solid()/cutout()/translucent()` 这套已不存在：`javap RenderTypes` 里
> 方块相关的只剩 `solidMovingBlock()/cutoutMovingBlock()/translucentMovingBlock()`（方块破坏/活塞动画用）。

### 1.2 三层分成两个 group，渲染到两个 target

`ChunkSectionLayerGroup`（`enum`，2 个值）`static {}`：

| group | 含层 | 输出 target | 证据 |
|---|---|---|---|
| `OPAQUE` | `{SOLID, CUTOUT}` | `GameRenderer.mainRenderTarget()` | `ChunkSectionLayerGroup.javap -c`：静态块 off 8 `iconst_2` + 塞 SOLID/CUTOUT；`outputTarget()` 的 `lookupswitch 1 → 28` 走 `LevelRenderer.translucentTarget()`，`default → 38` 走 `mainRenderTarget()` |
| `TRANSLUCENT` | `{TRANSLUCENT}` | `LevelRenderer.translucentTarget()` | 同上 |

也就是说 **半透明地形不再直接画进主 target**：先画到独立 target，再合成。我们的 Metal 管线要么
复刻这个 target 拆分（利于做折射/水下雾），要么在单 target 上按层排序画——但**排序语义要对齐**：

```java
// ChunkSectionsToRender.renderGroup(ChunkSectionLayerGroup, GpuSampler)
if (layer == ChunkSectionLayer.TRANSLUCENT) { draws = draws.reversed(); }
renderPass.drawMultipleIndexed(draws, defaultIndexBuffer, defaultIndexType,
        List.of("ChunkSection"), this.chunkSectionInfos);
```
（`net/minecraft/client/renderer/chunk/ChunkSectionsToRender`，CFR 反编译原文）

### 1.3 一条地形管线的全部 GPU 状态（都在 `RenderPipelines` 里）

`TERRAIN_SNIPPET` 由 `GENERIC_BLOCKS_SNIPPET` 叠出来（`RenderPipelines.javap -c` off 111–173）：

| 项 | 值 | 证据（字节码偏移） |
|---|---|---|
| 顶点格式 | `DefaultVertexFormat.BLOCK` | off 111 `withVertexBinding(0, DefaultVertexFormat.BLOCK)` |
| 图元 | `PrimitiveTopology.QUADS` | off 117 |
| 深度 | `DepthStencilState.DEFAULT` | off 123 |
| 着色器 | `core/terrain`（vs+fs 同名） | off 160 / 165 |
| 绑定组 | `BindGroupLayouts.PROJECTION` + `CHUNK_SECTION` | off 148 / 154 |
| Sampler | `SAMPLER0_SAMPLER2`（block 图集 + lightmap） | off 104 |

三个地形管线只在三处不同（`RenderPipelines.javap -c`）：

| pipeline | 差异 |
|---|---|
| `pipeline/solid_terrain` | 无定义、无 blend（off 1173–1198） |
| `pipeline/cutout_terrain` | `withShaderDefine("ALPHA_CUTOUT", 0.5f)`（off 1291–1294） |
| `pipeline/translucent_terrain` | `withColorTargetState(new ColorTargetState(BlendFunction.TRANSLUCENT))` + `ALPHA_CUTOUT=0.1f`（off 1328–1347） |

**片元着色器自己做采样**（`assets/minecraft/shaders/core/terrain.fsh`，原文）：

```glsl
uniform sampler2D Sampler0;
void main() {
    vec4 color = (UseRgss == 1 ? sampleRGSS(Sampler0, texCoord0, 1.0f / TextureSize)
                               : sampleNearest(Sampler0, texCoord0, 1.0f / TextureSize)) * vertexColor;
    color = mix(FogColor * vec4(1,1,1,color.a), color, ChunkVisibility);
    #ifdef ALPHA_CUTOUT
    if (color.a < ALPHA_CUTOUT) { discard; }
    #endif
    ...
}
```
⇒ `ChunkSection.TextureSize` = **图集像素尺寸**（用来算 `pixelSize`，做手工最近邻/RGSS 采样），
`ChunkVisibility` = chunk 淡入淡出因子。**我们的 Metal 管线不能只把 sampler 设成 linear+mip 了事**：
原版靠 shader 里的 `sampleNearest`/`sampleRGSS`（每个 texel 对齐、RGSS 4 抽样）来保持像素质感，
Metal 侧要么复刻这段，要么接受观感差异并记录。

**QUADS 的索引展开**：`RenderSystem.sharedSequentialQuad = new AutoStorageIndexBuffer(4, 6, gen)`
（`RenderSystem.javap -c static{}` off 43 `iconst_4` / 44 `bipush 6`），生成器字节码是
`i, i+1, i+2, i, i+2, i+3`（同一 `static{}` 前一个方法体 off 19–45）。Metal 侧直接照抄这个 6 索引模式。

### 1.4 层在哪里被决定（**烘焙期**，不是渲染期）

调用链，全部可查：

```text
UnbakedCuboidGeometry.bake(...)                       // 每个 element 的每个 face
  └─ FaceBakery.bakeQuad(baker, from, to, face, material, facing, state, rotation,
                         element.shade(), element.lightEmission())
       ├─ FaceBakery.computeMaterialTransparency(material, uvs)
       │    └─ material.sprite().contents().computeTransparency(minU/16, minV/16, maxU/16, maxV/16)
       │         // 逐像素统计该 face UV 区域的 alpha
       └─ BakedQuad.MaterialInfo.of(material, transparency, face.tintIndex(), shade, lightEmission)
            └─ ChunkSectionLayer.byTransparency(transparency)
                 // hasTranslucent → TRANSLUCENT; else hasTransparent → CUTOUT; else SOLID
```

`BakedQuad$MaterialInfo` 是个 record，**就是「这个 quad 的材质身份」**：

```java
public record BakedQuad.MaterialInfo(
    TextureAtlasSprite sprite, ChunkSectionLayer layer, RenderType itemRenderType,
    int tintIndex, boolean shade, int lightEmission) {
    public static MaterialInfo of(Material.Baked material, Transparency transparency,
                                  int tintIndex, boolean shade, int lightEmission) {
        ChunkSectionLayer layer = ChunkSectionLayer.byTransparency(transparency);
        ...
    }
    public @MaterialFlags int flags() {   // bit0 = layer.translucent(), bit1 = sprite.contents().isAnimated()
```

而 `SectionCompiler.compile` 把它直接当层用（**一个 quad 一个层，同一个方块的不同 quad 可以在不同层**）：

```java
EnumMap<ChunkSectionLayer, BufferBuilder> startedLayers = new EnumMap<>(ChunkSectionLayer.class);
BlockQuadOutput quadOutput = (x, y, z, quad, instance) -> {
    BufferBuilder builder = this.getOrBeginLayer(startedLayers, builders, quad.materialInfo().layer());
    builder.putBlockBakedQuad(x, y, z, quad, instance);
};
```

**关键事实：老版本的模型 JSON `render_type` 字段已经删了。** 实测 `client.jar` 里 `assets/minecraft/models/block/*.json`
中含 `render_type` 的文件数 = **0**；层完全由贴图 alpha 自动推导。这意味着：
**我们不可能从 JSON 里读「这方块是 cutout 还是 translucent」，只能从 MaterialInfo 读（或用同样的 alpha 统计自己算）。**

### 1.5 自发光（emissive）不是层，是两条独立机制

| 机制 | 触发 | 效果 | 证据 |
|---|---|---|---|
| 方块级全亮 | `BlockState.emissiveRendering() == true` | `LightCoordsUtil.getLightCoords` 直接返回 `0xF000F0`（block=15, sky=15） | `LightCoordsUtil.java`：`if (state.emissiveRendering()) return LightCoordsUtil.FULL_BRIGHT;` |
| 元素级发光 | 模型 element 的 `"light_emission": 0..15` | 写顶点时 `max(light, emission)`，保留层的原有 alpha 语义 | `CuboidModelElement` 常量 `FIELD_LIGHT_EMISSION="light_emission"`、`DEFAULT_LIGHT_EMISSION=0`、校验 `0..15`；`QuadInstance.getLightCoordsWithEmission` → `LightCoordsUtil.lightCoordsWithEmission` |

Vanilla 里用 `light_emission` 的模型只有 2 个：
`assets/minecraft/models/block/cross_emissive.json`、`flower_pot_cross_emissive.json`
（`grep -rl light_emission assets/minecraft/models/block/ | wc -l` = 2）。
所以**绝大多数「会亮」的方块（glowstone/torch/lava）在 Java 里并不自发光**——它们只是
block light 值高，贴图本身照常被 lightmap 点亮。这点 PBR 侧要特别注意：**别把「有光」当「发光」**。

### 1.6 流体走另一条路

`SectionCompiler.compile` 里流体的写法与方块并列，不经过 `ModelBlockRenderer`：

```java
if (!(fluidState = blockState.getFluidState()).isEmpty()) {
    fluidRenderer.tesselate(region, blockPos, fluidOutput, blockState, fluidState);
}
...
FluidRenderer.Output fluidOutput = layer -> this.getOrBeginLayer(startedLayers, builders, layer);
```
即 `FluidRenderer` 自己决定层（水=TRANSLUCENT），仍写进同一套 layer buffer / 同一套顶点格式。

---

## 2. 顶点数据：哪些字段是光、天光、AO（b）

### 2.1 地形顶点格式 = `DefaultVertexFormat.BLOCK` = **28 字节**

`DefaultVertexFormat.javap -c static{}`（off 42–81）原文：

```text
 42: iconst_0
 43: invokestatic  VertexFormat.builder:(I)Lcom/mojang/blaze3d/vertex/VertexFormat$Builder;
 46: ldc           String Position    51: addAttribute(Position, POSITION_FORMAT)
 54: ldc           String Color       59: addAttribute(Color,    COLOR_FORMAT)
 62: ldc           String UV0         67: addAttribute(UV0,      UV0_FORMAT)
 70: ldc           String UV2         75: addAttribute(UV2,      UV2_FORMAT)
 78: build()                         81: putstatic BLOCK
```
其中格式常量：`POSITION_FORMAT=RGB32_FLOAT`(12B)、`COLOR_FORMAT=RGBA8_UNORM`(4B)、
`UV0_FORMAT=RG32_FLOAT`(8B)、`UV2_FORMAT=RG16_SINT`(4B)（同方法 off 0–27）。

| attr | 语义 | GpuFormat | 字节 | 偏移 | 真机 dump（stride 28） | 含义 |
|---|---|---|---|---|---|---|
| 0 | `Position` | `RGB32_FLOAT` | 12 | 0 | `float3` | **section 局部坐标**（0..16，`SectionPos.sectionRelative`） |
| 1 | `Color` | `RGBA8_UNORM` | 4 | 12 | `uchar4Normalized` | RGB = **AO × 方向光 × tint**，A=255 |
| 2 | `UV0` | `RG32_FLOAT` | 8 | 16 | `float2` | **图集归一化 UV**（不是 1/16 网格，见 §3） |
| 3 | `UV2` | `RG16_SINT` | 4 | 24 | `short2` | **(blockLight*16, skyLight*16)**，0..240 |

内存字节序：`putRgba(ptr, argb)` 先 `ARGB.toABGR(argb)` 再 `memPutInt`（小端）⇒ 内存里就是
**R,G,B,A**，与 `RGBA8_UNORM` 一致（`BufferBuilder.putRgba`；`setColor(r,g,b,a)` 也按 +0..+3 依次写 r,g,b,a）。
⇒ Metal 直接 `MTLVertexFormatUChar4Normalized`，**不需要 BGRA 交换**。

### 2.2 36 字节那份是 ENTITY 格式（解释真机 dump 的第二组属性）

`DefaultVertexFormat.ENTITY`（同一 `static{}` off 84–139）：
`Position, Color, UV0, UV1, UV2, Normal` = 12+4+8+4+4+4 = **36**，
格式 `Normal = RGBA8_SNORM`。

`BufferBuilder.addVertex(...)` 的快路径字节偏移给出了铁证：

```text
= 28 字节分支（blockFormat）：
     putVec3f(ptr,        x,y,z)      // 0
     putRgba (ptr + 12,   color)      // 12
     memPutFloat(ptr+16, u) / (ptr+20, v)   // UV0
     putPackedUv(ptr + 24, lightCoords)     // UV2
= 36 字节分支（entityFormat）：
     putVec3f(ptr,        x,y,z)      // 0
     putRgba (ptr + 12,   color)      // 12
     float u @16 / v @20              // UV0
     putPackedUv(ptr + 24, overlayCoords)   // UV1
     putPackedUv(ptr + 28, lightCoords)     // UV2
     putNormals(ptr + 32, nx,ny,nz)         // Normal
```

⇒ 真机 dump 里 `attr3 short2 / attr4 short2 / attr5 char4Normalized` 的 36 字节那份是
**UV1(overlay) / UV2(light) / Normal**，是实体/物品/方块实体路径，**不是地形**。
地形只有 4 个属性、28 字节，`Normal` 根本不存在（面朝向只能从 `quad.direction()` 或三角形绕序推）。

### 2.3 每 quad 的写入顺序（Java 侧唯一权威）

`com/mojang/blaze3d/vertex/VertexConsumer.putBlockBakedQuad`（interface default，CFR 原文）：

```java
default void putBlockBakedQuad(float x, float y, float z, BakedQuad quad, QuadInstance instance) {
    Vector3fc normal = quad.direction().getUnitVec3f();          // 仅 entity 格式会用
    int lightEmission = quad.materialInfo().lightEmission();
    for (int vertex = 0; vertex < 4; ++vertex) {
        Vector3fc pos = quad.position(vertex);
        long packedUv = quad.packedUV(vertex);
        int vertexColor = instance.getColor(vertex);
        int light = instance.getLightCoordsWithEmission(vertex, lightEmission);
        float u = UVPair.unpackU(packedUv), v = UVPair.unpackV(packedUv);
        this.addVertex(pos.x()+x, pos.y()+y, pos.z()+z, vertexColor, u, v,
                       instance.overlayCoords(), light, normal.x(), normal.y(), normal.z());
    }
}
```

顶点顺序 = `BakedQuad.position0..3` 的顺序（模型 JSON 的顶点序，`FaceBakery` 烘焙时决定翻转）。
层的 buffer 是**每层一条**（`SectionCompiler.getOrBeginLayer` 里 `new BufferBuilder(buffer, QUADS, layer.vertexFormat())`）。

### 2.4 AO 藏在 Color 里的算法（决定我们能不能「拆掉」它）

`BlockModelLighter.prepareQuadAmbientOcclusion`（CFR 原文，节选）：

```java
// 4 个角的 shade = 相邻 4 个方块的 state.getShadeBrightness() 平均
float lightLevel1 = (shade3 + shade0 + shadeCorner03 + shadeCenter) * 0.25f;
outputInstance.setColor(remap.vert0, ARGB.gray(lightLevel1));   // 灰阶写进顶点色
...
outputInstance.scaleColor(quad.materialInfo().shade() ? cardinalLighting.byFace(direction)
                                                     : cardinalLighting.up());
```

- 非立方体/权重路径用 `faceShape[]` 加权（`doNonCubicWeight`, 8 个 `SizeInfo` 权重），结果仍写进 Color。
- **方向亮度常量**（`CardinalLighting.DEFAULT`）：`down=0.5, up=1.0, north=0.8, south=0.8, west=0.6, east=0.6`；
  NETHER = `0.9,0.9,0.8,0.8,0.6,0.6`。`BlockModelLighter$AdjacencyInfo` 里**仍保留**同名常量（`DOWN 0.5 / UP 1.0 / N-S 0.8 / W-E 0.6`）但实际参与运算的是 `level.cardinalLighting()`，即方向亮度现在是**世界/维度可配置**的 record，不再硬编码。
- `shade=false` 的元素（模型 `"shade": false`，默认 true）不吃方向亮度，只吃 `up()`。
- flat 路径（无 AO）：`prepareQuadFlat` → `setColor(ARGB.gray(cardinalLighting.byFace(dir)))`。
- `ARGB.gray(f)` = `channel = as8BitChannel(f)`（clamp 0..1 → 0..255），r=g=b=channel，a=255。

**结论给渲染侧**：顶点色 = 「AO × 方向光 × tint」，是一个 [0,1] 的**乘性暗化系数**，不含材质信息。
PBR 想不二次压暗，就得：`albedo_eff = tex.rgb * vertexColor.rgb`，然后**不要再乘自己的 AO/阴影**（或按 `aoStrength` 衰减）。

### 2.5 光（block/sky）藏在 UV2 里的位布局

打包函数（`net/minecraft/util/LightCoordsUtil`）：

```java
public static final int FULL_BRIGHT = 0xF000F0;   // = 0x00F000F0：low short 240, high short 240
public static int pack(int block, int sky)       { return block << 4  | sky << 20; }
public static int smoothPack(int block, int sky) { return block & 0xFF | (sky & 0xFF) << 16; }
public static int block(int packed) { return packed >> 4  & 0xF; }
public static int sky(int packed)   { return packed >> 20 & 0xF; }
public static int smoothBlend(int n1, int n2, int n3, int center) {
    ... return (n1 + n2 + n3 + center) >> 2 & 0xFF00FF;   // 4 角平滑
}
```

两种打包在数值上**位兼容**：`block<<4` 的低字节正好是 `level*16`，`sky<<4<<16` 的高字节同理。
写进顶点时 `BufferBuilder.putPackedUv` 把 int 拆成两个 short（小端）：

| UV2 分量 | 值域 | 归一化 | 语义 |
|---|---|---|---|
| `UV2.x`（low short） | 0..240 = `blockLevel*16` | `/16` ⇒ 0..15 级；`/256` ⇒ lightmap u | **方块光** |
| `UV2.y`（high short） | 0..240 = `skyLevel*16` | 同上 | **天光** |

Shader 侧解码（`assets/minecraft/shaders/include/sample_lightmap.glsl`，原文）：

```glsl
vec4 sample_lightmap(sampler2D lightMap, ivec2 uv) {
    return texture(lightMap, clamp((uv / 256.0) + 0.5 / 16.0, vec2(0.5 / 16.0), vec2(15.5 / 16.0)));
}
```
⇒ lightmap 是 **16×16**，`u = blockLevel/15`、`v = skyLevel/15`（`lightmap.fsh`：
`float block_level = floor(texCoord.x * 16) / 15;`），**不可当 0..1 直接乘**。

`lightmap.fsh` 里亮度曲线（PBR 侧若要复刻原版观感可照抄）：
`get_brightness(level) = level / (4 - 3*level)`，再由 `SkyFactor / BlockFactor / AmbientColor / BrightnessFactor / DarknessScale` 组合。

### 2.6 位置是 section 局部坐标（最容易被忽略的一条）

`SectionCompiler.compile` 调用时传的是 `SectionPos.sectionRelative(blockPos.getX/Y/Z)`；
shader 里补世界偏移（`assets/minecraft/shaders/core/terrain.vsh`，原文）：

```glsl
vec3 pos = Position + (ChunkPosition - CameraBlockPos) + CameraOffset;
gl_Position = ProjMat * ModelViewMat * vec4(pos, 1.0);
```
`ChunkSection` UBO 布局（`include/chunksection.glsl`）：
`mat4 ModelViewMat; float ChunkVisibility; ivec2 TextureSize; ivec3 ChunkPosition;`

⇒ 我们的 Metal 侧两种做法都行：**保留 section 局部 + 每 draw 传 chunk origin uniform**（和原版一致，便于
section 级重传/裁剪），或**烘焙时加世界偏移**（省 uniform，但重排/移动 section 要重写整段顶点）。

---

## 3. 图集与 UV 映射（c）

| 项 | 值 | 证据 |
|---|---|---|
| 方块图集位置 | `minecraft:textures/atlas/blocks.png` | `TextureAtlas.LOCATION_BLOCKS = Identifier.withDefaultNamespace("textures/atlas/blocks.png")` |
| 绑定点 | `Sampler0`（图集）、`Sampler2`（lightmap） | `RenderPipelines` 的 `SAMPLER0_SAMPLER2`；`core/terrain.fsh` 用 `Sampler0` / `Sampler2` |
| 图集尺寸 | `Stitcher(maxTextureSize, maxTextureSize, mipLevel, anisotropyBit)`，`maxTextureSize = this.maxSupportedTextureSize`（GPU 上限） | `SpriteLoader.java:63/83` |
| 精灵 UV | `u0=(x+padding)/atlasW`、`u1=(x+padding+w)/atlasW`（v 同理） | `TextureAtlasSprite` 构造器 50–53 行 |
| padding | `1 << mipLevel << clamp(anisotropyBit-1, 0, 4)`（mip 4、无各向异性 ⇒ 16 px） | `Stitcher.java:35` |
| quad UV 存储 | `packedUV = float(u) << 32 \| float(v)`（两个 float32） | `UVPair.pack/unpackU/unpackV` |
| vanilla 贴图分辨率 | 实测 `assets/minecraft/textures/block/stone.png` = **16×16**（`sips`） | 与 Wiki「默认 16×16」一致 |

### 3.1 「每图块 1/16」是错的（本项必须纠正）

UV 是**图集归一化坐标**，一块 16×16 的贴图在 4096×4096 图集里跨度是 `16/4096 = 1/256`，
不是 1/16。1/16 只在「16×16 个图块铺满一张 256×256 图集」这种自建网格里成立。
证据链：`u1 - u0 = contents.width()/atlasWidth`，`contents.width()` 是贴图本身像素宽。

对我们有用的推论：
- **不要**自己做 `uv >> 4` 或 `uv * 16` 的换算；`UV0` 已经是可直接采样的图集坐标。
- 同一图集里 `padding` 是**精灵外围留边**（mip/各向异性用），UV 已扣掉；做 mip 时必须保持同样的 padding 策略，否则会采到邻居。
- 动画贴图：`MaterialInfo.flags()` bit1 = `sprite.contents().isAnimated()`。原版靠 **sprite UBO**
  （`TextureAtlasSprite.uploadSpriteUbo`：`ortho2D` + `translate(x,y)` + `scale(w+2p, h+2p)` + `padding/w,h` + `level`）
  在 shader 里按 mip 换算 UV；我们若不实现 UBO，就要在动画帧切换时重建/平移 UV（或只处理静态精灵）。

### 3.2 `itemRenderType` 与地形无关但别混淆

`MaterialInfo` 同时带一个 `RenderType itemRenderType`（`Sheets.cutoutBlockItemSheet()/translucentBlockItemSheet()`），
那是**物品栏/手持**的提交路径。地形路径只用 `layer`，`itemRenderType` 只在
`BlockModelRenderState.submitModel(RenderType, PoseStack, SubmitNodeCollector, III)` 这类
"feature/submit" 路径里被消费。**不要把 itemRenderType 当成地形层。**

---

## 4. Java 侧 hook 点与导出字段（d）

前提：A2 的 agent 已经能改 26.2 字节（ASM ≥ 9.11，见 `docs/A2-SHADER-BRIDGE-26.2.md`）。
下面所有描述符都是 `javap -s` 实测，可直接写进 `A2IosCompatAgent` 的规则表。

### 4.1 hook 清单（按优先级）

| # | 类 | 方法 + 描述符 | 注入点 | 拿到什么 | 代价 |
|---|---|---|---|---|---|
| **H1** | `net/minecraft/client/renderer/block/ModelBlockRenderer` | `tesselateBlock` `(Lnet/minecraft/client/renderer/block/BlockQuadOutput;FFFLnet/minecraft/client/renderer/block/BlockAndTintGetter;Lnet/minecraft/core/BlockPos;Lnet/minecraft/world/level/block/state/BlockState;Lnet/minecraft/client/renderer/block/dispatch/BlockStateModel;J)V` | 方法入口 `push(state, pos, level)`；所有 RETURN 前 `pop`（thread-local 栈，编译线程复用） | **当前正在烘焙哪个方块**（state + pos + level），覆盖随后所有 quad | 每方块 1 次，可忽略 |
| **H2** | `net/minecraft/client/renderer/chunk/SectionCompiler` | `getOrBeginLayer` `(Ljava/util/Map;Lnet/minecraft/client/renderer/SectionBufferBuilderPack;Lnet/minecraft/client/renderer/chunk/ChunkSectionLayer;)Lcom/mojang/blaze3d/vertex/BufferBuilder;` | 方法入口 | **这条 quad 落到哪层**（第 3 参）；配合 H1 的 thread-local ⇒ 每 quad 的 (方块, 层) | 每 quad 1 次（比每顶点便宜两个数量级） |
| **H3** | `net/minecraft/client/renderer/chunk/SectionRenderDispatcher` | 字段 `sectionCompiler` → `SectionCompiler` 字段 `blockModelSet` | 一次性读字段（`LevelRenderer.sectionRenderDispatcher()` 是 public） | 遍历全部 `BlockState` 烘一张**材质表**（不需每帧跑） | 一次性，几百 ms 级 |
| **H4** | `net/minecraft/client/color/block/BlockColors` | `getTintSources(Lnet/minecraft/world/level/block/state/BlockState;)Ljava/util/List;` | 直接调（`Minecraft.getBlockColors()` 是 public） | 每个 `tintIndex` 的 `BlockTintSource`；`colorInWorld(state, level, pos)` 得 ARGB | 每方块 1 次，可缓存 |
| **H5** | `net/minecraft/client/renderer/chunk/ChunkSectionsToRender` | `renderGroup(Lnet/minecraft/client/renderer/chunk/ChunkSectionLayerGroup;Lcom/mojang/blaze3d/GpuSampler;)V` | 方法入口 | 本帧这批 draw 的**层分组 + 每段 draw 的 `ChunkPosition`**（`chunkSectionInfos`） | 每 group 1 次 |
| **H6** | `net/minecraft/client/resources/model/geometry/BakedQuad$MaterialInfo` | record accessor：`sprite()` `layer()` `tintIndex()` `shade()` `lightEmission()` | 只在 H2/H3 里当字段读 | 每 quad 的材质身份（不需要额外 hook） | 0 |

**不要钩的东西**（踩坑提示）：
- `SectionCompiler` 里那两个 `BlockQuadOutput` lambda 是**合成方法**（`lambda$compile$0/$1`），名字随编译器/版本变，H1+H2 组合已经等价且稳定。
- `VertexConsumer.putBlockBakedQuad` 是 **interface default**，ASM 改接口默认方法的调用点不可靠，且它是每 quad 调用（比 H2 贵）；要拿 quad 级信息用 H2。
- 别钩 `BufferBuilder.addVertex`：每顶点一次，地形一秒几百万次。

**H3 的取字段路径**（都是 private，需要 ASM `GETFIELD` 或反射）：
`Minecraft.getInstance().levelRenderer`（public）`→ LevelRenderer.sectionRenderDispatcher()`（public）
`→ SectionRenderDispatcher.sectionCompiler`（**private volatile**）`→ SectionCompiler.blockModelSet`（**private final**，类型 `BlockStateModelSet`）`→ BlockStateModelSet.get(BlockState)`（public）。
在渲染线程外拿到它以后，遍历 `BuiltInRegistries.BLOCK` 的每个 `defaultBlockState()`，
`model.collectParts(random, list)` → `part.getQuads(dir)` / `getQuads(null)` → `quad.materialInfo()`，
就能一次性把材质表全导出（不需要每帧 hook）。

### 4.2 导出字段清单（含「谁用」——石山自检的正面回答）

| 字段 | 类型/取值 | 来源（类#方法/字段） | 谁用 |
|---|---|---|---|
| `stateId` | `int`，`Block.BLOCK_STATE_REGISTRY` 全局状态 id | `Block.getId(BlockState)`（static，`BLOCK_STATE_REGISTRY.getId`） | 材质表**主键**；H1 每方块查询材质、Metal 侧每 draw 选 pipeline |
| `blockId` | `Identifier` | `BuiltInRegistries.BLOCK.getKey(state.getBlock())` | 材质表**按方块聚合**（同方块多 state 共享一组 PBR 参数） |
| `layer` | `0=SOLID,1=CUTOUT,2=TRANSLUCENT` | `quad.materialInfo().layer().ordinal()`（H2 第 3 参） | 选 pipeline / 决定 target / 决定排序方向（TRANSLUCENT 反向） |
| `spriteName` | `Identifier`（如 `minecraft:block/stone`） | `materialInfo.sprite().contents().name()` | 材质贴图命名（`_mer/_normal`）映射；同方块不同面不同图要分开 |
| `spriteRect` | `u0,v0,u1,v1`（float，图集空间） | `TextureAtlasSprite.getU0/getV0/getU1/getV1` | 校验 UV 归属；做贴图重打包/自有图集时定位 |
| `tintIndex` | `int`，`-1` = 无 | `materialInfo.tintIndex()` | 决定是否乘 `tint`；草地/树叶/水/红石等着色 |
| `tint` | ARGB `int`（可能随 biome/pos 变） | `BlockTintSource.colorInWorld(state, level, pos)` | shader 里 `albedo *= tint`（等价于原版烤进顶点色的那部分） |
| `shade` | `boolean` | `materialInfo.shade()` | 是否吃方向光；`false`（火把/花草/十字模型）时不要给它们算法线光照 |
| `lightEmission` | `0..15` | `materialInfo.lightEmission()` | PBR 自发光强度（乘 MERS 的 G 通道） |
| `emissiveRendering` | `boolean` | `BlockState.emissiveRendering()` | 该方块整体全亮（等价 `0xF000F0`），PBR 里强制 `emissive=1` |
| `blockLightEmission` | `0..15` | `BlockState.getLightEmission()` | 作为**光源**强度喂给我们的动态光（不是自发光贴图） |
| `aoBaked` | `boolean` = `cfgAO && state.getLightEmission()==0 && parts.getFirst().useAmbientOcclusion()` | `ModelBlockRenderer.tesselateBlock` 的分支条件 | 告诉 shader「顶点色里已含 AO」，避免二次压暗 |
| `isAnimated` | `boolean` | `materialInfo.flags() & 2` | 决定 UV 要不要每帧按帧表平移 |
| 顶点级 `color` | RGBA8（AO×方向光×tint） | 顶点 attr1（已在缓冲里） | shader 直接乘 |
| 顶点级 `uv2` | `short2` = `(block*16, sky*16)` | 顶点 attr3（已在缓冲里） | 采样 lightmap（/256 + 0.5/16） |

> 「谁用」一栏就是石山自检：**没有一条是"先导出着看看"**——每条都能指到一个消费者。
> 反过来，**不导出**的东西也写明理由：`itemRenderType`（地形不用）、`Normal`（地形格式里没有）、
> `Transparency`（只是 `layer` 的中间量，导出即冗余）。

---

## 5. 材质参数表（e）

### 5.1 先说清事实边界：Java 26.2 **没有** PBR

| 检查 | 结果 | 命令 |
|---|---|---|
| `client.jar` 内 `*_mer.png/_mers.png/_normal.png` | **0** 个 | `unzip -l client-26.2.jar \| grep -icE "_mer\.png\|_mers\.png\|_normal\.png"` |
| `client.jar` 内 `texture_set` JSON | **0** 个 | `unzip -l ... \| grep -ic texture_set` |
| 模型 JSON `render_type` | **0** 个 | `grep -rl render_type assets/minecraft/models/block/ \| wc -l` |
| Wiki | Vibrant Visuals（PBR + 延迟光照 + MERS）**Bedrock 独有**，「计划加入 Java 但尚未出现在任何开发版」 | https://minecraft.wiki/w/Vibrant_Visuals （页首 `This feature is exclusive to Bedrock Edition` + `planned for Java Edition ... It has not appeared in any development versions yet`） |

⇒ 材质参数**没有原版真值**，只有两条可依据的东西：
1. **Bedrock Vibrant Visuals 的通道约定**（事实，可引用）——我们照抄，未来 Java 上了也不用改；
2. **方块分类**（Wiki 事实：铜=金属、石英/砖=光滑、木头=粗糙、树叶=次表面散射、水=全反射），
   以及我们自己给的粗糙度/金属度数值（**启发式**，必须标注）。

### 5.2 通道约定（照抄 MERS，Wiki 事实）

| 通道 | 含义 | 约定 | 依据 |
|---|---|---|---|
| R | metalness | 黑=非金属，纯红=全金属，中间按亮度线性 | Wiki: "**Metalness** is a texture map on the red channel ... between black (non-metallic) and red (completely metalic)" |
| G | emissive | 黑=不发光，纯白=最亮 | Wiki: "The green channel **emissive** map ... Pure white pixels are emissive at its brightest" |
| B | roughness | 黑=光滑（镜面），蓝=粗糙 | Wiki: "**Roughness** is a blue channel ... Black pixels are smooth ... blue pixels allow only distorted light reflection" |
| A | subsurface (SSS) | 不透明像素允许更强的次表面散射；与 metalness 互斥（取较大者，相等时 SSS 胜） | Wiki: "alpha channel ... cannot be used in conjunction with the metalness map; if both are provided only the highest value is applied" |
| normal | RGB 法线 | `(128,128,255)` = 完全平坦 | Wiki: "with (128, 128, 255) being completely flat" |
| **默认值** | 无贴图时 | metalness 0%、emissive 0%、roughness **100%**、SSS 0% | Wiki: "Custom textures ... default to 0% metalness, 0% emissiveness, 100% roughness, and 0% subsurface scattering" |

贴图命名（Wiki）：`block/<id>_mers` / `_mer` / `_height` / `_normal`，与 `_mers` 同目录。
⇒ 我们的实现：`assets/…/textures/block/stone.png` 存在时找 `stone_mer.png`；找不到就用 §5.3 的**分类默认值**兜底。

### 5.3 分类默认值（Metal/粗糙度/F0）—— **启发式**

前提：`F0 = mix(0.04, albedo_linear, metalness)`；`specularIntensity` 只是给美术旋钮用的额外乘子（1.0 = 物理正确）。

| 类别 | 代表方块 | metalness | roughness | specular 强度 | 依据 |
|---|---|---|---|---|---|
| 石 / 土 / 沙 | stone, dirt, sand, deepslate, gravel | 0.0 | 0.85 – 0.95 | 1.0 | Wiki 只说「非金属、漫反射为主」；数值**启发式** |
| 木 / 原木 / 木板 | oak_log, planks, crafting_table | 0.0 | 0.75 – 0.85 | 1.0 | Wiki（VV）："rough surfaces like **wood** reflect nothing" ⇒ 高粗糙；数值**启发式** |
| 金属块 | iron_block, gold_block, copper_block | 0.9 – 1.0 | 0.25 – 0.40 | 1.0 | Wiki（VV）："Metallic surfaces like **copper** fully reflect sunlight and emissive light"；数值**启发式** |
| 光滑石 / 砖 / 石英 | smooth_quartz_block, bricks, polished_andesite | 0.0 | 0.20 – 0.35 | 1.0 | Wiki（VV）："smooth surfaces like **smooth quartz** and **bricks** reflect only sunlight" ⇒ 低粗糙 + 非金属；数值**启发式** |
| 玻璃 | glass, glass_pane | 0.0 | 0.05 – 0.15 | 1.2 | Wiki：透明方块不挡天光；玻璃本身无 metalness 描述 ⇒ 光滑电介质；数值**启发式** |
| 水 | water / 含水方块 | 0.0 | 0.02 – 0.08 | 1.0 | Wiki（VV）："**Water** surfaces are fully reflective"；数值**启发式** |
| 植被 / 树叶 | leaves, grass_block(top), vines | 0.0 | 0.80 – 0.95 | 0.6 | Wiki（VV）：树叶用 **SSS**，且 SSS 与 metalness 互斥 ⇒ metalness 必为 0；数值**启发式** |
| 发光方块 | glowstone, sea_lantern, shroomlight, lava | 0.0 | 0.70 – 0.90 | 1.0 | ⚠️ **事实纠偏**：这些在 Java 里 `light_emission` 模型字段=0，只有 block light 高；要不要给 emissive 由我们的 MERS 决定（**启发式**：emissive = blockLightEmission/15） |
| 真正元素级发光 | `cross_emissive` / `flower_pot_cross_emissive` 用到的方块 | 0.0 | 0.85 | 0.8 | 事实：`lightEmission` 字段 0..15 来自模型 JSON |
| 火把 / 灯笼（十字模型） | torch, lantern | 0.0 | 0.9 | 0.5 | `shade=false`（不吃方向光）+ 小面积光源；数值**启发式** |

**「Wiki 事实」与「启发式」的分界**：定性的（谁是金属/光滑/粗糙/次表面、通道含义、默认值、
flat normal 值）都是 Wiki 事实且给了链接；**所有数字区间都是我们的启发式**，需要真机截图调。

### 5.4 与顶点数据的整合公式（可直接实现）

```glsl
// 输入：tex = 图集采样(UV0)，vColor = 顶点色(AO×方向光×tint)，uv2 = (block*16, sky*16)
vec3 albedo   = tex.rgb * vColor.rgb * uTint;          // 原版观感（AO 已在 vColor 里）
vec4 mers     = sampleMER(uv0);                        // 缺失时用分类默认值常量 buffer
float metal   = mix(mers.r, uClassMetal,     uHasMER);
float rough   = mix(mers.b, uClassRough,     uHasMER);
float emis    = mix(mers.g, uClassEmissive,  uHasMER);
vec3  F0      = mix(vec3(0.04), albedo, metal);
vec2  lmUV    = clamp(vec2(uv2) / 256.0 + 0.5/16.0, 0.5/16.0, 15.5/16.0);
vec3  lm      = texture(lightmap, lmUV).rgb;           // 或按 lightmap.fsh 公式自算
vec3  lit     = pbrDirect(albedo, F0, rough, N) * lm + albedo * emis * uEmissiveGain;
```

注意事项（都是本文证据推出来的）：
1. **AO 不要乘第二次**：`vColor.rgb` 已含 AO×方向光；我们的 SSAO 只对「未烤 AO」的几何（实体/方块实体）开，或按 `aoBaked` 标记衰减。
2. **地形没有 NORMAL**：面法线用 `quad.direction()`（Java 侧导出/或用三角形绕序算），`shade=false` 的 quad 别算法线光照。
3. **lightmap 不是 0..1**：`uv2/256 + 0.5/16`，两端 clamp 到 `[0.5/16, 15.5/16]`。
4. **自发光 ≠ 有光**：`lightEmission`（模型字段）是唯一「像素级发光」来源；`blockLightEmission` 是照亮别人的光源。

---

## 6. 证据附录（可复现）

### 6.1 复现命令（构建机 192.168.3.172）

```bash
J=~/bootjdk/jdk-25.0.4.1+1/Contents/Home/bin      # JDK 25
JAR=~/agent_build/client-26.2.jar                 # MC 26.2 client.jar (82,127,535 B)

# 类清单 / 名字确认
unzip -l $JAR | grep -E "renderer/(block|chunk|rendertype)/"
$J/javap -p -cp $JAR net.minecraft.client.renderer.chunk.ChunkSectionLayer

# 字节码（分层/管线/顶点格式/写入顺序）
$J/javap -p -c -cp $JAR net.minecraft.client.renderer.chunk.ChunkSectionLayer
$J/javap -p -c -cp $JAR net.minecraft.client.renderer.RenderPipelines
$J/javap -p -c -cp $JAR com.mojang.blaze3d.vertex.DefaultVertexFormat
$J/javap -p -c -cp $JAR com.mojang.blaze3d.vertex.BufferBuilder
$J/javap -p -s -cp $JAR net.minecraft.client.renderer.block.ModelBlockRenderer

# 反编译（可读源码）
cd /tmp/m26/x && $J/java -jar /tmp/cfr.jar net/minecraft/client/renderer/block/ModelBlockRenderer.class --silent true

# shader / 资源（最硬的证据）
unzip -p $JAR assets/minecraft/shaders/core/terrain.vsh
unzip -p $JAR assets/minecraft/shaders/core/lightmap.fsh
unzip -p $JAR assets/minecraft/shaders/include/sample_lightmap.glsl
unzip -p $JAR assets/minecraft/shaders/include/chunksection.glsl
```

### 6.2 关键 javap 摘要（方法名 + 描述符，已核对）

```text
# net/minecraft/client/renderer/chunk/ChunkSectionLayer  (enum, 3 values)
  public static ChunkSectionLayer byTransparency(com.mojang.blaze3d.platform.Transparency)
  public com.mojang.blaze3d.pipeline.RenderPipeline pipeline()
  public int bufferSize();  public boolean translucent();  public VertexFormat vertexFormat()
  private ChunkSectionLayer(RenderPipeline, int, boolean)

# net/minecraft/client/renderer/chunk/ChunkSectionLayerGroup (enum, 2 values)
  public ChunkSectionLayer[] layers();  public RenderTarget outputTarget()

# net/minecraft/client/renderer/block/BlockQuadOutput  (functional interface)
  void put(float, float, float, BakedQuad, QuadInstance)          ← (FFFLnet/…/BakedQuad;Lcom/…/QuadInstance;)V

# net/minecraft/client/renderer/block/ModelBlockRenderer
  public void tesselateBlock(BlockQuadOutput, float, float, float, BlockAndTintGetter, BlockPos,
                             BlockState, BlockStateModel, long)
  private void tesselateAmbientOcclusion(...); private void tesselateFlat(...)
  public static boolean forceOpaque(boolean, BlockState)
  private void putQuadWithTint(...); private int getTintColor(...)

# net/minecraft/client/renderer/block/BlockModelLighter
  public int getLightCoords(BlockState, BlockAndTintGetter, BlockPos)
  public void prepareQuadAmbientOcclusion(BlockAndTintGetter, BlockState, BlockPos, BakedQuad, QuadInstance)
  public void prepareQuadFlat(BlockAndTintGetter, BlockState, BlockPos, int, BakedQuad, QuadInstance)

# net/minecraft/client/resources/model/geometry/BakedQuad  (record)
  BakedQuad(Vector3fc x4, long packedUV0..3, Direction direction, MaterialInfo materialInfo)
  public record MaterialInfo(TextureAtlasSprite sprite, ChunkSectionLayer layer,
                             RenderType itemRenderType, int tintIndex, boolean shade, int lightEmission)

# net/minecraft/client/renderer/chunk/SectionCompiler
  public SectionCompiler$Results compile(SectionPos, RenderSectionRegion, VertexSorting, SectionBufferBuilderPack)
  private BufferBuilder getOrBeginLayer(Map, SectionBufferBuilderPack, ChunkSectionLayer)

# com/mojang/blaze3d/vertex/VertexConsumer
  public default void putBlockBakedQuad(float, float, float, BakedQuad, QuadInstance)

# com/mojang/blaze3d/vertex/DefaultVertexFormat
  public static final VertexFormat BLOCK;   // Position(RGB32_FLOAT) Color(RGBA8_UNORM) UV0(RG32_FLOAT) UV2(RG16_SINT)
  public static final VertexFormat ENTITY;  // 上面 + UV1(RG16_SINT) + Normal(RGBA8_SNORM) = 36B
```

### 6.3 Wiki 引用（事实来源）

| 事实 | 链接 |
|---|---|
| 光等级 0–15；火把 14，每格衰减 1；垂直暴露天空的天光 15；sky light 不随夜晚降低 | https://minecraft.wiki/w/Light#Block_light / #Sky_light |
| Vibrant Visuals（PBR+MERS）为 Bedrock 独占，「计划加入 Java，尚未出现在任何开发版」 | https://minecraft.wiki/w/Vibrant_Visuals |
| MERS 四通道：R=metalness, G=emissive, B=roughness, A=subsurface；normal flat=(128,128,255) | https://minecraft.wiki/w/Vibrant_Visuals#Texture_sets |
| 无贴图时的默认值：metalness 0%、emissive 0%、roughness 100%、SSS 0% | https://minecraft.wiki/w/Vibrant_Visuals （Resource pack 段） |
| 定性材质：铜=金属全反射、smooth quartz/bricks=光滑、wood=粗糙不反射、grass/dirt/log=非金属、water=全反射、leaves=SSS | https://minecraft.wiki/w/Vibrant_Visuals#Physically_based_rendering |
| Java 的材料（Material）机制 1.20 已移除，属性改由每方块自己声明 | https://minecraft.wiki/w/Materials |
| MC Java 与 Bedrock 的 24w45a/1.21.4+ 方块模型与物品模型不再区分 | https://minecraft.wiki/w/Model |

---

## 7. 石山自检（本次交付物）

**架构 8 条对照**

| # | 规则 | 自查结果 |
|---|---|---|
| 1 | 单一职责 | 本文只做「方块渲染结构 + 材质规范」，不含实现代码、不含构建/CI 内容 |
| 2 | 禁止跨层 | 只提议 Java(agent) → Metal 的单向数据流（材质表/hook 回调），无 Metal 反向依赖 Java 具体类型 |
| 3 | 无循环依赖 | 导出字段表逐条写「谁用」，没有互相引用的数据结构 |
| 4 | 显式优于隐式 | 层用 `ordinal` 0/1/2 显式化；light 归一化写死公式 `/16`、`/256 + 0.5/16`；不给「魔法 0.5」留解释空间 |
| 5 | 命名即文档 | `aoBaked / lightEmission / blockLightEmission / spriteName`——名字自带语义，且**特意区分** "emissive（自己发光）" 与 "lightEmission（照亮别人）" |
| 6 | 不留死代码 | 6 个 hook 每个都有消费者；**未采用**的 hook 已写「不要钩」及原因（lambda/接口默认方法/每顶点） |
| 7 | 可测试 | 每条结论都有可复现命令（§6.1）；判据是 javap 输出与 shader 原文，不是"看起来像" |
| 8 | 新增即登记 | 本文是新增文档，需要在 `docs/ARCHITECTURE.md` 的渲染章节登记一条（**待办，见 §8**） |

**导出字段 → 消费者**：见 §4.2，13 个字段全部有明确消费者；无"导出但无人读"的项。

---

## 8. 未确认 / 下一步怎么确认

| # | 未确认的点 | 为什么重要 | 下一步（具体命令/判据） |
|---|---|---|---|
| 1 | `BlockStateModel.materialFlags()` 的位定义 | `BakedQuad.FLAG_TRANSLUCENT=1 / FLAG_ANIMATED=2` 已知，但 `BlockStateModel`/`BlockStateModelPart` 的 `materialFlags()` 是**聚合值**，是否复用同一位未逐位确认 | 取一张含动画精灵的方块（`water_still`/`lava_still` 或 `magma`），在 H3 里打印 `part.materialFlags()` 与 `quad.materialInfo().flags()` 对比 |
| 2 | 真机图集实际尺寸 | §3 的 `1/256` 是「4096 图集」推定值；iOS 的 `maxSupportedTextureSize` 可能不同，直接影响 mip/padding | ⚠️ `TextureAtlas.getWidth()/getHeight()` 是 **package-private**（`javap` 实测无 `public`），不能直接调。可行路径：① H2/H3 里用反射读 `TextureAtlas.width` 字段；② 或从 `terrain.fsh` 用的 `ChunkSection.TextureSize` UBO 读（那正是图集尺寸，见 §1.3）——**推荐 ②**，零反射且与 shader 一致 |
| 3 | 非地形方块（方块实体/破坏动画/手持）的顶点路径 | `BlockModelRenderState.submitModel(RenderType, …)` 走 `SubmitNodeCollector`，顶点格式可能是 BLOCK 也可能是 ENTITY；本文只覆盖地形 | `javap -p -c net.minecraft.client.renderer.feature.BlockModelFeatureRenderer`，确认它用哪个 `VertexFormat`/`RenderType`，再决定是否复用 §4 的表 |
| 4 | ~~`ChunkVisibility` / `TextureSize` 的用途~~ **已确认** | — | `TextureSize` = 图集像素尺寸（`terrain.fsh` 用 `1.0f/TextureSize` 当 `pixelSize`）；`ChunkVisibility` = chunk 淡入淡出因子（`mix(FogColor…, color, ChunkVisibility)`）。见 §1.3 引用原文 |
| 5 | `ARGB.as8BitChannel` 的取整方式（floor 还是 round） | AO 灰阶 ±1/255 的差异，肉眼不可见，但做逐像素回归对比时会有噪声 | 读 `ARGB.as8BitChannel` 字节码（`Mth.clamp` 后乘 255 还是 256） |
| 6 | `BlockModelSet`（非 `BlockStateModelSet`）与 H3 的关系 | 26.2 里同时存在 `BlockStateModelSet`（地形用）和 `BlockModelSet`（含 `BlockModel` 缓存），H3 该拿哪个决定材质表完整性 | `javap -p net.minecraft.client.renderer.block.BlockModelSet`，看 `get(BlockState)` 返回的 `BlockModel` 与 `BlockStateModel` 的关系 |

> 这 6 条都不影响 §1–§4 的主结论（分层/顶点/图集/hook），只影响「材质表覆盖度」与「非地形路径」的完备性。
> 建议按 2 → 3 → 1 的顺序做，第 2 条最便宜且最影响视觉正确性。
