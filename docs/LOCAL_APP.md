# Multi-ASR 本机 App 使用说明

更新日期：2026-10-28

10月28日阶段仅补建与无窗口检查，不启动App。下文启动方式的实际证据来自10月24日对应源码；新包原生复验按[HEADLESS_PROGRESS.md](HEADLESS_PROGRESS.md)和[MANUAL_ACCEPTANCE.md](MANUAL_ACCEPTANCE.md)恢复，当前不要为核对包而自动启动。

## 构建

在项目目录运行：

```bash
/Users/kion_ct/Documents/Dev/Multi-ASR/scripts/package_app.sh
```

产物位于：

`/Users/kion_ct/Documents/Dev/Multi-ASR/dist/Multi-ASR.app`

## 当前已验证启动方式

先按MANUAL_ACCEPTANCE.md校验包的源码指纹，再在项目根目录运行：

```bash
MULTI_ASR_PROJECT_ROOT="$PWD" dist/Multi-ASR.app/Contents/MacOS/Multi-ASR
```

最终包源码为7b9a502。此方式已通过本轮原生短流程；原生工具直接启动曾出现Python在dyld阻塞，系统原因未证实。应用对短元数据提供有界超时和可重试提示，不需要重置系统权限。最终包的构建与原生范围见ACCEPTANCE_PROGRESS.md。

## 运行条件

- 当前版本面向本机开发使用，不含正式签名、公证和自动更新。
- App 必须保留在本项目 `dist` 目录内，以便找到 `backend/.venv` 与本机模型目录。
- 首次运行前需完成后端初始化和 0.6B 模型下载。
- 所有音频、数据库和导出均保留在本机。

## 独立Python与CLI

项目使用`backend/.runtime/`中的独立CPython3.12.15，来源和固定SHA256在`backend/python-runtime.json`，不依赖其他应用内部文件。`scripts/bootstrap_backend.sh --runtime-only --offline`只修复/核验解释器并保留已安装依赖，不下载模型；无本地运行时归档时会报错。去掉`--offline`可下载约24MB校验后的解释器；去掉`--runtime-only`会要求uv同步锁定依赖，这些操作应按资源条件决定。

本轮已迁移本机解释器，旧配置/链接归档在`__deprecated/backend-runtime/`，该目录和运行时不进入Git。仅doctor成功不能证明模型权重存在或推理正常。2026-10-24四套计划权重已恢复并有短样本流程记录；两套量化候选只经流程验证，仍需手动确认，目标语言准确率待验。CLI入口为`scripts/multi-asr`，使用见`docs/CLI.md`，不会自动安装或下载。

## 验证

资源紧张时，运行不加载模型、不启动App的定向回归：

```bash
backend/.venv/bin/python scripts/run_lightweight_checks.py
```

该入口串行执行限定测试，Swift使用`--jobs 1`；每阶段写入`data/results/lightweight-check-YYYYMMDD-HHMMSS.json`及`lightweight-check-latest.json`。可用`--backend-only`或`--swift-only`接续；`--swift-only --swift-group cli-interchange`只执行2项纯小文本CLI/Swift工程互读，30秒上限。Swift首次增量构建仍会使用编译缓存；Codex受限沙盒若禁止写入缓存，需要按命令目的授权沙盒外执行。

资源允许时再运行完整MVP检查，该入口包含真实ASR、release打包和App启动：

```bash
/Users/kion_ct/Documents/Dev/Multi-ASR/scripts/run_mvp_checks.py
```

脚本为后端和 Swift 测试分别设置硬超时；超时会结束整个测试进程组。最近结果写入：

`/Users/kion_ct/Documents/Dev/Multi-ASR/data/results/mvp-check-latest.json`

## 麦克风与菜单栏

实时转录首次开始时由 macOS 请求麦克风权限，Info.plist 中的用途说明明确音频只在本机转录。关闭主窗口后 App 继续以菜单栏图标运行；菜单栏可重新打开主窗口。全局快捷键默认未分配，需在「设置」工作区明确保存。

截至 2026-08-29，方案 A 单卡双层时间轴、连续波形缩放和可配置应用内快捷键已进入最新 release App；构建、签名校验和定向回归通过。原生窗口、菜单栏、麦克风与真实长音频交互仍按 `DEFERRED_ACCEPTANCE_PLAN.md` 集中人工验收。
