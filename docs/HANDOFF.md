# HANDOFF — DafeiyuPetAI 交接文档（2026-12-20 晚，用户叫停：方向待想清楚，2.3 / 批次 3 挂起）

> 给接手的模型/开发者：本文是唯一需要先读的状态总览；坑与定案细节在 `docs/DEV-NOTES.md`
> （§10 = build.46 定案），硬规则在仓库根 `AGENTS.md`（iOS-Tweaks 工作区级，每次会话自动加载）。

## 1. 一句话现状

**当前（2026-12-20 晚，build.72 回执已到）**：设备在用 **build.72**（`54e4b25`，v6.5）。用户报两项：
①推理强度点选后看不到当前选的是哪档；②多次通信失败，气泡报「响应内容为空或超过 65536 字符」。

**两项的定案（2026-12-20 只读分析，证据见 §5「build.72 实机回执」）——同时更正 2.1 / 2.2 的误判**：
- 「超过 N 字符」**从来不是回复太长**。每次失败都发生在联网搜索**第 2 轮之后 0–4 秒内**，诊断尾是
  `stream events=46–97 … bytes=2–3 万 text=0 err=-`：引擎工具循环写死 `round < 2`，第 3 个请求的响应
  仍是 function_call，不再执行、正文为空 → 走的是「空」分支，只是报错文案把上限数字拼在了一起。
  8192 → 32768 → 65536 三次放宽都没打中根因（设备史上没有一次「两次搜索之后成功」的请求）。
  次要原因：后续轮只带上一轮的工具条目，第 1 轮的搜索结果在第 3 个请求里被丢掉。
- 官方面板单元格**不渲染行 subtitle**（`detailForItem:` 只认 choice 的当前项和几个特定键）。所以
  推理强度行的「当前档位」、2.2 写的轮数 / 触发条数语义副标题，在设备上从来没显示过；
  节 footer 才渲染。

**状态（2026-12-20 晚）：用户叫停，项目暂停、等方向决定。** 用户原话：「收工吧，我的改进方向有些混乱了，
因为继续下去似乎贴近 dsh-go 的方向。我需要好好想想」。**2.3 与批次 3 全部挂起——下次会话不要主动开工、
不要催，先听用户的方向决定。** 已备好的东西都在：两项问题的定案（上）、2.3 方案（§5「2.3」：A 工具循环
跨轮累积 + 上限 2→4 + 到上限强制作答；B 推理强度改原生 choice 行；C 行提示挪进节 footer）、批次 3 设计
（§6）。方向定了随时能接着做。
（我的理解，用户未确认：与 dsh-Go 重叠的主要是批次 3 的桌宠自主记忆工具和其后的设备操控；
2.3 的 A 只是把已发布的联网搜索修到不失败，B / C 是面板修补，都与方向无关。）
实机日志归档在 `_ci/device-logs/INDEX.md`（b66-67 … b72）。

**仓库与发布（2026-12-20 晚，用户点名执行）**：
- **main 已对齐实测线**：在 feature 分支上 `-s ours` 合并了 main 独有的诊断提交 `8c3bb1e`（DFYFrameImportStore
  诊断钩子，103 行；真合并在 `DafeiyuPetAI.m` 冲突，且合并后的组合没上过设备）。合并提交 `e70393d` 的树与
  `f827cf5` 逐字节一致，main 与 `fix/options-label-position-isolated` 现在同指 `e70393d`；诊断钩子代码不并入，
  要用从 `8c3bb1e` cherry-pick。提交带 `[skip ci]`，没有触发多余的构建。
- **GitHub Release `v0.2.0`（pre-release，tag 打在 `e70393d`）**：五个实机验证过的里程碑 deb——build.26（`af0e7ef`）/
  40（`bfd16d0`，36.5 MB 含皮肤包）/ 49（`f388228`）/ 66（`282e85c`）/ 72（`54e4b25`）+ `SHA256SUMS-v0.2.0.txt`。
  发布前过 `_ci/release-gate.py`（control / dylib 执行位 / arm64e 切片 isa auth>0 plain=0，5/5），发布后回抓哈希
  5/5 一致。地址 https://github.com/Chenlin8023/DafeiyuPetAI/releases/tag/v0.2.0 。
- **上越狱源站：暂缓**——用户 2026-12-20 原话「越狱站先放着，成品没达到我的心理预期」。不要再提上源站，
  等他自己开口。

**轮数 / 触发条数语义（2026-12-20 已口头答复用户，后续别改口）**：上下文轮数管「发送什么」——每次请求带
最近 N 轮（2N 条）+ 已有摘要，窗口外的不原样发送；压缩触发条数只管「什么时候压缩」——窗口外的未压缩
旧对话攒够 M 条才把它们压成摘要刷新一次。两个数不需要大小关系（20 轮 + 30 条合法），硬约束只有
ctxTokens 与请求体上限。（这段话 2.2 只写进了行副标题，设备上看不到，2.3 挪进节 footer。）

**以下为已闭环的历史节点（12-17，仅供追溯；逐批次流水在 §5）**

**build.49 实机验证（2026-12-17 05:16–05:29，.status+chat.json 实锤）**：三修全过——
①菜单精简 ✅（碎碎念组/摘要状态行全没了）；②web_search ✅（必应 RSS 出结果：
`5 条结果回传模型（1031/1436/1439 字，必应）` 多次复现；DDG 兜底逻辑在，一次双端点失败有正确文案）；
③chat 协议 reasoning_content 400 ✅ 消失（chat 工具轮正常推进）。
**新实锤一条**：chat 协议回复被截——`max_tokens:420` 只在 chat 分支发送（DFYAI.m:980），
DeepSeek thinking 模型把额度烧在 reasoning 上 → content 空（两次 `mirror fail: (code -4)
响应内容为空或超过 8192 字符`）或正文截断（26/31/96 字符超短回复，chat.json 里模型自述
「两次断」）；responses 协议不带 max_tokens（05:27 一次 712 字符长回复正常）——
这就是「chat 有字数限制、responses 没有」的根因，**不是中继站限制，是我们自己发的 420**。
清空对话行为正常（图片仓库+存档+摘要全清）。**记忆+压缩链用户判定「初步完成」。**
**build.50（commit 3121f79，run 49912044046，verify+audit 全过）**：chat max_tokens 默认
420→4096（kDFYAIMaxTokens，原版常量；responses 分支本就不带）；菜单新增「回复字数」行
（512→2048→4096→8192 循环，写 maxTokens 偏好）；engine 日志后追加 `max tokens: N（chat 协议生效）`
自证行。**待装机验证：chat 协议长回复不再截断。**下一阶段目标见 §6（重排序过）。

> run ID 备注：49866363943 已取消；49866580300 infra flake；49870150089 = build.48；
> 49890954823 = build.49；49912044046 = build.50；**49953664238 = build.51（B0 诊断包，待实机）。**

## 2a. B0：设置.app 入口修复（✅ 2026-12-18 完成，build.56；本节为排查过程存档）

**用户定案**：设置.app 入口不显示是**待修 bug**（此前误判为设备限制），设置面板是管理源头，
桌宠长按菜单只做快捷入口。

**已排除（deb 侧全合规）**：入口 plist 在（entry/Filter 格式合规）、bundle Info 合规
（NSPrincipalClass=RootListController）、bundle 二进制 PAC 断言过（auth 1/plain 0、签名全）。
问题必然在设备侧。候选根因：①PL 目录落点（roothide jbroot 映射）②Settings 沙盒读不到
③RootHide bootstrap 的 PL 组件没装 ④Settings 对 PL 快照缓存。

**build.51（commit 740d1d3，run 49953664238）**：diag 扩展——启动时把 PL 诊断整段落
`.diag-sb`。**build.51 实测定谳（2026-12-17 11:18）：`/var/jb` 在这台设备上根本不存在**
（readlink/stat/opendir 全 errno=2，连裸 `/Library/...` 也 stat 不到）——roothide jbroot
被隐藏，二进制里的 `/var/jb` 字面量不是有效路径（本包 roothide native 直装不过转换器，
字面量原样保留）。

**build.52（commit 900483f，run 49967125502）实测定谳（2026-12-17 11:54）**：jbroot 真身 =
`/var/containers/Bundle/Application/.jbroot-274E246E91791CD7`（RootHide 藏在 Application 容器）；
dylib 加载自 `<jbroot>/usr/lib/TweakInject/`（RootHide 布局，非 MobileSubstrate）；
RootHide `jbroot()` API dlsym 命中；**`<jbroot>/Library/PreferenceLoader/Preferences/
DafeiyuPetAIPrefs.plist` 存在（184 字节）——入口文件落点正确**。

**build.53（commit 727c333，run 49971723548）实测定谳（2026-12-17 12:29）**：
①**PL 组件在跑**：TweakInject 有 `PreferenceLoader.dylib` + `PreferenceLoader.plist`；
②**PL Preferences 目录 24 个邻居 entry 全在列**（Crane/BioProtect/MUtool/官方桌宠
`com.minis.dafeiyupet.prefs.plist` 等）；③**我们的 bundle 三件全在位**（二进制 68208B +
Info.plist 524B）+ entry plist 184B（被 dpkg 转成 binary plist）。**一切都在位，唯独不显示
→ 唯一剩余可能：entry plist 内容/格式与邻居有差异**。

**build.54（commit e9543f8，run 49976421805）实测定谳（2026-12-17 13:34）**：用户确认
**其他插件面板在设置.app 全部显示** → PL/Settings 侧全排除。v4 逐字段对比抓到差异：
**我们的 entry plist 多一个 `Filter`（邻居都没有）、缺 `detail`/`isController`/`icon`
三字段，bundle 里连 icon.png 都没有**。

**build.56（commits 0f632c1+458ed52，run 49985233120 失败=plist 漏闭合标签已修 + 49992014631 绿）**：
entry plist 逐字段对齐邻居结构（bundle/cell/detail=DafeiyuPetAIPrefsRootListController/
icon=icon.png/isController=1/label，Filter 移除）+ bundle 补 icon.png（蓝底小白鲸 883B）。
deb 内已人工确认：entry plist 六字段全齐、icon.png/二进制/Info.plist 三件在位、audit-isa plain 0。
**（已闭环）build.56 装机后入口显示 = B0 完成；「设置面板做成管理源头」由 C3 v6 落地（见 §5）。**

## 2. 坐标

| 内容 | 位置 |
|---|---|
| 插件源码 | `DafeiyuPetAI.m`（~2800 行，手动 swizzle，无 Logos）+ `Reconstructed/`（DFYAI/DFYBubbleView/DPYOptionBubbleView，运行时类名带 Compat 后缀防同名双注册） |
| 逆向产物 | `../../analysis/minis-dafeiyupet-172/`：`work/decompiled.c`（全量反编译，地址=arm64 切片）、`original/` 官方 deb |
| 本地 CI 助手 | `_ci/`（gitignore 不入库）：`syntax-check.sh`（tc19 语法自检）、`push-dispatch.sh`（推分支+dispatch）、`watch-catalog-build.sh <run-id>`（盯 CI+下载 artifact）、`verify-deb.sh`（新串清单随批次更新，当前到 2.2 / v6.5）、`audit-isa.py`（isa 断言）、`artifact-catalog/`（历史 deb 产物） |
| 实机日志 | 用户回传 `/var/mobile/Library/Preferences/.dafeiyupetai.status`（SpringBoard 侧）与 `.dafeiyupetai.prefs.diag`（设置侧）两个文件（设备无 SSH）；历次回传已本地归档 `_ci/device-logs/INDEX.md` |
| 经验沉淀 | `docs/DEV-NOTES.md`（§1–9 历史定案；**§10 = build.46 压缩裁剪/存档读取/双 Tab/联网工具调用**） |
| 记忆库 | `dafeiyupetai-*` 系列条目（MEMORY.md 索引自动加载） |

## 3. 设备与审批边界

- 设备：iPhone 15 Pro · iOS 17.2.1 · RootHide（jbroot `274E246E91791CD7`，随重建引导变化）。
  **设备无终端/SSH：实机操作一律 Filza/应用 UI 图形步骤**；日志回传靠用户发两个文件。
- 中继站：openminds.one，**只收 Responses 流式**（`stream:true,store:false`，顶层 instructions，
  不带 temperature）——SSE 解析在 DFYAI.m `dfyai_streamEvent:`。
- 审批：CI 推送/dispatch/取 artifact 有长期授权；**发 Release/tag、合并 main、上越狱源站前必须问用户**。
- 工作循环：改码 → `_ci/syntax-check.sh` → commit（`_pkg/` 是第一晚的打包暂存残留，2026-12-20 已从
  版本库移除并忽略；`_ci/`、`docs/CHAT-RECOVERY-2026-12-18.*` 也在 gitignore，都别提交）
  → `_ci/push-dispatch.sh` → `watch-catalog-build.sh` → `verify-deb.sh` + `audit-isa.py` →
  交付（GUI 步骤 + 预期日志行）→ 等用户回传日志。
- 说"修好了"必须有实机证据（日志行），编译通过不算。

## 4. 已闭环能力（不要重做）

1. **记忆系统**（build.42–45 建，1.1/1.2 定型）：存档 `chat.json` 唯一事实源（只增不删、键集去重、cap 500）+
   `chat.txt` 人读导出 + 面板重建续接 + `memory.json` 摘要（{summary,srcCount,updatedAt unix}）；
   设置项归设置面板「记忆与上下文」节（自动压缩开关 / 压缩触发条数 / 压缩规则补充 / 上下文轮数），
   桌宠菜单只留 立即压缩记忆 / 清除；官方聊天面板「新对话」= 整会话重置（存档 / 摘要 / 图片仓库）。
2. **图片全链**（build.41）：PHPicker 免权限全分辨率 + 键盘避让 + 发送气泡缩略图 + 历史图回填
   （maxHistoryImages=2）+ DPYImageStore 绑定落盘（单文本单图、4 张/8 MiB 上限）。
3. **选项气泡**：回复 JSON options 剥离进 DPYOptionBubbleView，点击发中文 label。
4. **引擎 mirror = DFYAICompat**：Responses=Codex 线格式 + SSE 流解析；chat 原样；多模态；
   DPYEXT 属性族（protocolOverride/mediaSource/maxHistoryImages/maxHistoryItems/memoryPrefix/
   **tools/functionCallHandler ← build.46 新增**）。
5. **桌宠长按菜单「AI 增强」**（v6 起只留即时操作与桌宠专属项）：桌宠皮肤 / Claude 动作自动导入
   （仅选了 Claude 时）/ 聊天记录管理 / 立即压缩记忆 / 清除聊天记录与图片；协议 / 引擎 / 字数 /
   联网 / 压缩等一次设置项已全部归设置面板。不提供注销（SpringBoard 弹窗点不动）；管理视图挂
   菜单卡片本体（host.window 穿透、DFYHost.view 太小——勿再换挂点，build.43/44 两次实机教训）。
6. **皮肤线**：鲸鱼娘转向定案（build.41），Claude 皮肤负载已出包（deb ~1 MB）。

## 5. 接手第一步：交付装机 + 等实机日志（§5 其余验证判据照用）

> **▶ 2026-12-20 收工点：最新一批是本节的「2.2」块（build.72，已交付用户）。**
> 接手先等用户回传 `.dafeiyupetai.status` + `.dafeiyupetai.prefs.diag`，按该块的三条验收判据下结论。
> 本节按时间顺序追加；各块标题里的状态（待装机 / ✅ 已实机验证）以块内「实机回执」为准。
> 从 build.49 起是 12-17 的历史验收表，判据仍可复用。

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

**B0 完成（2026-12-18 用户确认）**：build.56 装机后**设置.app 出现「大肥鱼 AI 增强」入口且正常打开**。
表现为设置主列表中的独立插件条目（PL 标准行为，与官方「大肥鱼Pet」平级）——是否合并进官方入口
归 C 阶段「设置面板统一」定案。修复内容：entry plist 对齐邻居结构（补 detail/isController/icon、
移除 Filter）+ bundle 补 icon.png。诊断代码（PL diag v1–v4）保留在包内，后续排查可复用。

**C0 完成（2026-12-18，build.57 已实机验证）**：run 50110021144 绿。
用户实机回传（.status 01:37-01:41）确认：联网搜索、记忆压缩、协议切换、上下文/聊天记录
视图全部工作。内容：Root.plist 补全 9 键（联网/压缩/轮数/菜单高级项）；官方聊天面板
「···」more 菜单 hook（dfy_presentSheet:sender:，9 动作+破坏性项特征识别）并入两开关
（v6 按「一个设置只出现一次」删掉了该表里的两个开关；`dfy_more:` 现由 1.2 用来包「新对话」，见下）；碎碎念下架改按 tag 0x6b/0x6c；
menuAdvanced 双读。

**C1（2026-12-18，build.59；两级子页方案，后被 C3 v6 整体取代——子页 plist 已全删，存档）**：run 50125384435 绿（build.58 因
Appearance.plist 闭标签笔误失败已修），verify/audit 过（auth 463/plain 0），三个子页
plist 已打进 deb Resources。**面板两级重排**（响应用户诉求：专业/精简/符合使用优先级）：
```
根页「大肥鱼 AI 增强」
├─ 基础（免进二级、常用开关平铺）
│   联网搜索 / 自动记忆压缩 / 上下文轮数
└─ 分类设置
    ├─ 引擎与协议 → Engine.plist（协议 / 实现引擎 / 最大输出 tokens）
    ├─ 外观与皮肤 → Appearance.plist（桌宠皮肤 / Claude 全量动作）
    └─ 高级选项 → Advanced.plist（菜单高级行开关 + 后续扩展位）
```
prefs bundle 增 3 个 ListController（DafeiyuPetAIPrefs.mm），清掉死链 DPYDiagnosticsCell
（代码中不存在该类，点击无反应）。**「菜单高级项」改名「菜单高级行」**并补 footer 说明
（用户此前不知其作用——语义=桌宠长按菜单 AI 增强节的低频行收起开关）。
**验收（装机后）**：设置入口 → 根页两组四行 + 三个子页全部可进、值可改；子页改动照旧
生效（键与 C0 相同，仅换了页面容器）。

**C2-fix（2026-12-18，build.61；specifiers 钩子方案，build.62 实机未生效，由下面的 v4 build.64 取代，存档）**：build.60 实机注入未生效（用户确认
官方面板无外来入口）。根因分析：官方 DFYPrefs.bundle **惰性加载**（用户点开「大肥鱼Pet」
才加载），我们此前 8 秒重试窗口远不够；且 Settings 进程无任何日志通道（.status 是
SpringBoard 侧的），失败无从排查。修复（run 50210707468 绿，verify/audit 过，
`dafeiyupetai.prefs.diag` 字符串确认进 Prefs 二进制）：
①重试窗口 8s→**10 分钟**（每 5 秒查 DFYRootListController 是否已加载）；
②**Settings 进程诊断日志**：`/var/mobile/Library/Preferences/.dafeiyupetai.prefs.diag`
（Prefs bundle 写；记录 loaded/install（override 版 or super 版）/注入行数/放弃原因）。
**验收（装机后）**：打开 Settings → 等 ≥5 秒 → 点「大肥鱼Pet」→ 尾部应出现「基础」
「分类设置」两组。无论成败，拉取 .dafeiyupetai.prefs.diag 看三段：loaded 行在（Prefs
加载正常）；install 行在且标 override/super 版（hook 挂上）；「注入：官方面板 N 行 +
我们 M 行」在（成功）或「10 分钟内官方类未出现/官方 specifiers 为空」（下一步线索）。
**若 install 行缺失**：Prefs bundle 本身没进 Settings（PL 加载问题，回到 B0 排查线）。
（auth 463/plain 0），注入符号（DFYAIInjectedRoot/DFYRootListController）确认进
Prefs 二进制。**两入口合二为一**：hook 官方 `DFYRootListController.specifiers`
（method hook + super 兜底 + 8 秒重试等官方 bundle 加载），把「AI 增强」基础组 +
分类设置注入「大肥鱼Pet」面板尾部；防重标记行 DFYAIInjectedRoot。**本版独立 entry
「大肥鱼 AI 增强」仍保留作保底**（注入失败时兜底入口可用）——实机确认注入成功后
下版移除 entry plist 即完成合体。
**验收（装机后）**：设置 → 大肥鱼Pet → 面板尾部出现「基础」「分类设置」两组；
两组行与子页全部可用 = 注入成功 → 可放心删独立入口。注入失败则官方面板照旧
（hook try/catch 保护），独立入口兜底。
**C2 注入实机验证成功（2026-12-18 14:26，build.64/v4）**：diag 实锤
`install: hook DFYRootListController.rebuild 已挂` + `注入：官方面板 9 节 + 增强 1 节（4 行）`；
用户确认官方面板底部可见「大肥鱼 AI 增强」分组。已知局限：官方 bundle 点开才加载 →
首次打开永远赶不上钩子（第二次 rebuild 起生效）。

**C3 v6 实机验证通过（2026-12-18 23:08，build.66，用户评价「排布还算可以」）**：diag 实锤
`install: hook DFYAISettingsPage.rebuild 已挂（v6 供应商页）` / `重构：官方 9 节 → 5 节（调校 12 项）
+ 并入：聊天 2 / 调校 1 / 关于 1（v6）` / `供应商页：并入 3 项（v6）`；首次打开即生效。
小待办（日志刷屏）已在批次 1（build.67）处理：成功 / 跳过行只记首次 + 256 KB 上限。

**面板小修批次 1（2026-12-19，build.67，`f23b4ff`，run 50334628498）——✅ 已实机验证（回执见下）**：只动 `DafeiyuPetAIPrefs.mm`。
① **去双「保存」**：官方 `DFYTextController` 自带页内 UIButton + 页眉 UIBarButtonItem 两个保存
（REVERSE-DOSSIER §6.2）。用户定案「删页内、留页眉」→ 后置钩子 `viewDidLayoutSubviews`，
**仅对我们自己的键**（`maxTokens` / `ctxRounds`）：页内按钮移出视图层级，说明文字改以输入卡片底边为基准；
官方文字页原样（要全去只需去掉键过滤）。
② 回复字数占位符 420 → 4096（build.50 改默认值后的遗留）。
③ Prefs 诊断日志：rebuild 的成功 / 跳过行只记首次（`PrefDiagOnce`），文件 256 KB 上限；异常行照常写。
产物：`_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.67/com.chenlin8023.dafeiyupetai_0.2.0-1+build.67_iphoneos-arm64e.deb`
（77048 B），sha256 `25c56fefb185cd7a0e400f4908b4fbc5d99b0a03b4c9596146995023b4d30d5c`；
build.66 备份在 `_ci/prev-build.66/`（sha `74e94c6a…0ab39`，设备在用的那版）。
**门禁（2026-12-19）**：CI run 50334628498 绿（「Install ldid」一步 24 分钟属正常，build.66 也是 21 分钟）；
`verify-deb.sh build.67` 0 MISSING——Prefs 二进制新增 7 串全在、占位符「420」已消失
（清单里「更多设置 / 收起高级项」是 v6 菜单精简的退役串，build.66 同样不存在，已改列 gone）；
`audit-isa.py`：主 dylib cfstring **auth 459 / plain 0**、Prefs 二进制 **auth 100 / plain 0**，LC_CODE_SIGNATURE 均在。
本批只动了 Prefs 二进制：装机后把「设置」App 从后台划掉重开即可，不必注销。
**验收（装机后）**：设置 → 大肥鱼Pet → AI 设置 → 回复字数上限——页内无「保存」，只有页眉右侧一个，
说明文字紧贴输入框下方（无空洞），页眉「保存」能存值；聊天节的「上下文轮数」同样。
回传 `.dafeiyupetai.prefs.diag`，应见
`install: hook DFYTextController.viewDidLayoutSubviews 已挂（页内保存移除）` 与
`文字页：已移除页内保存，只留页眉保存（key=maxTokens）`（每个键每次启动只记一次）；
反复进出面板，「重构：…」「供应商页：并入 3 项」各只有一行。

**build.67 实机回执（2026-12-19/20，用户三份日志）**：批次 1 过——双保存命中 `key=maxTokens`；
重构 / 供应商页注入每次都成功、无异常行。**用户报三项入口缺失，定性如下**：
①上下文轮数 / 自动记忆压缩在根面板聊天节（日志「聊天 2」每次都在），但实机确认看不到
→ **items 级插入未渲染**（反编译：根面板数据源活读 sections、`setItems:` 是普通 ivar 写、
模型层全成立——渲染矛盾未定谳，留待 1.1 的结构 dump 比对）；
②皮肤入口 v5 定案在桌宠菜单，设置里没有；且日志 `skin: pref=claude 但皮肤负载不存在 → 按鲸鱼娘生效`
状态错位；③压缩规则无说明。
**用户 2026-12-20 定案**：压缩触发条数可自行填写（太低）+ 允许自定义压缩规则；
「1.1 先做，没问题了再开始批次 2」。

**面板 1.1（2026-12-20，build.68，`9a76c9a`，run 50347561944）——✅ 已实机验证（回执见下）**：
- 根面板新增「记忆与上下文」节（行为节之后）：自动记忆压缩 switch（说明带当前阈值）/
  压缩触发条数 text（0 = 只手动）/ 压缩规则补充 text（追加进压缩请求，冲突以用户为准）/
  上下文轮数 text；聊天节 items 级插入路径整体撤销。
- 根面板新增「桌宠皮肤」节：action 行（副标题显示当前）→ 弹窗切换 鲸鱼娘 / Claude，
  写自己域 skin 键（与桌宠菜单同键），注销后生效。**入口形态（弹窗切换）是我定的默认、用户未逐项确认**
  ——若只想要指路行，只改 `DFYAI_SkinItem` 即可。
- 引擎（主 dylib）：`compressThreshold`（默认 6，0 = 关自动）+ `compressRules` 进共享键集
  （官方文字页保存写官方域 → 引擎官方域优先读）；压缩开始日志带「含自定义规则」标记。
- **结构 dump**：重构后落一行 `结构：标题(行数) …`——装机日志与界面逐节比对，定谳渲染问题层级。
- 版本标记 v6.1（loaded / 重构 / 供应商页三行日志都带）。
产物：`_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.68/com.chenlin8023.dafeiyupetai_0.2.0-1+build.68_iphoneos-arm64e.deb`
（79234 B），sha256 `e85465383b15b7ab3d5f7f22f42fb17621a6ee83ad0bba838d5e77fb3d004fcc`；
build.67 备份在 `_ci/prev-build.67/`（sha `25c56fef…0d5c`）。
**门禁（2026-12-20）**：CI run 50347561944 绿；`verify-deb.sh build.68` 0 MISSING（Prefs 新串 9 条全在，
主 dylib compressThreshold / compressRules 在）；`audit-isa.py`：主 dylib **auth 463 / plain 0**、
Prefs **auth 125 / plain 0**。**本批动了主 dylib（压缩链）→ 装机后必须注销**，只划掉设置不够。
**验收（装机后）**：根面板行为节之后见「记忆与上下文」4 行 +「桌宠皮肤」1 行；改触发条数为 0
后自动压缩不再触发（手动仍可）；填规则补充后压缩开始日志带「含自定义规则」；皮肤弹窗切换后
注销生效；结构 dump 与界面逐节一致。

**build.68 实机回执（2026-12-20）**：1.1 的节级方案成立——结构 dump
`手势(13) 记忆与上下文(4) 桌宠皮肤(1) 外观(1) AI(5) (5) 调校（低频，一般不动）(13)`（第 6 节标题是官方自带的
空串；这里早先被抄成「手动 / 聊天 / 调校」，2026-12-20 按 prefs.diag 原文更正），新节渲染、`key=ctxRounds`
页内保存命中移除、压缩「含自定义规则」跑通（8 条 → 159 字）、皮肤弹窗写入成功。
**这也反证了 v6 的谜题：聊天节本来就是 5 项，我们 items 级插进去的 2 项从未渲染——机制仍未定谳，
但结论够用：以后一律独立成节。** 用户新报四项：
①「压缩触发条数 / 压缩规则补充」又出现双「保存」——1.1 的键集合漏了这两个键；
②输入框能输汉字、压缩规则不能换行——官方文字页对非官方键原样落盘不校验，且这两行没开多行；
③**「新开对话后继承了前一会话的摘要」**——用户点的是聊天面板「···」里的官方「**新对话**」
（破坏性项，标题 CFString@0x91468；REVERSE-DOSSIER §4.4 把它写作「清空对话」是按语义推断的，以本条为准）：
官方处理器只清面板内存，不碰我们的存档 / 摘要 / 图片仓库，下次开面板存档把旧对话重建回来；
④清理聊天记录和图片时，被压缩对话对应的图片也要清掉。

**面板 1.2（2026-12-20，build.69，`c3a0076`，run 50362243206）——✅ 已实机验证（2026-12-20 回执）**：
数字键盘 / 校验拦截（用户实测两次「拦下不合法输入」）/ 四文字页单保存 / `只包官方「新对话」` /
`会话已重置（官方新对话）` 后 `chat save: 0 条` 干净开局 + `mirror ok` / 压缩含自定义规则照常。
- Prefs：键集合补全（`DFYAI_OwnTextKeys` 四键）；数字键（回复字数上限 / 上下文轮数 / 压缩触发条数）
  在 viewDidLoad 后换数字键盘；`save` 前做整数与范围校验（16–8192 / 0–200 / 0–1000，越界弹
  「无法保存」不落盘；留空 = 清掉用默认）；压缩规则补充 `setMultiline:`（UITextView，回车换行，≤2000 字）。
- 引擎：`DPYIntPref`（字符串必须整串是整数，否则回落默认）供 ctxRounds / compressThreshold，
  容忍设备上已存的汉字值。
- **官方「新对话」= 整会话重置**：`dfy_more:` 调用期间，给标题精确为「新对话」的
  `+[UIAlertAction actionWithTitle:style:handler:]` 包一层（原处理器显式 copy），点击先
  `DPYResetSession`（存档 / chat.txt / 摘要 / 图片仓库 / 面板内存）再走官方逻辑。三路清空
  （桌宠菜单 / 聊天记录视图 / 官方新对话）统一走 `DPYResetSession`，
  日志 `会话已重置（<来源>）：存档 / 摘要 / 图片绑定`。
- **压缩后清图**：压缩完成即删掉绑定在被压缩旧对话上的图片，日志 `压缩对应图片已清理：N 张`。
产物：`_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.69/com.chenlin8023.dafeiyupetai_0.2.0-1+build.69_iphoneos-arm64e.deb`
（81596 B），sha256 `b998e404719f3b1c0e7f5aca619b7b515e2861bca690f52c66345fce40b0da29`；
build.68 备份在 `_ci/prev-build.68/`（sha `e8546538…4fcc`）。
**门禁（2026-12-20）**：CI run 50362243206 绿；`verify-deb.sh build.69` 0 MISSING（Prefs 新串全在；
主 dylib「会话已重置 / 压缩对应图片已清理 / 只包官方「新对话」」与 `dfy_more:` /
`actionWithTitle:style:handler:` / `purgeImagesForUserTexts` 在，旧的两条清空文案已消失）；
`audit-isa.py`：主 dylib **auth 468 / plain 0**、Prefs **auth 138 / plain 0**。动了主 dylib → **必须注销**。
**验收（装机后，需注销）**：①三个数字行点进去是数字键盘、只有页眉「保存」；输入越界值（如 99999）
弹「无法保存」且不落盘；②压缩规则补充可回车换行，保存后重进换行还在；③聊天面板「···」→「新对话」后
发一条新消息：`.status` 有 `会话已重置（官方新对话）…`，新请求的 `mirror request` 里不再有
`[早期对话记忆摘要` 前缀，聊天记录视图为空；④触发一次压缩后 `.status` 出现 `压缩对应图片已清理：N 张`
（仅当被压缩对话带过图）。

**批次 2（2026-12-20，build.70，`4db5f7e`，run 50374076814）——✅ 已实机验证（回执见下）**：
- **reasoning 回传修复（DeepSeek thinking 400）**：引擎流内捕获 reasoning 输出项（`output_item.done`
  type=reasoning + completed 兜底）与 reasoning 增量文本；`streamResult` 并回 output；工具轮在
  function_call 前原样重放；一条都没有时按合成开关补 `{type:reasoning,summary:[],content:[reasoning_text]}`
  ——**合成默认关**（PetDFY 原版默认开但只在 plaintext 形态生效；我们不发 include，合成留给角落场景，
  实机遇 400 再开）。形状对齐 PetDFY 原版逆向（`PetDFY-merged/prefs-src/PDAIHelpers.m` 944–1036，
  注释带原版地址标注）。
- **思维链 / 推理强度**：thinking（服务默认/启用/关闭）+ reasoningEffort（服务默认/none/minimal/low/
  medium/high/xhigh/max）choice 行进供应商页；**默认「服务默认」什么都不发**（openminds Codex 线对
  多余参数敏感，temperature 曾 400），用户显式选择才发；off = responses `reasoning:{effort:none}` /
  chat `reasoning_effort:"none"`。
- **上下文上限（Token）**：ctxTokens 共享键（官方域优先），CJK=1 其余=0.25 粗估，超出从最旧裁
  （至少保最新一条）；0/留空 = 不限；日志 `ctx token trim: 上限 N → 按估算再裁最旧 M 条（余约 X token）`。
- **去 Ollama**：引擎分支 / 请求体 / 模型列表全删（`num_predict` 串退役）；官方 AIProvider choice
  收敛为单项「OpenAI 兼容」，历史值停在 ollama 的自动改回 0 并刷 AIConfigurationRevision（diag：
  `供应商：历史选择为 Ollama，已改回 OpenAI 兼容`）。
- 与 PetDFY 的有意偏差：不发 `include:["reasoning.encrypted_content"]`（不动现在能跑通的 openminds 线）；
  maxTokens 仍只 chat 发；多轮历史不存 reasoning（存档 schema 不变，工具轮内重放已够修 400）。
产物：`_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.70/com.chenlin8023.dafeiyupetai_0.2.0-1+build.70_iphoneos-arm64e.deb`
（84004 B），sha256 `a5cb82c910871b6145fa53b53511e1cb0ef3650b1c5d2fcdd0f9e92542d91f81`；
build.69 备份在 `_ci/prev-build.69/`。
**门禁（2026-12-20）**：CI run 50374076814 绿；`verify-deb.sh build.70` 0 MISSING（新串全在，
`num_predict` 已退役消失）；`audit-isa.py`：主 dylib **auth 481 / plain 0**、Prefs **auth 162 / plain 0**。
动了主 dylib 与引擎 → **必须注销**。
**验收（装机后，需注销）**：①供应商页「AI 增强」节变 6 行，「供应商」choice 只剩 OpenAI 兼容；
②联网搜索 + DeepSeek thinking + responses：工具轮不再 400（`mirror ok`）；③思维链选「关闭」→
`mirror request` 出现 `"reasoning":{"effort":"none"}`，选回服务默认后消失；④上下文上限填小值（如 2000）→
`ctx token trim` 出现且旧对话被裁；⑤openminds 线回归：默认不发新字段，`mirror ok` 照旧。
**批次 2 实机回执（2026-12-20）**：①③⑤全过——DeepSeek responses 连续两轮 web_search `mirror ok`
（400 消失）、供应商页 6 项、ctxTokens 文字页、openminds 线照常；唯一失败 = 04:16:19 回复触
8192 字符上限（两轮搜索结果把回答拉长）→ 2.1 修。

**2.1（2026-12-20，build.71，`23177a0`，run 50382202695）——✅ 已实机验证（设备在用；回执见下）**：
- **回复上限放宽**：`kDFYAIMaxTextLength` 8192→**32768**（历史条目 / 记忆前缀共用）；非流式响应体
  64 KiB→**512 KiB**（chat 3 万字 CJK 回复的 JSON 约 96 KB）；纯文本请求体 256 KiB→**1 MiB**；
  `maxTokens` 钢位 8192→**65536**（引擎夹紧 + 面板校验 + 文案同步）。流式文本上限 65536 不变（2 倍余量）。
- **推理强度改自由档位**：choice 八档 → 文本行（用户 2026-12-20：现在各模型的思考强度一般是
  关闭 / low / high / max，minimal、medium 早已取消；固定七级枚举必有冲突风险，且不同服务端对
  非法值是 400 还是静默忽略没有保证）。档位词校验（字母数字 _-，≤16 字）后原样下发；留空 / auto =
  服务默认；引擎接字符串 + 旧索引兼容。思维链开关（服务默认 / 启用 / 关闭）不变。
**验收（装机后，需注销）**：①同一问题触发联网搜索，长回复正常返回不再报「超过字符上限」；
②推理强度填 `high` → `mirror request` 里出现 `"reasoning_effort":"high"`（chat）；
填 `abc!` 被拦；留空不出现该字段；③回复字数上限可填 16384 并生效。
产物：`_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.71/com.chenlin8023.dafeiyupetai_0.2.0-1+build.71_iphoneos-arm64e.deb`
（build.71），sha256 `212a941e1869b03f74ffb793e8f946b5a9c25e57d22065ba6bd2216e7f8db688`；
build.70 备份在 `_ci/prev-build.70/`。
**门禁（2026-12-20）**：CI run 50382202695 绿；`verify-deb.sh build.71` 0 MISSING（v6.4 / 16–65536 /
如 low / high / max 在，v6.3 / 16–8192 已消失）；`audit-isa.py`：主 dylib **auth 481 / plain 0**、
Prefs **auth 157 / plain 0**。动了主 dylib 与引擎 → **必须注销**。
**2.1 实机回执（2026-12-20）**：上限 32768 生效但不够（chat 3 万字触顶两次 05:03:06/05:03:41）；
强度自由档位被用户填成数字 `4`/`2` → 422，且 422 原文**自带合法档位表**
`none/minimal/low/medium/high/xhigh/ultra/max`（用户以为取消了的 minimal/medium 其实有效）。

**2.2（2026-12-20，build.72，`54e4b25`，run 50389934485）——✅ 已装机（2026-12-20 回执；两项问题交 2.3）**：
- 回复上限 32768→**65536**、流式文本 65536→**131072**。
- **档位表自动学习**：mirror 失败时从服务端 422 原文抠 `expected one of …` 的枚举（`DPYLearnEffortVariants`）
  写自己域 `effortVariants` + 日志 `推理强度：服务端档位表 …`。标准 /models 只有模型 id 拿不到能力
  元数据，服务端校验错误才是权威来源（用户「拉取档位」的正解）。
- **强度改点选弹窗**（`DFYAI_EffortItem`）：action 行 → UIAlertController，第一项「服务默认（不发送）」
  + 学习到的档位逐项点选，不再手输（数字档位被拒、用户背枚举困难）；写官方域 reasoningEffort 字符串。
- 轮数 / 触发条数副标题写明语义互不相关（轮数 = 每次发送范围 2N 条；触发条数 = 窗口外攒 M 条才刷新
  一次摘要，只管压缩节奏）。
**验收（装机后，需注销）**：①chat 长回复不再触顶（上限 65536）；②推理强度点选 `high` → mirror request
出现 `"reasoning_effort":"high"`；故意点一个不支持的档位 → 422 后日志出现
`推理强度：服务端档位表 …`（学全），再点选合法档位恢复；③轮数 / 触发条数行显示新副标题。
产物：`_ci/artifact-catalog/DafeiyuPetAI-0.2.0-1+build.72/com.chenlin8023.dafeiyupetai_0.2.0-1+build.72_iphoneos-arm64e.deb`，
sha256 `08254c19584607d548006f757056bfc82a6385f64469f1eb3eda0936ace091bc`；build.71 备份在 `_ci/prev-build.71/`。
**门禁（2026-12-20）**：CI run 50389934485 绿；verify 0 MISSING（isa 主 dylib **auth 488 / plain 0**、
Prefs **auth 171 / plain 0**）。已知无害残留：旧强度校验文案「如 low / high / max」还在二进制里
（文本行改弹窗后成死分支，清理随批次 3）。
**build.72 实机回执（2026-12-20 20:04–20:09，用户两份日志，已归档 `_ci/device-logs/b72/`）**：
v6.5 加载正常（`loaded: … v6.5：推理强度档位表自动学习 + 点选弹窗`、`重构：官方 9 节 → 7 节 …（v6.5）`、
`供应商页：并入 6 项 …（v6.5）`）；20:06:29 一次搜索后 `mirror ok (527 chars)`（chat，max tokens 65536）。
用户报两项，定性如下：
- **推理强度无标记**：`设置：推理强度 → high` 两次（20:05:57 / 20:08:44）写入成功，引擎也读到了；
  但 ①弹窗里当前档位没有勾；②行上看不到当前值——官方面板单元格不渲染行 subtitle
  （反编译 `DFYRootListController::detailForItem_` 全函数没有 `subtitle` 调用；`subtitle` 只在文字页
  `setNoteText:` 与 `DFYChoiceController` 单元格两处被读）。**连带更正：v6.x 写在各行 subtitle 里的提示语
  （含 2.2 的轮数 / 触发条数语义、本块验收 ③）从未在设备上显示过；节 footer 才渲染
  （`tableView:titleForFooterInSection:` → `section.footer`）。**
- **通信失败「超过 65536 字符」**：20:07:53 / 20:08:27 / 20:08:59 / 20:09:21 / 20:09:43 连续 5 次，形态一致——
  两次 `web_search`（中文一搜、英文一搜）后 0–4 秒 `(code -4) 响应内容为空或超过 65536 字符`，诊断尾
  `stream events=46–97 first=response.created bytes=22312–33809 text=0 err=-`。回看 12-19 的三次
  （8192 / 32768 / 32768）形态完全相同。**根因 = 工具循环 `round < 2`**（`DFYAI.m` `dfyai_roundRequest`）：
  round 0 → 搜索 A，round 1 → 搜索 B，round 2 的请求照发，但响应里若仍是 function_call 就不再执行，
  `dfyai_extractContentFromJSON` 取不到正文 → 走「空」分支；报错文案 `响应内容为空或超过 %lu 字符`
  把两种情况拼在一句里。**2.1 / 2.2 把它读成「回复太长」是误判**，放宽上限只是让文案里的数字跟着变。
  次要原因：后续轮的 `extraItems` 只带上一轮的条目（不累积），round 2 的请求里没有搜索 A 的结果。

**2.3（方案已备好；2026-12-20 晚用户叫停，挂起等方向决定——别主动开工）**：
- A 工具循环（`Reconstructed/DFYAI.m` + 主 dylib 接线）：①后续轮累积全部历史工具条目（responses：每轮
  reasoning → function_call → function_call_output 依序；chat：assistant(tool_calls) → role:tool）；
  ②上限 2→4；③到上限的那一轮带 `tool_choice:"none"` 强制作答（tools 仍带上，否则线格式的
  function_call 条目没有定义）；④文案拆成「响应内容为空（模型第 N 轮仍只调用工具）」与「回复超过 N 字符」；
  ⑤每轮一行自证 `tool round n/4: web_search → 1061 字`，请求自证行带当前档位。
- B 推理强度（`DafeiyuPetAIPrefs.mm` + 引擎映射）：改回原生 choice 行（右侧显示当前档、选择页带勾，
  与思维链 / 协议格式一致）；官方域 `reasoningEffort` 存 NSNumber 索引（0 = 服务默认），引擎按档位表
  （自有域 `effortVariants`，缺省表两边统一）映射成档位词；已存的字符串值一次性迁移成索引；主 dylib
  学到新档位表时把索引按档位重映射；删死文案「如 low / high / max」与对应死分支。
- C 行提示语挪进节 footer：「记忆与上下文」footer 写轮数 / 触发条数语义；供应商页「AI 增强」footer 写
  推理强度 / 思维链说明；皮肤行当前值进标题（`桌宠皮肤：Claude`）。
**验收（装机后，需注销）**：①问一个会搜两次以上的时效性问题 → `tool round 1/4 …` `2/4 …` 之后
`mirror ok`，不再出现「响应内容为空」；②推理强度行右侧显示当前档，点进去当前档带勾，改档后请求自证行
显示新档位；③「记忆与上下文」节底部能看到轮数 / 触发条数的说明文字。

**C3 v6 真重构（2026-12-18，build.66，用户否决 v5「拼凑」后定案）**：用户三条：①「联网与记忆」
内「分类设置」三链接与外层三子页重复；②一个设置只出现一次——设置面板 = 一次性配置，
桌宠菜单 = 即时操作，按使用频率归侧；③增强设置直接并入官方面板（联网/协议进供应商页）。
v6 改动：Prefs.mm 全重写——不再有独立「AI 增强」节、不再有任何 PSListController 子页
（Root/Engine/Appearance/Advanced.plist 全删，Info.plist 去 NSPrincipalClass）。改用官方
DFYMenuItem 直接并入：**供应商页 DFYAISettingsPage.rebuild 单独挂钩** → 追加「AI 增强」节
（联网搜索 switch / 协议格式 choice / 回复字数上限 text）；**聊天节**（含 ChatMiniComposerEnabled）
第一个 action 前插 上下文轮数 text / 自动记忆压缩 switch；**调校节**首项 AI 实现引擎 choice；
**关于节**追加「大肥鱼 AI 增强」action（UIAlert 显版本/配置/日志路径，版本读 dpkg status）。
键值走官方域：官方 DFYPreferences 写 com.minis.dafeiyupet（choice=NSNumber 索引、switch=bool、
text=NSString）→ 主 dylib DPYPref / DFYAIOwnPref 改「官方域优先、自己域兜底」，DPYSetPref
双写（choice 转索引）；DPYChoiceIndex 统一索引/字符串读。桌宠菜单只剩 皮肤 / Claude 动作
自动导入（仅 Claude 时）/ 聊天记录管理 / 立即压缩记忆 / 清除；C0 聊天面板 more 表的
联网/压缩两开关一并删除（第三处重复入口）。menuAdvanced 折叠机制退役（键残留无害）。
diag 预期：`install: hook DFYAISettingsPage.rebuild 已挂（v6 供应商页）`、
`重构：官方 N 节 → M 节（…）+ 并入：聊天 2 / 调校 1 / 关于 1（v6）`、`供应商页：并入 3 项（v6）`。
验收：根面板无「AI 增强」节；聊天节多两行、调校节首行 AI 实现引擎、关于节末行「大肥鱼 AI 增强」；
进「AI 设置」（供应商）页底部见 AI 增强节 3 行；桌宠菜单 4–5 行无开关折叠；改协议后聊天即刻走新协议。

**C3 布局重构（2026-12-18，build.65 实机验证通过，run 50242892604）**：用户定案四条
（面板太长 / 删重复入口 / 一次设置项归面板 / 换肤归桌宠侧）：
①官方面板布局重构（Prefs.mm v5 `DFYAI_Restructure`，数据源与 tag 反查全动态 → 安全）：
启用节并入行为节首；低频 key（Whisper*/Physics*/EventsMusic/Scale/Alpha/VoiceRecordLimit/
VoiceSendDelay）收进「调校」节（关于节之前）；同名 action 去重（官方 rebuild 里「AI 设置」
action 出现两次——用户看到的重复入口之一）；搬空的节丢弃。官方 9 节 → 约 5-6 节。
我们的 AI 增强节上移到行为节之后（位置 2）。
②独立 PL 入口删除（layout/.../DafeiyuPetAIPrefs.plist）：Prefs bundle 改由主 dylib 在
Settings 进程加载——DafeiyuPetAI.plist Filter 加 `com.apple.Preferences`，dsm_init 检测
bundleIdentifier 后走 `dsm_loadPrefsBundle`（RootHide jbroot() API → <jbroot>/Library/
PreferenceBundles/…，字面量兜底），加载结果记 .prefs.diag（`settings: Prefs bundle 已加载/…`）。
③桌宠菜单删「协议/回复字数/实现引擎」三行（一次设置项归设置面板；tag 处理逻辑保留无害）；
菜单剩：皮肤/联网搜索/聊天记录管理 + 折叠高级行。
④皮肤行从 Appearance.plist 删除（桌宠长按菜单专属）；页改名「外观与动作」（Root.plist
链接同步改名）。
⑤首开竞争消除：Prefs.mm 加 NSBundle `load`/`loadAndReturnError:` 钩子——官方
DFYPrefs.bundle 加载完成瞬间同步挂 rebuild 钩子（bundle load 返回时类已注册，viewDidLoad
必经钩子）；0.5s 轮询降级为兜底。diag 特征行：`install: NSBundle.loadAndReturnError: 已挂`
/ `install: 官方 Prefs bundle 加载即挂` / `重构：官方 9 节 → N 节（调校 X 项，去重 action Y）`。
**验收（build.65 装机）**：设置主列表应只剩「大肥鱼Pet」一个入口；进面板即见重构布局
（首次打开也应直接生效）；AI 增强节在行为节后；底部「调校」节；桌宠长按菜单 AI 增强
节剩 皮肤/联网搜索/聊天记录管理/更多设置；设置面板「外观与动作」页只剩 Claude 全量动作。

**C2-fix v4 定案（2026-12-18，build.62 实机 diag 证据 + 反编译定谳；build.64 ✅ 实机验证通过，run 50235654416）**：
build.62（v3）实机 diag 只有 loaded/install 两行、点进「大肥鱼Pet」仍只有原版开关、无任何
注入日志——结合 `analysis/minis-dafeiyupet-172/work/decompiled_prefs.c` 定谳：
**官方 `DFYRootListController` 不是 PSListController**，而是自定义 UIViewController 直接当
UITableView 数据源（viewDidLoad / viewWillAppear: → `rebuild`；rebuild 构建
`DFYMenuSection/DFYMenuItem` 模型数组 → `[prefsTable reloadData]`；didSelectRow 对
kind==@"action" 的 item 直接调 handler block，无参）。v2/v3 挂 PSListController 的
`specifiers` / `loadSpecifiersFromPlistName:target:` 对官方面板永远不会命中。
v4 锚点改为 `-[DFYRootListController rebuild]`（官方 bundle 惰性加载：DFYRootListController
类出现前 0.5s 轮询，10 分钟上限）：原 rebuild 跑完后往 `sections` 追加「大肥鱼 AI 增强」
section（4 个 action 行：联网与记忆 / 引擎与协议 / 外观与皮肤 / 高级选项），handler 用官方
`pushPage:` 推我们自己的 4 个列表页（新增 DFYAIBaseListController 基类：specifiers 优先走
`loadSpecifiersFromPlistName:target:bundle:` 3 参显式传本 bundle，2 参+KVC 兜底）。
**验收**：设置 → 大肥鱼Pet → 面板最底部出现「大肥鱼 AI 增强」分组 4 行 → 点「联网与记忆」
进我们面板（基础组 + 三个子页）；diag 尾部应出现
`install: hook DFYRootListController.rebuild 已挂（v4 主锚点）` 与
`注入：官方面板 N 节 + 增强 1 节（4 行）（v4 rebuild 钩子）`。
注入确认后即可删独立 entry（DafeiyuPetAIPrefs.plist）。

**用户三项遗留诉求（记入待办）**：①官方面板自身布局占空间（供应商页等）——官方
plist 在 DFYPrefs.bundle 内，可后续注入重排，暂缓；②官方「供应商」协议与增强协议
未打通——C3 可让引擎读官方 AI 配置键（键位表 REVERSE-DOSSIER §3.3）；③选项气泡
依赖人设提示词 JSON 段——C3/C4 计划：指令挪进系统提示固定段 + 引擎层兜底解析，
不依赖人设可删改。

**B 阶段完成（2026-12-18，B1–B5 全部入档）**：`docs/REVERSE-DOSSIER.md` §1–§5。
B1=DFYPetMenu（tag 语义图/三页面）；B2=DFYPreferences（写白名单→AIConfigurationRevision、
通知名 com.minis.dafeiyupet.changed）；B3=DFYAIConfiguration+Credentials（AI 配置键位表、
Keychain 凭证、identity 指纹）；B4=DFYChatPanel（发送链路/官方记忆键 0x90d68/dfy_more_ 8 动作=
唯一设置聚合点，hook 追加 UIAlertAction 最优）；B5=DFYHost（reloadPreferences 全量 rebuild、
presenters、启动链）。**C 阶段挂载点清单见 §5.4。**

**推送通道变更（2026-12-18）**：git 走代理/直连均不稳（代理握手失败、直连 git 端点不通），
但 **`gh api` 直连 api.github.com 可用**（gh 已登录 Chenlin8023，repo+workflow 权限）。
已按 REST API 方式推送（blob→tree→commit→PATCH ref，脚本在会话 workspace api-push.ps1），
**API 造的提交 SHA 与本地不同（树相同）**：远端 81fd71c/ed870a3/758069f ↔ 本地
1398495/c588327/8385dcf。代理可用时跑 `git pull --rebase` 对齐（等价补丁会被自动丢弃）。
后续推送优先试 `git push`（代理），失败则走 api-push.ps1（gh api，blob 需从
`git cat-file blob <sha>` 取，不能读工作区文件）。

## 6. 批次进度表与下一阶段目标（2026-12-20 收工；12-17 原排序保留在后作背景）

**2026-12-19/20 用户定案后的批次（覆盖下面的 12-17 排序）——进度表（2026-12-20 收工）**：

| 批次 | 构建 | 状态 | 内容 |
|---|---|---|---|
| 面板 1 | build.67 | ✅ 实机验证 | 去双「保存」（删页内、留页眉右侧）、Prefs 日志限流 |
| 1.1 | build.68 | ✅ 实机验证 | 「记忆与上下文」独立成节（自动压缩开关 / 压缩触发条数 / 压缩规则补充 / 上下文轮数）+「桌宠皮肤」入口 |
| 1.2 | build.69 | ✅ 实机验证 | 数字键盘 + 整数校验、压缩规则多行、官方「新对话」= 整会话重置、压缩后清图 |
| 2 | build.70 | ✅ 实机验证 | reasoning 回传修复（DeepSeek thinking 400 消失）、思维链 / 上下文上限字段、去 Ollama |
| 2.1 | build.71 | ✅ 实机验证（设备在用） | 回复上限 32768、推理强度自由档位（实机证明手输不可取） |
| 2.2 | build.72 | ✅ 已装机（2026-12-20 回执） | 回复上限 65536、档位表自动学习、强度点选弹窗；回执暴露两项问题 → 2.3 |
| 2.3 | — | **挂起（用户 2026-12-20 叫停，等方向决定）** | 工具循环跨轮累积 + 上限 2→4 + 到上限强制作答；推理强度改原生 choice；行提示挪进节 footer |
| 3 | — | **挂起（同上）** | 见下 |
| 4 | — | 未开始 | 见下 |

各批次的 commit / run id / sha / 验收判据 / 实机回执见 §5 对应块。

**批次 3 人设与常驻记忆（2026-12-20 设计已提交，待用户批准；开工前提醒用户切换模型）**：
①根面板新节「人设与记忆」：人设提示词（官方 `AISystemPrompt` 键，多行，留空=内置人设；供应商页原行移除）；
②常驻记忆三格（角色性格与习惯 / 关键记忆：重要偏好与互动习惯 / 用户资料与长期印象），多行编辑，
存自己的文件 `.dafeiyupetai.resident.json`（官方「重置」清不掉），经 `memoryPrefix` 注入（人设后、
滚动摘要前），每请求必带不参与压缩，单格 ≤2000 字；三路清空不动三格，另设「清空常驻记忆」确认项；
③**桌宠自主记忆**（用户 2026-12-20 点名的核心）：记忆工具 `memory_list/read/write/append`，工作区
限定插件自己的 `<数据目录>/memory-workspace/`（PetDFY 记忆工作区同思路），工具循环 2→4 轮，
开关「允许桌宠自主记忆」默认开 + 逐笔日志；这套 function-calling 框架就是后续设备操控的载体，
设备操控（截屏 / 点击）另行开关与排期，不与记忆工具混装；
④压缩时顺带整理三格（结构化输出、解析失败保留旧值）。
随手项：清理 `DafeiyuPetAIPrefs.mm` 旧强度校验死文案「如 low / high / max」。

**批次 4 自动维护**：选项格式指令从人设挪进引擎固定段 + 引擎层兜底解析
（需精读 PetDFY `src/Sources/PDChatController.{h,m}` 的选项气泡）。

**之后另立项**：设备操控（借鉴 PetDFY `PDDeviceTools*` / `PDNative_IOSMCPHIDManager` / `PDNative_MCPAX*`，
先只读后点击）。「额度」= 模型订阅的账户余额；模型分组已取消（2026-12-19：密钥明文落盘有风险），
暂不涉及。

以下为 2026-12-17 的原排序（保留作背景）：

1. **chat 协议 max_tokens 修正（小修快赢，建议先做）**：`max_tokens:420` 是我们自己发的
   （DFYAI.m:980，chat 分支专属；默认 kDFYAIMaxTokens=420）。thinking 模型把额度烧在
   reasoning → content 空（-4 报错）或正文截断。候选修法：thinking 模型/带 tools 时调大
   （如 2048+）或干脆不发 max_tokens；`maxTokens` 偏好键已存在但设置面板写不进去
   （DFYAIMaxTokensPreference，0x2000=8192 封顶）。
2. **设置面板「完全可掌控」重构（用户原话最高优先）**：旧版官方记忆设置与增强设置语义重叠
   （DEV-NOTES §7.1）；max_tokens 调不了就是面板失败的直接代价。目标=所有可调项
   （协议/引擎/联网/ctxRounds/maxTokens/autoCompress/皮肤）都能在面板读写。
3. **工具扩展（用户需求：只联网不够做信息搜集与分析）**：候选按价值排——
   ①`fetch_url`：GET 网页正文喂给模型（搜索只给摘要，抓原文才能「分析」）；
   ②时间感知：请求里注入当前日期时间（模型现在不知道今天几号）；
   ③记忆笔记读写（notes/，模型自己列的愿望清单第一位）；
   ④本地文件读取（只读沙箱）。参考 chat.json 里模型自述的排序。
4. **提示词可见化/编辑**：发送内容预览（用户无法确定发的是摘要+窗口还是全部——ctx trim
   日志已能自证，但要面板级）+ memoryPrefix 编辑 UI（§7.4 通道已具备）。
5. **官方菜单其余节折叠**（§7.2）、**多会话/清理规则细分**（§7.3）、**B–D 阶段**（§8）随后。

## 7. 硬禁区（违反即返工，细节见 DEV-NOTES）

- 含自有 ObjC 类/捕获块的产物**只能走仓库 CI**（本地 tc19 缺 PAC 生成，Jikan 四轮实锤）；
  CI 产物不再补 isa，终审断言 `auth>0 plain=0`（`_ci/audit-isa.py`）。
- 主包 block 参数异步使用前必须显式 copy（栈块 retain 是 no-op，PC=0xffff… 实机复现过）。
- `g_lastPanel` 是 weak：菜单逻辑里**一切对话数据从存档读**（DPYChatArchiveLoad），别碰面板。
- SpringBoard 里 UIKit modal 不可靠：浮动卡片挂菜单卡片本体；UIAlertController 点不动。
- NSDate 不是 JSON 合法类型（build.44 安全模式根因）；写盘对象必须 property-list 合法。
- 对可能为 nil 的字符串先判 length 再 `caseInsensitiveCompare:`（返回 0 == NSOrderedSame）。
- pref 双读兼容：NSNumber/NSString 都要接（build.44 autoCompress 教训）。
- 报错文案「响应内容为空或超过 N 字符」先看是不是**空**的（工具循环到上限、响应里只有 function_call，
  诊断尾 `text=0`、失败距上一轮只有几秒），别按字面当超长——2.1 / 2.2 两次误判都栽在这。
- 官方面板单元格不渲染行 `subtitle`，提示语写进节 `footer`；要在行上显示「当前值」用原生 choice 行
  或写进标题。
- `.gitattributes` 二进制逐路径 `-text`；官方 store 根目录名不可改；官方下载器只收 https。
- dylib 必须带执行位；SpringBoard 只加载 arm64e 切片 → FAT 双切片（CI 已处理）。

## 8. 发布备忘（均需用户批准）

- 2026-12-20 起 main 与 `fix/options-label-position-isolated` 同指 `e70393d`（main 上的诊断提交 `8c3bb1e` 以
  `-s ours` 吸收、代码未并入）；此后两个分支一起推，保持一致。
- 上越狱源站：**暂缓**（用户 2026-12-20：成品没达到心理预期，先放着）。真要上时按
  `jailbreak-repo-page-standard`（repo-meta.json + make_repo.py，不手改索引）。
- GitHub Release `v0.2.0`（pre-release）已发：build.26 / 40 / 49 / 66 / 72 五个里程碑 deb + 校验和。再发新版照
  `_ci/release-fetch.sh`（取 Actions 产物）→ `_ci/release-gate.py`（WSL，终审断言）→ `gh release create`
  → 回抓比哈希。
