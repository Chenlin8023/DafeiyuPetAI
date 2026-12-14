# HANDOFF — DafeiyuPetAI 交接文档（2026-12-14 晚，皮肤线已转向鲸鱼娘）

> 给接手的模型/开发者：本文是唯一需要先读的状态总览；坑与定案细节在 `docs/DEV-NOTES.md`，
> 硬规则在仓库根 `AGENTS.md`（iOS-Tweaks 工作区级）与 `../../AGENTS.md`。记忆库索引
> （MEMORY.md）每次会话自动加载，`dafeiyupetai-*` 系列条目是本项目的事实库。

## 1. 一句话现状

**皮肤线已按用户指示转向鲸鱼娘**（2026-12-14：不再设计皮肤素材、Claude 负载出包、deb 控重）：
Claude 皮肤 payload（16 zip + mascot + plist/catalog，~35 MB）与 sidecar 已从 layout 删除，
postinst 已删；`DPYBootSkin` 门控「pref=claude 但负载不在 → 按鲸鱼娘生效」，皮肤代码全数休眠
（用户 Filza 手工放回 `DafeiyuPetSkin-claude/` 即可复活，含长按菜单皮肤行）。
鲸鱼娘态下解析器反向过滤此前批量导入的 166 个 Claude 动作（`claude-001..166` 前缀精确集），
公共仓库本身不动。回环包源线程已删除。同一构建（HEAD `feb96a3`，CI run 49280952430）还带上：
PHPicker 全分辨率图片输入（UIImagePickerController 在 SB 无相册权限、只回 ≤4 KB 缩略图，
是「4096 字节」问题头号嫌疑，待实机日志验证）+ 键盘避让（面板整体上移）+ 发送气泡缩略图
+ 历史文本 📷 标记 + 聊天记录 JSON 落盘/续接/菜单清除（`.dafeiyupetai.chat.json`）。
AI 引擎线不变：Responses（Codex 流式）对 openminds.one 正常。**"一次只改一个变量"在
2026-12-14 用户明确豁免（要求一趟出门期间完成尽可能多任务、回来测一个 CI 包）。**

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

## 5. 待办（2026-12-14 晚更新：1–3、5 已进 `feb96a3` 构建，全部待实机验证）

1. **图片输入**：✅已改 PHPickerViewController（免权限、全分辨率）+ 取图焦点归还 +
   键盘避让（`UIKeyboardWillChangeFrame` → 面板上移）。**实机验证点**：PHPicker 在
   SpringBoard 能否弹出（风险点，日志自证）、`PHPicker 原图 WxH → 压缩 N bytes` 是否为
   全分辨率（若仍是 ~4 KB，4096 问题在压缩链/面板层，继续往下剥）。
2. **聊天历史图片**：官方历史是**纯文本拼接**（`dfy_renderHistory` → `dfyReply` 标签），
   没有 cell；已实现发送气泡右下角缩略图（`dfySentBubble` 内 tag 子视图，
   `dfy_layoutChatContents` 钩子对齐）+ 历史文本 📷 标记（`history marks:` 日志）。
   历史视图内嵌真缩略图未做（需 layoutManager 定位，收益/风险比低，先看实机反馈）。
3. **4096 字节问题**：主修=换 PHPicker（UIImagePickerController 在 SB 无相册授权、
   只回低分辨率缩略图——`PHPicker 原图 … → 压缩 … bytes` 一行即可证实/证伪）。
   若换后仍小：候选余下 DPYCompressImage（150 KB 目标、1024/768/512 三档）、
   kDFYAIMaxBodyBytesMedia 4 MiB、官方 8192 字符限制。
4. **皮肤包自由切换**：**按用户指示取消**（不再设计皮肤素材、不再需要 claude）。
   遗留：设备上 shadow base store（`…/DafeiyuPet/mobile/…/BaseActions`，16 个 Claude 基础包）
   与公共仓库 166 个 Claude 动作仍在盘上（前者休眠、后者被解析器过滤）；
   166 代次重校验（注销后 ~80 s 磁盘+CPU）仍在，属官方固有行为。
5. **聊天记录备份与删除**：✅已实现——`dsm_chatSave`（每条收发后落盘，最多 60 条）、
   `dsm_hooked_panelInit` 续接（面板 messages 空时回灌）、长按菜单「清除聊天记录与图片」
   （连 DPYImageStore 绑定一起清，防老文本触发历史图回填）。

其他未收尾：`responses+图片` 的 SSE 路径未实机回归（PHPicker 全分辨率图一到位就该跑一发）；
分支仍未合 main、未上越狱源站（都要用户批准）。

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
