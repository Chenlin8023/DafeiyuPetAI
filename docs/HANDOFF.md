# HANDOFF — DafeiyuPetAI 交接文档（2026-12-17，build.48 产物已验证待装机）

> 给接手的模型/开发者：本文是唯一需要先读的状态总览；坑与定案细节在 `docs/DEV-NOTES.md`
> （§10 = build.46 定案），硬规则在仓库根 `AGENTS.md`（iOS-Tweaks 工作区级，每次会话自动加载）。

## 1. 一句话现状

**build.45 实机验证通过但暴露 3 个 bug + 1 个新需求**（用户 2026-12-17 实测）：
①「聊天记录管理」与「记忆摘要」两行菜单开的是同一视图；②被压缩的原始对话依旧发给模型
（只加摘要前缀没裁剪）；③「立即压缩」无反应（status 日志 `仅 0 条有效对话`×5，weak 面板已释放）；
④纯对话模型自认离线，需要联网搜索。**build.46 全部四项已实现并出包**：
commits `5bf0d61` + `4638744`，CI run **49870150089** 绿，
产物 `_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.48/com.chenlin8023.dafeiyupetai_0.2.0-1+build.48_iphoneos-arm64e.deb`
（deb 版本号 = `github.run_number`，本次是 build.48，与内部"build.46"标签无关，升级链不受影响）。
**verify-deb 0 MISSING（新串全 present、退役串 gone OK）+ audit-isa auth 403 / plain 0 全过——
就差装机实测。**接手第一件事见 §5。

> run ID 备注：49866363943（缺 4638744 补丁）已主动取消；49866580300 被 GitHub 侧偶发取消
> （workflow 无 concurrency 配置、脚本也不取消，纯属 infra flake）。**以 49870150089 为准。**

## 2. 坐标

| 内容 | 位置 |
|---|---|
| 插件源码 | `DafeiyuPetAI.m`（~2800 行，手动 swizzle，无 Logos）+ `Reconstructed/`（DFYAI/DFYBubbleView/DPYOptionBubbleView，运行时类名带 Compat 后缀防同名双注册） |
| 逆向产物 | `../../analysis/minis-dafeiyupet-172/`：`work/decompiled.c`（全量反编译，地址=arm64 切片）、`original/` 官方 deb |
| 本地 CI 助手 | `_ci/`（gitignore 不入库）：`syntax-check.sh`（tc19 语法自检）、`push-dispatch.sh`（推分支+dispatch）、`watch-catalog-build.sh <run-id>`（盯 CI+下载 artifact）、`verify-deb.sh`（新串清单已更新到 build.46）、`audit-isa.py`（isa 断言）、`artifact-catalog/`（历史 deb 产物） |
| 实机日志 | 用户回传 `/var/mobile/Library/Preferences/.dafeiyupetai.status` 与 `.diag-sb` 两文件（设备无 SSH） |
| 经验沉淀 | `docs/DEV-NOTES.md`（§1–9 历史定案；**§10 = build.46 压缩裁剪/存档读取/双 Tab/联网工具调用**） |
| 记忆库 | `dafeiyupetai-*` 系列条目（MEMORY.md 索引自动加载） |

## 3. 设备与审批边界

- 设备：iPhone 15 Pro · iOS 17.2.1 · RootHide（jbroot `274E246E91791CD7`，随重建引导变化）。
  **设备无终端/SSH：实机操作一律 Filza/应用 UI 图形步骤**；日志回传靠用户发两个文件。
- 中继站：openminds.one，**只收 Responses 流式**（`stream:true,store:false`，顶层 instructions，
  不带 temperature）——SSE 解析在 DFYAI.m `dfyai_streamEvent:`。
- 审批：CI 推送/dispatch/取 artifact 有长期授权；**发 Release/tag、合并 main、上越狱源站前必须问用户**。
- 工作循环：改码 → `_ci/syntax-check.sh` → commit（**绝不提交 `_pkg/*`**；`_ci/` 也在 gitignore）
  → `_ci/push-dispatch.sh` → `watch-catalog-build.sh` → `verify-deb.sh` + `audit-isa.py` →
  交付（GUI 步骤 + 预期日志行）→ 等用户回传日志。
- 说"修好了"必须有实机证据（日志行），编译通过不算。

## 4. 已闭环能力（不要重做）

1. **记忆系统**（build.42–45）：存档 `chat.json` 唯一事实源（只增不删、键集去重、cap 500）+
   `chat.txt` 人读导出 + 面板重建续接 + `memory.json` 摘要（{summary,srcCount,updatedAt unix}）+
   长按菜单五节（上下文/自动压缩/立即压缩/管理视图/摘要状态行）。
2. **图片全链**（build.41）：PHPicker 免权限全分辨率 + 键盘避让 + 发送气泡缩略图 + 历史图回填
   （maxHistoryImages=2）+ DPYImageStore 绑定落盘（单文本单图、4 张/8 MiB 上限）。
3. **选项气泡**：回复 JSON options 剥离进 DPYOptionBubbleView，点击发中文 label。
4. **引擎 mirror = DFYAICompat**：Responses=Codex 线格式 + SSE 流解析；chat 原样；多模态；
   DPYEXT 属性族（protocolOverride/mediaSource/maxHistoryImages/maxHistoryItems/memoryPrefix/
   **tools/functionCallHandler ← build.46 新增**）。
5. **长按菜单「AI 增强」**：皮肤/协议/引擎/联网搜索（build.46）/聊天记录管理 + 折叠高级项；
   不提供注销（SpringBoard 弹窗点不动）；管理视图挂菜单卡片本体（host.window 穿透、
   DFYHost.view 太小——勿再换挂点，build.43/44 两次实机教训）。
6. **皮肤线**：鲸鱼娘转向定案（build.41），Claude 皮肤负载已出包（deb ~1 MB）。

## 5. 接手第一步：交付装机 + 等实机日志（§5 其余验证判据照用）

**产物已过全部本地门禁**（2026-12-17）：

- CI run 49870150089 success，artifact 已下载：
  `_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.48/com.chenlin8023.dafeiyupetai_0.2.0-1+build.48_iphoneos-arm64e.deb`（63 KB）
- `verify-deb.sh build.48`：0 MISSING——build.46 新串（web_search / lite.duckduckgo.com /
  function_call_output / 联网搜索 / ctx trim / result-snippet / 存档仅 / 点开看摘要 /
  记忆摘要已复制到剪贴板 / 聊天记录视图已打开）全 present；退役串（BaseActions-claude /
  dfy_confirmRespring / 现在注销 / 见管理视图 / 当前仅 %lu 条有效对话）全部 gone OK；
  皮肤负载与 sidecar ABSENT；dylib 231 KB、双切片。
- `audit-isa.py`：arm64e 切片，cfstring **auth 403 / plain 0**，LC_CODE_SIGNATURE 完整——硬门禁过。

**接下来只剩交付用户装机**（Filza 装 deb → 注销），按下表对照 `.status` 日志逐项验收；
web_search 实测重点看中继站是否接受 `tools`（预期日志行见下表，400 处置见下）。

| 操作 | 预期 |
|---|---|
| 任意发消息 | `ctx trim: 存档 N 条 → 发送 M 条（已压缩舍弃 X，窗口 6 轮）`（有摘要时） |
| 聊满后点「立即压缩记忆」 | `记忆压缩：开始（N 条旧对话）`——**不再出现「仅 0 条」**（面板关着也能压） |
| 不足 3 轮就点压缩 | `记忆压缩：存档仅 N 条有效对话，聊满 3 轮再试` + 菜单重建（有视觉反馈） |
| 菜单行「聊天记录管理」 | 视图打开，默认「聊天记录」页，顶部双 Tab 可切换 |
| 菜单行「记忆摘要：…」 | 同一视图，默认停在「记忆摘要」页 |
| 问时效性问题 | `web_search tool: 搜索「…」` → `web_search tool: N 条结果回传模型（N 字）` → 回答带事实 |
| 切「联网搜索：关」再问 | 无 web_search 行，模型自称离线 |

**已知风险（留给实测裁决）**：中继站是否接受 `tools` 参数未知。若 400，`mirror fail` +
`mirror request` 日志带服务端原文——届时把 `DPYWebSearchTools()` 请求改走 chat 协议试验，
或在 body 组装处对 responses 分支去掉 tools（代码保留、日志自证，勿盲改）。

工具轮图片回读（`4638744`）：带图消息触发 function_call 时，round>0 从绑定表回读图片，
历史图回填上限 2 张照常生效。

## 6. 更远期待办（用户已提出、未排期）

1. **设置去重/重构**：旧版官方记忆设置与增强设置语义重叠（DEV-NOTES §7.1）。
2. **官方菜单其余节折叠**：需深挖 DFYPetMenu 节构建流程（§7.2）。
3. **多会话/清理规则细分**：按会话粒度清理聊天记录与图片绑定（§7.3）。
4. **系统提示词/常驻记忆编辑 UI**：引擎 memoryPrefix 通道已具备，缺编辑 UI + 独立存储（§7.4）。
5. **B–D 阶段规划**（五类深读成文→设计→实施）待用户拍板（DEV-NOTES §8）。

## 7. 硬禁区（违反即返工，细节见 DEV-NOTES）

- 含自有 ObjC 类/捕获块的产物**只能走仓库 CI**（本地 tc19 缺 PAC 生成，Jikan 四轮实锤）；
  CI 产物不再补 isa，终审断言 `auth>0 plain=0`（`_ci/audit-isa.py`）。
- 主包 block 参数异步使用前必须显式 copy（栈块 retain 是 no-op，PC=0xffff… 实机复现过）。
- `g_lastPanel` 是 weak：菜单逻辑里**一切对话数据从存档读**（DPYChatArchiveLoad），别碰面板。
- SpringBoard 里 UIKit modal 不可靠：浮动卡片挂菜单卡片本体；UIAlertController 点不动。
- NSDate 不是 JSON 合法类型（build.44 安全模式根因）；写盘对象必须 property-list 合法。
- 对可能为 nil 的字符串先判 length 再 `caseInsensitiveCompare:`（返回 0 == NSOrderedSame）。
- pref 双读兼容：NSNumber/NSString 都要接（build.44 autoCompress 教训）。
- `.gitattributes` 二进制逐路径 `-text`；官方 store 根目录名不可改；官方下载器只收 https。
- dylib 必须带执行位；SpringBoard 只加载 arm64e 切片 → FAT 双切片（CI 已处理）。

## 8. 发布备忘（均需用户批准）

- 分支 `fix/options-label-position-isolated` 领先 main 多个提交（含 build.41–46 全链）。
- 上越狱源站：按 `jailbreak-repo-page-standard`（repo-meta.json + make_repo.py，不手改索引）。
- build.46 属修复+新功能，建议实机验证通过后再谈合 main / 发 Release。
