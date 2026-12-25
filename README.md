# Oranpage

Oranpage 是一款用 Swift 和 SwiftUI 开发的文献阅读应用，支持 iPhone、iPad 和 Mac。你可以把论文、图片和笔记放在同一个项目里，分栏对照阅读，向 AI 提问，再把回复保存为 Markdown 笔记。

## 主要功能

- **文献管理**　按项目和文件夹组织文献，支持搜索、重命名、回收站恢复和永久删除。
- **阅读与批注**　支持 PDF、图片、Markdown 和纯文本。可切换源码与排版视图，离线渲染公式，在 iPad 上使用 Apple Pencil 批注 PDF 和图片。
- **工作区**　支持多标签页、分栏阅读、阅读位置恢复和浅色、深色主题。
- **AI 对话**　支持 OpenAI、月之暗面、阿里千问、MiniMax、深度求索和智谱 AI。可按项目保存多轮对话、引用选段、切换模型和查看流式回复。

## 快速开始

1. 使用 Xcode 27 打开 [Oranpage.xcodeproj](Oranpage.xcodeproj)，选择 `Oranpage` 方案。最低系统版本为 iOS 16、iPadOS 16 和 macOS 13。
2. 选择 iPhone 或 iPad 模拟器运行，或按下方说明为 Mac 和真机配置签名。
3. 点击「新建项目」或「导入文件」开始阅读。使用 AI 时，在「设置」的「模型服务」中选择厂商并保存 API Key。

## 运行与签名

- 在 Signing & Capabilities 中使用有权访问 `chengzhizhang.Oranpage` 的团队。iOS 与 macOS 的开发描述文件都需要包含 iCloud、CloudKit 和推送通知权限。
- 两端共用容器 `iCloud.chengzhizhang.Oranpage` 的私有数据库。如需更换容器，请同步更新 [Mobile.entitlements](Mobile.entitlements)、[Oranpage.entitlements](Oranpage.entitlements) 和 [Library.swift](Oranpage/Library/Library.swift)。发布前在 CloudKit Console 核对开发环境的记录类型并部署到生产环境。

## 数据与同步

- 数据保存在应用的 Application Support 目录。默认打开 iCloud 同步，关闭时继续使用同一个 SQLite 库。切换同步会重新载入工作区。模拟器没有 iCloud 身份或 Mac 缺少云权限时使用本机数据库。
- API Key 保存在系统钥匙串。同步打开时使用可同步的钥匙串条目。关闭时保留其他设备的条目，使用本地副本。在本地修改密钥后重新开启同步会将修改写回同步条目。跨设备同步密钥需要各设备启用 iCloud 钥匙串。

## 阅读与提问

从文献库导入会新建项目。从项目或文件夹的添加菜单导入会保存在该目录。支持 PDF、图片、UTF-8 文本与 Markdown。选中文本后点击“询问 AI”，或在图片和 PDF 上点取景框并拖出矩形。iPad 的笔尖按钮用于打开 Apple Pencil 工具。

在设置中选择服务并保存 API Key。保存后会选中该服务，模型菜单可切换服务和型号。内置接口使用 OpenAI 及国内厂商的官方服务地址。可在设置里单独填写对话和标题模型 ID，以适配账户权限。只有已知支持切换思考的型号显示开关，强制推理的型号遵循服务端行为。

### 哪些内容会发送给模型

发送问题时，应用会将问题和相关上下文提交给所选厂商。文献片段按页码、阅读位置和关键词在本地筛选。下表中的限制按字符计算，实际计费取决于模型的分词方式。

| 内容 | 发送范围 |
| --- | --- |
| 首轮标题 | 先发送问题的前 320 个字符，生成失败时使用问题开头作为标题 |
| 对话 | 含本轮问题在内最多 11 条消息，历史消息合计最多 5400 个字符 |
| 当前文献 | 最多 4200 个字符，引用选段时另附最多 1800 个字符的正文 |
| 其他文献 | 用回形针选择同项目的一份文献，最多 2000 个字符 |
| 图片 | 支持视觉的模型可接收框选图片或当前图片的压缩预览 |

每份 PDF 检索当前页和前 300 页，扫描页只对当前页做 OCR。对话历史保存文字和识别结果，不另存框选图。

## 代码与验证

- [Library](Oranpage/Library) 管理 Core Data 模型、文件层级、回收站及 CloudKit 镜像。
- [Views](Oranpage/Views) 管理导航、标签、目录和设置。
- [Reader](Oranpage/Reader) 使用 PDFKit、PencilKit 和 WebKit 实现阅读、批注和文档编辑。
- [Assistant](Oranpage/Assistant) 管理模型参数、钥匙串、本地上下文筛选、流式请求和对话界面。

在项目根目录执行 [Tests/run.sh](Tests/run.sh) 运行离线测试。测试使用临时数据库和本地 URLProtocol 模拟响应，不访问模型服务。

```sh
./Tests/run.sh
```

跨设备验证需要两台登录同一 Apple 账户并安装签名版本的设备。检查关闭同步后离线编辑、重新开启后的数据合并、项目恢复及钥匙串同步。使用 Apple Pencil 批注后，可通过缩放、翻页、重新打开文献及在 Mac 上预览来检查笔迹位置。

## 许可证

Oranpage 采用 [MIT 许可证](LICENSE)。内置的 Marked、DOMPurify 和 KaTeX 等第三方组件保留各自的许可，详见[第三方许可声明](Oranpage/Reader/Web/Licenses.txt)。
