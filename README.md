# Tern Projects · 工作区

在 [Tern](https://stencil.so/tern) 左侧按文件夹管理 AI 编程会话。置顶常用项目，点击正在运行的会话回到原窗格，或搜索以前的消息，从上次停下的地方继续。

**纯 Luau，安装即用。** 不需要 Rust、Cargo 或独立索引程序。支持简体中文和英文。

由 [@hal666](https://github.com/hal666) 独立维护。问题和建议请发到 [Issues](https://github.com/hal666/tern-projects/issues)，不接受 Pull Requests。

[下载 ZIP](https://github.com/hal666/tern-projects/archive/refs/heads/main.zip) · [安装](#安装) · [侧栏用法](#侧栏用法) · [快捷键](#快捷键) · [常见问题](#常见问题) · [English](#english)

## 安装

**无需 Git**：解压下载的 ZIP，在 Tern 的 **设置 → 插件 → 安装** 中选择包含 `plugin.toml` 的 `tern-projects-main` 文件夹。

**已安装 Git**：也可以直接运行：

```sh
tern plugin install github.com/hal666/tern-projects
```

### 第一次使用

1. 按 `Ctrl+Alt+B`（macOS：`⌥⌘B`），或在命令面板中选择 **工作区**。
2. 点右上角的 **添加文件夹**。在侧栏内浏览，或在输入框粘贴项目的绝对路径，确认添加。子目录中的会话也会归入项目。
3. 点项目右侧的 **＋** 新建会话，或在项目目录的终端中直接运行 `omp` 等工具。已打开的会话会出现在项目下，无需先发送消息。

> [!IMPORTANT]
> 已安装其他同名版本？插件 ID 都是 `tern-projects`，不能并排安装。若看到「请安装含索引程序的 Windows 插件包」，请[替换旧版](#切换版本与更新)，不需要安装编译工具。

## 侧栏用法

### 整理项目

| 项目行上的操作 | 效果 |
| --- | --- |
| 点击项目名 | 展开或折叠会话。默认只显示已打开的会话，项目名后的数字是打开数量。 |
| 点击 **＋** | 在本地项目目录中用 Tern 默认智能体新建会话。优先使用匹配的标签页，没有时新建。 |
| 点击 **历史** | 在已打开的会话下方显示未打开的历史会话，数字切换为总数。每次可再显示 25 条。 |
| 点击历史按钮右侧的 **图钉** | 置顶整个项目，图钉高亮。可以同时置顶多个项目，**最后置顶的排第一**。再点一次取消，项目回到普通列表。 |
| 右键或点击 **…** | 打开项目所在文件夹、复制相对或绝对路径，或从侧栏移除项目。 |

置顶顺序会跨标签页保留。比如先置顶 `api`，再置顶 `web`，列表顶部就是 `web`、`api`。想把 `api` 调到第一位，取消置顶后再置顶即可。

### 切换和恢复会话

- **正在运行**：点击会话即可跳转到原窗格，不会重复启动。绿色表示正在工作，琥珀色表示等待输入，蓝色表示已打开；当前会话所在行会高亮。
- **历史会话**：单击查看详情，双击、按 `Enter` 或点 **恢复对话** 继续。在项目列表选中一条历史会话后按 `Space` 可只读预览，不启动新进程。
- **会话菜单**：右键历史会话可置顶、重命名或复制 Session ID。会话置顶只影响会话排序，不改变项目顺序。清空自定义名称即可恢复原始标题。

### 搜索历史

在侧栏按 `/`，输入标题、报错片段或消息中的关键词。用 **全部项目** 限定项目，在 **搜索选项** 中选择工作树、仓库或全部对话。输入关键词后，可在 **最新** 和 **最相关** 之间切换。

例如，只记得之前讨论过 `connection refused`，不记得用的是哪个工具：先搜索全部对话，再按项目缩小范围。搜索不会把命中的目录自动添加到侧栏。

## 快捷键

以下是全局默认键位。可在 **Tern 设置 → 键盘** 中搜索「工作区」或 `Projects` 修改。

| 操作 | Windows / Linux | macOS |
| --- | --- | --- |
| 显示或隐藏工作区 | `Ctrl+Alt+B` | `⌥⌘B` |
| 搜索会话 | `Ctrl+Alt+,` | `⌃⌥⌘S` |
| 新建对话，选择位置 | `Ctrl+Alt+N` | `⇧⌘N` |
| 选择工具新建对话 | `Ctrl+Alt+M` | `⌥⌘M` |
| 查看已打开的会话 | `Ctrl+Alt+O` | `⌥⌘O` |
| 下一个 / 上一个会话 | `Ctrl+Alt+J` / `Ctrl+Alt+K` | `⌃⌥⌘]` / `⌃⌥⌘[` |

<details>
<summary>侧栏内快捷键</summary>

| 按键 | 操作 |
| --- | --- |
| `Tab` / `Shift+Tab` | 在工作区、搜索和设置间切换 |
| `/` | 从工作区或设置进入搜索 |
| `↑` / `↓` | 选择上一行或下一行 |
| `←` / `→` | 折叠或展开项目；在子项按 `←` 回到项目行 |
| `Enter` | 打开选中项或恢复会话 |
| `Space` | 在项目列表预览会话 |
| `Shift+F10` | 打开操作菜单 |
| `Ctrl+Y` | 复制恢复命令 |
| `Ctrl+R` | 刷新列表，重新读取本地历史 |
| `Esc` | 关闭详情、预览或弹窗，或清除搜索 |

</details>

## 设置与本地历史

在侧栏顶部打开 **视图选项 → 设置**。插件的新建命令和恢复命令可以分别选择打开位置：新标签页、右分屏、下分屏或新窗口。默认新建在右分屏，恢复在新标签页。

**项目旁的 ＋ 和全局新建命令有什么区别？** 本地项目的 **＋** 使用 **Tern 设置 → 智能体** 中的默认智能体。全局新建命令使用插件的 **默认工具**，可选择每次询问、指定工具、打开终端或运行自定义命令。

在 **视图选项** 中可以打开「已打开、置顶和最近对话」分区。最近对话可按当前目录或全部目录查看。

### 支持的历史会话

搜索和预览直接读取以下目录中的本地 JSONL 文件，不上传消息，也不保存第二份聊天记录。**恢复会话时才需要安装对应的命令行工具。**

- OMP：`~/.omp/agent/sessions/`
- Claude Code：`~/.claude/projects/`
- Codex：`~/.codex/sessions/` 下的 `rollout-*.jsonl`
- Pi：`~/.pi/agent/sessions/`

`~` 表示用户主目录。插件分批读取文件，在内存里建立会话列表。搜索匹配标题和可见消息，不搜索思考过程或工具输出。

## 切换版本与更新

**ZIP 安装**：下载最新 ZIP 并解压，在解压目录的上一级运行 `tern plugin install "./tern-projects-main" --force`。

**GitHub 安装**：手动更新或替换旧版时运行：

```sh
tern plugin install github.com/hal666/tern-projects --force
```

`--force` 会替换已安装的插件文件，**请先备份对插件源码的本地修改**。项目库和会话记录不会被替换。通过 `tern plugin link` 加载的开发目录不会被覆盖，请在对应源码目录更新。

从 GitHub 安装的副本可检查更新，自动安装默认关闭。

**从旧版升级**：首次在本地桌面加载时，插件通过 Tern 的只读数据库接口导入 `library.sqlite` 里的本地项目，保留项目置顶顺序。旧库、旧索引和原始聊天文件都不会被改写。旧版的会话备注、会话置顶和自定义命令不会导入。

纯插件版不再提供 SSH 历史镜像、永久删除会话、GitHub PR 状态和 OVNFS 管理，也不再读取 OpenCode、Cursor 和 Antigravity 的历史库。

## 常见问题

**打开后没有项目，是否索引失败？**  
首次使用时项目列表为空是正常的。先添加文件夹。已有历史会话但没有打开的窗格时，项目旁显示 `0`，点击历史按钮即可查看。

**找不到某条历史会话？**  
确认工具已将会话写入上述目录，清除搜索范围和项目过滤条件后按 `Ctrl+R`。插件跳过无法读取的文件、符号链接文件和超过 24 MiB 的单个会话文件。较长会话只搜索部分正文，预览最多显示最近 400 条消息、128 KiB。

**删除项目会删除文件或聊天记录吗？**  
不会。**删除项目** 只移除项目定义和关联，批量操作也一样。重新添加目录后仍能查找匹配的会话。

**数据存在哪里？**  
项目、置顶顺序、自定义会话标题和设置保存在 Tern 的插件数据目录中。会话文件仍由对应的 AI 工具管理。

## English

**Tern Projects** is a pure Luau sidebar for [Tern](https://stencil.so/tern). Group live AI sessions by folder, focus an existing pane, or search and resume local OMP, Claude Code, Codex and Pi conversations.

1. Install the unzipped folder containing `plugin.toml` via Tern Settings → Plugins → Install. With Git, run `tern plugin install github.com/hal666/tern-projects`. No compiler or separate indexer is needed.
2. Press `Ctrl+Alt+B` on Windows/Linux or `⌥⌘B` on macOS. Choose **Add folder**. Projects appear only after you add them.
3. Click **+** to start Tern’s default agent, **History** for closed chats, or the **pin** to keep a project at the top. Multiple pins are supported, newest first.
4. Click a live chat to focus it. Double-click a history entry to resume, or press `/` in the sidebar to search titles and messages.

Older versions use the same plugin ID. Back up local edits before using `--force` to update. The first desktop launch imports local project definitions from the old library without changing the original database or transcripts.

Maintained independently by [@hal666](https://github.com/hal666). Please use [Issues](https://github.com/hal666/tern-projects/issues) for bug reports and feature requests. Pull requests are disabled.

## 反馈与许可

[提交 Issue](https://github.com/hal666/tern-projects/issues/new) 时，请写明操作系统、Tern 和插件版本、复现步骤、预期与实际结果。建议注明使用的会话工具。请隐去令牌、私有路径及会话内容。

本项目采用 [MIT 许可证](LICENSE)。代码基于 [thegeneralist01/tern-projects v0.2.36](https://github.com/thegeneralist01/tern-projects/tree/v0.2.36)，保留原始版权与许可声明。

[本地开发与测试](CONTRIBUTING.md) · [行为与安全约束](docs/invariants.md) · [接入新工具](docs/adding-a-harness.md)
