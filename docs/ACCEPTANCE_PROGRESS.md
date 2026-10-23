# 当前源码验收与空间控制

更新日期：2026-10-23（Asia/Singapore）

## 授权与基线

用户允许恢复模型下载、实际运行及上屏测试，要求尽量降低磁盘占用；同时要求审计项目目录与Git历史的大文件、归档/压缩可再生文件、为无需跟踪的文件补充gitignore，并在合适时机提交。初始HEAD为`3e98942`，main领先origin/main9个提交，tracked与untracked均为0；忽略产物不等同于未提交源码。现有用户修改不得覆盖。

初始磁盘可用约38GiB，项目约50MiB；backend/.venv、backend/.runtime、app/.build均已清理，models仅保留约8.6MiB配置与分词器。旧207项报告是2026-10-15历史结果，不能作为本轮当前验收通过。

## 执行顺序

1. 独立审计项目与Git历史，只看文件metadata、大小和可达性；不读或改动.git/ai，不改写历史，不触碰其他工作进程。审计证据保存在data/results，报告在docs/DISK_USAGE_AUDIT.md。
2. 修复验收入口的旧App二进制名、失败不短路与取消清理，避免测试到旧包或遗留子进程。
3. 恢复固定哈希独立Python和锁定依赖；使用已有下载缓存或无额外缓存模式。模型直接下载到单份models目录，先0.6B，再对齐，再按验证与空间条件处理量化/高精度模型。
4. 串行运行短媒体文件、取消、实时会话、转换、选轨和时间轴检查；每阶段设硬超时并留报告。目标语言质量必须有已知参考，不将合成烟雾当成人工素材验收。
5. 构建单份当前release包，核验Info.plist的真实可执行文件及源码提交，再做原生上屏检查。旧可再生产物归档前先说明范围，移动到__deprecated不算空间节省。
6. 所有已验证代码、决策、原始结果分段提交；失败、超时、未知及恢复命令同步记录。

## 当前状态

- 独立Python3.12.15已按固定SHA256恢复，约24MB归档只保留一份；未使用其他应用内部运行时。
- 锁定依赖已恢复31项，使用现有uv缓存与硬链接安装，未源码编译；准备下载耗时38分01秒、安装59.06秒，doctor ready=true且未加载模型。版本/命令/锁文件哈希见dependency-restore-20261023.json。
- release单任务构建成功；23项播放/启动小集最终通过，重跑22.439秒（测试执行1.827秒）。初轮1项失败仅因测试夹具预算不足，生产限制未放宽；失败与成功报告分别保留。新App尚未发布。
- Git大文件审计完成：没有大模型/媒体进入历史，无需历史改写。已补充原子报告临时文件和旧App归档的精确忽略规则，源码/锁文件/完成的证据仍跟踪。
- 已提交68b36f4：固定8-bit解码器/BF16编码器候选，缺失文件单线程直写下载、已知大小与权重SHA256验证。候选仍禁用/未验证。
- 已提交845e325：兼容播放单文件512MiB、缓存1GiB预算及空间预检，CLI允许显式调整单文件上限；歌词编码限制单线程。播放边界已由39项无模型后端小集及23项原生小集覆盖，实际媒体另验。
- 验收入口8项短进程/包元数据回归通过，原始输出见data/results/acceptance-runner-check-20261023.json。报告或文档变更不再把未变化的App源码误判为过期。
- 首轮素材生成872,128字节；实际媒体四阶段随后全部通过，共68项检查。每次输出使用独立目录，正式报告media-acceptance-20261023-213933-684665-04d078b5-all.json内含完整SHA256、命令和原始结果，本次新增3,521,077字节。多轨全局index1/2、晚开始/短音轨的4秒完整时间轴、48kHz双声道WAV/M4A/FLAC与母版不变、MP4/MOV实际字幕像素和源声音均通过；本机真实renderer为svg-overlay。

- 诊断入口已延迟实时依赖导入：缺少numpy时doctor/model.list与纯媒体仍可运行，实时依赖失败返回结构化错误。39项小集通过12.163秒，报告backend-isolation-check-20261023.json。
- 退出与归档保护首轮release编译114.50秒通过，102项无模型原生检查有1项失败：立即保存正文的小测试读回空结构。原始报告lightweight-check-20261023-214650.json保留；已确认是真实保存竞争：迟到的句子时间失效任务把旧整表结构写回，可能覆盖刚保存的正文。正在改为局部更新句子状态，并增加15秒有界退出，防止底层worker挂起导致退出界面永久禁用。修复后先重跑相关小集，再做最终完整限定回归。

## 六组验收状态

| 工作组 | 当前状态 |
|---|---|
| 基础模型恢复 | 依赖与诊断已恢复，固定0.6B权重正在单份目录下载 |
| 模型档位 | 8-bit固定来源与静态兼容已核实，8-bit和1.7B本机流程/资源待验 |
| 真实识别/长文件/资源 | 待环境恢复后串行执行 |
| 实时录音/转换 | 48kHz双声道实际格式转换通过；真实设备、退出归档和失败重试待验 |
| 多轨/兼容播放/歌词成片 | 短媒体真实解码/时间轴/烧录通过，原生播放交互待验 |
| 新App/系统交互 | 旧包仍为d97cf6467934，待修复入口后重建 |

## 验收样本范围

用户已确认本轮暂无指定样本，先完成流程与资源验证。当前只用已知正文的本地合成英文短语和可精确比较的合成音视频；不将其换算成目标语言真实准确率，真实准确率单独保留待验收。

## 恢复入口

先看本文件和docs/DISK_USAGE_AUDIT.md，再看git status、最新分阶段报告和运行中的本任务子进程。下载按已完成文件恢复，不重复下载完整权重；固定Hub版本不保证失败后的单大文件断点续传。不运行旧run_mvp_checks.py直至入口安全修复通过。


## 本轮恢复命令

依赖恢复已结束。以后仅在环境缺失时复用固定锁文件恢复，不在别处复制解释器：

```bash
backend/.runtime/uv-tool/bin/uv sync --project backend --python "$PWD/backend/.venv/bin/python" --frozen --extra aligner --no-dev --link-mode hardlink --no-build
```

模型每次只运行一个显式阶段，下载不加载权重，推理强制离线：

```bash
python3 scripts/run_model_acceptance.py --stage download-base
python3 scripts/run_model_acceptance.py --stage file-base
python3 scripts/run_model_acceptance.py --stage download-aligner
python3 scripts/run_model_acceptance.py --stage align
python3 scripts/run_model_acceptance.py --stage download-low-memory
python3 scripts/run_model_acceptance.py --stage file-low-memory
python3 scripts/run_model_acceptance.py --stage stream-low-memory
```

高精度采用独立1.7B预量化候选qwen3-asr-1.7b-8bit，仍禁用/未验证，避免FP16副本；必须先核对catalog固定版本与启用状态，再运行download-high-accuracy/file-high-accuracy。不把下载成功当作启用验收。每个阶段会在data/results生成唯一报告和原始JSONL，推理180秒、下载900秒硬上限。


## 2026-10-23模型恢复检查点

- 完整依赖已恢复，当前无安装任务。正在运行download-base，开始时间22:03:03，报告model-acceptance-20261023-220303-187537-8e82c321-download-base.json。模型权重未加载；原始stderr仅有公共Hub匿名下载限速提示，不需要用户提供令牌。
- 高精度采用1.7B8-bit解码器/BF16编码器的独立固定候选，未启用；原FP16目录条目保留，不下载重复副本。四套计划必需文件合计7,199,046,497字节，较高精度FP16方案少2,235,277,798字节；这是计划占用差，不能称为本次已释放空间。
- 两套量化候选的精确metadata和未启用状态7项目录回归通过，报告model-catalog-candidates-check-20261023.json。对应主来源摘录保存在model-high-accuracy-candidate-20261023.json，正文未完整留存的部分已明示，不冒充完整原始响应。


## 2026-10-23保存保护与模型首轮实测

- 退出、失败重试和局部句子失效更新已完成，15项定向原生检查最终通过，报告termination-idle-recheck-20261023.json。原来首次正文读回空的真实竞争已修复。编译/下载并发负载下曾有一项既有转换测试的3秒启动等待超时，未放宽生产或测试限制；空闲后复用构建7.831秒通过，测试实际2.541秒。
- download-base通过240.818秒，下载权重仅单份并通过SHA256；file-base通过25.373秒，RSS峰值804,831,232字节，参考与输出不完全一致，明示仅为流程烟雾。下载和推理的原始JSONL/stderr分别留在data/results/model-acceptance-*独立目录。
- download-aligner已通过；真实对齐开始执行。当前新增可选MLX分配器指标，读取已导入运行时，不为诊断/假模型导入MLX；不能将其与RSS相加或视为整机物理内存。
- 153项后端一轮仅取消测试整段含启动耗时超过2秒，现保留2秒实际清理上限并从清理信号时刻计时。随后160项一轮仅新增遥测测试的sys.modules回滚引发NumPy重复导入，正在修正测试隔离，生产遥测未据此放宽。所有失败报告保留。
