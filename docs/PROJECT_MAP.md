# Multi-ASR 项目地图

更新日期：2026-10-28

## 协作入口

新会话或其他 Agent 开始工作前，依次阅读：

1. `README.md`
2. `docs/PROJECT_CHARTER.md`
3. `docs/DECISIONS.md`
4. `docs/STATUS.md`
5. `docs/FILE_TRANSCRIPTION_SPEC.md`
6. `docs/REALTIME_TRANSCRIPTION_SPEC.md`
7. `docs/DEFERRED_ACCEPTANCE_PLAN.md`
8. 处理歌词或ニコカラ范围时阅读 `docs/KARAOKE_AUTHORING_ASSESSMENT.md`
9. 本文件
10. 最新稳定性与兼容性工作阅读`docs/OPTIMIZATION_REVIEW.md`，验证证据在`data/results/lightweight-check-*.json`。
11. 功能补齐进展与中断恢复阅读`docs/IMPLEMENTATION_PROGRESS.md`，历史汇总为`data/results/feature-implementation-20261015.json`。
12. 快速结果见`data/results/current-stage-completion-20261024.json`。本轮恢复优先阅读`docs/ACCEPTANCE_PROGRESS.md`收口段、`docs/DISK_USAGE_AUDIT.md`和`data/results/acceptance-summary-20261024.json`，不要从历史下载/未验记录推断当前状态。
13. 10月28日无窗口收尾已完成，优先阅读`docs/HEADLESS_PROGRESS.md`与`data/results/headless-completion-20261028.json`，再看Git状态和原始报告；432项限定回归及同源码包验证通过，本阶段未启动App或操作屏幕。

## 目录规划

| 路径 | 职责 | 当前状态 |
|---|---|---|
| `app/` | SwiftUI macOS 文件、实时、歌词打轴、历史、模型和设置工作区 | 六个工作区已接入；主要短流程原生通过，真实未覆盖边界见当前验收进度 |
| `app/Sources/MultiASRApp/ProjectDocument.swift` | `multi-asr-project` v3、v1/v2/legacy JSON兼容、媒体重关联和可选歌词工程 | 已建立 |
| `app/Sources/MultiASRApp/KaraokeDocument.swift` | 歌词行、演唱单元、ルビ、歌手、样式及 TXT/LRC/ASS/JSON 导入 | 已接入 |
| `app/Sources/MultiASRApp/KaraokeViewModel.swift` | 歌词结构编辑、自动保存、修订、字幕导出和成片任务 | 已接入 |
| `app/Sources/MultiASRApp/KaraokeWorkspaceView.swift` | 预览主导的歌词打轴原生工作区 | 已完成歌词JSON/视频关联与半屏滚动原生复验 |
| `app/Sources/MultiASRApp/WorkbenchProjectEditing.swift` | 段落/句子/字词时间修改、结构菜单和工程保存/导入接线 | 已建立 |
| `app/Sources/MultiASRApp/WorkbenchSupportViews.swift` | 滚轮检测、时间边界编辑和低矮整体波形双端视窗 | 已建立 |
| `app/Sources/MultiASRApp/TranscriptImport.swift` | TXT、带时间 TXT、TSV、JSON、SRT、VTT 自动识别与可用结构覆盖 | 已建立并有格式回归测试 |
| `app/Sources/MultiASRApp/RealtimeRecording.swift` | 原格式WAV母版、录音元数据、可恢复母版迁移 | 合成回归及4.300秒真实WAV暂停/继续/正常停止通过 |
| `app/Sources/MultiASRApp/RealtimeRecordingHistoryActions.swift` | 历史录音状态、Finder定位、格式转换与取消 | 已接入，原生操作待验收 |
| `app/Sources/MultiASRApp/RevisionComparison.swift` | 只读段落差异、句词归属与未保存正文覆盖 | 定向回归通过 |
| `app/Sources/MultiASRApp/RevisionHistoryView.swift` | 预览后明确恢复、版本备注和差异统计 | 两入口版本预览/备注/恢复原生通过 |
| `backend/` | Python 3.12 MLX 文件/实时转录、时间对齐与模型管理 | 已建立文件与实时监督 worker、波形、字词对齐和六种导出；短流式与短录音通过，长期真实质量待验 |
| `backend/pyproject.toml` | 后端 Python 版本与精确依赖清单 | 已建立 |
| `backend/uv.lock` | 可复现的后端依赖锁文件 | 已建立 |
| `backend/model_catalog.json` | 固定模型来源、revision、体积、能力和本地目录 | 已建立 |
| `backend/src/multi_asr_backend/` | JSONL 子进程入口、运行环境诊断、媒体探测、模型状态及歌词输出 | 已建立 |
| `backend/src/multi_asr_backend/karaoke.py` | ASS/LRC/JSON 导出与 FFmpeg/libass、SVG/qtrle 回退视频成片 | 已接入，轻量真实成片通过，待用户素材验收 |
| `backend/src/multi_asr_backend/recording.py` | 无模型录音转换、保留母版、原子发布、取消和结构化错误 | 模拟回归通过，未执行实际编码 |
| `backend/src/multi_asr_backend/cli.py` | 公开CLI别名、JSONL、退出码、取消和计划检查 | 不自动安装或下载 |
| `backend/src/multi_asr_backend/project_commands.py` | 无模型的版本化工程、文本导入、JSON Patch和原子输出 | 轻量夹具验证 |
| `backend/src/multi_asr_backend/output_transactions.py` | 同卷完整文件发布、禁止覆盖时的原子独占写入 | 共用于转录与歌词输出 |
| `app/Sources/MultiASRApp/PlaybackPreparation.swift` | 可取消的兼容PCM准备与元数据缓存 | 不读取整段源文件计算哈希 |
| `app/Sources/MultiASRApp/ModelSelectionPolicy.swift` | 档位、本地可用与验证状态、压力和明确确认 | 不虚构模型资源或质量 |
| `docs/CLI.md` | 用户CLI命令、工程编辑和运行边界 | 已建立 |
| `docs/` | 项目章程、决策、状态和功能规格 | 已建立 |
| `docs/OPTIMIZATION_REVIEW.md` | 当前实现与预期差异、稳定性修复、验证范围和中断恢复入口 | 历史基线与10月28日当前差异分开记录 |
| `docs/HEADLESS_PROGRESS.md` | 无窗口收尾任务、原始验证与恢复入口 | 避免窗口焦点、模型加载与高资源动作 |
| `docs/IMPLEMENTATION_PROGRESS.md` | 完整形态功能补齐设计、责任边界、验证与恢复入口 | 实时录音、历史预览与输入校验已留档 |
| `docs/BACKEND_PROTOCOL.md` | SwiftUI 与 Python 的逐行 JSON 子进程协议 | 已建立 |
| `docs/FILE_TRANSCRIPTION_SPEC.md` | 文件选区、播放同步、时间戳、导出、编辑与历史规格 | 已建立 |
| `docs/REALTIME_TRANSCRIPTION_SPEC.md` | 麦克风采集、流式状态、语言切换、实时历史和菜单栏规格 | 已建立 |
| `docs/DEFERRED_ACCEPTANCE_PLAN.md` | 用户回来后的分阶段硬超时验收顺序 | 已建立 |
| `docs/MANUAL_ACCEPTANCE.md` | 原生工作台导入、播放、转录、编辑、对齐与导出集中人工验收 | 首轮问题已修复，待用户复验 |
| `docs/LOCAL_APP.md` | 本机 `.app` 构建、运行条件和统一检查说明 | 已建立 |
| `docs/KARAOKE_AUTHORING_ASSESSMENT.md` | 歌词打轴、ニコカラ现有工具与自研边界评估 | 已建立 |
| `docs/KARAOKE_AUTHORING_SPEC.md` | 独立歌词工作区、数据、时间、格式、预览与完成标准 | 实施基线 |
| `docs/mockups/karaoke-workspace-options.html` | 三种歌词工作区方案；方案 B 已采用 | 已建立 |
| `docs/DESIGN_SYSTEM.md` | Liquid Glass、色彩、回退与可访问性规范 | 已建立 |
| `docs/MODEL_STRATEGY.md` | 模型目录、显示规则和未来换模流程 | 已建立 |
| `docs/mockups/selected-b-file-first.html` | 当前文件优先方案 B 视觉规格 | 已建立 |
| `docs/mockups/` | 原始方案比较与较早视觉迭代 | 已建立 |
| `scripts/` | 环境检查、模型准备、打包和统一测试 | 已建立后端初始化、烟雾音频、MVP 硬超时检查和本机 App 打包 |
| `backend/python-runtime.json` | 独立CPython固定来源和SHA256 | 本机迁移完成，运行时不进入Git |
| `scripts/bootstrap_runtime.py` | 校验/安全解包、自有解释器关联、小文件归档与回滚 | 保留依赖，不下载模型 |
| `scripts/summarize_lightweight_checks.py` | 从明确通过的报告生成测试数及源码哈希快照 | 不执行检查或加载模型 |
| `scripts/run_lightweight_checks.py` | 无模型、无App启动的定向串行回归，含硬超时和逐阶段报告 | 资源紧张时的验证入口 |
| `backend/src/multi_asr_backend/local_streaming_session.py` | 锁定0.3.5的离线流式收尾适配 | 复用本地模型/分词器，升级依赖前须重新核对私有helper |
| `scripts/run_model_acceptance.py` / `scripts/run_media_acceptance.py` | 明确阶段、短样本及硬超时的真实流程验收 | 已完成阶段见当前汇总，不默认重跑 |
| `scripts/acceptance_runner.py` | 源码指纹、私有子进程监督及原子报告 | 验收入口共享基础 |
| `scripts/summarize_current_acceptance.py` | 只读汇总已有证据和源码关系 | 不加载模型或推断整体通过 |
| `scripts/audit_disk_usage.py` | 项目及Git对象元数据审计 | 不读取权重内容或执行清理 |
| `tests/` | 后端、协议、导出、数据层与应用测试 | 后端诊断、媒体、模型、转录、对齐和导出测试已建立 |
| `data/` | 测试媒体说明、格式矩阵、测试结果与可追溯数据 | 准备说明和首次真实转录、对齐、导出结果已建立 |
| `data/private/` | 用户本机私有测试音频与视频，不进入 Git | 待用户按需放入 |
| `outputs/` | 本机生成的转录与导出结果，不进入 Git | 运行时创建 |
| `models/` | 本机模型权重，不进入Git | 当前状态以models list为准；历史下载及烟雾记录不证明现存权重 |
| `__deprecated/` | 废弃但不直接删除的项目文件 | 需要时创建 |

## 预期组件

### 原生应用

- 文件导入、媒体探测和时间范围选择
- 波形、播放头、倍速和段首/段尾控制
- 转录段落与播放位置双向同步
- 自动滚动与手动暂停跟随
- 转录文字编辑、自动保存、修订历史和恢复
- 时间戳显示、精度设置和多格式导出
- 模型选择、下载状态和内存压力提示
- 实时转录、麦克风控制、确认/临时结果和分段语言重判
- 菜单栏快速面板、实时历史和可配置全局快捷键
- MVP 后「歌词打轴 / ニコカラ」独立工作区；参考成熟 Windows 工具流程，面向 Apple Silicon macOS 实现

### 本地识别进程

- 统一模型生命周期和单模型驻留
- FFmpeg 格式归一化、范围裁切与 PCM 输入
- 文件分块、自动语言识别和逐段结果
- ForcedAligner 时间对齐
- 结构化事件、进度、错误与资源状态报告
- 后续流式状态

### 本地数据层

- 文档和持久文件访问引用
- 转录任务、段落和字词时间
- 当前工作副本
- 不可变修订版本和恢复记录
- 导出设置
- 时间层级避免封死，为未来歌词词、音节时间保留扩展空间

### 进程协议

计划使用逐行结构化消息。协议必须覆盖：

- 启动和健康检查
- 列出模型
- 下载、加载和卸载模型
- 探测文件、音轨、时长和格式
- 创建选区转录任务、暂停、取消和读取进度
- 分块文字、语言、段落时间与字词时间
- 时间对齐状态
- 后续开始、输入音频和结束流式会话
- 内存与错误状态

协议格式将在命令行文件原型验证后写入独立文档。


## 当前源码验收与磁盘控制

- 最新进度与恢复命令：docs/ACCEPTANCE_PROGRESS.md。
- 目录/Git大文件审计与净节省边界：docs/DISK_USAGE_AUDIT.md；复现脚本scripts/audit_disk_usage.py。
- 固定模型来源、精确大小与验证边界：docs/MODEL_RESOURCE_PLAN.md。
- 模型分阶段真实流程：scripts/run_model_acceptance.py；短媒体真实解码/成片：scripts/run_media_acceptance.py。
- 本地流式收尾适配：backend/src/multi_asr_backend/local_streaming_session.py；固定运行时升级边界见docs/DECISIONS.md的D-065。
- 只读验收总表：scripts/summarize_current_acceptance.py，生成data/results/acceptance-summary-20261023.json；按最新尝试展示失败/待验，不挑选历史成功覆盖新失败。
- 完成/失败/超时的唯一原始报告及JSONL：data/results/，模型与可再生媒体本体分别在已忽略的models/、outputs/。
