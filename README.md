# Multi-ASR

Multi-ASR 是面向 macOS 的本地多语言语音转录项目，目标是在 Apple Silicon Mac 上提供可播放、可编辑、可追溯的文件转录和麦克风近实时转录。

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

## 当前阶段

文件转录 MVP 和ニコカラ前模块已完成代码接入。第三轮工作台采用 C2「可折叠文字侧栏」：应用导航默认显示完整文字，时间轴保持全宽和图标控制轨，短音频总览/细节使用统一分析域，次级工作区全高顶部对齐，并统一 SwiftUI/AppKit 动态主题色；定向自动化门禁已通过。最新原生布局、保存面板、快捷键设置、工程重关联及真实多语言质量仍待集中人工验收。

## 项目文档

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
- [设计系统](docs/DESIGN_SYSTEM.md)
- [模型策略](docs/MODEL_STRATEGY.md)
- [后端子进程协议](docs/BACKEND_PROTOCOL.md)
- [当前 C2 可折叠文字侧栏与全宽时间轴工作台](docs/mockups/workspace-layout-options-v3.html)
- [较早的 C 全宽时间轴方案比较](docs/mockups/waveform-workbench-options-v2.html)
- [当前方案 B：文件优先 Liquid Glass 工作台](docs/mockups/selected-b-file-first.html)
- [较早的实时转录版方案 B](docs/mockups/selected-b-liquid-glass.html)
- [原始界面方案比较](docs/mockups/model-selector-options.html)

## 主要技术来源

- Qwen3-ASR 官方项目：https://github.com/QwenLM/Qwen3-ASR
- Apple Silicon MLX 移植：https://github.com/moona3k/mlx-qwen3-asr
- Apple MLX：https://github.com/ml-explore/mlx
- FFmpeg 格式文档：https://ffmpeg.org/ffmpeg-formats.html
