# SharpSpatialSDK

面向 iOS 18+ 的 Swift Package。将 SHARP 768 Core ML 输出烘焙为 16 个按逆深度排序的层，使用 Metal 播放和导出视频。适用于非商业研究。项目独立开发，与 Apple 无关联。

## 权重下载

模型页提供许可、版本和完整文件列表。Hugging Face 需要先在模型页接受许可，再使用账户的读取权限。 [Hugging Face 模型页](https://huggingface.co/Omni-AI-org/spatial-polaroid-sharp-768) · [ModelScope 模型页](https://www.modelscope.cn/models/omniai.org/spatial-polaroid-sharp-768)

| 文件 | 下载 |
| --- | --- |
| `sharp-768-group4.mlmodelc.tar` | [Hugging Face](https://huggingface.co/Omni-AI-org/spatial-polaroid-sharp-768/resolve/main/sharp-768-group4.mlmodelc.tar) · [ModelScope](https://www.modelscope.cn/models/omniai.org/spatial-polaroid-sharp-768/resolve/master/sharp-768-group4.mlmodelc.tar) |

权重为 SHARP 的衍生模型，仅供非商业研究。手动下载时请同时保留模型仓库中的 `LICENSE_MODEL`。

## Swift Package 产品

- `SharpSpatialSDK` 提供权重安装、sRGB 解码、Core ML 推理、Metal 烘焙、交互播放和 MP4 导出。
- `SharpSpatialDemoSupport` 提供空间拍立得使用的许可、安装和统计界面。集成到其他应用时可以只依赖核心产品。

```swift
import SharpSpatialSDK

let release = try SharpRelease.load(from: releaseConfigURL)
let store = try SharpModelStore(release: release)
let model = try await store.install(acceptedLicense: userAccepted, tokens: accessTokens)
let pipeline = SharpPipeline(release: release, modelURL: model, cacheDirectory: optionalCacheURL)
let photo = try SharpPhoto(data: localImageData)
let result = try await pipeline.generate(photo, cacheKey: optionalPhotoFingerprint)
// SwiftUI: SpatialPlayer(scene: result.scene)
```

内置归档可在创建 `SharpModelStore` 时指定 `source: .bundledArchive(archiveURL)`，同意后使用同样的哈希校验和安装路径。

保持同一个 `SharpPipeline` 实例可复用已加载的模型。使用缓存时，`cacheKey` 必须能区分照片字节。管线以权重 SHA-256、函数和高斯数共同隔离缓存。缓存最多保留五个结果。每个 App 将权重保存到自己的 Application Support。

## 权重接口

输入为 `rgb`（Float32 `[1,3,768,768]`，sRGB 0–1）和 `disparity_factor`（Float32 `[1]`）。Group 4 双入口包使用 `sharp_768`，默认高斯数为 `2 × 384 × 384`。输出为 `mean_vectors`、`singular_values`、`quaternions`（wxyz）、`colors`（线性 sRGB）、`opacities`，采用 Float32、高斯优先布局。其他网格用发布清单指定总数。独立单函数模型可设置 `functionName: null`。

真机复用实测的 `cpuAndGPU` 路径。模拟器使用 `cpuOnly`。推理计时沿用基准的双线性 align-corners 缩放口径。烘焙将 NDC 高斯投影到带边缘余量的照片平面，在各层保存预乘 RGBA 和带覆盖率的深度矩，可按像素恢复深度。播放和导出都通过共享顶点的连续深度网格进行透视重投影。原图颜色随可见表面移动，露出的后景使用模型预测颜色。

## 许可

SDK 源代码许可由发布者决定。**SHARP 衍生权重不适用此源码许可**。权重属于 SHARP 的修改版，受 [Apple Machine Learning Research Model License](https://github.com/apple-aiml-research/ml-sharp/blob/main/LICENSE_MODEL) 约束，仅限非商业研究。

Apple Machine Learning Research Model is licensed under the Apple Machine Learning Research Model License Agreement.
