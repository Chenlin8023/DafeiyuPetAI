# DafeiyuPetAI — 大肥鱼桌宠 AI 增强（companion hook）

给 `com.minis.dafeiyupet`（Minis 大肥鱼桌宠）加多供应商 AI 协议 / 图片输入 / 气泡多选项按钮。

## 第一版：协议抽象

协议由独立纯文本文件 `/var/mobile/Library/Preferences/.dafeiyupetai.protocol` 决定：
- 文件不存在 / 内容非 `responses` → `chat`（chat-completions，原逻辑直通，不干预）。
- 内容填 `responses` → OpenAI `/v1/responses` 协议，swizzle `request:history:complete:` 自实现。

为什么用独立文件而非 plist 键：写进 `com.minis.dafeiyupet.plist` 的 `AIProtocol` 会被
DafeiyuPet 自己「拉取模型」等写偏好操作冲掉（它不认识这个外来键），cfprefsd 也会写回旧缓存。
独立文件 cfprefsd/DafeiyuPet 都不碰，不会被还原。

设置方法（Filza）：
1. 新建文本文件 `/var/mobile/Library/Preferences/.dafeiyupetai.protocol`。
2. 内容只写一行：`responses`（切回 chat 就删掉文件或改成别的）。
3. respring。

## 原理（还原锚点）

- `-[DFYAI request:history:complete:]`：拼 `{role,content}` messages + `{model,messages,stream:false,max_tokens,temperature}`。
- 响应解析分支：ollama→`message.content`，openai→`choices[0].message.content`；responses 是新分支 `output[]...output_text.text`。
- completion 块签名：`void (^)(id content, NSError *error)`，主线程回调。
- 配置：`+[DFYAIConfiguration dfy_current:]`、`+[DFYAICredentials dfy_keyForScope:error:]`。

## 实机验证

1. 装本包 + 原包，respring。
2. 新建 `/var/mobile/Library/Preferences/.dafeiyupetai.protocol`，内容填 `responses`，respring。
3. `cat /var/mobile/Library/Preferences/.dafeiyupetai.status` 看 `hooked ... protocol=responses`，发消息后看 `responses ok (HTTP 200 ...)` 或失败原因。
4. 不支持的模型会据实把错误回给用户（气泡显示）。

## 下一步

- 图片输入：多模态 `content`（text + image_url data URI）。
- 气泡多选项按钮：JSON 选项解析 + `dfy_button:image:action:` 渲染。
