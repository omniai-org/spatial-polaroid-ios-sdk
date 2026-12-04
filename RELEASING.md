# 发布空间拍立得、SDK 与权重

## 权重

用 iOS 版 Core ML 编译包素材制作两个平台共享的归档。推荐从已跑过真机基准的 `sharp-dual.mlmodelc` 开始。保持完整的 `.mlmodelc` 目录，不要重新编译已经验证的版本。下面以 SDK 根目录为起点。

```bash
python3 Tools/prepare_release.py /path/to/sharp-dual.mlmodelc /path/to/new-model-staging \
  --license /path/to/ml-sharp/LICENSE_MODEL \
  --hugging-face OWNER/REPO --hf-revision TAG \
  --modelscope OWNER/REPO --ms-revision TAG \
  --changes '填写本次量化方式、位宽、精度保留项、输入档位及有无微调'
```

1. 将同一个 `sharp-768-group4.mlmodelc.tar` 和原样的 `LICENSE_MODEL` 上传到两个权重仓库。各自把对应的 `*.README.md` 重命名为模型卡 `README.md`。确认发布标签与配置中的 revision 一致。
2. 在 Hugging Face 打开 Gated Access，使用细粒度读取令牌测试。ModelScope 使用要求先接受许可的访问入口。如果仓库没有同等门槛，先保留受限可见性，接受许可后才授予下载权限。使用独立账号检查两端未授权时无法下载，接受许可后能下载并得到相同 SHA-256。
3. 将生成的 `ModelRelease.json` 复制到SpatialPolaroid 的 `Config`。镜像顺序默认为 Hugging Face → ModelScope。超时、拒绝、字节数、哈希或归档安装失败都会切换。登录所用令牌由使用者在 App 当次输入。ModelScope 令牌按官方 SDK 登录方式换取当前会话 Cookie。访问控制最终以实际仓库的行为为准。
4. 发行前使用各平台的真实受限账号验证，包含故意禁用第一端时的回退、退出重开后使用本地缓存，以及拒绝许可后保持无下载。

[Hugging Face Gated Models 文档](https://huggingface.co/docs/hub/models-gated) · [ModelScope 下载文档](https://modelscope.cn/docs/models/download)

## SDK GitHub Release 的备份

在 SDK 的 GitHub Release 上传 `sharp-768-group4-offline.zip`。ZIP 内有 `model.tar`、完整 `LICENSE_MODEL`、`MODEL_CARD.md` 和匹配的 `ModelRelease.json`。发布说明写明衍生模型、修改内容、仅限非商业研究和规定署名。使用者可手动下载后用它构建离线版。

## 本地选择打包方式

| 构建方式 | App 项目设置 | 首次启动 |
| --- | --- | --- |
| 在线版 | `Config/ModelRelease.json` 填两站镜像，`Config/BundledModel` 只保留占位文件 | 同意许可后尝试 Hugging Face，失败转到 ModelScope |
| 离线版 | 从备份 ZIP 取 `model.tar` 和 `LICENSE_MODEL` 放进 `Config/BundledModel/`。使用匹配的 `Config/ModelRelease.json`，镜像列表可留空 | 可离线阅读完整许可，同意后验证归档 SHA-256 并安装到 Application Support |

在 `Config/BundledModel` 中添加或移除模型文件后运行 `xcodegen generate` 再编译。该目录的模型文件由 App 的 `.gitignore` 排除。离线版 IPA 比在线版多约 296 MB，首次安装还需为解包后的模型预留相近空间。

## 代码与 IPA

1. 建立两个 GitHub 仓库，分别发布本目录的 SDK 和 `SpatialPolaroid`。为各仓库选定源码许可证。先给 SDK 打版本标签。
2. 在SpatialPolaroid 的 `project.yml` 中把 SDK 的 `path: ../SharpSpatialSDK` 改为版本固定的远程包依赖。使用发布者自己的 Bundle ID。提交 `Config/ModelRelease.json` 和包版本锁文件。权重和凭据留在源码仓库外。
3. 在 Xcode 选择签名团队和发行配置，导出对应目标的 IPA。具备签名和设备授权后也可以从 SDK 根目录运行：

   ```bash
   Tools/export_ipa.sh ../SpatialPolaroid YOUR_TEAM_ID /path/to/ExportOptions.plist /path/to/releases download
   Tools/export_ipa.sh ../SpatialPolaroid YOUR_TEAM_ID /path/to/ExportOptions.plist /path/to/releases bundled
   ```

4. 为空间拍立得创建 GitHub Release。若同时提供在线和离线 IPA，用文件名标识两种版本。IPA 的安装范围由签名和 provisioning profile 决定，Ad Hoc 导出仅能安装在已登记设备。其他使用者可以自行签名编译。

## 真机验收

对同一型号和 iOS 版本记录三组，每组三次。每次保留几秒空间播放，让 FPS 统计收集样本。

| 场景 | 操作 |
| --- | --- |
| 冷启动首张 | 安装好权重后首次启动推理。记录设备和模型版本。首张测试的下载等待时间单独记录。 |
| 重开首张 | 结束 App 后重开。对准同一场景拍照。 |
| 连续生成 | 同一进程中使用固定照片顺序，保留加载完成的模型。 |

三指轻点打开计时面板，点“导出 CSV”。CSV 记录模型加载、含缩放推理、烘焙、场景就绪至首帧、解码后至首帧及播放 FPS。独立 App 启动的记录应在结束进程前分别导出。真机按 Metal drawable 的实际展示时间计算首帧和 FPS。模拟器使用 CPU 推理和 GPU 完成时间，供功能检查。视频引用以真机 CSV 为准。
