<p align="center">
  <img src="assets/AppIcon-1024.png" alt="WeChat Vault" width="96" height="96" />
</p>

<h1 align="center">WeChat Vault</h1>

<p align="center">
  <strong>一键全量导出 macOS 微信中的全部私聊与群聊记录，100% 合规离线保存在本地。</strong><br />
  基于 <a href="https://github.com/BENZEMA216/wechat-for-agent">WeChat for Agent</a> 合规识别引擎构建 · 零数据库破解 · 零密钥提取 · 零注入 · 零联网
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-16a34a.svg" alt="MIT License" /></a>
  <a href="https://github.com/BENZEMA216/wechat-vault/releases/latest"><img src="https://img.shields.io/github/v/release/BENZEMA216/wechat-vault?label=release&color=15803d" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B%20Apple%20Silicon-1f2937.svg" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/privacy-100%25%20Local%20%C2%B7%20Offline-0f766e.svg" alt="100% Local Offline" />
</p>

<p align="center">
  <img src="assets/demo.gif" alt="WeChat Vault 实机界面演示（虚构模拟群聊数据）" width="100%" />
</p>
<p align="center">
  <sub>实机界面演示（使用虚构模拟群聊数据，无马赛克）：一键全量导出队列与断点续传 · 本地归档浏览（Markdown / JSONL / 图片附件 / 真实链接）· SHA-256 与 0700/0600 完整性合规审计</sub>
</p>

---

## 快速安装（macOS 14+ Apple Silicon）

1. **下载安装包**：打开 [**Latest Release (v0.1.0)**](https://github.com/BENZEMA216/wechat-vault/releases/latest)，下载 `WeChat-Vault-v0.1.0.dmg`。
2. **拖入应用程序**：双击 DMG，把 `WeChat Vault.app` 拖进 `/Applications`。
3. **首次打开（开源免费版使用 ad-hoc 签名，未购苹果公证证书）**：
   ```bash
   xattr -cr "/Applications/WeChat Vault.app" && open "/Applications/WeChat Vault.app"
   ```
4. **一步授权即可开跑**：在应用顶部状态条点击 **「一键引导」**，把 `WeChat Vault` 图标拖进系统设置的 **「屏幕录制」** 与 **「辅助功能」** 列表后点击重启生效，随后打开微信主窗口即可点 **「一键导出全部聊天记录」**。

---

## 核心特性

1. **一键全量遍历全部私聊与群聊**
   - 自动识别 macOS 微信 4.x 左侧会话列表（结合 64-bit RGB565 头像视觉聚类，连纯 Emoji 联系人也不会遗漏，并通过有界 Accessibility 读取真实标题）；
   - 默认自动跳过系统号与服务通知（微信支付、服务通知、订阅号、微信运动、腾讯新闻、折叠群聊等），保留「文件传输助手」；
   - 逐个点开会话后先定位底部最新消息，再**取消单会话步数上限**持续向上滚屏至历史顶部（连续 3 次递进延迟确认，防微信历史懒加载误判），完成后自动回顶部复检期间收到新消息顶上来的会话。
2. **默认全程开启 Plan B 深度富媒体补全**
   - **Plan A**：自动裁切保存可见图片气泡至 `attachments/`（SHA-256 内容去重，`0700`/`0600` 权限）；
   - **Plan B**：通过右键安全白名单提取高清原图，并注册 `Alternate` 级 URL 接收器通过 **`打开方式 > WeChat Vault`** 提取链接卡片真实 URL（**绝不接管系统默认浏览器**），全量模式下每会话支持高达 2,000 次富媒体补全，且剪贴板全程 fail-closed 无损恢复。
3. **断点续传、增量早停与无人值守保护**
   - 每 20 屏自动原子刷盘写入 Markdown、JSONL 与 `vault/checkpoint.json`；
   - 移动鼠标、点击、按键、切走窗口、锁屏或退出应用时立即暂停并刷盘保存断点，随时一键续导；
   - 已导到历史顶部的会话在后续一键导出时自动识别连续强重叠并提前结束（支持脱敏占位符归一化匹配），几秒完成增量同步；
   - 导出期间申请 macOS `IOPMAssertion` 防止息屏休眠，并在屏幕右上角显示不抢焦点的迷你悬浮进度条。
4. **本地双格式合规归档（与 `~/RawContext/WeChat/` 完全互通）**
   ```text
   ~/RawContext/WeChat/          (0700)
   ├── INDEX.md                  (0600 · 会话总索引，与 WeChat for Agent / wechat-ctx 自动互通)
   ├── chats/                    (0700)
   │   └── <会话>.md              (0600 · 人类可读 + AI Agent 直接消费)
   ├── jsonl/                    (0700)
   │   └── <会话>.jsonl           (0600 · 完整合并后的结构化 JSONL，含时间戳/断层/附件 SHA-256)
   ├── attachments/              (0700 · 去重图片与原图附件，0600)
   └── vault/                    (0700)
       ├── checkpoint.json       (0600 · 全量断点与队列状态)
       └── MANIFEST.json         (0600 · 全库 SHA-256 完整性校验清单)
   ```
   - 严格执行 `0700`/`0600` 私有权限、`O_NOFOLLOW` + `fchmod` 防符号链接穿越与悬空软链检测；
   - 支持可选本地 PII 自动脱敏（手机号、邮箱、身份证号、银行卡号、API Key）与损坏配置 fail-closed 哨兵锁。

---

## 本地无头审计 CLI（`wechat-vault-cli`）

安装脚本会自动链接 `~/.local/bin/wechat-vault-cli`：

```bash
# 查看本地归档队列、清单汇总与完整性状态
wechat-vault-cli status [--root <dir>] [--json]

# 校验全部文件 SHA-256、0700/0600 权限与防符号链接边界（可一键修复并补齐历史 JSONL）
wechat-vault-cli verify [--root <dir>] [--fix-permissions] [--rebuild-manifest] [--json]

# 查看完整 MANIFEST.json 校验清单
wechat-vault-cli manifest [--root <dir>] [--rebuild-manifest] [--json]
```

---

## 从源码构建与测试

```bash
# 1. 运行 12 组严格并发核心与安全回归自测（仅需 CommandLineTools，无需完整 Xcode）
swift run -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors wechat-vault-tests

# 2. 严格并发模式编译并打包 WeChat Vault.app 与 DMG（公开发布默认 ad-hoc 签名）
SIGN_IDENTITY="-" bash scripts/build_app.sh --dmg

# 3. 安装到 /Applications/WeChat Vault.app 并链接 CLI ~/.local/bin/wechat-vault-cli
SIGN_IDENTITY="-" bash scripts/build_app.sh --install
```

---

## 合规边界声明

- 本项目为独立开源本地工具，与腾讯 / 微信无任何官方关联；
- 严格仅使用 macOS 官方 `ScreenCaptureKit`、`Apple Vision`、`Accessibility` 与 `IOKit` 接口在本地内存中识别用户当前可见的微信界面；
- **绝不读取或解密微信本地加密数据库、绝不提取内存密钥、绝不附加调试器、绝不重签或注入微信进程、绝不把整屏截图落盘、绝不联网上传任何数据**；
- 仅可导出当前 macOS 微信客户端中可正常滚动查看到的本人聊天历史（不包括仅手机端未同步或已删除记录）。
