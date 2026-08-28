# Multi-ASR Backend

这是 Multi-ASR 的本地 Python 3.12 子进程后端。SwiftUI 应用后续通过标准输入输出逐行 JSON 消息与它通信，不启动常驻 HTTP 服务。

## 当前状态

- 已在 `backend/.venv/` 建立 Python 3.12 独立环境。
- 已固定并安装 `mlx-qwen3-asr==0.3.5`，依赖由 `uv.lock` 锁定。
- 已建立不加载模型的 `doctor`、`file.probe`、`waveform.extract` 和 `model.list` 命令。
- 已建立固定 revision 的 `model.download` 和指定范围 `transcription.start` 命令。
- 已固定三个官方模型条目的来源、revision、预计下载体积和项目内路径。
- 已下载并真实加载验证 Qwen3-ASR-0.6B FP16 和 Qwen3-ForcedAligner-0.6B FP16；尚未下载 1.7B。
- 文件转录由监督进程管理独立 MLX worker，可输出进度、段落、完成与及时取消事件；独立对齐进程可输出字词时间。
- 麦克风实时路径使用监督进程和长驻 MLX worker，支持 PCM JSONL 输入、临时/确认文字、停顿分段、暂停/继续和分段语言重判；代码待延期验收。
- 已实现同一数据源的纯 TXT、段落时间 TXT、字词 TSV、JSON、SRT 和 VTT 导出。

## 建立环境

在项目根目录执行：

```bash
bash scripts/bootstrap_backend.sh
```

该脚本会在 `backend/.venv/` 创建 Python 3.12 环境、安装固定依赖，并运行诊断。模型权重不会在此步骤下载。

## 运行诊断

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend doctor
```

输出是一行 JSON。当前已安装环境应返回 `ready:true`、`modelLoaded:false`。

## 探测媒体文件

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend file.probe "/absolute/path/to/media.m4a"
```

该命令通过 `ffprobe` 输出文件类型、容器、时长和逐音视频流元数据。它不导入 ASR 包，也不下载或加载模型。

## 查看模型目录

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend model.list
```

该命令读取 `backend/model_catalog.json`，报告官方来源、固定 revision、预计体积、本地路径和 `not_downloaded`、`incomplete` 或 `available` 状态。它不访问网络，也不导入或加载模型。

## 转录指定范围

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend transcription.start "/absolute/path/to/media.m4a" --start-seconds 12.5 --end-seconds 42.5
```

该命令通过 FFmpeg 提取选区，使用已下载的 0.6B 模型输出 JSONL 任务、进度、段落和完成事件。段落时间会加回选区起点，保持原文件时间轴。

## 麦克风实时协议

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend realtime.start --model-id qwen3-asr-0.6b-fp16
```

该命令从 stdin 接收 `audio.append`、`realtime.pause`、`realtime.resume` 和 `realtime.stop` JSONL。音频必须为 base64 little-endian mono 16 kHz PCM16。模型在隐藏 worker 中只加载一次。

## 字词级时间对齐

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend alignment.start "/absolute/path/to/media.m4a" --text "confirmed transcript" --language English
```

该命令在独立进程中加载 ForcedAligner，输出原文件时间轴上的逐词时间。日语和韩语使用 `aligner` 可选依赖。

## 导出

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend export.write "/absolute/path/to/result.json" --format all --output "/absolute/path/to/output" --timeline source
```

`source` 保留原文件时间，`selection` 让选区从 0 开始。TSV 只使用真实字词时间；缺少字词数据时返回错误。

## 模型下载边界

模型下载和首次转录必须在重新检查内存后单独执行。不得在环境初始化、应用启动或会议开始时隐式下载模型。
