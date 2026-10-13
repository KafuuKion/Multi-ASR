# 测试媒体准备说明

真实测试音频和视频放入 `data/private/`。该目录已被 Git 忽略，不会进入版本控制；文件仍只保存在本机。

## 轻量回归证据

`results/lightweight-check-YYYYMMDD-HHMMSS.json`保留每次定向验证的源提交、未提交清单、命令、耗时、测试数、状态和完整输出；`results/lightweight-check-latest.json`用于查看最后一次运行。单阶段运行只证明该阶段，先前阶段需查看对应时间戳报告。`pendingCheck`存在表示该阶段尚未完成，不得将其记为通过。运行入口为`backend/.venv/bin/python scripts/run_lightweight_checks.py`。

## MVP 建议样本

不需要一次准备齐全，优先提供短文件：

| 优先级 | 内容 | 建议时长 | 建议格式 |
|---|---|---:|---|
| 1 | 普通话 | 30–90 秒 | WAV、M4A 或 MP3 |
| 1 | 上海话 | 30–90 秒 | WAV、M4A 或 MP3 |
| 1 | 沪普混说 | 60–120 秒 | WAV、M4A 或 MP3 |
| 2 | 英语口音 | 30–90 秒 | WAV、M4A 或 MP3 |
| 2 | 日语 | 30–90 秒 | WAV、M4A 或 MP3 |
| 2 | 韩语 | 30–90 秒 | WAV、M4A 或 MP3 |
| 2 | 含音轨的视频 | 30–90 秒 | MP4 或 MOV |
| 3 | 真实长文件 | 10–30 分钟 | 日常使用格式 |

## 文件命名

建议使用不含姓名或联系方式的名称，例如：

```text
data/private/
├── zh-mandarin-short-01.m4a
├── zh-shanghai-short-01.m4a
├── zh-mixed-short-01.m4a
├── en-accent-short-01.m4a
├── ja-short-01.m4a
├── ko-short-01.m4a
└── video-short-01.mp4
```

## 可选参考文本

如果方便，可为短文件附一份人工确认文本，例如 `zh-shanghai-short-01.txt`。不需要逐字时间戳；它只用于判断漏字、错字和语言切换。

不要为了测试重新录制敏感内容。优先使用你有权处理、且可以只保存在本机的素材。
