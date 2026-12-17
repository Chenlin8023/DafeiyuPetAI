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
