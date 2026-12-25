# TokenTray

<!-- impeccable:product-schema 1 -->

## Platform

adaptive

当前交付 macOS 菜单栏应用，Windows 客户端推后。macOS 使用 SwiftUI、AppKit 和 Rust 核心。

## Users

使用多个编程助手和订阅账号的开发者，需要在工作过程中查看本人的额度和 Token 消耗。

## Product Purpose

从菜单栏查看已添加账号的剩余订阅额度、重置时间和按量余额。保留独立的「用量」入口，按工具和时段查看本机记录，区分未缓存输入、缓存读取、缓存写入和输出。

## Capabilities and Constraints

- 概览只列出已连接的账号与手动添加的来源。同平台的不同账号用备注区分。订阅授权使用隔离的 CLI 目录。
- 本机日志可能覆盖多个账号。按工具统计的 Token 数、估价、平台报告的额度百分比和实际账单分别说明。
- API 密钥与 Cookie 会话保存在 macOS 钥匙串：密钥提交后再次查询无需重新输入；Cookie 型来源（Cursor）通过内嵌登录窗口获取会话，启动时恢复。关闭面板时仍清除密钥输入；移除来源时清除对应凭据。
- 用户可以在 1、3、7、24 小时和 7、30 天之间切换，查看时序、构成和模型明细。
- 概览里的订阅账号与已添加来源可通过拖动把手或右键菜单调整顺序，顺序保存在本机；不按额度百分比自动排序。

## Evidence on Hand

离线示例位于 `fixtures/snapshot.json` 和 `fixtures/token-usage.json`。预览使用示例数据，实际读数由登录状态和本机记录决定。
