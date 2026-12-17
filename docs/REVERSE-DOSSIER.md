# REVERSE-DOSSIER — 官方反编译精读档案（B 阶段产出）

> 来源：`analysis/minis-dafeiyupet-172/work/decompiled.c`（全量反编译，7 万+ 行）。
> 每类一节：方法表 / 布局参数 / 语义映射 / 可挂载点。B1=DFYPetMenu（本文件首个完成节）。
> 标注 ⭐ 的行 = 对 C 阶段设计有直接影响的发现。

## §1 DFYPetMenu（长按菜单）— B1 完成 2026-12-18

类定义：`UIScrollView` 子类。源码区段 37905–38590。
创建点：`DFYHost` 侧 34679（alloc → initWithHost: → setDfyOnClose: → dfy_place）。

### 1.1 方法表

| 方法 | 作用 | 关键细节 |
|---|---|---|
| `initWithHost:` | 初始化 | 弱引用 host；背景 rgb(0.993,0.99,0.961)；圆角 16；边框 1px 白 alpha0.3；clipsToBounds；垂直滚动条；`dfy_rebuild` 收尾 |
| `dealloc` | 释放 | invalidate `dfyTimeout`（定时自动关闭） |
| `dfy_close` | 关闭菜单 | invalidate timeout → 清 onClose → removeFromSuperview → 执行 onClose block |
| `dfy_heading:` | 造节标题行 | UILabel，systemFont **11.5 bold**，色 rgb(0.25,0.24,0.275)，高约束 **23**，入 stack |
| `dfy_button:tag:` | 造按钮行 | UIButton plain；contentInsets(top0,leading12,bottom0,trailing8)；systemFont **14 medium**；水平对齐=1；标题色 rgb(0.12,0.325,0.6)ⓘ；背景 rgb(0.92,0.945,0.98)；圆角 11.5；target=`dfy_choose:` event 0x40；高约束 **38** |
| `dfy_rebuild` | 全量重建菜单 | 删旧 stack → 新建（vertical，spacing **5**）→ 按 `dfyIntervals`/`dfyMoods` 标志渲染三个页面之一（见 1.3） |
| `dfy_place` | 定位菜单 | container=host.container；宽 = min(容器宽−安全区−16, **360**)；stack 在 (12,10)；高度自适配后夹紧；**默认在桌宠上方（petMinY−h−12），放不下则移到桌宠下方（petMaxY+12）**；x 夹在安全区内 |
| `dfy_save:key:` | 写偏好 | `DFYPreferences dfy_writeValue_forKey:` → 成功 `broadcastChange` + `host.reloadPreferences`；失败加一条 heading（0x92c08，"写入失败"类文案）+ dfy_place |
| `dfy_choose:` | 点击分发 | tag 语义图见 1.2；toggle 类按键→写偏好→`dfy_rebuild` 刷新 |
| `dfyHost` / `dfyOnClose` / `dfyStack` / `dfyIntervals` / `dfyMoods` / `dfyTimeout` | 存取器 | host 为 weak；intervals/moods 是**子页导航标志**（非持久化） |

### 1.2 `dfy_choose:` tag 语义图（全部实锤）

| tag | 动作 | 备注 |
|---|---|---|
| **0x73** | `host dfy_presentActionLibrary` | 动作库 |
| **0x74** | `setDfyMoods_=1` | 进入**心情子页**（标题=当前心情） |
| ⭐ **0x76** | `host dfy_presentChatSettings` | **官方已有"聊天设置"独立页**——B3/C 阶段提示词 UI 的优先挂点 |
| 0x65 | toggle `PositionLocked` | 锁定位置 |
| 0x6d | toggle `AutoRoam` | 自动漫游 |
| 0x6e | toggle `pet.dfyRoamPaused` | 暂停/继续漫游（运行态，非偏好） |
| 0x67 | `host dfy_resetPetPosition` | 复位位置 |
| 0x72 | toggle `PhysicsEnabled` | 物理 |
| 0x69 | `setDfyIntervals_=1` | 进入**间隔子页**（标题=当前间隔秒） |
| **0x6b** | toggle `WhisperEnabled` | ⭐ 碎碎念开关（偏好键名实锤） |
| **0x6c** | `host dfy_sayWhisper` | ⭐ 听一句碎碎念 |
| 0x6a | `dfy_close` | 收起 |
| **200–205** | 写 key `0x92888`（间隔秒，默认 300，min 30 max 1800）后回主页 | 间隔子页选项 |
| **300–302** | 写 key `0x928e8`（心情 0–2）后回主页 | 心情子页选项 |
| 303 (0x12f) | `setDfyMoods_=0` | 心情子页返回 |

已实锤的偏好键名：`PositionLocked`、`AutoRoam`、`WhisperEnabled`、`PhysicsEnabled`；
间隔/心情两键在二进制里是地址常量（0x92888 / 0x928e8），键名字符串待运行期 dump。

### 1.3 三页面结构（dfy_rebuild）

- **主页**（intervals=0 且 moods=0）：[0x73 动作库] [0x74 心情:xxx] [0x76 聊天设置]
  → heading → [0x65 锁定][0x6d 漫游][0x6e 暂停][0x67 复位][0x72 物理]
  → heading → [0x69 间隔:xxx] [0x6b 碎碎念:xxx] [0x6c 听一句] [0x6a 收起]
- **心情子页**（moods=1）：heading → [300][301][302]（选中带 ✓）→ [303 返回]
- **间隔子页**（intervals=1，优先于心情页）：heading → [200..205]（选中带 ✓）

### 1.4 与现有 hook 的关系 / 挂载点

1. **改进项（建议 build.57）**：我们的 `dsm_hooked_menuRebuild` 目前按**标题含"碎碎念"**过滤下架
   0x6b/0x6c 两行——tag 现已实锤，应改为**按 tag 过滤**（0x6b、0x6c + 其所在 heading 行），
   标题过滤对动态文案（"碎碎念：开/关"）依赖脆弱。
2. **追加节挂点**：`dfy_rebuild` 末尾（主页渲染完）追加「AI 增强」节 = 现状做法，安全；
   子页标志（dfyIntervals/dfyMoods）不影响追加段——hook 里追加段无条件渲染在主页,
   子页打开时也会出现（实测如此），若要"仅主页显示"需读这两个 ivar。
3. ⭐ **0x76 dfy_presentChatSettings**：官方聊天设置页的存在使"提示词可见化/常驻记忆编辑"
   可能不必自建面板，B3（DFYAIConfiguration）+ B5（DFYHost）须先摸清该页的类与 specifier 结构。
4. 按钮/标题样式参数（1.1 表）可直接复用 `dfy_heading_`/`dfy_button:tag:` 造行——
   我们 hook 已复用，无需自绘。

### 1.5 未决项

- 主页各按钮的**字面文案**（0x92908/0x92968/0x92a88/0x92b08/0x92bc8/0x92be8/0x914a8 等
  常量地址）未解码——语义已由动作推断，字面串可由运行期 hook dump 或二进制 strings 提取。
- `DFYPreferences dfy_writeValue_forKey_` 的白名单机制（哪些 key 可写）——B2 深读时确认。

## §2 DFYPreferences — B2 完成 2026-12-18

核心定义区 decompiled.c 7359–7964（shared 7359；valueForKey 7407；setValue 7422；
dfy_writeValue 7440；broadcastChange 7462；fallback 族 7481–7667；set 族 7679–7727；
removeKey 7734；resetAll 7752；dfy_resetPosition 7827；属性访问器 7849–7964）。

### 2.1 存储与通知机制

- **域**：`com.minis.dafeiyupet`（CFPreferences，CurrentUser/AnyHost）。
- `valueForKey:` = `CFPreferencesAppSynchronize` + `CFPreferencesCopyAppValue`——每次读都同步。
- `setValue:forKey:` = 静默写 + `broadcastChange`。
- ⭐ **`dfy_writeValue:forKey:`（菜单/面板写路径专用）**：`CFPreferencesSetAppValue` 后，
  **若 key ∈ 白名单常量数组（0x95d18，二进制数据段，内容待提取）→ 顺带写
  `AIConfigurationRevision = 新 UUID`**；然后 AppSynchronize，返回同步成功 bool。
  ⇒ **官方引擎靠读 AIConfigurationRevision 变化感知 AI 配置被改**（B3 验证）。
  我们 hook 改配置若想被官方引擎感知，必须走同一机制（或自己发通知）。
- `broadcastChange` = `notify_post("com.minis.dafeiyupet.changed")`——**Darwin 通知名实锤**。
- `resetAll`：枚举域内**全部键逐一置 nil** → `PositionResetRevision=新UUID` →
  ⭐ `AILegacyDisabled=true`（重置即启用新 AI 线）→ `AIConfigurationRevision=新UUID` → sync+broadcast。
- `dfy_resetPosition`：PosX/PosY=出厂常量（0x96610/0x96620）→ PositionResetRevision=新UUID → sync+broadcast。

### 2.2 类型容错 fallback 族（我们 hook 可直接复用的坑位清单）

- `boolForKey:fallback:`：NSNumber/NSString 都接（`boolValue`）；⭐ 特例：键
  `ChatMiniComposerEnabled` 缺失时**回退 OR 两个旧键**（0x8f2c8/0x8f2e8）——双键兼容先例。
- `integerForKey:fallback:min:max:`：NSNumber 为主；⭐ 特例：键 `IdleInterval` 允许
  NSString（NSScanner scanInteger，整串必须是整数才算数）；min/max 夹紧。
- `doubleForKey:`：夹紧 + **NaN 防御**（|v|>DBL_MAX 时回落 fallback）。
- `stringForKey:fallback:`：NSString 直返；NSNumber → stringValue。
- 写入族 `setBool/setDouble/setInteger:forKey:` 全走 `setValue:forKey:`（即都 broadcast）。

### 2.3 属性访问器键名/默认值（部分键名为地址常量，字面名待提取）

| 属性 | 键 | 默认 | 范围 |
|---|---|---|---|
| `scope` | 0x8f3a8 | 0 | 0–2 |
| `scale` | 0x8f3c8 | 0.92 | 0.45–1.9 |
| `alpha` | 0x8f3e8 | 1.0 | 0.3–1.0 |
| `enabled` | 0x8f408 | YES | — |
| `touchEnabled` | 0x8f428 | YES | — |
| `voiceEnabled` | 0x8f448 | YES | — |
| `normalizedPosition` | x:0x8f368 y:0x8f388 | 0.7 / 0.76 | 0–1 |
| 写路径白名单 | 0x95d18（数组） | — | 触发 AIConfigurationRevision 刷新 |

已实锤字面键名：`ChatMiniComposerEnabled`、`IdleInterval`、`AIConfigurationRevision`、
`PositionResetRevision`、`AILegacyDisabled`、`PosX`、`PosY`；域 `com.minis.dafeiyupet`；
通知名 `com.minis.dafeiyupet.changed`。

### 2.4 对本插件的直接可用结论

1. 我们的偏好读写本就走 DFYPreferences（等价 API），通知/broadcast 语义一致——无需改。
2. **若要官方引擎感知我们的配置修改（C 阶段设置面板写 AI 配置）**：必须走
   `dfy_writeValue:forKey:`（自动刷 AIConfigurationRevision）——B3 时确认引擎读哪个键。
3. 新增自研键（maxTokens/DPYEXT 族）不在官方白名单，不会误触 revision——安全。
4. fallback 双键/字符串兼容先例 = 我们 pref 双读兼容做法与官方同构，保持。

## §3 DFYAIConfiguration + DFYAICredentials — B3 完成 2026-12-18

定义区：`dfy_current_` 1530–1750（配置解析器，~220 行核心）；属性 ivar 存取器 1757–1956
（provider/chatURL/modelsURL/model/scope/identity/prompt/temperature 及对应 setter，
全部普通 ivar 读写）。DFYAICredentials：keyForScope 3341、saveKey 3674、reset 3785、
revision（多处调用，键链读取）。

### 3.1 `dfy_current_`（配置解析器，每次调用现场构造实例）

流程（全部键名=地址常量，语义已实锤）：

1. **provider**：int 键 0x8dda8，0–1，默认 0 → `"openai_compatible"` / `"ollama"`。
2. **baseURL**：字符串键 0x8d888，fallback 常量 0x8d8a8；trim 后空 → `https://api.deepseek.com`；
   **长度 >0x800 直接判失败**。
3. **URL 严格校验**：scheme ∈ 白名单数组 0x95c70（http/https）；禁止 user/password/query/
   fragment/控制字符；⭐ **scheme=http 需布尔键 0x8dde8（允许不安全连接）=true**，否则报错 -3；
   默认端口 443/80 剥除；host 小写化。
4. **路径规范化**：剥尾部 `/`；
   - openai_compatible：剥 `/models` 尾缀 → 不以 `/chat/completions` 结尾时，host≠
     `api.deepseek.com` 且 path 不匹配 beta 正则（`/v\d(beta)?` 类）则补 `/v1` →
     补 `/chat/completions`；modelsURL = path+`/models`；默认模型 `deepseek-chat`。
   - ollama：剥 `/api_tags`/`/api` 尾缀 → 补 `/api/chat`；models=`/api/tags`；
     默认模型 `llama3.2`。
5. **model**：字符串键 0x8df68（默认如上）；须过 `_DFYAIValidModel`。
6. **scope** = format(provider|chatURL 绝对串)——**scope 是配置指纹的一部分**。
7. **prompt**：字符串键 0x8e008，fallback 常量 0x8de28；trim 空则另一默认常量；
   **长度 ≥0x2001（8193）判失败**。
8. **temperature**：double 键 0x8e068，默认 0.85，范围 0–2。
9. **identity** = format(scope|model|credentials.revision|prompt|temperature|allowHTTP键0x8dde8)
   + 追加字符串键 0x8e0c8（fallback 0x8e0e8）——⭐ **identity 是全配置指纹，Keychain key 按
   identity 存取；改任何一项都会使旧 key "失联"**（须重新存 API key 或 revision 未变时才命中）。
10. 失败一律返回 nil + error（code -3 / -40，带文案常量）。

### 3.2 DFYAICredentials（API key = Keychain，非偏好域）

- `dfy_keyForScope:error:`：scope → identity（先试 DFYAIConfiguration.dfy_current_，
  再试 **DFYAITTSConfiguration.dfy_current_**——TTS 与 AI 共用凭证机制）；
  有原生 entitlement 时走 app-group operation 路径（operation=read + nonce=新UUID 防重放），
  否则 **SecItem 精确匹配读 kSecReturnData**；itemNotFound 容忍为 nil。
- `dfy_saveKey:scope:identity:completion:`：operation=save + nonce，global queue(QOS0x19) 异步，
  completion 回 main。
- `dfy_resetWithCompletion:`：清除全部凭证。
- `dfy_revision`：凭证代次（进 identity 组成）——**改 key 会带动 identity 变化**。

### 3.3 对 C 阶段（设置面板统一/完全可掌控）的直接结论

1. ⭐ **设置面板写 AI 配置的正确姿势 = 组装偏好键后调 `DFYAIConfiguration dfy_current_` 校验
   + `DFYAICredentials dfy_saveKey:...` 存 key**——全部复用官方类，不必自研校验；
   官方聊天设置页（§1 0x76）大概率就是这么做的。
2. 我们引擎（Reconstructed/DFYAI.m）自读偏好不走 dfy_current_——保持现状可行，
   但若想与官方面板互通（用户在官方页改配置我们即刻生效），应监听
   `com.minis.dafeiyupet.changed` 通知 + 读 AIConfigurationRevision（§2）。
3. baseURL 键 0x8d888 / allowHTTP 0x8dde8 / prompt 0x8e008 / model 0x8df68 /
   temperature 0x8e068 / provider 0x8dda8——**面板逐键可读写的完整键位表已齐**。
4. prompt 上限 8193 字符、baseURL 上限 2048——面板输入框校验参数照抄即可。
