# DafeiyuPetAI — 大肥鱼桌宠 AI 增强（companion hook）

给 `com.minis.dafeiyupet`（Minis 大肥鱼桌宠）加多供应商 AI 协议 / 图片输入 / 气泡多选项按钮。

## 第一版：协议抽象

偏好 `AIProtocol`（写进 `com.minis.dafeiyupet` 偏好域）：
- `chat`（默认）— chat-completions，原逻辑直通，不干预。
- `responses` — OpenAI `/v1/responses` 协议，hook `request:history:complete:` 自实现。

切换方法（Filza 改 plist 或后续加设置页）：
```
com.minis.dafeiyupet.plist 里加: AIProtocol = "responses"
```

## 原理（还原锚点）

- `-[DFYAI request:history:complete:]`：拼 `{role,content}` messages + `{model,messages,stream:false,max_tokens,temperature}`。
- 响应解析分支：ollama→`message.content`，openai→`choices[0].message.content`；responses 是新分支 `output[]...output_text.text`。
- completion 块签名：`void (^)(id content, NSError *error)`，主线程回调。
- 配置：`+[DFYAIConfiguration dfy_current:]`、`+[DFYAICredentials dfy_keyForScope:error:]`。

## 实机验证

1. 装本包 + 原包，respring。
2. 把 `AIProtocol` 设成 `responses`，配一个支持 `/v1/responses` 的端点（OpenAI 兼容）。
3. `cat /var/mobile/Library/Preferences/.dafeiyupetai.status` 看 `responses ok (N chars)` 或失败原因。
4. 不支持的模型会据实把错误回给用户（气泡显示）。

## 下一步

- 图片输入：多模态 `content`（text + image_url data URI）。
- 气泡多选项按钮：JSON 选项解析 + `dfy_button:image:action:` 渲染。
