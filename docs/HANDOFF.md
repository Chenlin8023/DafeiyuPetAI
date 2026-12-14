# HANDOFF — DafeiyuPetAI 交接文档（2026-12-14）

> 给接手的模型/开发者：本文是唯一需要先读的状态总览；坑与定案细节在 `docs/DEV-NOTES.md`，
> 硬规则在仓库根 `AGENTS.md`（iOS-Tweaks 工作区级）与 `../../AGENTS.md`。记忆库索引
> （MEMORY.md）每次会话自动加载，`dafeiyupetai-*` 系列条目是本项目的事实库。

## 1. 一句话现状

换肤（b 方案）与 AI 引擎两条线均已实机闭环：设备现役 **build.40**（commit `bfd16d0`），
切 Claude 桌宠 → 16 个基础包本地直喂自动安装 → 待机/游走/动作库全 Claude；
Responses（Codex 流式线格式）对中转站 openminds.one 通信正常。
仓库 HEAD = `afa3dc5`（= build.40 内容 + 安装钩子重试上限 + docs），**已推送，尚未出包装机**。

## 2. 坐标

| 内容 | 位置 |
|---|---|
| 插件源码 | `DafeiyuPetAI.m`（~1900 行，手动 swizzle，无 Logos）+ `Reconstructed/`（DFYAI/DFYBubbleView/DPYOptionBubbleView 复原+扩展，运行时类名带 Compat 后缀防同名双注册） |
| 皮肤资源 | `layout/.../DynamicLibraries/DafeiyuPetSkin-claude/`（basic-webp.plist=官方字节、basic-webp-catalog.json、mascot、packages/16 zip） |
| 素材管线 | `skins-pipeline/`（精灵图→帧包转换器、catalog 打包器、`upload-skin-base-releases.sh` 只跑过 dry-run） |
| 逆向产物 | `../../analysis/minis-dafeiyupet-172/`：`work/decompiled.c`（地址=arm64 切片）、`tools/{cfstr_e,objc_ivars}.py`、`original/` 官方 deb、REPORT/INDEX/FEATURE-MATRIX |
| 本地 CI 助手 | `_ci/`（gitignore）：`syntax-check.sh`（tc19 语法自检）、`push-dispatch.sh`（推分支+dispatch）、`watch-catalog-build.sh <run-id>`（盯 CI+下载 artifact）、`verify-deb.sh`、`audit-isa.py`（isa 断言）、`validate-packs.py`（离线复刻 store 校验）、`artifact-catalog/`（build.40 deb 在内） |
| 实机日志样本 | `D:\Edgedownloadss\.dafeiyupetai*.status/.diag-sb`（build.36/37/39/40 各轮回执） |
| 经验沉淀 | `docs/DEV-NOTES.md`（四道坎/Codex SSE/解析器事实/UI 约束/发热结论） |

## 3. 设备与审批边界

- 设备：iPhone 15 Pro · iOS 17.2.1 · RootHide（jbroot `274E246E91791CD7`，会随重建引导变化）。
  **设备无终端/SSH：实机操作一律 Filza/应用 UI 图形步骤**；日志回传靠用户发
  `/var/mobile/Library/Preferences/.dafeiyupetai.diag-sb` 与 `.status` 两个文件。
- 审批：CI 推送/dispatch/取 artifact 有长期授权；**发 Release/tag、合并 main、上越狱源站前必须问用户**。
- 工作循环：改码 → `_ci/syntax-check.sh` → commit（只提交源码/文档，**绝不提交 `_pkg/*`**）→
  `_ci/push-dispatch.sh` → `watch-catalog-build.sh` → `verify-deb.sh` + `audit-isa.py` →
  交付（GUI 步骤 + 预期日志行）→ 等用户回传两个日志文件。
- 说"修好了"必须有实机证据（日志行），编译通过不算；一次只改一个变量。

## 4. 已闭环能力（不要重做）

1. **换肤全链**：`rootPath` hook 指向 dylib 同目录皮肤目录；`+[DFYFrameImportStore baseActionsStore]`
   类方法 hook 让 Claude 用独立仓库（借 `…/DafeiyuPet` 当平台 var，见 DEV-NOTES §2.3）；
   严格 sha256 对账触发 `installWithProgress:` 代点；**本地直喂**（必拒 https URL + didCompleteWithError
   钩子把本地 zip 写进 job payload + 官方 `validateAndCommitJob:`）绕过官方下载器的 https-only 校验。
   实测 16 包 ≈15 秒，装完 `base actions current (audit=sha256)`，下次注销 `attempts=0`。
2. **批量导入 166 个 Claude 动作**（公共仓库，去重问 `installedActionIdentifiers`，已装满 166）。
3. **解析器过滤**：Claude 生效时 `updateSnapshots:` 钩子滤掉键 ∈ {16 clip id} ∪ {17 行为短 id} 的
   鲸鱼娘条目（用户已手删公共仓库的鲸鱼包，`installed=166`）；skin=off 全量放行。
4. **AI 引擎 mirror**：Responses=Codex 线格式（stream:true+store:false+instructions，无 temperature/
   max_output_tokens）+ SSE 解析；chat-completions 原样；original 直通带日志；多模态图片 +
   历史图回填（maxHistoryImages=2）+ 选项气泡（JSON 剥离不进历史，点选项发中文 label）。
5. **长按菜单「AI 增强」**：桌宠皮肤/协议/实现引擎三行；不提供注销（SpringBoard 弹窗点不动）。
6. **诊断**：`.diag-sb` + `.status` 两份日志，每个钩子分支都有自证行；HTTP 失败透出服务端原文 +
   `mirror request:` 诊断行（含流式 events/first/bytes）。

## 5. 用户排定的待办（2026-12-14，顺序即优先级）

1. **图片输入的键盘避让**：入口 `dsm_presentImagePicker`（现为 UIImagePickerController，扰乱
   firstResponder）；方向=换 PHPickerViewController + 面板键盘避让。
2. **聊天记录历史图片缩略图**：图文件与索引在 `DPYImageStore`（`/var/mobile/Library/Preferences/.dafeiyupetai.images/`，
   index.json 按用户文本绑定）；官方历史 UI（DFYChatPanel）不显示图，需 hook 其 cell 渲染加缩略图。
3. **图片导入大小问题（用户报「不超过 4096 字节」）**：先实机复现定位是哪层截的
   （候选：`DPYCompressImage`/`DPYResizedJPEG` 压缩链、`kDFYAIMaxBodyBytesMedia` 4 MiB、
   官方输入 8192 字符限制、面板对 base64 的处理）；修复目标=图能完整进模型。
4. **皮肤包快捷导入/自由切换**：现 Skin 目录写死 `DafeiyuPetSkin-claude`（`DPYSkinDir`）；
   方向=扫描 `<dylib 目录>/DafeiyuPetSkin-*` + 菜单动态列出 + 每肤一仓库
   （平台 var 命名要按皮肤名区分，注意 §2.3 布局约束）。
5. **聊天记录备份与删除**：现状 `_messages` 内存态、无持久化；方向=JSON 落盘
   （Preferences 域或 Documents）+ 删除 UI + 续接对话（结合 DPYImageStore 的图绑定迁移）。

其他未收尾：`responses+图片` 的 SSE 路径未实机回归；`afa3dc5`（重试上限）未装机——下次出包自然带上；
皮肤回环服务器线程已无流量（本地直喂后闲置），做第 4 项时顺手关停；Claude 身形的待机/动作尺寸调优；
分支未合 main、未上越狱源站（都要用户批准）。

## 6. 硬禁区（违反即返工，细节见 DEV-NOTES）

- 含自有 ObjC 类/捕获块的产物**只能走仓库 CI**（本地 tc19 缺 PAC 生成）；CI 产物不再补 isa，
  终审断言 `auth>0 plain=0`（`_ci/audit-isa.py`）。
- `.gitattributes`：二进制资源必须逐路径 `-text`；新增后 `git show :<path> | cmp -` 核字节
  （`*.plist text eol=lf` 曾压坏 bplist，是七轮静态待机的真因）。
- 官方 store 根目录名不可改（`platform-var-layout` 硬约束）；官方下载器只收 https。
- 官方类只声明不实现（`@interface` 不进 classlist）；`Class` 型接收者的 `alloc` 结果先落 `id`；
  BOOL ivar 用 `ivar_getOffset` 读，不要 `object_getIvar`。
- 从主包拿到的 block 参数异步使用前必须显式 copy（build.22 安全模式根因）。
- 对可能为 nil 的字符串先判 length 再 `caseInsensitiveCompare:`（返回 0 == NSOrderedSame）。
- 发热结论：插件无持续 CPU 路径；注销后 ~80 s 的官方全量重校验是固有行为，别再归因到插件。

## 7. 发布备忘（均需用户批准）

- 合并到 main：分支 `fix/options-label-position-isolated`（`afa3dc5`）领先 main 多个提交，
  合并前确认另一窗口的 main 改动不冲突。
- 上越狱源站：按 `jailbreak-repo-page-standard`（repo-meta.json + make_repo.py，不手改索引）。
- GitHub Release 瘦身方案（上传 16 个基础包 release、deb 缩到 ~1 MB）已无必要——本地直喂
  不依赖网络，用户已定调"先走通本地"。
