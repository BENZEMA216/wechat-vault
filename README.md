# WeChat Vault — 微信全量合规本地导出应用

> **一键全量导出 macOS 微信中的全部私聊与群聊记录，100% 合规离线保存在本地。**
> 基于 [WeChat for Agent](https://github.com/BENZEMA216/wechat-for-agent) 合规识别引擎演进：绝不破解微信数据库、绝不提取内存密钥、绝不注入或重签微信、绝不联网上传。

---

## 核心特性

1. **一键全量遍历全部私聊与群聊**
   - 自动识别 macOS 微信 4.x 左侧会话列表（含头像视觉行聚类，连纯 Emoji 联系人也不会遗漏），默认跳过系统号/服务号（微信支付、服务通知、订阅号、微信运动等），保留「文件传输助手」；
   - 逐个点开每个会话，取消单会话步数硬上限，自动向上滚动直至真实历史顶部（连续 3 次递进延迟确认，防微信历史懒加载误判）。
2. **默认全程开启 Plan B 深度富媒体补全**
   - Plan A：自动裁切保存可见图片气泡至 `attachments/`（SHA-256 内容去重，`0700`/`0600` 权限）；
   - Plan B：通过右键安全白名单提取高清原图，并通过 `Alternate` 级 `打开方式 > WeChat Vault` 零闪窗提取链接卡片真实 URL（**绝不接管系统默认浏览器**），全量模式下每会话支持高达 2000 次富媒体补全。
3. **断点续传、增量早停与无人值守保护**
   - 每 20 步自动刷盘写入 Markdown、JSONL 与 `vault/checkpoint.json`；
   - 移动鼠标、点击、按键、切走窗口或锁屏立即暂停并保留断点，随时一键续导；
   - 已导到历史顶部的会话在下次一键导出时自动识别连续重叠并提前结束（几秒完成增量同步）；
   - 导出期间自动申请 macOS `IOPMAssertion` 防息屏休眠，并在屏幕右上角显示不抢焦点的迷你悬浮进度条。
4. **本地双格式合规归档（与 `~/RawContext/WeChat/` 完全互通）**
   - `~/RawContext/WeChat/chats/<会话>.md` + `INDEX.md`：与 `WeChat for Agent` 及 `wechat-ctx` CLI 直接互通，Agent 立即可查；
   - `~/RawContext/WeChat/jsonl/<会话>.jsonl`：结构化机器可读 JSONL（含元数据、消息 ID、时间戳、断层标记与附件 SHA-256）；
   - `~/RawContext/WeChat/vault/checkpoint.json` 与 `MANIFEST.json`：完整断点、SHA-256 校验清单与一键本地完整性审计；
   - 所有目录强制 `0700`、所有文件强制 `0600`，全链路拒绝符号链接穿越，支持可选本地 PII 自动脱敏。

---

## 构建、测试与安装（macOS 14+ Apple Silicon）

```bash
# 1. 运行全套严格并发单元测试（Swift Testing，无需完整 Xcode，CommandLineTools 直接可跑）
swift test --enable-swift-testing --disable-xctest -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors

# 2. 构建并打包 WeChat Vault.app 与 DMG（公开发布默认 ad-hoc 签名）
SIGN_IDENTITY="-" bash scripts/build_app.sh --dmg

# 3. 安装到 /Applications/WeChat Vault.app 并链接 CLI ~/.local/bin/wechat-vault-cli
SIGN_IDENTITY="-" bash scripts/build_app.sh --install

# 4. CLI 校验本地归档完整性
wechat-vault-cli status
wechat-vault-cli verify --fix-permissions --rebuild-manifest
```

---

## 合规边界声明

- 本项目为独立开源本地工具，与腾讯 / 微信无任何官方关联；
- 仅使用 macOS 官方 `ScreenCaptureKit`、`Apple Vision`、`Accessibility` 与 `IOKit` 接口在本地内存中识别用户当前可见的微信界面；
- 绝不读取或解密微信本地加密数据库、绝不提取内存密钥、绝不修改微信二进制或重签注入、绝不将整屏截图落盘、绝不联网上传任何用户数据；
- 只能导出当前 macOS 微信客户端中可正常滚动查看到的本人聊天历史（不包括仅手机端未同步或已删除记录）。
