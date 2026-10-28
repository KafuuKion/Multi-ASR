# Multi-ASR 后端子进程协议

更新日期：2026-10-15
协议版本：1

## 1. 目标

SwiftUI 应用通过本机子进程调用 Python 后端。双方使用标准输入输出逐行交换 JSON，不启动 HTTP 服务。

## 2. 通道规则

- `stdout`：只输出协议 JSON，每条消息一行。
- `stderr`：只输出供诊断的日志，不混入协议消息。
- UTF-8 编码。
- 每条消息必须包含 `protocolVersion` 和 `event`。
- 模型下载、加载和转录都必须由显式命令触发。

## 3. 当前命令

### `doctor`

用途：检查 Python、机器架构、FFmpeg 和固定依赖，不导入或加载 ASR 模型。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend doctor
```

输出示例：

```json
{"protocolVersion":1,"event":"doctor.result","ready":false,"modelLoaded":false,"checks":[{"id":"python","ok":true,"actual":"3.12.13","expected":"3.12.x"}]}
```

`ready` 仅表示所有列出的运行条件都满足。缺少模型权重不属于 `doctor` 失败，因为该命令不检查或下载模型。

### `file.probe`

用途：通过 `ffprobe` 读取本地音频或视频的容器、时长和音视频流，不导入或加载 ASR 模型。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend file.probe "/absolute/path/to/media.m4a"
```

成功时返回一行 `file.probe.result`：

```json
{"protocolVersion":1,"event":"file.probe.result","file":{"path":"/absolute/path/to/media.m4a","name":"media.m4a","mediaType":"audio","formatNames":["mov","mp4","m4a","3gp","3g2","mj2"],"formatLongName":"QuickTime / MOV","durationSeconds":12.5,"sizeBytes":210000,"bitRateBps":134400,"audioStreamCount":1,"videoStreamCount":0},"streams":[{"index":0,"type":"audio","codecName":"aac","codecLongName":"AAC (Advanced Audio Coding)","durationSeconds":12.5,"language":"und","sampleRateHz":48000,"channels":2,"channelLayout":"stereo","width":null,"height":null}]}
```

字段规则：

- `mediaType`：存在视频流时为 `video`；否则存在音频流时为 `audio`；没有音视频流时为 `unknown`。
- `formatNames`：FFmpeg 返回的所有容器名称，按逗号拆分。
- 不适用于当前流或 FFmpeg 未提供的字段使用 `null`，不省略键。
- 所有路径在返回前转换为绝对路径；带空格或非 ASCII 字符的本地路径受支持。

失败时返回一行 `file.probe.error`，进程退出码为 `2`：

```json
{"protocolVersion":1,"event":"file.probe.error","error":{"code":"file_not_found","message":"Input file does not exist.","path":"/absolute/path/to/missing.wav"}}
```

当前错误码：

- `file_not_found`
- `ffprobe_unavailable`
- `ffprobe_failed`
- `ffprobe_invalid_output`

`file.probe`独立入口收到SIGTERM后回收自己启动的ffprobe，覆盖进程创建与登记之间的取消窗口；随后返回`file.probe.canceled`、`reason:user`并退出130。ffprobe内部默认10秒期限，超时返回`ffprobe_timeout`，先kill、排空并等待真实退出。嵌套探测保留调用方的信号语义。原生doctor/model.list/file.probe另有15秒读取期限；取消或协议错误也保留独立0.5秒清理宽限，不误报为读取超时。

### `waveform.extract`

用途：通过 FFmpeg 流式读取媒体音轨，返回固定数量的归一化峰值，用于原生波形和拖动选区；不加载 ASR 模型。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend waveform.extract "/absolute/path/to/media.m4a" --samples 160 --start-seconds 30 --end-seconds 60
```

`--samples` 上限为 32,768；`--start-seconds` 和 `--end-seconds` 用于只解码当前可视窗口。成功返回 `waveform.result`，包含整段 `durationSeconds`、实际 `startSeconds`、`endSeconds`、`analysisRateHz`、`sampleCount` 和数值范围 0～1 的 `samples`。分析率按窗口时长在 20～1,000 Hz 动态选择，12 小时总览不会固定使用 1,000 Hz。失败返回 `waveform.error`。

### `model.list`

用途：读取版本化模型目录并检查项目内权重文件状态，不访问网络、不导入 MLX，也不加载模型。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend model.list
```

返回一行 `model.list.result`：

```json
{"protocolVersion":1,"event":"model.list.result","catalogVersion":1,"modelsRoot":"/absolute/project/models","modelLoaded":false,"models":[{"id":"qwen3-asr-0.6b-fp16","displayName":"Qwen3-ASR-0.6B · FP16","family":"Qwen3-ASR","kind":"asr","source":{"provider":"huggingface","repoId":"Qwen/Qwen3-ASR-0.6B","url":"https://huggingface.co/Qwen/Qwen3-ASR-0.6B"},"revision":"5eb144179a02acc5e5ba31e748d22b0cf3e303b0","precision":"FP16","runtime":{"name":"mlx-qwen3-asr","version":"0.3.5"},"roles":["file","balanced","prototype"],"languages":["Chinese","Wu Chinese","English","Japanese","Korean"],"supportsStreaming":true,"supportsTimestamps":false,"expectedDownloadBytes":1880560703,"localDirectory":"qwen3-asr-0.6b-fp16","validationState":"unverified","enabled":true,"localPath":"/absolute/project/models/qwen3-asr-0.6b-fp16","downloadState":"not_downloaded","downloadedBytes":0,"missingFiles":["config.json","model.safetensors"]}]}
```

`downloadState` 规则：

- `not_downloaded`：本地目录不存在。
- `incomplete`：目录存在，但缺少目录中声明的一个或多个必要文件。
- `available`：必要文件全部存在；这只表示可尝试加载，不等于目标语言验证通过。

### `model.download`

用途：按模型目录中的固定来源和 revision，将一个模型显式下载到项目 `models/` 目录。该命令不加载模型。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend model.download qwen3-asr-0.6b-fp16
```

成功后返回一行 `model.download.result`，包含 `modelId`、`localPath`、`downloadState`、`downloadedBytes`、`expectedDownloadBytes`、`revision` 和 `alreadyAvailable`。下载器自身的进度只写入 `stderr`，不污染 JSONL `stdout`。

失败时返回一行 `model.download.error`，退出码为 `2`。当前错误码：

- `model_not_found`
- `download_failed`
- `download_incomplete`

### `model.delete`

用途：删除版本化 catalog 中一个已知模型的本地完整或未完成下载目录，不接受调用方提供任意路径，也不加载模型。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend model.delete qwen3-forced-aligner-0.6b-fp16
```

成功返回 `model.delete.result`，包含 `modelId`、`localPath`、`downloadState: "not_downloaded"`、`freedBytes` 和 `alreadyAbsent`。删除后可再次使用 `model.download`。未知 catalog ID、catalog 目录越过 `models/` 根目录、目标不是目录或删除失败时返回 `model.delete.error`，退出码为 `2`。

### `transcription.start`

用途：将本地音频或视频的指定时间范围归一化为单声道 16 kHz WAV，使用已下载的 ASR 模型转录，并以 JSONL 输出任务、进度、段落和完成事件。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend transcription.start "/absolute/path/to/media.m4a" --model-id qwen3-asr-0.6b-fp16 --start-seconds 12.5 --end-seconds 42.5
```

`--start-seconds` 默认 `0`；省略 `--end-seconds` 时处理到文件末尾；`--language` 可选，省略时由模型识别。`--chunk-seconds` 默认 `120`，决定应用级顺序分块长度；同一进程内复用已加载模型。事件顺序：

1. `transcription.started`
2. 每个应用分块的零个或多个 `transcription.progress`
3. 每个应用分块完成后立即输出一个或多个 `transcription.segment`
4. 全部完成后输出 `transcription.complete`

段落的 `startSeconds` 和 `endSeconds` 使用原文件时间轴，即已加回选区和应用分块起点。`transcription.progress` 的 `chunkIndex`、`totalChunks`、`processedAudioSeconds` 和 `audioDurationSeconds` 使用整个选区口径，不使用上游分块的局部口径。

Swift 对当前 `transcription.start` 监督进程发送 SIGTERM。监督进程不加载 MLX；实际推理由独立 worker 执行。收到取消后，监督进程立即结束 worker、删除本轮临时目录、输出 `transcription.canceled`，并以状态码 `130` 结束。应用保留取消前已经发布的段落。

失败时返回 `transcription.error`，退出码为 `2`。当前错误码：

- `file_not_found`
- `invalid_range`
- `invalid_chunk_size`
- `no_audio_stream`
- `model_not_found`
- `model_unavailable`
- `ffmpeg_unavailable`
- `ffmpeg_failed`
- `transcription_failed`

### `realtime.start`

用途：启动一个监督式麦克风近实时会话。监督进程转发双向 JSONL；隐藏 worker 只加载一次 ASR 模型，并在持续静音后确认片段。

启动：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend realtime.start --model-id qwen3-asr-0.6b-fp16
```

进程启动后，Swift 向 stdin 逐行写入 JSON：

- `audio.append`：`pcm16` 为 base64 little-endian 单声道 PCM16，`sampleRate` 固定为 `16000`。
- `realtime.pause`：完成当前尾段并暂停接收。
- `realtime.resume`：恢复接收并从新片段开始。
- `realtime.stop`：完成尾段，输出完成事件并正常退出。

stdout 事件顺序和含义：

1. `realtime.loading`：worker 正在加载固定模型。
2. `realtime.started`：模型可用，可以开始发送 PCM。
3. 零个或多个 `realtime.partial`：包含 `stableText`、`unstableText`、完整 `text`、语言和音频时长。
4. 每次持续静音后输出 `realtime.segment`：包含确认正文、开始、结束和该片段语言。
5. 暂停/继续分别输出 `realtime.paused`、`realtime.resumed`。
6. 正常停止输出 `realtime.complete`；SIGTERM 输出 `realtime.canceled`；失败输出 `realtime.error`。

每个确认片段后建立新的 streaming state，以便下一段重新自动识别语言。ASR 模型对象在整个会话中复用；实时会话不得与文件 ASR 或 ForcedAligner 同时运行。

### `alignment.start`

用途：在 ASR 进程结束后，使用独立 ForcedAligner 进程将已确认文本对齐到媒体选区，输出字词级时间。ASR 与对齐器不得同时驻留。

调用：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend alignment.start "/absolute/path/to/media.m4a" --text "confirmed transcript" --language English --start-seconds 12.5 --end-seconds 42.5
```

事件顺序为 `alignment.started`、零个或多个 `alignment.word`、`alignment.complete`。每个字词的 `startSeconds` 和 `endSeconds` 使用原文件时间轴。日语和韩语需要安装项目锁定的 `aligner` 可选依赖。

失败时返回 `alignment.error`，退出码为 `2`。当前错误码：

- `file_not_found`
- `invalid_range`
- `invalid_text`
- `no_audio_stream`
- `model_not_found`
- `model_unavailable`
- `ffmpeg_unavailable`
- `ffmpeg_failed`
- `alignment_failed`

### `export.write`

用途：从同一份结构化转录数据导出纯 TXT、段落时间 TXT、字词级 TSV、JSON、SRT 和 WebVTT。

输入 JSON 至少包含 `text`、`selectionStartSeconds` 和 `segments`；字词 TSV 还必须包含非空真实 `words`。每个段落或字词包含 `text`、`startSeconds`、`endSeconds`。

单格式调用中的 `--output` 是用户选择的精确文件路径；`all` 中是用户命名的精确文件夹路径：

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend export.write "/absolute/path/to/result.json" --format srt --output "/absolute/path/My Notes.srt" --timeline source
PYTHONPATH=backend/src python3.12 -m multi_asr_backend export.write "/absolute/path/to/result.json" --format all --output "/absolute/path/客户访谈导出" --timeline selection
```

`--format`默认`txt_timed`。输入无timeline或为source时按原文件时间处理；输入selection时按selectionStartSeconds还原原文件基准，再转换为所选输出时间轴，避免反复导出重复减偏移。选区本身始终保留源时间，JSON保留已知顶层语言和全局audioStreamIndex。不允许未知timeline、缺失selection偏移、负时间、结束早于开始或倒序。显式TSV缺少字词时返回错误；all缺少字词时导出其余五种格式。

默认拒绝已存在的目标文件或文件夹。只有用户已在保存窗口确认覆盖后，Swift 才传 `--overwrite`。单文件覆盖该文件；`all` 复用现有文件夹并覆盖本次同名导出文件，不删除其他内容。格式与目标类型不匹配时失败。

所有文件先在目标同卷写完整暂存并flush/fsync，再原子发布；无覆盖发布使用独占rename或独占硬链接，不以检查存在后直接覆盖兜底。all格式的正常SIGTERM/SIGINT取消及可处理失败会恢复旧文件。恢复失败时返回output_rollback_failed并保留recoveryPath中的旧文件备份与recovery.json；不保证断电时多文件整体原子性或并发写入完全隔离。正常取消返回export.canceled、退出130；单文件已原子发布，或完整集合已越过最终取消检查后，迟到取消不撤销已完成结果。

成功返回 `export.result` 和实际文件路径。失败返回 `export.error`，退出码为 `2`。当前错误码：

- `input_not_found`
- `invalid_input`
- `invalid_timeline`
- `missing_words`
- `output_exists`
- `invalid_output_target`
- `output_failed`
- `atomic_publication_unsupported`
- `output_rollback_failed`（保留recoveryPath）
- `output_cleanup_failed`（输出已发布，暂存清理失败）

### `karaoke.export`

用途：从完整 `KaraokeProject` JSON 确定性导出 ASS、增强 LRC 或可继续编辑的 JSON，不加载 MLX。

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend karaoke.export karaoke.json --format ass --output song.ass
```

输入包含 `lines`、`units`、`singers`、`style` 和 `preview`。ASS 为每个歌手生成 Style；只有边界状态为 `aligned` 或 `manual` 的演唱单元才写 `\kf` 厘秒标签，最后一个单元吸收舍入差。增强 LRC 使用行级 `[mm:ss.xx]` 和词级 `<mm:ss.xx>`。默认拒绝已存在文件；用户在原生保存窗口确认后才传 `--overwrite`。成功返回 `karaoke.export.result`；失败返回 `karaoke.error`。

### `karaoke.render`

用途：将ワイプ字幕烧录到本地视频，并以 H.264/AAC 输出 MP4 或 MOV；不加载 MLX。后端先探测 FFmpeg filter：有 `ass` 时使用临时 ASS/libass；没有 `ass` 时使用 macOS `sips` 将 Unicode SVG 转成带 alpha 的 TGA，编码为 qtrle 透明字幕视频，再与源画面单次 overlay。

```bash
PYTHONPATH=backend/src python3.12 -m multi_asr_backend karaoke.render karaoke.json --media song.mp4 --output song-karaoke.mp4
```

两条路径都向 FFmpeg 传 `-nostdin`，显式映射 `0:v:0` 和全部 `0:a?` 音轨；当前音轨统一转码为 AAC 192 kbps。输出先写到临时目录，完整成功后再原子移动到目标。Swift 终止 invocation 时，后端同时终止当前 `sips` 或 FFmpeg 子进程、清理临时目录、返回 `karaoke.canceled` 并以状态码 `130` 结束。成功返回 `karaoke.render.result`，并包含 `renderer`（`ass` 或 `svg-overlay`）及 `audioMode`。当前错误码：

- `input_not_found`
- `invalid_input`
- `invalid_timeline`
- `invalid_format`
- `media_not_found`
- `ffmpeg_missing`
- `sips_missing`
- `video_stream_missing`
- `video_geometry_missing`
- `invalid_tga`
- `empty_text`
- `no_timed_lines`
- `render_failed`
- `output_exists`
- `invalid_output`
- `output_failed`

### `recording.convert`

用途：将已保存的本地录音转换为WAV、M4A或FLAC，不导入或加载识别模型。Swift在实时模型完全退出后获取独立转换任务锁，转换期间不启动其他模型任务。

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend recording.convert "/absolute/path/master.wav" --format m4a --output "/absolute/path/recording.m4a"
```

`--format`必须为`wav`、`m4a`或`flac`；输出扩展名必须匹配，不得与输入为同一文件。默认拒绝覆盖，明确授权覆盖时才传`--overwrite`。输入先由ffprobe核验音频；已核验的PCMWAV转WAV直接复制，其余使用单线程、非交互FFmpeg。输出先写目标父目录临时文件，验证后原子发布。无覆盖模式依赖文件系统支持硬链接，不支持时返回结构化输出错误；输入母版始终保留。

成功返回`recording.convert.result`，含`path`、`format`、`sourcePath`、实际`sampleRateHz`、`channels`及`masterPreserved:true`。失败返回`recording.convert.error`，退出码2，包含`error.code/message/path`；取消返回`recording.convert.canceled`，退出码130，并清理该转换的独立进程组与临时输出。旧目标和母版不变。

原生默认WAV目标直接复用已完成的母版，不调用此命令、不复制整段录音。M4A使用AAC有损压缩；FLAC保存整数样本，浮点母版转换可能量化，不能宣称与浮点WAV逐样本一致。

### 数值输入校验

转录范围、分块长度、对齐范围、波形时间以及导出的时间与样式数值必须为有限值。NaN、Infinity和数值溢出不能进入FFmpeg、模型或时间格式化。段落时间仍要求正向且单调；字词允许合法零时长。Swift协议整数字段拒绝超出Int范围或带小数的数值，返回不可用而不触发运行时陷阱。

## 4. 下一批协议

当前一命令一进程模式已通过进程生命周期实现取消，并保持 ASR 与 ForcedAligner 不共存。后续协议包括：

1. `model.unload`：仅在未来改成长驻子进程时显式卸载当前模型并报告内存状态。
2. 若未来改成长驻通用后端，再加入跨任务的资源状态和显式模型卸载事件。

每个命令的字段必须在实现前补入本文档，不能只存在于代码中。

## 多音轨与兼容播放补充（2026-10-15）

`transcription.start`、`alignment.start`、`waveform.extract`和`media.prepare-playback`接受`--audio-stream-index INDEX`。INDEX是`file.probe`的全局`streams[].index`，必须对应audio，不能传音轨序号或video索引。多音轨省略参数返回`audio_stream_required`，无效索引返回`invalid_audio_stream`；单轨省略时选择唯一音轨。相关结果返回实际`audioStreamIndex`。探测还返回媒体及流的`startSeconds`，各命令保持原文件时间轴。

```bash
PYTHONPATH=backend/src backend/.venv/bin/python -m multi_asr_backend media.prepare-playback '/path/to/media.mkv' --audio-stream-index 2 --output '/path/to/cache.wav'
```

该命令不调用ASR，使用单线程FFmpeg准备全长PCM WAV，保留原采样率、声道和时间轴。默认拒绝覆盖，`--overwrite`显式允许替换。输出先放目标目录，验证WAV、时长、采样率和声道后原子发布。成功事件为`media.prepare-playback.result`，包括`path/sourcePath/audioStreamIndex/sampleRateHz/channels/durationSeconds/timeline`；失败为`.error`，取消为`.canceled`并退出130。取消须等子进程实际退出。没有实际运行或原生验收时，不能据此声称所有容器均同步正确。

公开用户CLI见`docs/CLI.md`，它复用本协议；内部worker不属于公开入口。


歌词ASS/LRC/JSON输出在目标目录同卷暂存，完整写入、flush/fsync后原子替换。失败或中断不会截断先前成功副本。原生只把成功的完整JSON当作未关联歌词的可退出保存快照；ASS/LRC/视频输出不替代完整工程保存。
