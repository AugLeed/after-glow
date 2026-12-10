# 余光 Afterglow

> 贴在光标旁的打字愉悦工具——不读内容、不抢注意力，用艺术动效、敲击微光与轻声响，回应每一次敲击。

余光只活在你的视线边缘：它回应的是"你正在输入"这件事本身（键位 / 节奏），而不是你输入了什么。

## 三条铁律（不可妥协）

1. **只回应敲击，不解读文字**——反馈只来自键位 / 节奏，绝不来自输入内容。
2. **只在焦点旁，不进余光之外**——贴光标、小、半透明、不遮字；宁可弱一点，不可抢一眼。
3. **提醒像气泡不像弹窗**——有起势有收束，浅浅一挥而过，不要求任何操作。

## 功能（Mac MVP / M1）

- 全局键盘监听：只读键位 / 节奏，不读内容
- 敏感场景隐身：密码框 / 全屏 / 演示 / 锁屏自动隐藏
- 空闲休眠：停手约 3 秒动画休眠，CPU 近 0
- 光标锚定 + 余韵条 + 敲击微光，半透明不遮字
- 5 套艺术主题：花信 / 游锦 / 枝蔓 / 萤渡 / 雪痕
- 6 套实时合成音效：露滴 / 纸语 / 木叩 / 风铃 / 气泡 / 星响
- 定时提醒任务：微光 + 一行小字，约 2–3 秒自动消散，无需点击取消
- 今日击键数（本地计数）
- 辅助功能权限引导

路线图：M1 Mac MVP → M2 Mac 完整 → M3 Windows。商业化仅预留接口，暂不启动。

## 快速开始

需要 Xcode 27 / Swift 6，SDK 需显式指定：

```bash
SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk \
  swift build -c release
./scripts/make-app.sh
open Afterglow.app
```

首次启动会引导授权「辅助功能」（系统设置 → 隐私与安全性 → 辅助功能）。应用为 accessory（无 Dock 图标、无主窗口抢焦点），设置都在菜单栏。

> 当前版本 ad-hoc 签名，仅用于本地开发验证；正式分发将使用 Developer ID 签名 + 公证。

## 仓库结构

```
Package.swift                 SwiftPM 清单
Sources/Afterglow/            应用入口
Sources/AfterglowKit/
  Input/                      键盘监听、空闲与敏感场景检测
  Core/                       节奏引擎、光标锚定、隐私守卫、本地统计
  Overlay/                    余韵条 / 微光 / 无焦点浮动面板
  Themes/                     主题
  Audio/                      实时合成音效
  Reminders/                  定时提醒任务
  UI/                         菜单栏与设置面板
Tests/                        单元与隐私边界测试
scripts/                      打包与安全审计脚本
docs/                         隐私、权限、架构、代码审查规范与清单
.github/                      PR / Issue 模板、CI
```

## 隐私声明（Privacy Promise）

这是本项目的第一优先级，也是代码审查的一票否决项。详见 [docs/PRIVACY.md](docs/PRIVACY.md)。

- **不读取内容**：只监听键盘事件，不读取、不记录、不上传任何输入文字内容。反馈信号仅来自键位、节奏等元数据。
- **不上传数据**：击键数据仅本地保存。项目不含任何将输入数据发送到远程服务器的代码路径。
- **无内容类权限**：不申请屏幕录制、麦克风、摄像头、文件读写（除本地计数与配置）等与核心功能无关的权限。
- **敏感场景自动隐身**：密码框 / 全屏 / 演示 / 锁屏下不显示动效、不触发提醒。
- **代码公开可审计**：`scripts/privacy_audit.sh` 对全部 Swift 源码做静态审计，命中取字符 API 即构建失败。

发现任何违反上述承诺的实现，请按 [SECURITY.md](SECURITY.md) 的方式报告；我们视隐私回归为阻断级缺陷。

## 权限说明（Permissions）

| 权限 | 是否申请 | 用途 | 边界 |
|---|---|---|---|
| 辅助功能（Accessibility） | 是 | 获取光标位置以实现贴光标渲染、敏感场景检测 | 仅取光标坐标与 AX 角色；不读取输入框文字、不读取屏幕内容 |
| 输入监控（Input Monitoring） | 视系统要求 | 部分 macOS 版本上全局键监听所需 | 与辅助功能二选一或并存，以系统实际要求为准；同样不取内容 |
| 屏幕录制 / 麦克风 / 摄像头 | 否 | — | 永不申请 |
| 网络 | 否 | — | MVP 不含内容上传；主题在线更新为后续可选功能，需单独告知并征得同意 |

## 测试

```bash
SDKROOT=... swift test
./scripts/privacy_audit.sh
```

覆盖：隐私字段白名单、6 套音效幅度 / 时长 / 确定性、5 套主题完整性、本地计数、提醒频度 / 抑制 / 单条限制。

## 开源协议

本项目采用 [Mozilla Public License 2.0](LICENSE)（MPL-2.0）。

## 相关文档

- [隐私与权限说明](docs/PRIVACY.md)
- [代码审查规范](docs/CODE_REVIEW.md)
- [代码审查清单](docs/REVIEW_CHECKLIST.md)
- [架构边界](docs/ARCHITECTURE.md)
- [安全报告](SECURITY.md)
