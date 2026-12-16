# HANDOFF — DafeiyuPetAI 交接文档（2026-12-17，build.49 产物已验证待装机）

> 给接手的模型/开发者：本文是唯一需要先读的状态总览；坑与定案细节在 `docs/DEV-NOTES.md`
> （§10 = build.46 定案），硬规则在仓库根 `AGENTS.md`（iOS-Tweaks 工作区级，每次会话自动加载）。

## 1. 一句话现状

**build.48 实机验证（2026-12-17）**：压缩链 ✅（开始→完成→防重入全过）、ctx trim ✅
（存档 42 条 → 发送 2 条，随轮次增长）、双 Tab 管理视图 ✅；**暴露两个新实锤**：
①web_search 调用链通但 DuckDuckGo 国内不可达（`无响应（超时或网络不可达）`，端点选型问题，
非 tools 参数问题——中继站收了 tools 且模型正常发 tool_calls）；②chat 协议工具轮 400
（DeepSeek 原文 `The reasoning_content in the thinking mode must be passed back to the API`——
流式装配只还 content，reasoning_content 没累积没回传）。
**build.49 已修四项**（commit `f388228`，CI run **49890954823** 绿）：
①web_search 端点换必应 RSS（`www.bing.com/search?q=…&format=rss`，国内直连可达；DDG lite 降兜底）；
②chat 工具轮回传 reasoning_content（流内累积→streamResult 并回 message→extract 捕出→followUp assistant 条目带上）；
③桌宠菜单「碎碎念」组整体下架（按标题过滤 dfyStack 行，设置面板已有入口）；
④菜单「记忆摘要」状态行移除（管理视图双 Tab 已覆盖，用户定案）。
产物 `_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.49/com.chenlin8023.dafeiyupetai_0.2.0-1+build.49_iphoneos-arm64e.deb`
（64 KB）。**verify-deb 0 MISSING（format=rss / 必应与 DuckDuckGo / 无响应或 0 条结果 /
reasoning_content 全 present；点开看摘要→gone OK）+ audit-isa cfstring auth 411 / plain 0 全过——
就差装机实测。**接手第一件事见 §5。

> run ID 备注：49866363943（缺 4638744 补丁）已主动取消；49866580300 被 GitHub 侧偶发取消
> （workflow 无 concurrency 配置、脚本也不取消，纯属 infra flake）；49870150089 = build.48（已实机验证）；
> **49890954823 = build.49（当前最新，待实机）。**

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

**build.49 产物已过全部本地门禁**（2026-12-17）：

- CI run 49890954823 success，artifact 已下载：
  `_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.49/com.chenlin8023.dafeiyupetai_0.2.0-1+build.49_iphoneos-arm64e.deb`（64 KB）
- `verify-deb.sh build.49`：0 MISSING——新串（format=rss / 必应与 DuckDuckGo /
  无响应或 0 条结果 / reasoning_content）全 present；退役串（点开看摘要 → gone OK；
  记忆摘要：未生成 / 展开后可手动压缩 / 旧超时文案 / DuckDuckGo 搜索「%@」的结果 均 gone）。
- `audit-isa.py`：arm64e 切片，cfstring **auth 411 / plain 0**，LC_CODE_SIGNATURE 完整——硬门禁过。

**接下来只剩交付用户装机**（Filza 装 deb → 注销），按下表对照 `.status` 日志逐项验收；
web_search 实测重点：必应 RSS 是否真回结果、chat 协议工具轮是否不再 400。

| 操作 | 预期 |
|---|---|
| 菜单「更多设置」展开 | **无「碎碎念」任何行**（间隔/离线开关/听一句，原版菜单组整体下架）；**无「记忆摘要：…」状态行** |
| 任意发消息（已有摘要时） | `ctx trim: 存档 N 条 → 发送 M 条（已压缩舍弃 X，窗口 N 轮）` |
| 问时效性问题（联网搜索开） | `web_search tool: 搜索「…」` → `web_search tool: N 条结果回传模型（N 字，必应）` → 回答带事实 |
| 切「协议：Chat」再问时效性问题 | 工具轮正常推进，**不再出现 `mirror fail: (code 400) reasoning_content`** |
| 必应失败时（海外代理网络） | 自动落到 `（…字，DuckDuckGo）`——两级端点兜底 |
| 双端点都失败 | `web_search tool: 无响应或 0 条结果（必应与 DuckDuckGo 均未返回）` + 模型收到失败说明文本 |

**仍属已知风险（留给实测裁决）**：①必应 RSS 对中文 query 的返回质量（HTML 实体/CDATA
解析已处理，但 query 语言相关性未实测）；②reasoning_content 只在 chat 协议流式线补齐——
若中转站对 chat 请求也强制 stream（现配置如此），链路已通；若后续切非流式 chat，非流式响应
里 reasoning_content 在 message 上直接可得，extract 已顺带兼容。400 若仍现，`mirror request`
日志带服务端原文，把原文发回来再定。

工具轮图片回读（`4638744`）：带图消息触发 function_call 时，round>0 从绑定表回读图片，
历史图回填上限 2 张照常生效。

## 6. 更远期待办（用户已提出、未排期）

1. **设置面板调整一直是失败的（用户原话，待排期最高优先）**：旧版官方记忆设置与增强设置
   语义重叠（DEV-NOTES §7.1）；目标是「完全可掌控」。具体方向待用户拍板后展开。
2. **提示词管理/可见化（用户需求，build.49 遗留）**：用户无法确定每次发送的是「摘要+最近几轮」
   还是「全部对话」——ctx trim 日志行已能自证，但用户要的是面板级的发送预览/编辑能力；
   与 §7.4 memoryPrefix 编辑 UI 可合并做。
3. **官方菜单其余节折叠**：需深挖 DFYPetMenu 节构建流程（§7.2）。
4. **多会话/清理规则细分**：按会话粒度清理聊天记录与图片绑定（§7.3）。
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
