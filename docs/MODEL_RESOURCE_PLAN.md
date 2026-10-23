# 模型空间与验证计划

更新日期：2026-10-23

## 采用方案

识别、时间对齐、低内存候选和高精度候选各保留一套本地目录，按顺序下载和验证，避免同时加载多模型。0.6B识别与ForcedAligner沿用既有官方固定版本；低内存和高精度候选采用mlx-community的固定预量化版本，省去本机量化及转换临时权重。候选在本机验收前保持禁用和未验证状态。原1.7B FP16条目保留，9项必需文件的完整性元数据已补齐，本轮不下载该可选副本。既有高精度决策允许具体量化档位经实测后确定。

基础模型和0.6B候选的原始远端元数据、配置与权重索引保存在[data/results/model-resource-audit-20261023.json](../data/results/model-resource-audit-20261023.json)；1.7B预量化候选的三次主来源读取结果保存在[data/results/model-high-accuracy-candidate-20261023.json](../data/results/model-high-accuracy-candidate-20261023.json)，其中明确标记保留的响应字段和配置、索引摘要，未把摘要称为完整原始响应。这些记录证明文件来源、版本、体积及静态兼容依据，不证明本机识别质量、运行内存或设备验收通过。

## 精确文件与空间

本轮四套模型的合计分别按7项requiredFiles计算，可选1.7B FP16按9项计算；均不包含模型卡、Git历史、运行环境、临时音频和测试输出。GB按10^9字节计算，GiB按2^30字节计算。

| 用途 | 固定来源与版本 | 必需文件合计 | GiB |
|---|---|---|---|
| 平衡识别 | [Qwen/Qwen3-ASR-0.6B@5eb144179a02acc5e5ba31e748d22b0cf3e303b0](https://huggingface.co/Qwen/Qwen3-ASR-0.6B/tree/5eb144179a02acc5e5ba31e748d22b0cf3e303b0) | 1,880,559,542字节 | 1.751 |
| 字词对齐 | [Qwen/Qwen3-ForcedAligner-0.6B@c7cbfc2048c462b0d63a45797104fc9db3ad62b7](https://huggingface.co/Qwen/Qwen3-ForcedAligner-0.6B/tree/c7cbfc2048c462b0d63a45797104fc9db3ad62b7) | 1,840,012,323字节 | 1.714 |
| 低内存候选 | [mlx-community/Qwen3-ASR-0.6B-8bit@89e96d92ba34aca20b3e29fb10cc284097d1219f](https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-8bit/tree/89e96d92ba34aca20b3e29fb10cc284097d1219f) | 1,010,698,258字节 | 0.941 |
| 高精度候选，本轮短测 | [mlx-community/Qwen3-ASR-1.7B-8bit@a8379a2e2f9e313c9292cdf1af4055ab56d50d55](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit/tree/a8379a2e2f9e313c9292cdf1af4055ab56d50d55) | 2,467,776,374字节 | 2.298 |
| 高精度可选FP16，本轮不下载 | [Qwen/Qwen3-ASR-1.7B@7278e1e70fe206f11671096ffdd38061171dd6e5](https://huggingface.co/Qwen/Qwen3-ASR-1.7B/tree/7278e1e70fe206f11671096ffdd38061171dd6e5) | 4,703,054,172字节 | 4.380 |

基础识别和对齐共3,720,571,865字节(3.465GiB)；加入低内存候选后共4,731,270,123字节(4.406GiB)。本轮计划下载这三套及1.7B预量化候选，四套合计7,199,046,497字节(6.705GiB)。高精度候选比FP16少2,235,277,798字节；不同时下载FP16副本，避免重复占用。

0.6B、ForcedAligner及两套预量化候选分别包含config.json、generation_config.json、merges.txt、model.safetensors、preprocessor_config.json、tokenizer_config.json、vocab.json。当前运行时真正读取的最小核心为模型配置、权重及分词文件；保留两个数百字节的标准配置文件可维持既有目录完整性约定，无需为省略这部分增加兼容分支。可选1.7B FP16使用两片权重及索引，表内合计按其9项requiredFiles计算。

官方源权重的远端元数据标为BF16；既有目录名「FP16」表示运行时以float16加载，不表示远端文件已转换为float16。两套预量化候选的实际格式均为8-bit解码器和BF16编码器，不能写成全模型8-bit或全程FP16。

## 8-bit兼容依据与边界

[运行时0.3.5发布说明](https://github.com/moona3k/mlx-qwen3-asr/releases/tag/v0.3.5)和[上游修复记录](https://github.com/moona3k/mlx-qwen3-asr/pull/14)明确说明：已支持mlx-community检查点共用词嵌入和输出投影权重，以及只量化解码器的布局，并对0.6B的BF16、4-bit、8-bit版本做过真实加载验证。当前固定候选的索引含1,005个张量，量化参数位于model模块，audio_tower保留全精度，并省略独立lm_head，正好符合该修复覆盖的格式。

这比根据仓库名中的「MLX」「8bit」推断兼容性更充分，但仍需在本机执行短样本文件识别、流式输入和与平衡模型的同样本比较，才能决定是否启用。当前0.3.5加载器在没有独立quantization_config.json时，从权重形状推断位数和分组大小；候选config.json声明8-bit、group_size64，实际加载仍应记录推断结果。

1.7B预量化候选的固定配置同样声明8-bit affine、group_size64和BF16编码器；索引含1,101个张量，197个量化模块均位于model，audio_tower有397个全精度张量，没有独立lm_head。编码器24层、解码器隐藏维度2,048由当前运行时的动态配置处理，静态布局符合0.3.5的加载逻辑。已引用的上游真实加载验证只明确列出0.6B，不能直接当作本次1.7B检查点已验证的证据；本轮已完成其独立加载、短识别与资源记录，目录标为smoke_passed；因正文偏差与目标准确率待验，仍不启用预设。

运行时作者另行发布的[0.6B预量化权重](https://huggingface.co/moona3k/mlx-qwen3-asr-0.6b-8bit)体积较小，但其模型卡要求mlx-qwen3-asr>=0.4.1。当前项目固定0.3.5，故没有把它直接列为可用候选。第三方转换仓库也没有代替当前上游已验证格式的必要。

## 下载、完整性与恢复

模型下载仅请求requiredFiles中缺失或已知损坏的文件，max_workers固定为1，local_dir直接指向models内对应目录。该用法只在目录内增加少量下载元数据，不先创建一套Hub快照再复制权重。当前固定huggingface_hub1.29.0的[实现](https://github.com/huggingface/huggingface_hub/blob/v1.29.0/src/huggingface_hub/_snapshot_download.py)和[local_dir文件写入路径](https://github.com/huggingface/huggingface_hub/blob/v1.29.0/src/huggingface_hub/file_download.py)可复核此行为。若机器已经存在另一套Hub缓存，应先盘点再复用，避免库从既有缓存复制后形成两个文件副本。

空间预检只计待下载或待修复文件，不再次计入已完整的模型文件。对于待替换的损坏文件，按完整目标大小预留空间，避免假设原文件能被安全覆盖后再开始写入。旧目录没有逐文件元数据时，仍兼容原有存在性判断及整套大小估计，但会扣除已存在的必需文件。五个目录条目均已加入逐文件大小和权重SHA256，只有计划中的四套进入本轮下载。1.7B FP16两片权重也会在列表检查中拒绝空文件和截断文件，其可选下载合计为4,703,054,172字节。

模型列表刷新只检查存在性、已知大小和此前明确失败的完整性记录，不反复读整套权重。显式下载结束后以4MiB缓冲顺序计算已知SHA256，并把校验结果和文件大小、修改时间写入模型目录的小型完整性记录。零字节、截断文件或已知同大小哈希失败文件都不能显示为可用；失败后可重新下载修复。显式再次执行下载也会验证已存在的已知权重，无需产生另一份文件。

当前huggingface_hub1.29.0使用每次下载独立的临时文件，失败时不保留可复用的分片，因此恢复按已完成文件进行，不能承诺单个大权重断点续传。临时文件和最终目录位于同一卷，发布时移动，不再复制整套权重。HF_XET_CHUNK_CACHE_SIZE_BYTES对固定hf-xet1.6.0不生效；可在进程启动前设置HF_HUB_DISABLE_XET=1使用普通HTTP路径，避免启用高性能并发模式。[环境变量说明](https://huggingface.co/docs/huggingface_hub/package_reference/environment_variables)

## 本地量化备选

[上游0.3.5转换器](https://github.com/moona3k/mlx-qwen3-asr/blob/v0.3.5/scripts/convert.py)支持从已有的本地官方目录执行8-bit、group_size64、float16转换，输出weights.safetensors、quantization_config.json和分词配置，无需再次下载官方权重。转换调用为：

```bash
backend/.venv/bin/python outputs/model-conversion/convert-v0.3.5.py --model models/qwen3-asr-0.6b-fp16 --quantize 8 --group-size 64 --dtype float16 --output-dir models/qwen3-asr-0.6b-8bit-local
```

该命令的脚本须取自上述固定版本并记录自身SHA256；本项目没有执行这条转换命令。它会在现有原始权重之外产生一套量化输出，且加载、类型转换、量化和保存可能同时持有多种张量表示。仅源权重和约1GB输出的大小就接近2.9GB，这只是张量数据量估计，不是进程峰值内存。峰值取决于MLX延迟执行及缓存，尚无本机实测，不应直接套用上游短语音推理内存。当前采用预量化候选，避免先承担未经测量的转换峰值。

## 验证顺序

1. 恢复基础两套并完成逐文件大小及权重SHA256检查。
2. 用同一短样本顺序验证0.6B识别和ForcedAligner，退出前一个进程后再加载下一个模型。
3. 下载0.6B8-bit候选，完成完整性检查，再用同一样本验证文件与流式路径，记录实际输出、耗时和峰值内存。
4. 前一个模型进程退出后，下载并独立验证1.7B8-bit高精度候选，沿用同一样本及资源记录方式，不同时准备FP16副本。
5. 确认质量和资源结果后，再决定是否把各候选改为可用；自动档位映射另按既有模型策略决定。
6. 目标语言覆盖、长文件及设备验收独立留档。没有用户真实语言样本时，合成样本只能证明流程可运行，不能证明真实准确率。


## 2026-10-23实际短流程结果

四套必需文件均已下载并通过已知权重SHA256。量化候选的文件与流式流程通过，低内存实际取消通过2.392秒，监督进程以130退出且所有记录子进程自行停止，无工具兜底。流程报告、原始事件和资源计数位于data/results/model-acceptance-*，最新尝试由acceptance-summary-20261023.json汇总。

| 模型与任务 | 命令耗时(秒) | OS峰值RSS(字节) | MLX峰值已分配(字节) |
|---|---:|---:|---:|
| 基础0.6B，文件 | 6.058 | 912,326,656 | 3,752,091,800 |
| 0.6B8-bit候选，文件 | 7.924 | 568,098,816 | 1,676,556,864 |
| 0.6B8-bit候选，流式 | 4.445 | 407,109,632 | 1,685,998,378 |
| 1.7B8-bit候选，文件 | 5.057 | 870,432,768 | 3,280,248,640 |
| 1.7B8-bit候选，流式 | 5.978 | 933,249,024 | 3,320,001,816 |
| ForcedAligner，对齐 | 8.018 | 558,628,864 | 3,670,973,080 |

表中识别使用同一4.773秒本地合成英文，文件与流式任务不同，不能混算性能。各次有冷启动、缓存和并行工作差异，不推出速度倍数。RSS来自macOS时间工具，MLX计数只覆盖当前进程分配器，两者不可相加，也不是整机峰值物理内存。实际正文与参考不一致，尤其流式有明显偏差，不计算真实准确率。

两套量化候选均标为smoke_passed、enabled=false。低内存模型已显示较低的MLX分配量，但目标语音质量仍待验；1.7B尚未证明更高精度。因此均保留手动选择与本次明确确认，暂不启用命名预设。自动仍固定基础0.6B。原1.7B FP16未下载，避免2,235,277,798字节的计划额外占用；这不是本轮已释放空间。
