# Multi-ASR命令行

更新日期：2026-11-22

CLI复用原生应用的Python后端、固定模型目录和原文件时间轴。入口为项目内`scripts/multi-asr`，不会自动安装环境、下载模型或打开应用。`--help`查看参数，`--dry-run`只校验参数并输出计划，不读取工程输入、不写文件、不调用模型。真正执行转写和对齐需要事先准备模型。2026-10-23已完成短样本真实后端流程，公开CLI的短转录结果另留在data/results/public-cli-model-check-20261023.json；这些不代表真实准确率通过。

## 常用入口

```bash
scripts/multi-asr --help
scripts/multi-asr doctor
scripts/multi-asr models list
scripts/multi-asr media probe '/path/to/media.mkv'
scripts/multi-asr transcribe '/path/to/media.mkv' --audio-stream-index 2 --start-seconds 0 --end-seconds 60 --dry-run
scripts/multi-asr align '/path/to/media.mkv' --audio-stream-index 2 --text '已确认正文' --language Chinese --dry-run
```

多音轨必须显式传`--audio-stream-index`，索引取`media probe`返回的全局`streams[].index`，不使用「第几条音轨」的序号。单音轨允许省略。波形、播放兼容准备、转写、对齐沿用同一索引和原文件时间轴。

## 能力覆盖

| 用户命令 | 作用 |
|---|---|
| `doctor` | 检查解释器、架构、依赖版本和FFmpeg，不加载模型 |
| `models list/download/delete` | 查看本地状态，或明确下载/删除catalog中的模型 |
| `media probe/prepare-playback` | 检查媒体；按所选音轨准备兼容播放WAV |
| `waveform` | 提取选轨和选区波形 |
| `transcribe`、`align` | 文件转写、字词对齐，复用后端事件与取消 |
| `batch` | 递归全文转写MP3，可配置并发、格式和命名，保留逐文件结果与续跑记录 |
| `export` | 从后端转录JSON导出文本和字幕 |
| `recording convert` | WAV/M4A/FLAC录音转换 |
| `karaoke export/render` | 歌词ASS/LRC/JSON导出及MP4/MOV成片 |
| `realtime start` | JSONL标准输入接收`audio.append`与暂停、继续、停止控制；采集设备由调用方提供 |
| `project inspect/create/import-text/edit/export` | 读取、创建、导入、结构编辑和导出版本化工程 |
| `backend <公开协议命令>` | 透传全部稳定后端能力，拒绝私有worker入口 |

实际模型名由`--model-id`指定，CLI不会根据档位自动下载或升级。原生四档选择规则及未验证模型的明确确认属于原生应用流程。`models delete`只接受模型目录中的稳定ID，执行前应先确认目标。

批量转写从指定输入目录递归读取MP3，默认在输出目录保留层级和文件名，输出TXT。`scripts/multi-asr batch --input-dir '/path/to/mp3' --output-dir '/path/to/transcripts' --format txt --jobs 1`可直接运行，先加`--dry-run`可查看输入输出映射。可选格式、命名模板、并发设置和异机安装见[批量发布说明](BATCH_RELEASE.md)。

## 工程编辑

工程支持v1/v2/v3与旧转录JSON读取，写出为v3，保留ID与原文件时间。旧转录JSON明确为selection时间轴时先加回选区起点，再保存为原文件基准，同时保留已知语言与ffprobe全局音轨索引。写入必须指定`--output`，已有文件须加`--overwrite`；先在目标目录写完整暂存文件，再原子发布。macOS无覆盖优先使用独占rename，缺少支持时使用独占硬链接；两种都不支持则安全失败。原文件只有在显式指定同一路径并允许覆盖时才会替换。

```bash
scripts/multi-asr project create --media '/path/to/media.wav' --duration 60 --output '/path/to/work.asrproj'
scripts/multi-asr project inspect '/path/to/work.asrproj' --full
scripts/multi-asr project import-text '/path/to/work.asrproj' '/path/to/transcript.srt' --output '/path/to/imported.asrproj'
scripts/multi-asr project edit '/path/to/imported.asrproj' --patch '/path/to/patch.json' --output '/path/to/edited.asrproj'
scripts/multi-asr project export '/path/to/edited.asrproj' --format srt --output '/path/to/result.srt'
```

编辑采用JSON Patch，支持`add/remove/replace/test/move/copy`。数组路径可以使用稳定ID，例如`/paragraphs/@p1/text`。删除或合并段落时，须在同一个补丁中处理所属句子和字词，避免留下悬空归属。正文修改使所属细粒度时间失效，不能把旧对齐当作新正文的真实时间。

直接修改句子或字词的`text`时，CLI会将旧正文按Unicode规范等价匹配映射回所属段落的UTF-16范围。仅在旧片段唯一可定位且同批修改互不重叠时同步段落正文；重复、无法定位或相互重叠时返回`ambiguous_text_range`，不写文件。若同一个补丁已明确修改段落正文，则以该正文为准。该行为保留段落作为唯一正文来源，避免字词修改后纯文本导出仍显示旧文字。

```json
[{"op":"test","path":"/paragraphs/@p1/text","value":"旧正文"},{"op":"replace","path":"/paragraphs/@p1/text","value":"新正文"}]
```

TXT、带时间TXT、TSV、JSON、SRT、VTT用于转录；歌词可用`--target karaoke`导入TXT/LRC/ASS/JSON。没有真实时间的正文可以导出纯文本或工程，字幕输出不会捏造时间。ASS及成片沿用已接受的样式降级边界，工程JSON保存完整样式。

ASS导入保留歌手颜色和基础Style中的字体、字号、粗体、描边、阴影、位置、边距；工程共用一套基础样式，确定性采用文件中首个完整Style，不承诺完整保留多套字体或逐行特效。演唱单元结束时间不超过所属行结束时间。

## 输出与退出

成功及错误以JSONL输出；0表示完成，2表示输入或运行错误，130表示取消。SIGINT/SIGTERM沿用后端任务清理，不能仅凭已收到取消事件认定后台进程已经退出。模型命令、长媒体和编码消耗取决于真实输入，`--dry-run`不验证真实运行结果。

转录单文件导出在完整暂存后原子发布，失败保留旧文件。`all`格式先暂存完整集合，再备份并发布；可处理失败和正常取消会回滚。若恢复失败，错误中的`recoveryPath`指向保留的旧文件备份与`recovery.json`，应先核对备份，不删除该目录。多文件不具备断电时整体原子性，也不保证多个写入者完全隔离。

较早的CLI实施只使用小文本、临时SQLite和假后端。2026-10-23已新增CLI双时间轴JSON到原生的真实小文本往返；selection时间轴JSON回读会还原选区偏移。最新真实模型、短媒体、麦克风及原生执行范围见ACCEPTANCE_PROGRESS.md，不把这些流程等同于长媒体或真实语言准确率验收。
