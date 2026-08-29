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

## 麦克风与菜单栏

实时转录首次开始时由 macOS 请求麦克风权限，Info.plist 中的用途说明明确音频只在本机转录。关闭主窗口后 App 继续以菜单栏图标运行；菜单栏可重新打开主窗口。全局快捷键默认未分配，需在「设置」工作区明确保存。

截至 2026-08-29，方案 A 单卡双层时间轴、连续波形缩放和可配置应用内快捷键已进入最新 release App；构建、签名校验和定向回归通过。原生窗口、菜单栏、麦克风与真实长音频交互仍按 `DEFERRED_ACCEPTANCE_PLAN.md` 集中人工验收。
