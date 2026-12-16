# DEV-NOTES — DafeiyuPetAI 开发经验沉淀

> 换肤（b 方案）+ AI 引擎战役的坑与定案。逆向依据：`analysis/minis-dafeiyupet-172/work/decompiled.c`
> （DafeiyuPet 1.7.2，地址对应 arm64 切片）。配合记忆库 `dafeiyupet-skin-b-route` /
> `dafeiyupet-asset-store-layout` / `dafeiyupet-decompile-toolkit` 使用。

## 1. 构建与协作

- **含自有 ObjC 类/捕获块的插件必须走仓库 CI（Apple 工具链）**；本地 tc19 缺 PAC 指令级生成。
  CI：`.github/workflows/build.yml`（macos-15-intel + Theos，`FINALPACKAGE=1`，产物进 artifact）。
- **产物终审**：`_ci/audit-isa.py <dylib>` 断言 `__cfstring` isa `auth>0 plain=0`；
  `_ci/verify-deb.sh` 验版本/postinst CR/执行位/皮肤 plist 字节；`_ci/validate-packs.py` 离线复刻 store 校验。
- **本地语法自检**：`_ci/syntax-check.sh`（tc19 clang -fsyntax-only，不产码、不违反硬规则 8）。
- **CI 网络加固**（2026-12-13 两次失败教训）：theos 克隆、`brew install` 都可能静默失败——
  步骤必须带重试且**不要用 `2>/dev/null || true` 吞错**；ldid 失败时直连下载 Procursus 二进制兜底。
- 分支与 main 隔离（并行窗口），版本号 `+build.$run_number` 由 CI 写入 control。

## 2. 换肤管线：四道坎

1. **`.gitattributes` 的显式 text 规则会压坏二进制资源**。`*.plist text eol=lf` 把皮肤目录的二进制
   `basic-webp.plist`（bplist）归一化，内部 0D 0A 被压成 0A → 官方日志「basic-webp.plist 缺失或不安全，
   使用静态吉祥物」→ 行为目录恒空 → 待机静态。修法：二进制资源逐路径 `-text`，入库后
   `git show :<path> | cmp - <源文件>` 核字节。`* text=auto` 本身能识别二进制，出事的都是显式规则。
2. **官方「已就绪」判定很松**：`-[DFYBaseActions refresh]` 只比 `manifest.clip`/`frameCount`，不比 sha256。
   皮肤 catalog 沿用官方 clip/帧数过校验 → 鲸鱼娘旧包被判成已装 → 自动安装永不触发。
   对策：`DPYBaseAudit` 按 `activateBaseActions:` 同款规则严格对 `receipt.sha256/bytes`，不过才代点
   `installWithProgress:completion:`，装完补发 `DFYFrameImportDidChangeNotification` 刷桌宠。
3. **store 根目录名是硬约束**：`prepareRoot → FUN_00050128` 要求 root **字面等于**
   `platformVarPath + "/mobile/Library/Application Support/DafeiyuPet/{BaseActions|ImportedActions}"`，
   且实际走 `realpath(platformVarPath) + 同一后缀`（全二进制唯一一处 realpath）。**改目录名必死**
   （`platform-var-layout`，EINVAL 22）。要独立仓库只能换 platformVarPath：现行做法借官方根的上一级
   `…/DafeiyuPet`（mobile 属主、必然存在）当皮肤仓库的平台 var，后缀从官方根反解，不写路径字面量。
4. **官方下载器只收 HTTPS**：`FUN_00053600`（静态 C 函数，挂不了钩）校验 scheme==https、host 非空、
   无 user/password/fragment。回环 `http://127.0.0.1` 直接被拒（「链接必须为 HTTPS…」）。
   **本地直喂**绕法（`bfd16d0`）：`importURLString` 钩子登记 `action → 本地 zip` 并把 URL 换成必拒的
   `https://127.0.0.1:1/…`；新钩子 `-[DFYFrameImportStore URLSession:task:didCompleteWithError:]` 拦截
   连接错误，把 zip `write()` 进 job 的 `_archiveFD`，置 `_responseAccepted/_expected/_received`，
   再调官方 `validateAndCommitJob:`——uid/sha256/manifest/逐帧校验与提交**全走官方代码**，只替它"下载"。
   实测 16 包 ≈15 秒。

## 3. 官方仓库 / 解析器关键事实

- `+[DFYFrameImportStore baseActionsStore]` 是 base 层唯一入口，三处消费者全走它
  （DFYBaseActions init / base 层读帧 / base 层隔离）→ hook 这个**类方法**（挂 metaclass）即可整体换仓库。
- 快照字典以**行为短 id**（dragging/idle/roam_walk…）为键；`DFYBaseActions.refresh` 的 `_validated`
  也以 `runtimeTargetForSourceID(entry.clip)`（=行为 id）为键；`ready` = restored && 16 条目 && 16 有效。
- 解析器 `rebuild`：clip-id 键**先查 imported（公共仓库）**，base 只在 builtin 行为 id 且 imported 失败时
  兜底 → 用户导入过的鲸鱼娘包会继续出现在动作库和随机抽选里。对策：Claude 生效时 hook
  `-[DFYActionSourceResolver updateSnapshots:]` 过滤键 ∈ {16 个皮肤 catalog clip id} ∪ {plist 17 个行为短 id}；
  公共仓库本身不动，skin=off 全量放行。
- `restoreAtEpoch:` 结尾无条件置 `restored=YES`（空仓库/建目录失败都算）；每次注销对全部代次重校验
  （逐帧 sha256）——166 代次约 80 秒，这是注销后最热的时段，官方固有行为。
- `DFYFrameImportJob` ivars：`_finished/_committed/_responseAccepted(B)`、`_archiveFD/_workFD(i)`、
  `_received/_expectedBytes(Q)`、`_expected(q)`、`_revision/_workPath/_payloadPath/_action/_expectedSHA`。
- 给官方类写 `@interface X : NSObject` 只声明不实现是安全的（不进 classlist）；消息发给 `Class` 型接收者
  时 `[cls alloc]` 的结果是 Class 型，要先落到 `id` 再调实例方法；BOOL ivar 不能走 `object_getIvar`
  （要 `ivar_getOffset` 按字节读）。ivar 清单用 `analysis/minis-dafeiyupet-172/tools/objc_ivars.py`。

## 4. AI 引擎（mirror = DFYAICompat）

- **用户中转站（openminds.one）只收 Responses + 流式**（Codex CLI 线格式）。Chat Completions → 404；
  非流式 Responses → 400「请开启 "stream": true」。
- Codex 线格式：`stream:true` + `store:false`，系统提示放顶层 `instructions`、`input` 只留
  user/assistant 的 `type:message` 条目（`input_text`/`input_image`），不带 `temperature` 与
  `max_output_tokens`（推理 token 计入会把正文挤没）。
- SSE 解析按 `Content-Type: text/event-stream` 进入（没标类型的看正文 `data:` 开头再认一次）；
  事件按空行切（LF/CRLF 都认、跨包留缓冲）；只消费 `response.output_text.delta`，`done/completed`
  仅在没收到 delta 时兜底，`incomplete/failed/error` 取 `error.message`；收场把正文还原成非流式
  JSON 形状，调用方解析不用改。上限：4 MiB / 65536 字符；包间空闲 90 s、总时长 150 s。
- **排障日志一轮定位**：非 2xx 读完响应体报 `HTTP <code>: <error.message 或页面标题>`；
  失败请求多一行 `mirror request: METHOD URL | 脱敏请求体`（图片换占位），流式再附
  `stream events=N first=… bytes=… text=… err=…`。挂点 `error.userInfo[DFYAIErrorRequestInfoKey]`。
- 崩溃定案（build.22）：从主包拿到的 block 参数只要异步使用，先显式 `copy`（栈 block 的 retain 是 no-op）。
- **记忆系统（build.42→43 迭代定案，2026-12-14/15）**：原版 6 轮上限在 `DFYAI::request:history:complete_`
  内写死（`count < 0xd` 否则留末 12 条）；面板 `_messages` 本身全量增长（官方记忆三件套存
  DFYPreferences 字典：`enabled`/`history`/`identity` = 记忆开关/关键记忆对/人设，init 回灌、
  identity 变化时清空重写）。注意官方回灌用的是 `FUN_0001ef54`（user/assistant 成对 + 单条限长
  user<2049 / assistant<8195 字符）。我们的实现：引擎 `maxHistoryItems`（0=不限）/`memoryPrefix`
  （{role,content} 摘要前缀，插在系统提示后、窗口前）；tweak 侧 `DPYApplyContextPolicy` 在每次
  镜像请求前设窗口（pref `ctxRounds` 6/12/20/50/0）并注入 `.dafeiyupetai.memory.json` 摘要；
  窗口外旧消息 ≥ 上次压缩源 +6 条时后台 AI 压缩（独立 DFYAICompat 实例、g_memCompressing 防重入）。
  落盘三件：`chat.json`（cap 500）/`chat.txt`（人读）/`memory.json`（摘要缓存），全在 Preferences 域。
  菜单折叠收纳：默认 4 行（协议/引擎/聊天记录管理/更多▸），「更多设置」展开高级行（上下文/压缩/
  清除/收起▲），pref `menuAdvanced`。
  **build.43 三大坑（实机实锤，勿回退）**：
  ① **瞬时空面板会覆盖存档**——带图发送/气泡输入路径下 presentChatText 在 messages 还没追加时就
  触发 save，`chat save: 0 条` 直接把 chat.json 清零（「打开对话后历史被抹掉」的真凶）。
  对策：存档 grow-only 合并（只增不删，清空只走菜单显式操作）。
  ② **双重回灌叠加**——官方 DFYPreferences 记忆回灌 + 我们 chat.json 回灌给同一面板灌两份
  （实机 4 条变 8 条），显示与发送都重复。对策：面板 init 一律以 chat.json 为唯一事实源重建
  （removeAll+重建），并 pin `dfyIdentity` = 官方 providerIdentity（官方在 identity 不匹配时
  整段清空 messages——抹掉历史的另一半元凶）；另在保存与发送前各做一次去重
  （相邻重复合并 + 整块对折 [A A]→[A]，`DPYDedupePairs`）。
  ③ **UIKit modal 在 SpringBoard 不可靠**——present 的模态路由坏：全屏盖脸、按钮点不动、触摸穿透
  （与 UIAlertController 点不动同根）。对策：管理视图 = 宿主窗口内浮动卡片（全屏遮罩容器拦截穿透 +
  点遮罩关闭 + 静态强引用保持 target 存活）。

## 5. UI / 菜单约束

- **SpringBoard 里弹的 UIAlertController 点不动**（build.36/37 实机）→ 桌宠菜单不提供注销，
  点皮肤行只翻 pref，标题写「桌宠皮肤：注销后切换为 X」，再点可取消。
- 官方长按菜单 `DFYPetMenu` = UIScrollView+UIStackView，`dfy_button:tag:` 造按钮、`dfy_rebuild`
  整列重建、`dfy_place` 算高、60 s 自动关；hook `dfy_rebuild` 在主页面尾部追加「AI 增强」节。
- 对可能为 nil 的字符串做 `caseInsensitiveCompare:` 前必须先判 length（返回 0 恰好 == NSOrderedSame）。
- 生效皮肤按 SpringBoard 生命周期锁定（`DPYBootSkin`），rootPath/安装链/URL 重写/过滤全认它。

## 6. 排障手段（每步自证）

- 两份日志：`.dafeiyupetai.diag-sb`（诊断，DPYDiagLine）+ `.dafeiyupetai.status`（状态，dsm_status），
  都在 `/var/mobile/Library/Preferences/`，追加式。
- 关键自证行：`diag on: store hooked (…, baseStore=hooked)`、`skin base store: var=… ok=1`、
  `basic-webp.plist parsed (17 clips)`、`base check: N/16 match`、`base import …: 本地直喂 …`、
  `base feed <action>: N bytes -> 官方校验/提交`、`base actions current (audit=sha256)`、
  `resolver feed: 过滤 N 个鲸鱼娘条目`、`mirror request: … || stream events=…`。
- 没有日志的失败等于永远查不出来：每个钩子的每个分支都要落一行。

## 7. 遗留需求清单（2026-12-15 用户提出，按优先级）

1. **设置去重/重构**：旧版记忆设置（官方 DFYPreferences 三件套 enabled/history/identity）与
   增强设置（ctxRounds/autoCompress/memory.json）语义重叠，需统一成一个设置面。
2. **官方菜单其余节折叠**：「AI 增强」节已折叠收纳；官方原生节（间隔/心情等）未收纳——
   需深挖 DFYPetMenu 的节构建流程（`dfy_rebuild` 只重建主页面尾部追加段，官方节在更早的构建路径）。
3. **多会话/清理规则细分**：目前「清除聊天记录与图片」是全局操作；多份聊天记录 + 各自对话
   图片绑定时需要按会话粒度清理（依赖多会话存档结构设计）。
4. **系统提示词 / 常驻记忆编辑 UI**：官方 persona（DFYPreferences identity + DFYAIConfiguration
   prompt）目前只能跟随官方配置；需要增强侧可编辑的系统提示词 + 常驻记忆（不经压缩、每请求必带）。
   实现挂点已具备：引擎 memoryPrefix 就是常驻记忆通道，补一个编辑 UI 与独立存储即可。
5. **管理视图宿主**：DFYHost.view 是实测可收触摸的挂点（选项气泡同款）；`host.window` 会穿透
   且引发 respring——勿回退（build.44 定案）。

## 8. 下一步大方向（2026-12-15 规划，待用户拍板）

**结论：不需要「重新反编译」——`analysis/minis-dafeiyupet-172/work/decompiled.c` 已经是全量
反编译产物（7 万+ 行）。缺的是对五个关键类的成体系精读与接口文档化。**

规划四阶段：
- **A（build.44 热修，已完成）**：providerIdentity 实例方法修正 + 管理视图挂 DFYHost.view +
  resolver 日志防刷屏。
- **B（深读成文，纯读码不产码）**：精读 decompiled.c 中 DFYChatPanel（全量）、DFYPetMenu、
  DFYAIConfiguration、DFYPreferences、DFYHost 五个类，产出《接口与布局文档》：每类的方法表、
  ivar 表、调用关系、布局流程（dfy_rebuild/dfy_place 细节、卡片层级）、可挂载点清单。
  这是后续一切重构的图纸。
- **C（设计定案，写文档不写码）**：基于 B 的图纸做四件事的设计——设置面板统一（消灭新旧重复）、
  官方菜单全节折叠、多会话存档结构（含图片绑定归属）、系统提示词/常驻记忆编辑 UI。
- **D（实施）**：按 C 的定案分批出包，每批独立可验证。

## 9. 发热 / CPU 排查结论（2026-12-14）

- 插件无常驻定时器/轮询；所有 `dispatch_after` 重试链都有上限并在完成后停止；唯一线程是皮肤回环
  服务（阻塞 accept，闲置 0% CPU；本地直喂后已无流量）。
- `dsm_install` 的兜底重试尾巴原先无上限（官方 dylib 缺类时会 0.5 s 空转到底），已加 40 s 上限。
- 设备发热的大头是**官方固有行为**：每次注销后 store 对全部代次重校验（166 代次约 80 s 的磁盘+CPU）、
  桌宠常驻动画渲染、对话时的流式请求。插件自身没有持续占用 CPU 的路径。

## 10. build.46 定案（2026-12-17）：压缩裁剪 + 联网工具调用

### 压缩后的对话必须舍弃（build.45 反例）

build.45 只把摘要加进 system 前缀，被压缩的原始对话仍整段发给模型——token 双倍浪费，
用户实测抓包发现「摘要之前的对话依旧发送」。定案：

- **裁剪三步全在 `DPYApplyContextPolicy` 完成**（DafeiyuPetAI.m），引擎侧 `maxHistoryItems`
  置 0 不再二次截断：① 按 memory.json 的 `srcCount` 掉头（存档前 srcCount 条已进摘要，舍弃）；
  ② 再按 ctxRounds 窗口截尾（0=不限）；③ 返回**已裁好的数组**由 hooked_request 直接发。
- 自动压缩触发 = 窗口外且未压缩条数 ≥ 6（`older.count ≥ srcCount + 6`，原有门槛保留）；
  ctxRounds=0（全部）时不自动压缩，但 srcCount 裁剪照常生效——手动压缩在任何窗口模式下
  都能立即缩短请求。日志行 `ctx trim: 存档 N 条 → 发送 M 条` 自证。
- `srcCount` 越界（≥ 存档条数）按 0 处理：宁可多发不误删。

### 立即压缩读存档，不读面板

面板引用 `g_lastPanel` 是 **weak**，聊天卡片关闭后即释放 → 菜单「立即压缩」读到 nil →
「仅 0 条有效对话」五连击（.status 实锤）。定案：一律 `DPYChatArchiveLoad()`（唯一事实源）；
门槛拒绝路径不再 `return`，统一走菜单重建给视觉反馈。

### 管理视图双 Tab

「聊天记录管理」与「记忆摘要」两行菜单此前打开同一视图、同一内容。build.46 起同一浮动
卡片顶部加两个 Tab（聊天记录 / 记忆摘要），摘要行（`DPYMenuTagMemView`）打开默认停摘要页，
记录行（`DPYMenuTagChatMgr`）默认停记录页；复制按钮按当前页复制；清空后按当前页重读。

### 联网搜索（function calling，引擎 DPYEXT）

- **引擎通用化**：`DFYAICompat.tools`（通用形状 {name,description,parameters}，引擎按协议
  整形：responses 扁平 / chat 嵌套 function；**ollama 不带**）+ `functionCallHandler`
  （后台队列调用，返回文本直接作 function_call_output）。工具循环最多 2 轮，最终轮正文
  才走原 completion；每轮独立请求（取消外层 task 不中止后续轮）。
- **流内捕获**：responses SSE 的 `response.output_item.done`（item.type==function_call）+
  `response.completed` 兜底；`dfyai_streamResult` 把捕获项原样并回 output 数组。
- **设备侧执行**（DafeiyuPetAI.m）：DuckDuckGo lite 页 GET（UA 伪装、15 s 超时、后台信号量），
  正则抓前 5 条（result-link 标题/链接 + result-snippet 摘要，uddg= 跳转解包），≤3500 字回传。
- 菜单行「联网搜索：开/关」（pref webSearch，默认开，NSString/NSNumber 双读兼容）。
  压缩请求用独立 DFYAICompat 实例、不带 tools，天然不受影响。
- **风险自证**：中继站（openminds Codex 线）是否接受 tools 未知——若 400，`mirror fail` +
  `mirror request` 日志会带服务端原文，用户实测再定；代码保留。
