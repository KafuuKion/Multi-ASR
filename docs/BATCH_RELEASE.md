# Multi-ASR批量转写安装与使用

批量发布包可直接传给另一台Apple Silicon Mac。目标Mac用「终端」解压、安装和运行，无需Git、ChatGPT账号或Xcode。首次安装需要联网获取锁定的依赖，模型下载完成后，本地MP3可离线转写。

## 安装

1. 将`Multi-ASR-v0.2.0-macos-arm64.tar.gz`和同名`.sha256`文件放到同一目录。在macOS 14或更新版本的Apple Silicon Mac上，用原生arm64「终端」执行。macOS 14是锁定MLX wheels的最低版本，本项目随包验证在macOS 26上进行。
2. 准备可运行的`ffmpeg`和`ffprobe`。已有Homebrew时可执行`brew install ffmpeg`。也可从FFmpeg下载页选择适配Apple Silicon的预编译版本，把两个可执行文件放在同一个`PATH`目录，例如`$HOME/.local/bin`。[FFmpeg下载页](https://ffmpeg.org/download.html)
3. 在新的可写目录解压并安装。以下示例假定下载到了「下载」目录。

```bash
release=Multi-ASR-v0.2.0-macos-arm64
cd "$HOME/Downloads" &&
shasum -a 256 -c "$release.tar.gz.sha256" &&
mkdir -p "$HOME/Applications" &&
test ! -e "$HOME/Applications/$release" &&
tar -xzf "$release.tar.gz" -C "$HOME/Applications" &&
cd "$HOME/Applications/$release" &&
export PATH="$HOME/.local/bin:$PATH:/opt/homebrew/bin" &&
./scripts/install_batch.sh
```

校验通过且目标目录不存在时才会解压。安装脚本验证`ffmpeg`和`ffprobe`可执行，按固定SHA-256安装原生CPython 3.12，从`uv.lock`安装PyPI的预编译依赖，再检查MLX能否访问Metal。现有`uv`可直接使用，缺少时脚本从GitHub下载并校验固定的uv 0.13.5。依赖和虚拟环境放在解压目录内。安装完成后，保留该目录的位置。如需迁移，把原发布包解压到新位置并重新安装。[uv 0.13.5发布资产](https://github.com/astral-sh/uv/releases/expanded_assets/0.13.5)

## 下载模型与运行

```bash
./scripts/install_batch.sh --check
./scripts/multi-asr models list
./scripts/multi-asr models download qwen3-asr-0.6b-fp16
```

基础模型约1.88 GB，从Hugging Face下载到解压目录下的`models`。请为安装和模型合计预留至少3 GB，另给输出与处理长媒体的临时音频预留空间。下载是单独的命令。安装检查不会下载或加载模型。

先将MP3放到一个输入目录，使用另一个目录保存输出。将示例目录替换为实际路径。第一次用`--dry-run`确认计划和文件名。

```bash
./scripts/multi-asr batch \
  --input-dir "$HOME/Movies/待转写" \
  --output-dir "$HOME/Movies/转写结果" \
  --model qwen3-asr-0.6b-fp16 --format txt --jobs 1 --dry-run

./scripts/multi-asr batch \
  --input-dir "$HOME/Movies/待转写" \
  --output-dir "$HOME/Movies/转写结果" \
  --model qwen3-asr-0.6b-fp16 --format txt --jobs 1
```

- 命令递归扫描MP3，默认保留相对子目录和原文件名。输出格式支持`txt`、`txt_timed`、`json`、`srt`和`vtt`。用`--language Chinese`指定语言，省略时由模型识别。其他参数用`./scripts/multi-asr batch --help`查看。
- `--name-template '会议/{parent}/{stem}-逐字稿.{ext}'`可调整输出目录和命名。`{parent}`是相对输入子目录，`{stem}`是原名去掉`.mp3`，`{ext}`是所选格式的扩展名。路径越界和重名会在执行前报错。`txt_timed`的扩展名为`.txt`。
- 默认逐个处理。使用`--jobs 2`可同时跑两份录音，每个任务各加载一份模型。先用单任务测量目标Mac的内存压力，再提高并发。每个文件默认按最多120秒的音频窗口连续解码至末尾，窗口上限可用`--chunk-seconds 30`至`300`调整。优先在窗口末端的停顿处分段，连续讲话也会按上限分段。字幕时间是语段时间。
- 中断后重新执行同一条命令，已验证的结果会自动跳过。其他已存在的输出默认报错。确认要保留这些文件时加`--skip-existing`，确认要替换这些文件时加`--overwrite`。
- 每轮输出JSONL，并在输出目录的`.multi-asr-batch/runs/`保留同样的记录。`batch.file.completed`包含实际输出路径和SHA-256，`batch.file.failed`包含失败原因，`batch.summary`包含完成、跳过、失败和取消数量。退出码`0`为完成，`1`为有文件处理失败，`2`为参数或运行准备错误，`130`为取消。续跑以文件为单位，保留`.multi-asr-batch/`才能校验既有结果。
- 新终端中如找不到FFmpeg，重新设置上面的`PATH`并执行`./scripts/install_batch.sh --check`。如果安装提示Metal不可用，在能访问本机GPU的原生终端中检查。

## 维护者打包

```bash
python3 scripts/package_batch_release.py --version v0.2.0
```

将`dist/`中生成的归档和SHA-256文件一起交付。归档内的`RELEASE.json`记录Git HEAD、被打包文件的摘要和工作区改动状态。发布包只收录运行所需的代码、依赖锁、模型目录、许可证和本说明。模型权重、媒体、测试结果、账号凭据、安装缓存和原生App均不在归档内。原生App使用独立的SwiftUI打包流程，要求macOS 26或更新版本。
