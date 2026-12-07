# Traylet 文档

欢迎查阅 Traylet 文档。Traylet 是一款轻量、本机优先的 macOS 原生菜单栏效率工具，集成了截图编辑、文字与截图翻译、OCR 识别以及剪贴板历史。

## 应用指南

| 文档 | 内容 |
| --- | --- |
| [快速上手](guide/getting-started.md) | 系统要求、安装方式、菜单栏入口、默认快捷键与设置概览 |
| [截图与标注编辑](guide/capture-and-editing.md) | 区域/屏幕/滚动截图、选区微调、工具栏、标注工具与悬浮置顶 |
| [文字与截图翻译](guide/translation.md) | 划词预填、截图翻译、Apple 系统翻译与外部引擎配置 |
| [OCR 识别](guide/ocr.md) | 独立识别窗口、识别引擎（本机 Vision / AI OCR）、预设模式与文本后处理 |
| [剪贴板历史](guide/clipboard.md) | 自动记录机制、筛选搜索、详情预览、本机归档与排除应用 |
| [系统权限说明](guide/permissions.md) | 屏幕录制、辅助功能与登录项权限说明及授权引导 |

## 开发文档

| 文档 | 内容 |
| --- | --- |
| [架构与模块](development/architecture.md) | 代码结构、模块职责、共享边界与本地测试命令 |
| [数据与隐私](development/privacy.md) | 本机离线处理、外部请求边界、本机加密凭据与系统权限 |
| [构建、打包与发布](development/packaging.md) | 源码构建、签名公证、双通道 CI、本地交付与自动更新 |

## 设计规范与交互原型（Stitch 统一维护）

Traylet 的原生设计规范与全部页面视觉原型统一维护在 Stitch 中（已移除本地 HTML 原型与独立规范文件，确保单一事实源）：

- **Stitch 项目名称**：`Traylet macOS Prototype`
- **项目资源路径**：`projects/14170263427367915595`
- **浏览器访问地址**：<https://stitch.withgoogle.com/projects/14170263427367915595>
- **设计系统资产**：`Traylet macOS Liquid Glass`（`assets/2528778490629004259`）

### 原型页面位置与 Screen ID 索引

| 编号 | 页面名称 | Screen ID | 画布坐标 (`x, y`) |
| --- | --- | --- | --- |
| — | 设计系统 (`Traylet macOS Liquid Glass`) | `assets/2528778490629004259` | `(-1160, 0)` |
| 01 | 菜单栏与桌面入口 (Menu Bar & Desktop Entry) | `f10b6443ddf3418ead24bd4a4f52374a` | `(0, 0)` |
| 02 | 区域截图与标注编辑器 (Region Capture & Annotation Editor) | `f484bb39871c48e4acad0d632d3d05a8` | `(1480, 0)` |
| 03 | 滚动截图与实时采集 HUD (Scrolling Capture & Live HUD) | `ab53566516c046d7aed5f2c33dced85f` | `(2960, 0)` |
| 04 | 文字与截图翻译窗口 (Translation Workspace) | `2693a035584d40ec8624444ecea6a318` | `(4600, 0)` |
| 05 | 独立 OCR 识别窗口 (Standalone OCR Workspace) | `9bda121a2ba04a64860aef28fa336199` | `(6080, 0)` |
| 06 | 剪贴板历史浮窗与伴随详情弹窗 (Clipboard History & Companion Detail Popup) | `a69b62d5e51c447f96fc61c122a15280` | `(7560, 0)` |
| 07 | 剪贴板图片网格与伴随详情 (Clipboard Image Grid & Detail Popup) | `3ddf1049b2694e4ea4e2529358ded2de` | `(9040, 0)` |
| 08 | 系统设置 — 通用 (Settings — General) | `5796defd6d79413a91c129c9d2485d2f` | `(0, 1224)` |
| 09 | 系统设置 — 快捷键 (Settings — Shortcuts) | `73f770acd5984298a5ffab3cc548ef2b` | `(1480, 1224)` |
| 10 | 系统设置 — OCR 识别 (Settings — OCR Recognition) | `2432bc96a53a4267b56c6276e2a78227` | `(2960, 1224)` |
| 11 | 系统设置 — 翻译 (Settings — Translation) | `f86d4cd4a289425893e1c972ad988ddf` | `(4600, 1224)` |
| 12 | 系统设置 — 剪贴板 (Settings — Clipboard) | `7ce4bd392a0f47579cad58806c1b42cf` | `(6080, 1224)` |
| 13 | 系统设置 — 权限 (Settings — Permissions) | `a260a94d629e48c99158b66ee9ca577c` | `(7560, 1224)` |
| 14 | 系统设置 — 关于 (Settings — About) | `be69ba859c604933892c11faa0104edd` | `(9040, 1224)` |
