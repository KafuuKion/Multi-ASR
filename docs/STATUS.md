# Multi-ASR 项目状态

更新时间：2026-10-23（Asia/Singapore）

## 当前阶段

当前正在进行2026-10-23源码与实际产物验收，详细进度与恢复入口见[ACCEPTANCE_PROGRESS.md](ACCEPTANCE_PROGRESS.md)。本轮已允许下载模型和原生上屏，继续使用短样本、串行模型、单任务release构建及空间预算。不能沿用10月15日未跑模型/不操作屏幕的历史限制，也不能把旧报告当成本轮通过。

已完成Git/目录大文件审计及精确gitignore补充；没有大模型/媒体进入Git历史，无需历史改写。固定8-bit候选已纳入目录，仍禁用/未验证；下载只补缺失/损坏文件并校验已知权重。兼容播放加入512MiB单文件与1GiB缓存预算。最终后端160项与原生105项限定回归通过，共265项；短媒体四阶段共68项实际检查通过，初轮失败记录保留。依赖及基础识别/对齐两套权重已恢复并通过SHA256，真实英文短识别与10词对齐流程通过，低内存候选正在下载，新App待最终打包。合成英文识别与参考存在差异，只记录流程通过。

独立Python3.12.15已按固定SHA256恢复。退出、归档失败保护与旧结构覆盖正文的保存竞争均已修复并通过定向回归，真实麦克风和原生上屏仍待验。用户已确认暂无指定样本，本轮先做流程与资源验证，真实准确率单独保留待验收。高级歌词输出继续沿用已接受的代表色降级，独立分发/公证/更新不属于本阶段。

## 2026-10-15代码基线

2026-10-15继续完成低资源代码实施：多音轨统一选择与工程保存、原生播放检查及PCM兼容回退、四档模型选择和明确不可用状态、覆盖稳定后端与工程编辑的用户CLI、独立Python运行时。前一阶段的原格式录音母版、暂停无空档、历史差异预览和数值校验继续保留。最终115项后端、92项Swift限定回归通过，合计207项，包含真实CLI小文本生成工程后的Swift解码。实现与验证进度见`docs/IMPLEMENTATION_PROGRESS.md`，汇总见`data/results/feature-implementation-20261015.json`，CLI使用见`docs/CLI.md`。

项目Python已从另一款应用内部解释器迁移到项目自有CPython3.12.15，保留原依赖目录；doctor检查通过，模型运行库未导入。当时0.6B识别和对齐模型均缺少model.safetensors，1.7B未下载，8-bit尚无已采用权重；未自动补下载，也未调用模型。四档界面会按真实目录状态显示不可用，不能把选择规则完成当作模型质量和资源验证完成。

该轮只进行串行、带硬超时的模拟/SQLite/小文本回归及单线程增量编译，不运行真实模型、麦克风、媒体编码、App启动或屏幕操作。release包未重打，`dist/Multi-ASR.app`仍为旧源码产物。真实目标语言、长媒体、设备、编码、容器同步和原生交互均待集中验收。高级歌词样式降级属于已接受限制，独立安装、签名、公证和更新仍在首版范围外。

## 已完成的历史里程碑

下列下载、真实转录和打包记录仅代表各自日期；当前模型与运行产物状态以上节为准。

- 已确认并采用全局 steering 规则。
- 已确认项目根目录为 `/Users/kion_ct/Documents/Dev/Multi-ASR`。
- 已初始化本地 Git 仓库并持续用本地提交保存里程碑。
- 已完成 Xcode、Swift、Python、uv、FFmpeg、架构和内存环境检查。
- 已建立项目章程、项目地图、决策日志、状态、设计系统和模型策略文档。
- 已制作并实际渲染验证三套原始界面方案。
- 用户已选择方案 B「转录工作台」作为主界面。
- 用户已确认项目最初期高频场景为文件转录，默认主界面改为「文件转录」。
- 已建立文件转录工作流规格，覆盖选区、边播放边转录、双向跳转、自动滚动、倍速、段首/段尾、时间戳、导出、编辑与版本历史。
- 已完成文件优先 Liquid Glass mockup，并通过 macOS WebKit 1440×900 实际渲染检查。
- 已确认方案 A 后续作为菜单栏快速面板，并保留可配置全局快捷键路线。
- 已确认模型选单显示实际模型名称，并支持未来按统一验证结果更换模型。
- 已读取 Unicode-IME 的 Web Glass、原生 SwiftUI Glass和可访问性回退决策。
- 已核实当前 `mlx-qwen3-asr` 公开实现包含原生 MLX ForcedAligner、字词级时间戳、常用导出格式和 FFmpeg 非 WAV 输入路径。
- 已确认歌词打轴与ニコカラ不进入 MVP；MVP 完成后作为独立工作区开发，并参考成熟 Windows 工具的功能与流程。
- 已保留较早的实时转录版方案 B，当前视觉规格切换到文件优先版本。
- 已建立 Python 3.12 后端骨架、精确依赖与锁文件、JSONL `doctor`、`file.probe`、`model.list`、`model.download` 和 `transcription.start` 协议及测试。
- 已下载固定 revision 的 Qwen3-ASR-0.6B FP16，并在本机完成 AIFF 全段与指定范围真实转录烟雾验证。
- 已下载并在独立进程真实验证 Qwen3-ForcedAligner-0.6B FP16，安装锁定的日语/韩语分词依赖。
- 已实现 TXT、字词 TSV、JSON、SRT、VTT 同源导出及原文件/选区时间轴切换。
- 已建立 SwiftUI 26 三栏文件工作台，接入文件探测、模型目录和转录 JSONL 事件。
- 已接入 AVFoundation 播放、暂停、±5 秒、0.50×～3.00× 倍速、段首/段尾、时间戳跳转、活动段高亮和可暂停的自动跟随；视觉验收按 D-025 合并到后续集中人工检查。
- 已接入系统 SQLite 工作副本、文件安全书签、300 毫秒编辑保存、2 秒修订快照、重新打开恢复和非破坏版本恢复。
- 后端保留 `chunkSeconds` 作为寻找自然边界的目标长度；文件工作台优先明显停顿，其次模型句子边界，无边界时保留完整长段。Python 监督进程隔离 MLX 工作进程，取消时结束 worker、清理临时目录并输出 `transcription.canceled`。
- 已接入应用内 ForcedAligner、字词时间 SQLite 持久化、正文变化自动失效，以及原文件/选区时间轴的纯 TXT、段落时间 TXT、TSV、JSON、SRT、VTT 同源导出。
- 集中验收首轮已修复双重文件选择器导致的导入按钮失效、标题栏背景割裂和导入按钮低对比度；应用从 Bash 启动会成为前台应用，并支持 Finder 拖拽导入。
- 已修复播放倍速属性观察器自赋值导致的无限递归崩溃；0.50×、1.00×及范围钳制已加入 Swift 回归测试。
- 已移除窗口青红渐变和失焦 Glass 偏色，恢复有标题与导入操作的标准统一标题栏；卡片改为中性不透明系统表面。
- 已接入真实 FFmpeg 波形、波形左右边界选区、四档时间显示精度、系统内存压力提示、段落时间 TXT 和本机 `.app` 打包。
- 已建立独立「实时转录」工作区：AVAudioEngine 麦克风采集、专用队列 mono 16 kHz PCM16 转换、长驻 MLX Session、稳定/临时文字、暂停/继续/停止和加载阶段取消。
- 已建立 `realtime.start` 监督协议和隐藏 worker；持续静音确认片段，下一片段重建 streaming state 以重新自动识别语言。
- 已在现有 SQLite 增加 `realtime_sessions` 与 `realtime_segments`，并建立可打开历史会话的「历史记录」工作区。
- 已启用「模型管理」工作区：显示数据目录中的实际模型、体积、验证状态、streaming 能力和显式下载边界。
- 已建立菜单栏快速面板和 Carbon 全局快捷键设置；开始/停止与显示/隐藏面板默认均未分配，冲突时保留原设置。
- 已建立共享 `ModelTaskCoordinator`，在代码层互斥文件 ASR、ForcedAligner、实时 ASR 和模型下载。
- 已采用方案 A「单卡双层时间轴」：连续波形、播放进度、选区、缩放和视窗移动合并在同一卡片；段落、句子、字词切换紧邻结果，句子与字词只使用真实 ForcedAligner 时间。
- 已接入可持久化的应用内快捷键设置。默认键位覆盖播放、跳转、倍速、选区、缩放及文件 0%～90% 定位；输入文字时停用，Escape 释放焦点，可逐项禁用、修改或恢复默认。
- 已将波形总览上限扩展到 32,768 点，并按 20～1,000 Hz 动态分析；缩放和平移重新提取可视窗口，12 小时总览计算策略已有后端回归。
- 已将句子改为段落正文投影并支持编辑；正文变化使旧字词时间失效，手动或自动 ForcedAligner 使用最新正文。
- 已接入共享持久化偏好：系统强调色开关、点击播放/仅定位、三类默认 -0.5 秒 offset、默认开启的自动字词时间和默认「TXT + 时间」导出格式。
- 已移除独立播放进度条，调整段尾位置和播放时间布局；时间轴按钮支持窄宽度图标模式。菜单栏与 Dock 在主窗口释放后可通过具名 SwiftUI Scene 重开。
- 已将导出改为原生保存窗口：支持用户重命名、格式和时间轴 accessory、成功后记忆设置；单格式使用精确文件 URL，「全部格式」创建用户命名文件夹并受覆盖确认保护。
- 全局与应用内快捷键已改为点击后直接捕获物理按键，纯修饰键忽略、Escape 取消，每行 `x` 可禁用；全局修饰键转换为 Carbon flags。
- 模型管理已支持下载、继续下载及确认删除完整/未完成目录；`model.delete` 只接受 catalog ID，删除后刷新并允许重新下载 ForcedAligner。
- 文件工作台已采用 C 全宽时间轴：细节/整体双层波形、双端视窗、完整文件峰值统一增益、20%～75% 安全区和可拖拽上下/左右分隔。
- 段落、句子、字词三种模式均支持滚轮/触控板暂停跟随和「继续跟随」；句子编辑只失效所属段落时间，不再强制切回段落。
- SQLite 已保存段落、句子、字词边界及 `aligned/manual/stale/unresolved`，版本恢复覆盖完整结构；界面支持时间修改、删除、前后合并和向后插入。
- 已接入 `multi-asr-project` v2 保存、另存、导入、v1/legacy JSON 兼容、媒体重关联和歌词工程；`⌘S`、`⇧⌘S`、`⌥⌘S`、`⌘1`～`⌘5`、`⌘,`、`⌘←/→`、`⌘I` 已接线。
- 自动分段改为优先明显停顿、其次模型句子边界；无自然边界时保留完整长段，绝不固定时长硬切。
- 保存面板 accessory 已改为原生 `NSPopUpButton`；快捷键录入文字改由原生 `NSTextField` 绘制，避免 CoreText 属性字典崩溃。
- 已完成独立歌词打轴/ニコカラ工作区代码接入：工程 v2、SQLite 歌词修订、TXT/LRC/ASS/JSON 导入、行/演唱单元/ルビ/罗马字/歌手/样式编辑、AVPlayer ワイプ预览、ASS/LRC/JSON 导出及 FFmpeg 成片。

## 环境基线

| 项目 | 结果 |
|---|---|
| 机器架构 | arm64 / Apple Silicon |
| 统一内存 | 16 GB |
| 最近检查时可用内存 | 首次模型加载前约 4.3 GB；此前低至 2.6 GB，需每次重型步骤前复查 |
| Xcode | 26.6，Build 17F113 |
| 当前全局 Developer Directory | `/Applications/Xcode.app/Contents/Developer` |
| 项目构建方式 | 可直接使用完整 Xcode；打包脚本仍显式固定 `DEVELOPER_DIR` |
| Swift | 6.3.3 |
| 系统 Python | 3.14.6，不用于项目后端 |
| Python 3.12 | `backend/.venv/` 已建立，解释器为3.12.15（2026-10-23按固定哈希恢复，依赖恢复中） |
| uv | 0.13.5，本项目工具目录内使用 |
| ffmpeg | `/opt/homebrew/bin/ffmpeg` |

## 已核实的上游能力

- MLX 移植公开支持 0.6B、1.7B、4-bit、8-bit、长音频分块、字词级时间戳和流式路径。
- 非 WAV 音频及视频依赖 FFmpeg；WAV 有原生快速路径。
- 公开输出包括 TXT、JSON、SRT、VTT、TSV。
- 字词级时间戳由独立 `Qwen/Qwen3-ForcedAligner-0.6B` 提供；日语和韩语需要额外对齐依赖。
- 上述为上游公开说明，不等于已在目标 M5 Air 上完成本项目验证。

来源：

- https://github.com/moona3k/mlx-qwen3-asr
- https://github.com/QwenLM/Qwen3-ASR
- https://ffmpeg.org/ffmpeg-formats.html

## 歌词打轴与ニコカラ评估

- Windows 11 x64 上，「ニコカラメーカー 3 + RhythmicaLyrics」已覆盖传统ニコカラ的歌词时间标签、ルビ、ワイプ、样式预览和视频输出，没必要重复开发同等工具。
- ニコカラメーカー 3 官方明确不支持 Arm，因此不能把当前 M5 Mac 的 Windows 11 ARM 虚拟机视为可靠替代。
- Aegisub 3.4.2 提供 macOS 安装包，可从视频读取音轨、逐行/逐音节打轴、处理 furigana 与 karaoke effect，并导出 ASS；最终烧录仍需 mpv、HandBrake 或 FFmpeg。
- 本次检索未发现 Apple Silicon macOS 上同时集成自动 ASR、版本历史、歌词精细打轴、ワイプ预览和成片输出的一体化工具。
- 已确认 MVP 后开发完整独立工作区；「ニコカラメーカー 3 + RhythmicaLyrics」只作为功能基准和交互参考，不作为当前 M5 Mac 的可用替代。
- 详细评估：`docs/KARAOKE_AUTHORING_ASSESSMENT.md`。

## 当前风险

1. 第四轮原生复测已确认波形和长日语文件转录可完成；最新 C 全宽时间轴、自然边界分段、完整结构编辑、工程重关联、应用命令、快捷键设置展开和文件图标仍需最新二进制集中人工复测。菜单栏图标、全局快捷键注册、麦克风权限和真实实时会话也仍待验证。
2. 目标机器可用内存较少，首次验证必须从 0.6B 开始，且避免 ASR 与 ForcedAligner 同时驻留。
3. 尚无用户真实上海话、沪普混说、日语和韩语样本，不能验证实际准确率及字词边界质量。
4. 0.6B低内存候选已固定为8-bit解码器/BF16编码器的预量化权重，来源及当前运行时兼容证据见MODEL_RESOURCE_PLAN.md；本机峰值资源、流式路径与同样本输出仍待验证。
5. 应用级逐块即时输出和监督取消已通过 mock 分块、真实 FFmpeg 裁切和真实睡眠 worker 信号测试；真实 MLX worker 的取消响应、长媒体接缝质量和多段字幕单调性仍待人工与长样本验证。
6. 开发期 Swift/Python 子进程定位、JSONL 事件桥和 SQLite 数据层已验证；发布版 App 打包、后端捆绑与持久书签跨重启恢复仍需最终验证。
7. 全局 `xcode-select` 已永久切换到 `/Applications/Xcode.app/Contents/Developer`，`xcrun` 可直接找到 XCTest；Swift 测试无需再前置 `DEVELOPER_DIR`。
8. Aegisub 3.4.2 在目标 M5/macOS 26.6 上的实际运行和视频解码兼容性尚未试装验证。

## 当前待决事项

- 尚无用户真实普通话、上海话/沪普混说、英语、日语、韩语和含音轨视频样本；当前仅完成本地合成英文烟雾测试。
- 段落、句子、字词结构编辑、历史预览、备注、多音轨选择和兼容播放已有代码；真实容器和原生操作仍待验收。
- 自动人声分离或 off-vocal 制作是否属于未来ニコカラ范围。
- 文件转录后自动生成字词时间已默认开启并可关闭；关闭时保留手动生成入口。

## 尚未完成的真实验证

- 真实麦克风原格式录音、长录音、暂停后尾帧、压缩转换与原生录音管理。
- 低内存8-bit可信权重准备、本机资源和质量；高精度1.7B目标语言与资源验证。本轮已允许下载和加载，按串行与空间条件逐步验证；不做本机整套量化。
- 多轨不同编码、晚开始音轨、原生视频组合与PCM回退时间轴；不能用模拟命令断言代替音画同步验收。
- 新源码release打包及六个工作区的真实交互验收。当前App包与已验证源码不同。

## 下一步

1. 资源紧张期间只使用`run_lightweight_checks.py`明确白名单，先查看最近报告与工作区状态，不默认执行完整MVP。
2. 资源条件允许并调整当前「不实际调用模型」约束后，再由用户决定补齐所需权重，按`MANUAL_ACCEPTANCE.md`执行真实素材、麦克风、长文件和原生操作。
3. 验收前按打包脚本生成新release包并核验源码提交号；ASS/视频继续披露高级样式降级。CLI已获允许提前实施，不再等待原生验收才开始写代码。

## 验证记录

- 2026-08-30 响应式与波形跟随复修：窄窗口改为独立导航弹层，右侧检查栏按钮移到结果栏时间戳开关右侧，转录范围延后到 520 pt 才换行；播放键使用突出样式。4.773061 秒烟雾音频的初始全长波形由 160 点提高到 4,774 点，保留后端 1,000 Hz 分析细节；旧缓存因密度不足不会命中新请求。缩放改为围绕当前预览中心，放大播放按 10%～85% 安全区离散翻页，不再逐帧追赶播放头。采样策略测试 1/1、播放器占用同一文件时的真实 FFmpeg 高分辨率导入测试 1/1 通过；生产 Swift 编译、`git diff --check`、单线程 release 构建、Bundle 提交号/可执行名/Bundle ID、严格签名和三秒启动烟雾均通过。窗口断点、导航弹层、波形观感和播放翻页仍需按 `docs/MANUAL_ACCEPTANCE.md` 进行原生视觉与手感验收。

- 2026-08-30 ニコカラ代码接入：新增工程 v2、SQLite 歌词工作副本/修订、独立原生工作区、TXT/LRC/ASS/JSON 导入、ASS/增强 LRC/JSON 导出和 FFmpeg/libass 成片；新增 Swift 4 项与 Python 4 项回归文件。按用户要求未执行测试、构建、真实 FFmpeg 或原生交互；相关 Swift/Python 文件语言服务静态诊断均为零。该记录不等于编译、测试、视觉或成片通过。

- 2026-08-30 最新原生验收修复：Swift 统一导入、工程兼容、结构覆盖和应用命令定向 15/15 通过；其中 TXT/带时间 TXT/TSV/JSON/SRT/VTT 解析 5/5，SQLite「只替换可用结构」集成测试通过，`.asrproj` 后缀有独立回归。生产 UI 编译、静态需求契约和 `git diff --check` 通过。资源为 tight 时使用单线程完成 release App 构建；`dist/Multi-ASR.app` 通过严格签名、Bundle ID `local.multi-asr.app` 和三秒启动烟雾。播放控制位置、全范围把手、统一文件选择/拖拽、替换前保存确认及三个全宽工作区仍需用户原生复验。

- 2026-08-30 第二轮整批实现：Swift 全量 47/47 通过，覆盖真实后端波形/转录、取消、SQLite 迁移、工程 JSON、原生导出控件、应用命令、快捷键录入崩溃回归、模型下载策略、局部字词失效和结构编辑。后端全量 43/43 通过，覆盖停顿优先、无边界整段保留、模型句子边界、原时间轴、波形峰值协议和取消。单线程 release App 构建、严格签名、Bundle ID 和三秒启动烟雾通过；`git diff --check` 通过。原生视觉与菜单交互仍按 D-025 由用户集中验收。

- 2026-08-30 第一轮验收修复第二批：后端波形、导出与模型删除定向回归 18/18 通过，Python `py_compile` 与 `git diff --check` 通过；Swift 偏好、分句、导出命名、快捷键、长音频策略与自动对齐定向测试 13/13 通过，生产 debug build 通过。轻量假后端自动对齐集成测试验证了任务启动设置快照和转录锁释放后才获取对齐锁。资源为 tight 时使用 `--jobs 1` 完成 release App 打包（7.40 秒）；`dist/Multi-ASR.app` 通过严格签名校验，Bundle ID 为 `local.multi-asr.app`，签名为 ad-hoc。原生保存面板、物理按键、三次窗口重开和真实 12 小时文件留待一次集中人工验收。

- 2026-08-30 第一轮验收修复第一批：后端波形 4 个测试通过，覆盖指定时间窗口、32,768 点上限和 12 小时动态分析率；Swift 偏好、句子投影、快捷键与时间轴策略定向测试 9/9 通过。菜单栏具名 Window 恢复、自适应时间轴按钮、共享偏好和自动对齐接线完成后，单线程 `swift build` 通过；相关静态诊断为零。真实 12 小时媒体和关闭/重开三次的原生视觉交互留待用户集中验收。

- 2026-08-29 用户完成全局 Xcode 永久切换；`xcode-select -p` 返回 `/Applications/Xcode.app/Contents/Developer`，`xcrun --find xctest` 成功。不设置 `DEVELOPER_DIR` 直接运行本轮 5 个定向 Swift 回归，全部通过，0 失败。

- 2026-08-29 方案 A 时间轴里程碑：5 个生产 Swift 文件静态诊断为零；生产 debug 构建通过。使用已安装完整 Xcode 的 `DEVELOPER_DIR` 后，5 个定向 Swift 回归全部通过，覆盖默认快捷键唯一性、指定缩放与百分比跳转键位、恢复默认冲突、全角时间归一化及长音频采样密度。单线程 release App 在 7.03 秒内重新构建并通过临时签名、严格签名校验和 `Info.plist` 校验。最终 mockup 已通过 HTML 解析和 Playwright 实际渲染，连续波形、缩放行、视窗滑杆、播放控件与结果切换无重叠或截断；原生 App 交互仍按 D-025 留待用户集中验收。

- 2026-08-29 第四轮原生复测确认非交互 FFmpeg 修复后长日语文件可完成转录；完成保存时出现 `UNIQUE constraint failed: segments.id`。源码核实 `segments.id` 与 `word_timings.id` 均为全库主键，而 App 使用任务内重复的「序号＋开始时间」生成 ID；现改为 UUID。文件工作台显式传入 `--chunk-seconds 30`，未分配快捷键不再显示候选默认组合，文件修订行可恢复并返回文件工作台，文件转录图标改为稳定的 `doc.text`。四个修改文件无静态诊断，单线程生产 `swift build` 0.15 秒通过。新增轻量回归覆盖任务中段落可见、30 秒参数和跨文档 ID；首次测试在 45 秒全量编译阶段被外层超时终止，增量重跑发现当前 Command Line Tools 缺少 `XCTest.swiftmodule`，测试体尚未执行，不能写成测试通过。
- 2026-08-29 第三轮 GUI 复测显示「波形读取超时」。同一 4.773 秒 AIFF 的 Python `waveform.extract` 1.173 秒通过，真实 Swift BackendClient 0.473 秒通过，PlaybackController 已打开同一文件时的 AppViewModel 波形路径 0.764 秒通过，排除文件、解码、进程桥和播放器只读占用。GUI 与测试的剩余差异为 FFmpeg 继承交互式 stdin；波形提取和转录选区裁切均新增 `-nostdin` 与 `stdin=DEVNULL`。相关后端测试 6/6 通过，并显式断言非交互参数；GUI 结果仍待用户复测。
- 2026-08-29 第二轮人工复测确认五工作区已可切换、文件转录取消可在数秒内恢复；但取消后波形仍长期停留在「正在读取波形」，证明 UI 曾允许 `waveform.extract` 与 MLX 转录并发。现规定波形读取期间 `canTranscribe == false`，波形成功、失败或 15 秒超时后才进入「准备就绪」；延迟 0.6 秒波形夹具回归 1/1 通过，测试耗时 0.745 秒，debug App 已重新链接。该轻量改动未重复加载真实模型，沿用上一轮真实取消和完整转录结果。
- 2026-08-29 用户首轮 A/B/C 验收发现：后端入口因错误导入 `collections.abc.TextIO` 全面失败；最新 Swift 源码存在 `UnsafeAudioBufferListPointer` 编译错误；旧 debug 进程中工作区、菜单栏、标题栏、播放按钮、紧凑时间、导出格式和启动取消均不可接受。修复后 `doctor`、`model.list`、`file.probe` 通过，后端 28/28 通过；单线程 `swift build --disable-sandbox` 通过。真实取消测试首次复现 10 秒收不到 `transcription.started`，确认 `FileHandle.read(upToCount:)` 延迟 JSONL 事件；普通和实时桥改为 `availableData` 后，取消夹具从约 1.28 秒降至 0.033 秒，真实 0.6B AppViewModel 启动取消 0.571 秒通过并释放任务锁，完整 4.773 秒转录 3.382 秒通过。清理遗留测试 worker 后可用内存由约 2.5 GB 回升到 5.0 GB。阶段 B 原生界面和阶段 C 麦克风实时闭环仍待最新二进制人工复测。
- 2026-08-29 新增模块按用户要求未运行测试、构建、麦克风、真实模型或原生交互；语言服务对实时后端、实时 ViewModel、麦克风、快捷键、运行时、工作区、ContentView、AppViewModel、TranscriptStore 和 CLI 未报告静态诊断，`git diff --check` 通过。该记录不等于编译或运行通过。
- 统一 MVP 检查 `/Users/kion_ct/Documents/Dev/Multi-ASR/scripts/run_mvp_checks.py` 全部通过：后端 28/28，Swift 12/12，release `.app` 打包和三秒启动烟雾均通过；各阶段分别设置 45、120、120、15 秒硬超时并在超时时清理进程组。
- 真实 AppViewModel 路径（导入→探测→160 点波形→模型目录→0.6B 转录→持久化）2.601 秒通过；直接 Swift BackendClient→Python 监督进程→0.6B MLX 路径 1.958 秒通过。
- 合成格式矩阵覆盖 WAV、AIFF、FLAC、MP3、M4A、OGG/Opus 和含音轨 MP4；六种导出覆盖纯 TXT、段落时间 TXT、TSV、JSON、SRT、VTT。
- 最终机器可读报告：`data/results/mvp-check-latest.json`。
- Swift 后端桥定向测试已实际调用项目内 Python 环境的 `model.list`，断言 0.6B ASR 为 `available`、`smoke_passed`：1 个测试通过，耗时 0.170 秒；原生 App 运行烟雾也持续 3 秒无崩溃。
- 接入真实 `file.probe`、模型目录和转录事件后的 SwiftUI App 串行 debug build：通过，耗时 1.93 秒。
- 本轮仍未提供 Computer Use 工具，因此上述运行烟雾不构成原生窗口视觉验收。
- AVFoundation 播放与活动段同步接入后，Swift 串行 debug build 通过，耗时 3.59 秒；活动段与真实 JSONL 桥 2 个定向测试全部通过，耗时 0.170 秒。
- 按 D-025，本轮不单独请求人工视觉检查；与 SQLite 历史和应用内导出完成后的工作台集中验收合并。
- SQLite 接入后 Swift 串行 debug build 通过，耗时 2.81 秒；工作副本/恢复、活动段和真实后端桥 3 个定向测试全部通过，耗时 0.164 秒。
- SQLite 定向测试证明恢复旧版本会新增「恢复版本」、保留原修订，并在重新打开同一文档时读取已恢复正文；默认数据库迁移后的 App 三秒运行烟雾通过。
- 应用分块与取消接入后，全部 24 个轻量后端测试通过，耗时 0.555 秒；覆盖 3 个应用分块即时事件、完整选区进度、原时间轴、SIGTERM 事件和 130 退出码。
- 4 个 Swift 定向测试全部通过，耗时 1.463 秒；真实临时 Python 子进程收到取消并返回 `transcription.canceled`。取消夹具已限制为最多 1 秒，避免回归时测试无限等待。
- 当前资源余量约 3 GB，未加载 0.6B MLX 做真实多块推理；不能把 mock 分块测试视为长媒体接缝或准确率验证。
- 应用内对齐与导出接入后，8 个 Swift 定向测试全部通过，耗时 1.615 秒；覆盖字词持久化/失效、合法零时长字词、编辑正文导出和真实 Swift→Python 五格式写入。
- 真实 Swift→Python 导出测试生成 TXT、TSV、JSON、SRT、VTT 五个文件并确认全部存在；已有默认 SQLite 数据库新增 `word_timings` 表后的 App 三秒运行烟雾通过。
- 本轮未在低内存状态重复加载 ForcedAligner；应用内调用参数与事件解析已编译，后端 ForcedAligner 的真实 10 词验证沿用既有独立进程结果，仍不代表目标语言准确率。
- 文件导入与应用激活修复后，8 个 Swift 测试全部通过；从 Bash 启动 debug 可执行文件后，NSWorkspace 实测前台应用为 `MultiASRApp`。拖拽目标高亮与 Finder 实际投放仍由用户在集中验收中确认。
- 本轮倍速定向测试通过（0.010 秒），Swift→Python 取消测试通过（1.327 秒）；Python 分块与监督取消测试共 6 项通过，真实监督器在 0.104 秒测试内结束 30 秒睡眠 worker。受低内存限制未重新加载 0.6B MLX，真实转录完成与取消仍由下一轮集中验收确认。
- 基线文档及原始 mockup 文件存在性检查：通过。
- 原始三方案 HTML 解析与本地 HTTP：通过。
- Playwright MCP 在 1440×900 深色模式下实际渲染原始三套方案：通过。
- 原始三方案浏览器控制台：0 个错误、0 个警告。
- 文件优先 `selected-b-file-first.html`：HTML 解析、README 链接和关键需求检查通过；本地 HTTP 返回 200。
- 本轮 Playwright MCP 仍返回 `agent-act-not-authorized`；macOS 应用改动授权不等于 KiroCrew Browser Mode 授权，未绕过。
- Chrome headless 使用全新临时配置和禁用 GPU 后仍以 `Trace/BPT trap: 5` 退出，确认不是页面代码导致。
- 改用 macOS 自带 WebKit 在 1440×900 离屏渲染成功，并实际检查截图。
- 首次截图发现播放条 7 列承载 8 个控件，导致倍速按钮换行；已改为 8 列并复查通过。
- 最终视觉检查：波形选区、活动段、时间戳、播放条、模型、导出和版本历史均清晰，无可见截断或重叠。
- 后端 `doctor` 语法检查、2 个定向单元测试和 JSONL 烟雾测试：通过。
- `scripts/bootstrap_backend.sh` 已成功建立 `backend/.venv/`，安装锁定依赖并生成 `backend/uv.lock`；未下载模型权重。
- 当前诊断结果：Python 3.12.13、arm64、`/opt/homebrew/bin/ffmpeg`、`mlx-qwen3-asr==0.3.5` 全部通过，`ready:true`、`modelLoaded:false`。
- `file.probe` 已通过真实生成 WAV、带空格和非 ASCII 路径、含音轨 MP4、单行 JSONL 及缺失文件结构化错误测试。
- 使用新虚拟环境运行全部 6 个后端定向单元测试：通过。

- `model.list` 已固定 0.6B、1.7B 和 ForcedAligner 的官方来源、revision、预计体积与本地状态；3 个定向测试通过。
- `model.download` 已通过固定 revision、幂等跳过和未知模型结构化错误测试；官方 0.6B FP16 下载完成，实际目录约 1.88 GB，`model.list` 返回 `available`。
- `transcription.start` 已通过选区偏移、无效范围和真实 FFmpeg 裁切的 3 个定向测试。
- macOS Albert 合成 AIFF 全段真实转录：4.773 秒音频，7.243 秒完成，事件链完整、未截断；文本未完全匹配，不作为准确率验证。
- 同一 AIFF 的 1.0～4.0 秒真实选区转录：1.945 秒完成，段落返回原文件 1.0～4.0 秒时间轴；截断句首后文本明显失真。
- 原始结果留档：`data/results/2026-08-28-backend-smoke.json`；样本可由 `scripts/generate_smoke_audio.sh` 重建。

- Qwen3-ForcedAligner-0.6B 固定 revision 已下载，实际目录约 1.84 GB；英文 10 词真实对齐用时 3.563 秒，时间单调且位于音频范围内。
- 真实对齐结果包含一个合法零时长字母边界 `R: 1.600～1.600`；TSV 保留该数据，不伪造时长。
- 已从 `uv.lock` 安装 `nagisa==0.3.0`、`soynlp==0.0.493` 及锁定传递依赖，支持后续日语/韩语对齐验证。
- `export.write` 4 个定向测试通过；首次发现并修复选区偏移后的浮点噪声。
- 使用真实对齐结果生成 TXT、TSV、JSON、SRT、VTT 全部成功；SRT 为 `00:00:00,000 --> 00:00:04,773`。
- 新增对齐与导出后，全部 22 个后端测试通过，耗时 0.529 秒。
- SwiftUI App 使用 Xcode 26.6、Swift 6.3.3、macOS 26 target 串行 debug build：通过，耗时 6.78 秒。
- SwiftPM 默认构建沙盒在当前环境返回 `sandbox_apply: Operation not permitted`；项目无依赖和插件，使用官方 `--disable-sandbox` 后编译通过。
- 当前会话未提供 Computer Use 工具，尚未实际截图核对原生窗口；不能把编译通过视为视觉验收完成。

- 2026-08-30 第五轮原生反馈修复：完成短窗口密集重采样、三窗口预取与内存/磁盘波形缓存、30 Hz 播放头、精细滚轮/触控板/捏合手势、10%～85% 安全区、受限跟随速度、overview 把手中心/高度/命中统一、持久纵向布局、可折叠文件 inspector、句子/字词独立编辑和结构菜单、重转录保存确认、等宽时间字体、菜单快捷键、应用名称及可核验启动指引。Swift 单线程 debug build 通过；Python 波形/歌词 10/10、Swift 歌词工程/工程兼容 9/9 通过。原生视觉、精细触控方向、窄宽悬浮和真实连续拖动仍需按修订后的 `docs/MANUAL_ACCEPTANCE.md` 集中验收。

## 2026-08-30 原生交互与歌手配色增强验证

- 极窄结果栏工具行改为占满宽度并左对齐；时间轴只反转垂直滚轮缩放，横向与 Shift 平移逻辑未改。
- 句子/字词时间按钮统一按压样式；字词卡片只有文字本身进入编辑，其他区域仍定位播放。
- 歌词三组原生 SplitView 分隔器增加横向或纵向可见把手。
- 歌手样式模型、v3 兼容迁移、默认未唱色、渐变往返、自动配色及重算 undo/redo 已通过 `KaraokeDocumentTests` 7 项测试。
- 文件转录语义撤销已通过 `WorkbenchEditingTests` 5 项测试，覆盖正文、字词正文、句子时间、插入、合并和 redo；应用命令映射通过 `ApplicationCommandTests` 3 项测试。
- 后端 `tests/backend/test_karaoke.py` 通过标准库 `unittest` 5 项测试，验证 ASS 渐变代表色、描边、阴影和降级注释。
- `swift test --disable-sandbox --jobs 1 --filter WorkbenchEditingTests` 已完成一次无警告增量构建；`swift build --disable-sandbox --jobs 1` 通过。release 打包流程已验证：`package_app.sh` 成功，Bundle 的 `MultiASRSourceRevision` 与构建时 HEAD 一致，`CFBundleExecutable` 为 `Multi-ASR`，Bundle ID 为 `local.multi-asr.app`，严格签名和三秒启动烟雾通过。
- 新用户可用性审查已修复两项阻塞：主色支持逐字输入并只在合法值提交；ASS/MP4/MOV 在输出卡片和保存面板前明确显示降级范围。歌词打轴仍以宽工作区为主，极窄窗口的专用单栏编排未在本轮引入，避免破坏现有 SplitView autosave；列入人工验收观察项。

## 2026-08-30 视频一站式歌词工作流

- 歌词工作区可直接导入或更换视频；无歌词时仍显示 AVPlayer 画面、播放/跳转控制和下一步操作。
- 同一视频媒体直接进入现有文件转录体系，不生成中间音频副本；媒体探测确认音轨后才启用「转录视频音轨」。
- 更换视频先做 `file.probe`，失败不破坏旧播放器、歌词或转录状态；歌词区更换视频保留当前歌词并附着到新媒体记录。
- `documentID` 变化时统一执行「附着待处理歌词」或「载入该媒体已有歌词」，不再同时竞争。
- 从转录重新生成会保留歌手高级配色、字幕样式和预览设置；覆盖已有手工歌词前显示确认。
- 本机 FFmpeg 8.1.2 没有 `ass` filter。后端已实测自动使用 SVG/TGA/qtrle 回退并成功生成 H.264/AAC MP4；测试确认成片包含视频流、音轨、可见日文字幕，且同一演唱单元内已唱色像素随时间增加。
- 一站式视频里程碑已完成 release 打包验证：Bundle 修订与构建时 HEAD 一致，严格签名、Bundle 元数据和三秒启动烟雾通过；最终文档提交后需按同一流程增量重打包。
