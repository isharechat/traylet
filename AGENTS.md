# Traylet 开发指引

## 项目范围

当前产品范围是 macOS 菜单栏截图（区域/屏幕/滚动截图）与标注编辑、输入/截图翻译、独立 OCR 识别、始终本机保存且整段运行记录的剪贴板历史及系统权限管理。应用指南见[docs/guide/](docs/guide/getting-started.md)，文档总入口见[docs/README.md](docs/README.md)。先检查当前源码和任务状态；不要根据历史记录推断当前实现或验收结果。

## 协作与迭代工作流

1. **Stitch 原型图与设计系统是唯一基准（先对齐设计再落地代码）**：设计规范与交互原型已统一收口至 Stitch 项目 **`Traylet macOS Prototype`**（`projects/14170263427367915595`，访问地址：`https://stitch.withgoogle.com/projects/14170263427367915595`，设计系统资产：`assets/2528778490629004259`；全部 14 页 Screen ID 与画布坐标索引见 [docs/README.md](docs/README.md)），不再维护本地 HTML 原型与独立设计文档。凡涉及界面排版、页面结构、视觉细节或交互重构，必须先同步更新对应的 Stitch 页面与设计系统，收敛确认后再改造原生 SwiftUI / AppKit 代码，确保 Stitch 永远与最新设计与实现一致。
   - **Stitch 画布原地替换与隐藏归档约束**：StitchMCP 没有删除 screen 的接口，直接从 `screen_instances` 列表移除旧 screen ID 会导致前端自动将其作为未布局孤立页面重新插回画布并与其他页面重叠。因此每次 `edit_screens` 完成后，**必须**调用 `update_project(updateMask: ["screen_instances"])`：(1) 将原编号槽位（保持原 `x`、`y`、`width`、`height`、`label`）的 `sourceScreen` 原地替换为新生成的 screen ID 并清理临时重叠实例；(2) 将被替换下来的旧 screen ID 保留在 `screen_instances` 中且显式标记 `"hidden": true`、放置在无重叠归档区（`y >= 3600`），防止自动回弹；最后调用 `get_project` 核验所有可见实例包围盒零重叠且无重复页面。
2. **真机反馈按清单逐项闭环**：用户基于真机体验给出编号问题清单（如 `1. 2. 3.`）时，逐项定位根因并一并修复，不遗漏或弱化任意条目；涉及交互或性能问题（如窗口/图片拖动卡顿）须从根因优化，避免表层修补。
3. **默认端到端完成本地验证**：修改代码后自主补齐/更新对应单元测试与中英文文案覆盖，执行构建与测试并确认通过，再汇报结果。
4. **“提交并推送构建新版本”标准闭环**：当用户要求提交、推送并构建新版本时，按顺序一次性完成以下流程（无需中途反复确认）：
   - 核对所有本地验证通过（编译、Swift 单元测试、Python 工具脚本测试，以及受影响的表面/文案检查）；
   - 同步递增根目录 `VERSION`（如 `0.1.0-beta.N` → `0.1.0-beta.(N+1)`）与 `BUILD_NUMBER`（`N` → `N+1`）；
   - 运行 `scripts/package/package-ci.sh` 生成本地检查包，并对产物执行 `scripts/package/smoke-package.sh <zip>` 完成解包、严格验签、版本核对与实际启动验证（若本机 CommandLineTools 默认 SDK 缺少 `SwiftUIMacros`，显式传入 `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`）；
   - 按 Conventional Commits 提交全部变更（说明含目标版本号），默认打预览通道 tag `v<VERSION>-preview`（除非用户明确要求正式公证通道 `v<VERSION>`），并将 `main` 与新 tag 一并推送到 `origin` 以触发 GitHub Actions 自动构建发布。

## 原生 UI 与体验红线

UI 改动须遵循 Stitch 设计系统 **`Traylet macOS Liquid Glass`**（`projects/14170263427367915595` / `assets/2528778490629004259`），并守住以下高频纠偏准则：

- **界面零解释性文本**：保持界面极简克制，不放置解释性辅助段落、开关/设置行下方的描述性副标题或冗余快捷键/状态提示文案，通过清晰标签、图标、状态胶囊与直接操纵控件表达意图。

- **一体化无边顶栏与交通灯严格对齐**：主窗口采用无边一体化顶栏，红黄绿窗口控制按钮不得单独占用一行头部；顶部右侧胶囊控件的高度与外边距须与系统红黄绿按钮（实测 macOS 27 `top: 9pt`、`height: 14pt`、中心距顶 `16pt`、`left: 9pt`）保持水平与垂直中心对齐。
- **玻璃与实底双模式视觉统一**：关闭“启用玻璃效果”或系统开启减少透明度/提高对比度时，须回退为低对比柔灰中性实底色板并保持布局尺寸一致，避免高对比色块割裂。
- **克制信息密度与零冗余控件**：
  - 高频工具栏默认仅展示核心工具/动作，次要项折叠收纳；纯图标高频按钮（如复制）不堆砌多余文字；
  - 同一界面不放重复入口或多余图标（如设置侧边栏顶部不放关于图标、关于页顶栏不放重复的检查更新按钮），状态提示优先以紧凑图标融入对应按钮；
  - 关键元信息（如剪贴板来源应用名）不得被操作按钮挤占截断，优先采用顶部完整元信息 + 底部独立操作栏的分层布局。
- **浮窗预览与拖动流畅度**：剪贴板详情采用伴随主面板的独立弹窗展示而非挤压列表的左右分栏（图片支持网格预览、OCR 与悬停复制/收藏/删除操作，不设独立全屏大图灯箱弹窗）；禁止在 `windowDidMove` / `inLiveResize` 中高频重排子窗口或重建 `NSHostingView.rootView`，画布缩放与平移采用局部 `@GestureState` 与 GPU 合成偏移，保证拖拽与缩放无卡顿。

## 开始任务与文档约束

- 新增产品行为前读对应[应用指南](docs/README.md)与[架构与模块](docs/development/architecture.md)；改采集、持久化、权限、凭据或外发时必读[数据与隐私](docs/development/privacy.md)；改版本、打包、签名或安装时必读[打包与发布](docs/development/packaging.md)。
- 产品行为或规范变化时同步更新 `docs/` 对应文档入口，保持代码与文档一致。
- 汇报时严格区分**源码改动**、**本地合成/单元测试**与**真机系统集成验收**；测试结果按**通过、跳过、排除、失败**分类陈述，不将本地 ad-hoc 打包等同于正式签名公证放行。

## 权限与数据

- 屏幕录制、辅助功能、登录项和语言资源使用 macOS 原生流程；不改 TCC、Gatekeeper、系统信任或绕过授权。
- 剪贴板整段运行始终记录，从启动后的新 `changeCount` 基线开始，不补录启动前内容；普通历史与收藏始终写入 `~/Library/Application Support/Traylet/v2/clipboard` 的未加密归档，无逐次确认及运行时暂停开关，仅退出时停止。
- 外部翻译、AI OCR 与更新检查须遵守[数据与隐私](docs/development/privacy.md)的外发边界；API Key 仅保存在 `~/Library/Application Support/Traylet/v2/credentials.enc` 本地加密存储，不写明文。
- V2 用户数据保留在新版命名空间；不读取、迁移或删除旧版资料。未加载正文不得以空状态覆盖归档。

## 代码与模块边界

- 主线拥有 `Application`、`Capture`、`Shared`、`Evidence`、工程与脚本；`Editing`、`OCR`、`Translation`、`Clipboard`、`Settings`、`Localization` 按对应模块所有权修改。
- 修改共享接口前核对所有调用方与测试；并行工作不得覆盖共享文件。
- 当前菜单栏入口为区域截图、屏幕截图、滚动截图、输入翻译、截图翻译、OCR 识别、剪贴板、设置、退出。滚动截图包含自动（向下/向上）与手动双模式拼接，以及 1:1 逻辑宽度长图编辑器。

## 构建、验证与发布

从根目录执行：

```sh
scripts/dev/swift-local.sh build
scripts/dev/swift-local.sh test --no-parallel --skip EditingColorWellTests
python3 -m unittest discover -s Tests/TrayletToolingTests
```

- **版本元数据源**：根目录 `VERSION` 与 `BUILD_NUMBER` 是唯一打包元数据源，不在本文件硬编码具体版本号。
- **统一组装与冒烟检查**：脚本按用途分在 `scripts/dev`、`scripts/package`、`scripts/install`。应用组装与签名统一走 `scripts/package/assemble-app.sh`（`build-from-source.sh`、`package-local.sh`、`package-ci.sh` 均调用它），新增打包入口或改动资源时不得绕过它单独签名二进制，否则会重现“已损坏”提示。打包产物上传或发布前必须通过 `scripts/package/smoke-package.sh`，验签通过不等于能运行，不可省略。
- **双通道发布**：tag 决定发布通道。`v<VERSION>` 发布正式 Release（配置 Developer ID 与 Apple 公证凭据时执行正式签名与公证；未配置时回退为 ad-hoc 签名的开源未公证包并显著标注提示）；`v<VERSION>-preview` 发布未公证预发布（Prerelease），Release 说明须标注该边界。详见[打包与发布](docs/development/packaging.md)。
- **本地交付**：不能把打包等同放行；本机安装使用 `scripts/install/deliver-local.sh`，运行状态未知时会安全暂存且不强退。
