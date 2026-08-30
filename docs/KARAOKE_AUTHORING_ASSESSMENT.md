# 歌词打轴与ニコカラ能力评估

更新日期：2026-08-28

## 1. 结论

传统ニコカラ制作已经有成熟工具，不应直接把「完整歌词视频制作器」加入 Multi-ASR 当前 MVP。

- 如果可以使用 Windows 11 x64，官方持续维护的「ニコカラメーカー 3 + RhythmicaLyrics」已经能覆盖传统工作流的核心：视频素材、歌词ルビ、时间标签、ワイプ字幕、样式预览和成片输出。此时没有必要重复开发。
- 如果必须在当前 Apple Silicon Mac 上完成，Aegisub 3.4.2 有 macOS 安装包，可处理视频音轨、逐行/逐音节打轴、日文假名相关工作、karaoke effect 和 ASS 字幕；但最终烧录视频仍依赖 mpv、HandBrake 或 FFmpeg，不是一体化ニコカラ制作器。
- 本次检索没有发现一款经过官方资料确认、可在 Apple Silicon macOS 上一体化完成「自动转录草稿、歌词打轴、日文ルビ、逐字ワイプ、视频预览、版本历史、字幕与成片输出」的工具。

已确认的项目策略是：完整歌词打轴与ニコカラ制作不进入 MVP；MVP 完成后，在 Multi-ASR 中作为独立工作区开发。Windows 11 x64 的「ニコカラメーカー 3 + RhythmicaLyrics」不能作为当前 M5 Mac 的可用替代，但其成熟功能、任务顺序和交互方式将作为后续实现的重要参考。

## 2. 本次评估的能力边界

将「做ニコカラ」暂按以下核心能力理解：

1. 导入音频或带音轨的视频。
2. 导入歌词，或从 ASR 结果生成歌词草稿。
3. 逐行、逐词或逐音节设置演唱时间。
4. 日文歌词可设置ルビ或读音。
5. 预览随演唱进度变化的ワイプ颜色。
6. 设置字体、描边、位置、多人颜色等字幕样式。
7. 导出可继续编辑的字幕文件。
8. 将字幕烧录到视频并输出成片。
9. 自动保存、版本历史和恢复。

本轮不默认包含以下更大范围：

- 自动人声分离或制作 off-vocal 音轨。
- 自动变调、伴奏重制或混音。
- 歌词版权取得和发布授权。
- 多机位剪辑、复杂转场或完整非线性视频编辑。

若这些也属于目标，规模会进一步扩大，不能视为普通的「时间戳编辑」功能。

## 3. 现有工具核查

### 3.1 ニコカラメーカー 3 + RhythmicaLyrics

官方定位：

- 「ニコカラメーカー 3」是卡拉 OK 字幕视频烧录工具。
- 官方说明可指定视频和带时间标签的歌词，设置字幕字体、位置和动作，并边预览边制作。
- 官方完整教程明确把流程拆为歌词准备、RhythmicaLyrics ルビ与时间标签、ニコカラメーカー 3 字幕制作和视频输出。
- 截至 2026-08-17，官网列出的版本为 13.79，说明仍在持续维护。

限制：

- 官方要求 Windows 11、Intel/AMD x64；明确不支持 Arm CPU。
- 当前 M5 Mac 即使运行 Windows 11 ARM 虚拟机，也不属于官方支持范围。
- 非商用免费；商用使用需另行确认许可。
- 工作流从已有歌词和时间标签开始，不提供 Multi-ASR 计划中的本地多语言 ASR 草稿与修订历史。
- 完整流程实际是两个工具配合，不是单一界面。

判断：

- 对 Windows x64 用户：已经足以替代大部分传统ニコカラ自研需求。
- 对当前 Apple Silicon Mac：不能作为原生直接替代。

来源：

- 官网与系统要求：https://shinta.coresv.com/software/nicokaramaker3-jpn/
- 项目入口：https://github.com/shinta0806/NicoKaraMaker3
- 官方新手教程入口：https://note.com/shinta0806/n/ndc253f562f4c

### 3.2 Aegisub 3.4.2

官方资料确认的能力：

- 有 macOS `.dmg` 安装包；官网列出的 3.4.2 发布于 2025-01-12。
- 可直接从视频读取音轨，并显示波形进行逐行打轴。
- Karaoke 模式可进一步拆分词和音节。
- 提供 Furigana Tutorial、Kanji Timer、Karaoke Templater 和 ASS 样式体系。
- 可导出 ASS 等字幕，并生成 karaoke effects。
- 提供自动保存。

限制：

- 官网下载页写的是「OS X」安装包，没有在该页明确声明 `.dmg` 是原生 arm64 还是通用构建；在目标 M5 Mac 上的实际兼容性仍需试装验证。
- Aegisub 主要输出字幕脚本，不在应用内直接完成最终视频编码。
- 官方烧录说明要求再使用 mpv、HandBrake、FFmpeg 或其他编码工具。
- 没有 Multi-ASR 的自动语言识别、ASR 初稿、文档级版本恢复和面向非技术用户的简化工作流。
- 高级效果依赖 ASS 标签和模板，学习成本明显高于当前方案 B。

判断：

- 对愿意接受「Aegisub + 外部编码」的 macOS 用户：核心歌词打轴需求已经可以完成，不必自研完整编辑器。
- 对需要原生一体化、自动 ASR 辅助和版本历史的用户：只覆盖一部分。

来源：

- 下载页：https://aegisub.org/downloads/
- Karaoke Timing Tutorial：https://aegisub.org/docs/latest/karaoke_timing_tutorial/
- 导出与 karaoke effect：https://aegisub.org/docs/latest/exporting/
- 烧录工作流：https://aegisub.org/docs/latest/attaching_subtitles_to_video/
- 项目仓库：https://github.com/TypesettingTools/Aegisub

### 3.3 RhythmicaLyrics

公开教程与软件介绍显示：

- 可载入音乐或视频，并通过按键为歌词添加时间标签。
- 支持ルビ和ワイプ timing 准备。
- 可保存 LRC、KRA、TXT 等歌词时间文件。
- 它是歌词准备和打轴工具，不负责完整字幕视频样式与最终成片。

判断：它是ニコカラメーカー 3 的有效配套工具，不是独立的完整替代方案。

参考：

- https://note.com/shinta0806/n/ne93a5c9f7ec7
- https://home.kingsoft.jp/news/app/freesoft/rhythmicalyrics.html

## 4. 与 Multi-ASR 的重合和分叉

### 可直接复用

- 音频与视频导入、音轨探测和 FFmpeg 解码。
- 波形、播放头、倍速、选区和片段循环播放。
- ASR 歌词草稿和 ForcedAligner 字词时间。
- 点击文本跳转、播放驱动滚动和段首/段尾检查。
- SQLite 自动保存、修订历史和恢复。
- SRT、VTT、TSV、JSON 的时间数据。

### 需要新增的独立系统

- 歌词行、词、音节和字符的层级时间模型。
- 日文汉字、ルビ、罗马字之间的对应关系。
- 按演唱进度连续变化的ワイプ遮罩，而不是普通字幕出现/消失。
- 字体、描边、阴影、位置、多人演唱颜色和模板。
- 视频画面与字幕合成的实时预览。
- ASS karaoke tags、LRC/KRA 等格式兼容。
- 字体收集、渲染一致性、视频编码和音轨封装。
- 若需要 on-vocal/off-vocal：人声分离、音轨切换和两套成片任务。

结论：它适合复用同一个媒体与时间轴底层，但不适合直接塞进当前「文件转录」页面。若实现，应在同一应用中作为独立「歌词打轴」工作区，共享文件、播放、对齐和历史组件。

## 5. 已确认路线

### MVP 阶段

- 不改变文件转录优先顺序。
- 不把完整ニコカラ制作列入首个可用版本。
- 在数据模型中避免把段落时间写死为仅适合语音转录，保留未来细化为词、音节的能力。
- ASS/LRC 兼容可以作为底层预留，但不要求在 MVP 中形成完整歌词制作界面。

### MVP 完成后

在同一应用中建立独立「歌词打轴 / ニコカラ」工作区，按阶段实现：

1. 导入纯歌词并与 ASR/ForcedAligner 结果比对。
2. 行、词、音节时间编辑，以及 ASS karaoke、LRC 和字词时间导入导出。
3. 日文ルビ、罗马字和多人演唱颜色。
4. ワイプ字幕样式、视频画面合成与实时预览。
5. 字体、视频编码、音轨封装和成片输出。

「ニコカラメーカー 3 + RhythmicaLyrics」作为成熟功能基准，重点参考其歌词准备、ルビ、时间标签、字幕样式、ワイプ预览和成片任务顺序；不照搬 Windows 技术实现或界面。

## 6. 后续参考验证

在设计独立工作区前，用一段约 60 至 90 秒、包含日文汉字与ルビ的视频分别走通现有工具流程：

1. Aegisub macOS：导入视频、逐行打轴、逐音节拆分、设置ルビ、导出 ASS，并使用 mpv 或 FFmpeg 生成测试成片。
2. 通过官方资料、教程或可用 Windows x64 环境记录「ニコカラメーカー 3 + RhythmicaLyrics」的完整任务顺序。
3. 记录工具切换、关键快捷操作、预览方式、样式设置、版本恢复和成片参数。
4. 将成熟做法转化为 macOS 原生工作区规格，同时避免复制与 Multi-ASR 无关的复杂功能。

## 7. 未验证项

- Aegisub 3.4.2 `.dmg` 在当前 M5/macOS 26.6 上是否原生运行、通过 Rosetta 运行或存在媒体解码问题。
- ニコカラメーカー 3 在 Windows 11 ARM 虚拟机中的实际表现；官方明确不支持 Arm，因此不应把可运行视为既定事实。
- 现有工具对中文、上海话、韩语歌词的逐字ワイプ和字体回退体验。
- 自动人声分离是否属于用户所说的「做ニコカラ」。

## 8. 实施结果（2026-08-30）

评估阶段确认的独立工作区路线已经转入实现：

- 规格：`docs/KARAOKE_AUTHORING_SPEC.md`。
- 三方案与采用基线：`docs/mockups/karaoke-workspace-options.html`，采用方案 B。
- 原生实现：`KaraokeDocument.swift`、`KaraokeViewModel.swift`、`KaraokeWorkspaceView.swift`。
- 后端实现：`backend/src/multi_asr_backend/karaoke.py`。
- 工程/历史：`.asrproj` v3 和 SQLite 歌词工作副本/修订。
- 格式：TXT/LRC/ASS/JSON 导入，ASS/增强 LRC/JSON 导出，FFmpeg/libass 或 macOS SVG/qtrle 回退的 MP4/MOV 成片。

按用户要求，本轮没有运行测试、构建、真实日文样本、真实 FFmpeg 成片或原生视觉验收；因此这里只表示代码接入完成，不表示运行验收通过。原评估中的 Aegisub M5 兼容性仍未验证，但已经不再阻塞 Multi-ASR 自身实现。
