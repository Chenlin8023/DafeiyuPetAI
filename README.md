# DafeiyuPetAI — 大肥鱼桌宠 AI 增强（companion hook）

给 `com.minis.dafeiyupet`（Minis 大肥鱼桌宠 1.7.2）加多供应商协议 / 图片输入 / 气泡多选项按钮。
0.2.0 起，请求与气泡层换成**逆向复原的两个类**，不再靠零散 hook 逻辑拼接。

> **状态（2026-12-20）**：最新版本见 [Release v0.2.0](../../releases/tag/v0.2.0)
> （build.26 / 40 / 49 / 66 / 72 五个实机验证过的里程碑，设备现用 build.72）。
> 进度、批次表与实机回执以 [`docs/HANDOFF.md`](docs/HANDOFF.md) 为准（2.3 与批次 3 暂挂起）。
> 下文是 2026-12-11 的 0.2.0 初版说明：其中的常量（maxTokens 默认值与上限、历史条数、
> 请求 / 响应上限）和「已知限制」已随后续构建多次调整，现状看源码与 HANDOFF §4。

## 结构

```
DafeiyuPetAI.m                     偏好 / 图片仓库 / 选项解析 / 5 个 swizzle
Reconstructed/DFYAI.{h,m}          复原 DFYAI（请求组装、响应解析、传输、模型列表）
Reconstructed/DFYBubbleView.{h,m}  复原 DFYBubbleView（圆角 12 / 白底 0.94 / 尾巴几何）
Reconstructed/DPYOptionBubbleView.* 复用气泡外观的选项按钮容器（新增类）
```

复原对照表（方法 ↔ 原地址）写在两个头文件顶部；运行期类名是 `DFYAICompat` /
`DFYBubbleViewCompat`，避免与主包同名类双注册（同名类会被 objc runtime 随机压制）。

## 偏好（域 `com.chenlin8023.dafeiyupetai`，设置页可改）

| 键 | 值 | 默认 | 说明 |
|---|---|---|---|
| `protocol` | `chat` / `responses` | `chat` | responses 走 OpenAI `/v1/responses`（`input[]` / `input_image`）|
| `engine` | `mirror` / `original` | `mirror` | mirror=全部走复原引擎；original=chat 纯文本走原版 DFYAI |
| `maxTokens` | 16–8192 | `420` | 原版常量 420（0x1a4）；提高可放开“40 字” |

也兼容旧机制：`/var/mobile/Library/Preferences/.dafeiyupetai.protocol` 文本文件填 `responses`。

## 四项能力

1. **多协议**：`DFYAICompat` 复刻 `request:history:complete:` 的全部规则（最近 12 条历史、
   role 白名单、输入/响应 8192 上限、请求体 256 KiB、响应 64 KiB、禁重定向、identity 变更丢弃），
   并新增 responses 分支（`output[] → message → output_text`）。
2. **图片输入**：聊天栏「粘贴」按钮改为相册入口（标题 📷）。选图后压缩到 ≤150 KB（1024/768/512
   逐级降质），chat 协议发 `image_url` + data URI，responses 协议发 `input_image`。原版请求体
   不含图片——这是纯扩展。
3. **气泡多选项**：回复里出现
   `{"message":"…","options":[{"label":"…","value":"…"}]}`（也兼容 ```json``` 代码块）时，
   自动从正文剥离、历史只存干净文本，并渲染按钮；点击发送选项的 `label`（中文原文），
   不发送机器 `value`——用户消息与历史保持可读原文。按钮位置：有回复/已发气泡时贴其下方，
   否则回到左侧固定位 `(20,120)`，并以输入框 `field` 为上限保证不遮挡输入区。
4. **图片持久化**：图片与用户文本绑定，写入
   `/var/mobile/Library/Preferences/.dafeiyupetai.images/`（index.json + 单图文件，最多 4 张/8 MiB）。
   后续回合按历史里的用户文本回填（每次请求最多 2 张），不再“阅后即焚”。

## 实机验证

1. 装包 + 原包，respring。
2. `cat /var/mobile/Library/Preferences/.dafeiyupetai.status`，应看到
   `hooked: DFYAI + DFYChatPanel (engine=mirror, protocol=chat)`。
3. 发一条普通消息：`engine: mirror …` → `mirror ok (N chars)`。
4. 点 📷 选图再发：日志出现 `发送图片（xxx KB）并记入历史`；下一轮追问时看请求是否仍带图
   （模型回答能引用图中内容即为回填成功）。
5. 让模型按格式回选项 JSON：气泡正文不显示 JSON，出现按钮；点击后发送 label 中文原文。
6. 切 `engine=original` 可回退到原版 DFYAI 对比行为（responses/图片仍强制走复原引擎）。

## 构建与分支（2026-12-11）

- 本线独立分支：`fix/options-label-position-isolated`（基于 `53a283e`，**不含**另一窗口的
  `8c3bb1e` FrameImport 诊断提交）。
- 已实机验证：`build.24`（崩溃修复）→ `build.26`（选项 label/位置）；产物在 `packages/`。
- `main` 由另一窗口推进；本线不合并、不引用其构建。

## 已知限制

- 图片回的“界面”仍是纯文本气泡；图片只进模型上下文，不在聊天记录里显示缩略图。
- `responses` 协议下 `max_output_tokens` 仍是 420 语义；推理型模型请用设置页调大。
- 复原引擎的请求体上限：纯文本沿用原版 256 KiB；带图请求放宽到 4 MiB（多模态 base64 体积大），
  超大图会被压缩，压不进会显式报错。
- 选图仍用 `UIImagePickerController`，会扰乱键盘/firstResponder（键盘避让失效，待换 PHPicker）。
