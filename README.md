# Multi-ASR

Multi-ASR 是面向 macOS 的本地多语言语音与歌词制作项目，目标是在 Apple Silicon Mac 上提供可播放、可编辑、可追溯的文件转录、麦克风近实时转录和ニコカラ制作。

Apple Silicon Mac可用独立CLI递归转写MP3。批处理支持自定义格式、命名和并发，重跑时校验并跳过已完成文件。目标Mac的安装与命令见[批量发布说明](docs/BATCH_RELEASE.md)。

## 目标语言

- 中文：普通话、上海话/吴语
- 英语：多地区口音
- 日语
- 韩语

## 核心能力

- 本地处理音频，模型下载完成后无需把录音上传到云端
- 指定文件时间范围，边播放边转录
- 点击转录段跳转播放，并随播放头自动滚动
- 自定义倍速、段首和段尾快速跳转
- 可配置段落级与字词级时间戳，并导出纯 TXT、段落时间 TXT、TSV、JSON、SRT、VTT
- 直接修改转录结果，自动保存并回退到任意已保存版本
- 根据最近一段语音自动识别语言并切换转录语言
- 支持用户选择识别模型，并根据内存压力给出安全提示
- 麦克风临时/确认文字、停顿分段和分段语言重判
- 菜单栏快速面板、实时历史和默认未分配的可配置全局快捷键
- 独立歌词打轴工作区：行/词/音节时间、ルビ、罗马字、多人颜色、ワイプ预览、ASS/LRC/JSON 与视频成片

## 当前阶段

2026-10-28无窗口收尾已完成，修复导出取消/回滚、JSON元数据往返、歌词保存与恢复退出竞争、实时历史切换和缓存隔离。96cd53c源码432项限定回归全部通过，同源码release包已补建并通过严格签名核验；未启动App、操作屏幕或麦克风、加载模型。最新结果与恢复入口见[无窗口收尾进度](docs/HEADLESS_PROGRESS.md)；新包原生复验、真实质量/设备故障及耗资源的长媒体测量仍保留，以下原生结果仅证明各自历史源码。

文件转录、实时转录及独立「歌词打轴」工作区均已完成代码接入。ニコカラ部分采用预览主导打轴台和 A「渐进式歌手检查器」，可从当前转录或 TXT/LRC/ASS/JSON 生成歌词，编辑行与演唱单元时间、ルビ、罗马字，以及每位歌手已唱/未唱的文字、描边和阴影实色或渐变。`.asrproj` 已升级为兼容 v1/v2 的 v3；SQLite 保存歌词工作副本和不可变修订。应用预览与歌词 JSON 完整保留高级样式；ASS 与 MP4/MOV 会使用代表色降级，导出前会明确提示；视频可在歌词区直接导入并实时预览，同一音轨可直接进入文件转录。烧录优先使用 FFmpeg/libass；本机 FFmpeg 没有 libass 时自动使用 macOS SVG/TGA 与透明 qtrle 字幕层回退。相关 Swift 定向测试、后端歌词导出及真实轻量成片测试已通过，原生视觉与用户素材成片仍按集中人工验收文档执行。

2026-10-24本轮实现与短样本流程/资源验证已收口。四套单份模型与锁定依赖已恢复，离线文件/流式、对齐、取消及68项实际短媒体检查通过；核心317项限定回归通过。最终7b9a502 App经生产构建、签名和原生复验，覆盖短录音、历史预览、JSON双时间轴、歌词往返/退出保护及半屏可达性。两套量化候选仍需手动确认，不因流程通过宣称准确率；目标语言、长媒体、故障恢复和部分系统入口仍待验。详细源码范围与恢复记录见[当前验收进度](docs/ACCEPTANCE_PROGRESS.md)。

## 项目文档

- [无窗口收尾进度与恢复入口](docs/HEADLESS_PROGRESS.md)
- [当前验收进度与恢复入口](docs/ACCEPTANCE_PROGRESS.md)
- [磁盘与Git历史审计](docs/DISK_USAGE_AUDIT.md)
- [完整形态功能补齐进度与恢复入口](docs/IMPLEMENTATION_PROGRESS.md)
- [稳定性、兼容性与用户预期审查](docs/OPTIMIZATION_REVIEW.md)
- [用户CLI](docs/CLI.md)
- [批量发布与目标Mac安装](docs/BATCH_RELEASE.md)
- [项目章程](docs/PROJECT_CHARTER.md)
- [项目地图](docs/PROJECT_MAP.md)
- [决策记录](docs/DECISIONS.md)
- [最新状态](docs/STATUS.md)
- [原生工作台集中人工验收](docs/MANUAL_ACCEPTANCE.md)
- [本机 App 构建与使用](docs/LOCAL_APP.md)
- [文件转录工作流规格](docs/FILE_TRANSCRIPTION_SPEC.md)
- [麦克风近实时转录规格](docs/REALTIME_TRANSCRIPTION_SPEC.md)
- [延期分阶段验收计划](docs/DEFERRED_ACCEPTANCE_PLAN.md)
- [歌词打轴与ニコカラ能力评估](docs/KARAOKE_AUTHORING_ASSESSMENT.md)
- [歌词打轴与ニコカラ工作区规格](docs/KARAOKE_AUTHORING_SPEC.md)
- [歌词打轴三方案与已采用方案 B](docs/mockups/karaoke-workspace-options.html)
- [歌手高级配色检查器方案比较与已采用方案 A](docs/mockups/karaoke-singer-palette-options.html)
- [设计系统](docs/DESIGN_SYSTEM.md)
- [模型策略](docs/MODEL_STRATEGY.md)
- [后端子进程协议](docs/BACKEND_PROTOCOL.md)
- [C2 可折叠文字侧栏选择基线](docs/mockups/workspace-layout-options-v3.html)
- [较早的 C 全宽时间轴方案比较](docs/mockups/waveform-workbench-options-v2.html)
- [当前方案 B：文件优先 Liquid Glass 工作台](docs/mockups/selected-b-file-first.html)
- [较早的实时转录版方案 B](docs/mockups/selected-b-liquid-glass.html)
- [原始界面方案比较](docs/mockups/model-selector-options.html)

## 资源紧张时的验证

运行`backend/.venv/bin/python scripts/run_lightweight_checks.py`，串行执行限定的假后端、SQLite和输出事务回归，不加载模型、不启动App、不操作屏幕。可用`--backend-only`或`--swift-only`接续单个阶段，报告写入`data/results/`。`scripts/run_mvp_checks.py`仍会运行真实ASR、打包和App启动，适合资源充足时的完整验收。

历史记录（2026-10-13）：源码已补齐原采样率/原声道WAV录音母版、暂停无空档、无文字录音历史、目标格式设置与事后转换；历史修订增加段落差异预览和备注。本轮51项后端、42项Swift限定回归通过，真实麦克风、实际压缩编码与原生界面仍待验收；release包尚未更新。

## 主要技术来源

- Qwen3-ASR 官方项目：https://github.com/QwenLM/Qwen3-ASR
- Apple Silicon MLX 移植：https://github.com/moona3k/mlx-qwen3-asr
- Apple MLX：https://github.com/ml-explore/mlx
- FFmpeg 格式文档：https://ffmpeg.org/ffmpeg-formats.html
