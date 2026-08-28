# Multi-ASR 本机 App 使用说明

更新日期：2026-08-29

## 构建

在项目目录运行：

```bash
/Users/kion_ct/Documents/Dev/Multi-ASR/scripts/package_app.sh
```

产物位于：

`/Users/kion_ct/Documents/Dev/Multi-ASR/dist/Multi-ASR.app`

## 运行条件

- 当前版本面向本机开发使用，不含正式签名、公证和自动更新。
- App 必须保留在本项目 `dist` 目录内，以便找到 `backend/.venv` 与本机模型目录。
- 首次运行前需完成后端初始化和 0.6B 模型下载。
- 所有音频、数据库和导出均保留在本机。

## 验证

统一运行：

```bash
/Users/kion_ct/Documents/Dev/Multi-ASR/scripts/run_mvp_checks.py
```

脚本为后端和 Swift 测试分别设置硬超时；超时会结束整个测试进程组。最近结果写入：

`/Users/kion_ct/Documents/Dev/Multi-ASR/data/results/mvp-check-latest.json`
