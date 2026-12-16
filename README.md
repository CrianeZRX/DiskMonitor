# 磁盘监控 DiskMonitor

一个轻量的 macOS 菜单栏小工具：盯着磁盘剩余空间，不够时提醒你；看清楚空间被谁占了；给出可以放心清理的建议，还可以调用本机已登录的 **Claude Code** 或 **Codex** 做一次更深入的只读分析。

- 原生 Swift / SwiftUI，无第三方依赖，通用二进制（Apple 芯片 + Intel），macOS 14+
- 平时只有一个低频定时器，几乎不占资源；分析窗口关掉即释放内存

## 功能

**空间预警**
- 菜单栏显示最高使用率，超限时图标变成警告
- 每块磁盘可单独设置条件：「已用 ≥ X%」或「剩余 ≤ X GB」
- 系统通知提醒，可设置重复提醒间隔、恢复通知、弹窗提醒、登录时启动

**磁盘占用分析**
- 点击菜单里的磁盘即可扫描，多线程 + `getattrlistbulk` 批量读取，几百万个文件也只要十几秒
- 逐层下钻、面包屑导航、右键在 Finder 中显示
- 按实际占用统计，硬链接只算一次，不跟随符号链接，不会触发 iCloud「仅在云端」文件的下载

**清理建议**（菜单栏 › 清理建议…，或分析窗口右上角）
- 内置规则找出常见的空间大户，分为「可放心清理」（缓存，删了会自动重建）和「请确认」两类：

  | 分类 | 内容 |
  | --- | --- |
  | 应用缓存 | `~/Library/Caches` 下各 App 的缓存、更新下载包（跳过 Apple 自带缓存） |
  | 浏览器临时副本 | Chrome / Edge 等每次启动或更新时复制的自身副本，自动排除正在使用的那份 |
  | 编辑器与扩展 | VS Code / Cursor / Windsurf 已被替换的旧版扩展、扩展安装包缓存、旧版本代码缓存、90 天未打开的工作区数据 |
  | 开发工具缓存 | npm、uv、pip、Gradle、Cargo、Go 模块缓存，Xcode DerivedData、模拟器缓存、iOS DeviceSupport，conda 安装包压缩文件 |
  | 安装包与备份 | 下载 / 桌面里的 `.dmg` `.iso` `.pkg` 等安装包、iPhone 固件、设备本地备份 |
  | AI 工具残留 | 超过一天未改动的 Claude Code 会话临时目录、Codex 两个月前的会话记录 |
  | 日志 / 废纸篓 | 较大的 App 日志、清空废纸篓 |

- 勾选后点「清理所选…」，可以选择**移到废纸篓**（可恢复）或**永久删除**（立即释放空间）
- 无论建议来自规则还是 AI，下面这些位置都不会被删除：主目录本身及「文稿」「桌面」「下载」等顶层文件夹、钥匙串、iCloud 云盘、邮件、信息、照片图库、`~/.ssh` 等

**AI 深入分析（可选）**
- 在清理建议窗口点「AI 深入分析」，选择 Claude Code 或 Codex
- AI 只能做只读检查：
  - Claude Code：只开放 Read / Glob / Grep 和 `du` `ls` `stat` `df` 命令，禁止编辑、写入和联网工具
  - Codex：在 `--sandbox read-only` 只读沙盒中运行
- AI 返回的每条建议都会被 App 再校验一遍：路径必须存在、不在保护名单里、不和已有项重复，大小由 App 自己重新计算。AI 建议默认**不勾选**
- 发给 AI 的是目录路径和大小（以及已找到的清理项），不含文件内容；AI 运行时自己执行的 `du` / `ls` 结果会经过对应工具的服务端

## 安装

1. 到 [Releases](../../releases/latest) 下载最新的 `DiskMonitor-x.y.z.zip`，解压后把 **DiskMonitor.app** 拖到「应用程序」。
2. App 没有经过 Apple 公证，第一次打开前在终端运行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/DiskMonitor.app
   ```
3. 打开后菜单栏会出现磁盘图标，首次启动会打开设置窗口。

### 权限

- **完全磁盘访问权限**（推荐）：系统设置 › 隐私与安全性 › 完全磁盘访问权限 › 打开「磁盘监控」，然后重启 App。没有这个权限时，扫描会漏掉受保护的目录，清理建议会跳过下载、桌面、废纸篓和设备备份。
- **通知**：首次启动时允许，用于空间预警。
- App 使用临时签名（ad-hoc），**每次升级后 macOS 可能会认为它是新 App**，需要在「完全磁盘访问权限」列表里把旧条目删掉、重新添加。

## AI 分析需要什么

- 本机装好并登录了 [Claude Code](https://docs.claude.com/en/docs/claude-code/overview) 或 [Codex](https://github.com/openai/codex) 的命令行。App 会自动查找：
  - Claude Code：`~/.local/bin/claude`、`/opt/homebrew/bin/claude`、Claude 桌面版自带的版本等
  - Codex：`/opt/homebrew/bin/codex`、ChatGPT 桌面版自带的版本、VS Code 的 ChatGPT 扩展自带的版本等
- 也可以在「设置 › AI 深入分析」里手动指定可执行文件。
- 从菜单栏启动的 App 拿不到终端里设置的代理。需要代理时在设置里选「使用系统代理」（默认）或填写自定义地址；选「自定义」时会覆盖 `~/.claude/settings.json` 里的代理设置。

## 命令行

```bash
# 列出内置规则找到的清理建议
/Applications/DiskMonitor.app/Contents/MacOS/DiskMonitor --list-cleanup

# 运行一次 AI 分析并打印结果（只读，不删除任何东西）
/Applications/DiskMonitor.app/Contents/MacOS/DiskMonitor --ai-analyze codex

# 启动并直接打开清理建议窗口
open -a DiskMonitor --args --show-cleanup
```

## 从源码构建

只需要 Xcode 命令行工具（`xcode-select --install`），不需要 Xcode 工程：

```bash
./build.sh            # 构建到 build/DiskMonitor.app
./build.sh install    # 构建并安装到 /Applications 后启动
./build.sh dist       # 构建并打包成 build/DiskMonitor-<版本>.zip
```

改图标：编辑 `Icon/make_icon.swift` 后运行 `Icon/build_icon.sh`。

## 发布

每次 push 到 `main`，GitHub Actions 会自动构建通用二进制并发布一个新版本（[.github/workflows/release.yml](.github/workflows/release.yml)）：

- 版本号 = `VERSION` 文件里的「主.次」版本 + 工作流运行序号，例如 `1.1.7`。要升主/次版本，改 `VERSION` 即可。
- 更新说明自动取自上一个版本以来的提交信息。
- 只修改 Markdown 文档或 `LICENSE` 的提交不会触发发布；也可以在 Actions 页面手动运行。

## 许可证

[MIT](LICENSE)
