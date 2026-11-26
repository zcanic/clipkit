# Handoff：从 FlowDown 借鉴前端组件到 macOS 原生直播翻译剪辑应用

## 背景

- 来源项目：FlowDown（https://github.com/Lakr233/FlowDown），Swift 写的 AI 聊天客户端，支持 iOS 和 macOS（Catalyst）。
- 目标项目：我自己的 macOS 原生（AppKit / SwiftUI）直播翻译剪辑应用。
- 目的：FlowDown 的前端性能好、也好看，想找出哪些组件和做法能用到目标项目里。
- 本次只做了调研，没有写任何代码。下一步是在目标项目里逐项评估。

## 结论摘要

1. FlowDown 的前端是 UIKit 写的，在 Mac 上靠 Catalyst 运行。App 本身的界面代码（`FlowDown/Interface/`）不能直接放进 AppKit 项目，只能借鉴思路。
2. 撑起它性能和观感的是作者另外开源的几个 SwiftPM 库，大多原生支持 AppKit 和 macOS，可以直接引入。

## 一、可以直接引入的库

平台支持情况是看各库 GitHub 上的 `Package.swift` 和 README 得出的，**还没有实际编译验证**。

| 库 | 仓库 | 最低 macOS | FlowDown 里用来做什么 | 目标应用里可能的用法 |
|---|---|---|---|---|
| ListViewKit | github.com/Lakr233/ListViewKit | 12 | 支持 diff 和复用的消息列表，有 UIKit 和 AppKit 两套实现 | 实时字幕和转写的时间线：段落不断追加，前面的段落也会被修正 |
| Litext | github.com/Lakr233/Litext | 12 | 基于 CoreText 的高性能富文本标签，支持 AppKit 和 SwiftUI | 原文和译文对照、关键词高亮、点击某个词跳到对应时间点。要求 Swift 6.2 / Xcode 26 |
| GlyphixTextFx | github.com/ktiays/GlyphixTextFx | 11 | 标题文字逐字变换的动画 | 译文从“初稿”修正成“定稿”时平滑过渡 |
| MarkdownView | github.com/Lakr233/MarkdownView | 13 | 边接收 token 边渲染 Markdown，有 UIKit 和 AppKit 两套实现 | 显示 AI 生成的摘要、章节大纲、剪辑建议 |
| ColorfulX | github.com/Lakr233/ColorfulX | 12 | Metal 渲染的流动渐变背景 | 直播中、录制中的状态背景，或空白页面的装饰 |
| ChatClientKit | github.com/Lakr233/ChatClientKit | 14 | 大模型客户端：OpenAI 兼容的 Completions 和 Responses 接口、本地 MLX、Apple Foundation Models、SSE 流式 | 流式翻译、润色、摘要、剪辑点建议，可以云端，也可以完全离线 |

暂时不建议直接引入的：UIEffectKit、AlertController、ConfigurableKit。它们偏 UIKit，对 AppKit 的支持还没确认。

## 二、值得对照着看的 FlowDown 源码（借鉴思路，不能直接用）

| 位置 | 看点 | 和目标应用的关系 |
|---|---|---|
| `FlowDown/Interface/MessageListView/` | token 来得很密时，先合并、再刷新列表 | 实时字幕高频刷新是同一个问题 |
| `AGENTS.md` 的 “UI” 小节 | 连续输入（拖动、窗口缩放）先合并到 `CADisplayLink`，每帧最多执行一次带动画的布局，否则动画越积越多，界面会卡死 | 拖时间轴、调剪辑片段边界的时候用得上（macOS 14+ 可以用 `NSView.displayLink(target:selector:)`） |
| `FlowDown/Interface/RichEditor/SimpleSpeech/` | 用 `SFSpeechAudioBufferRecognitionRequest` 做流式语音识别，包括权限申请 | 只当入门参考。直播场景建议评估 macOS 26 的 `SpeechAnalyzer` / `SpeechTranscriber` |
| `FlowDownTranslationProvider/` | 用 `TranslationUIProvider` 和 ExtensionKit 把大模型翻译接到系统的“翻译”菜单 | 想让用户在其他 App 里选中文本就能调用你的翻译时可以参考 |
| `ChatClientKit/Sources/ChatClientKit/MLXClient/` | MLX 模型加载、流式生成、reasoning 分流 | 离线翻译 |
| `ChatClientKit/Sources/ServerEvent/` | 轻量的 SSE 解析 | 自己接流式 API 时可以参考 |

## 三、建议的下一步（在目标项目里做）

1. 新建一个 SwiftPM 试验 target，引入 ListViewKit 和 Litext，用假数据模拟每秒 10–30 次的字幕段落追加和修正，看滚动和 CPU 占用。
2. 在字幕的修正动画上试 GlyphixTextFx，对比直接替换文字的观感。
3. 用 ChatClientKit 接一个 OpenAI 兼容接口，做流式翻译的原型。注意它依赖 MLX，会增加包体积和编译时间；只用云端的话，看能不能不引入 MLX 相关的 product。
4. 检查各库的开源协议，以及和目标项目的 Swift 版本、Xcode 版本、最低 macOS 版本是否兼容。
5. 时间轴拖动按上面的 `CADisplayLink` 规则改造。

## 四、未验证和需要注意的地方

- 以上所有库都没有在 macOS 上实际编译过。
- ChatClientKit 的 `Package.swift` 里 `mlx-swift-lm` 依赖跟的是 `branch: "main"`，正式产品里建议锁定版本。
- swift-tokenizers 被限制在 `0.3.2 ..< 0.5.0`，因为 0.5.0 起不再提供 Catalyst 版本；原生 macOS 不受这个限制，但如果目标项目也要支持 Catalyst，就要留意。
