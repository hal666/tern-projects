# Tern Projects · 工作区

在 [Tern](https://stencil.so/tern) 左侧按文件夹管理 AI 编程会话。置顶常用项目，点击正在运行的会话回到原窗格，或搜索以前的消息，从上次停下的地方继续。

**纯 Luau，安装即用。** Tern 直接读取本地 OMP、Claude Code、Codex 和 Pi 会话，无需 Rust、Cargo 或独立索引程序。界面支持简体中文和英文。

由 [@hal666](https://github.com/hal666) 独立维护。问题和建议请发到 [Issues](https://github.com/hal666/tern-projects/issues)，不接受 Pull Requests。

[下载 ZIP](https://github.com/hal666/tern-projects/archive/refs/heads/main.zip) · [安装](#安装) · [侧栏用法](#侧栏用法) · [搜索历史](#搜索历史) · [快捷键](#快捷键) · [切换版本与更新](#切换版本与更新) · [常见问题](#常见问题) · [English](#english)

## 安装

**无需 Git**：解压下载的 ZIP，在 Tern 的 **设置 → 插件 → 安装** 中选择包含 `plugin.toml` 的 `tern-projects-main` 文件夹。

**已安装 Git**：也可以直接运行：

```sh
tern plugin install github.com/hal666/tern-projects
```

### 第一次使用

1. 按 `Ctrl+Alt+B`（macOS：`⌥⌘B`），或在命令面板中选择 **工作区**。
2. 点右上角的 **添加文件夹**。在 Windows 本机直接用系统窗口选择项目目录。其他平台、远程连接或系统窗口不可用时，在侧栏内浏览或粘贴绝对路径。子目录中的会话也会归入项目。
3. 点项目右侧的 **＋** 新建会话，或在项目目录的终端中直接运行 `omp` 等工具。已打开的会话会出现在项目下，无需先发送消息。

## 侧栏用法

### 整理项目

| 项目行上的操作 | 效果 |
| --- | --- |
| 点击项目名 | 展开或折叠会话。默认只显示已打开的会话，项目名后的数字是打开数量。 |
| 点击 **＋** | 在本地项目目录中用 Tern 默认智能体新建会话。优先使用匹配的标签页，没有时新建。 |
| 点击 **历史** | 项目名后的数字切换为会话总数。已打开的会话仍排在上方，不会在历史中重复出现。历史每次显示 25 条。 |
| 点击历史按钮右侧的 **图钉** | 置顶整个项目，图钉高亮。可以同时置顶多个项目，**最后置顶的排第一**。再点一次取消，项目回到普通列表。 |
| 右键或点击 **…** | 打开项目所在文件夹、复制相对或绝对路径，或从侧栏移除项目。 |

**嵌套目录按最具体的路径归类。** 例如，同时添加 `work` 和 `work/api` 后，`work/api/src` 中的历史会话归入 `work/api`。移除 `work/api` 项目后，这些会话会重新归入 `work`，无需重新导入。

置顶顺序会跨标签页保留。比如先置顶 `api`，再置顶 `web`，列表顶部就是 `web`、`api`。想把 `api` 调到第一位，取消置顶后再置顶即可。

### 切换和恢复会话

- **正在运行**：点击会话即可跳转到原窗格，不会重复启动。绿色表示正在工作，琥珀色表示等待输入，蓝色表示已打开；当前会话所在行会高亮。
- **历史会话**：单击查看详情，双击、按 `Enter` 或点 **恢复对话** 继续。在项目列表选中一条历史会话后按 `Space` 可只读预览，不启动新进程。
- **会话菜单**：右键历史会话可置顶、重命名或复制 Session ID。会话置顶只影响会话排序，不改变项目顺序。清空自定义名称即可恢复原始标题。

### 搜索历史

在侧栏按 `/`。即使还没添加项目，也能搜索本地历史。输入 `连接超时` 或 `Error: [42]` 即可查找原文，方括号等符号无需转义，英文字母不区分大小写。正文命中时，结果会高亮显示匹配片段。

- **筛选范围**：点击 **全部项目** 选择一个项目。在 **搜索选项** 中选 **工作树** 只看当前工作树，选 **仓库** 可同时查找同一 Git 仓库的关联工作树。选 **全部对话** 可取消目录限制。
- **排序**：**最新** 按会话更新时间排列。**最相关** 优先显示标题命中，其次是仅正文命中的会话；每组内仍按更新时间排列。
- **翻页**：每页最多显示 50 条，底部显示当前范围和匹配总数。搜索不会自动把目录添加到侧栏。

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

如果项目包含多个文件夹，启动前会列出工具无法同时打开的目录，并将找不到或无法读取的目录标为 **不可用**。确认后才会跳过这些目录。若主目录不可用，请先编辑项目，更换主目录。

打开的对话显示在所属项目下。要集中查看置顶的对话，在 **视图选项** 中开启 **显示置顶对话**。没有置顶对话时不显示这个分区。

### 支持的历史会话

搜索和预览直接读取以下目录中的本地 JSONL 文件，不上传消息，也不保存第二份聊天记录。**恢复会话时才需要安装对应的命令行工具。**

- OMP：`~/.omp/agent/sessions/`
- Claude Code：`~/.claude/projects/`
- Codex：`~/.codex/sessions/` 下的 `rollout-*.jsonl`
- Pi：`~/.pi/agent/sessions/`

`~` 表示用户主目录。搜索和预览只包含可见消息，不包含隐藏的思考过程或工具输出。对于有分支的 OMP 和 Pi 会话，只显示当前分支的消息。

### 历史何时刷新？

打开侧栏时，插件分批读取本地文件。侧栏显示期间，每两分钟自动检查一次，优先读取新文件、最近更新的会话，以及能从窗格识别出会话文件的 OMP 对话。较早的会话会复用内存中的记录。

如果刚从备份恢复了旧会话，或在其他程序中修改了旧文件，在侧栏按 **`Ctrl+R`**。手动刷新会重新检查所有支持的会话文件，不用重启 Tern。

## 切换版本与更新

**ZIP 安装**：下载最新 ZIP 并解压，在解压目录的上一级运行 `tern plugin install "./tern-projects-main" --force`。

**GitHub 安装**：手动更新或替换旧版时运行：

```sh
tern plugin install github.com/hal666/tern-projects --force
```

`--force` 会替换已安装的插件文件，**请先备份对插件源码的本地修改**。项目库和会话记录不会被替换。通过 `tern plugin link` 加载的开发目录不会被覆盖，请在对应源码目录更新。

从 GitHub 安装的副本可在 **工作区 → 视图选项 → 设置 → 插件更新** 中点 **立即检查**。有新版时，版本行会显示版本变化。点 **查看更新** 确认安装，或点旁边的刷新图标重新检查。自动安装默认关闭。

Windows 旧版如果在设置中更新时报 `os error 32`，请在插件安装目录以外（例如用户主目录）打开终端，运行上面的命令升级到 1.0.2 或更高版本。之后可直接在设置中更新。

**从旧版升级**：首次在本地桌面加载时，插件通过 Tern 的只读数据库接口导入 `library.sqlite` 里的本地项目，保留项目置顶顺序。旧库、旧索引和原始聊天文件都不会被改写。旧版的会话备注、会话置顶和自定义命令不会导入。

纯插件版不再提供 SSH 历史镜像、永久删除会话、GitHub PR 状态和 OVNFS 管理，也不再读取 OpenCode、Cursor 和 Antigravity 的历史库。

## 常见问题

**打开后没有项目，是否索引失败？**  
首次使用时项目列表为空是正常的。先添加文件夹。已有历史会话但没有打开的窗格时，项目旁显示 `0`，点击历史按钮即可查看。

**找不到某条历史会话？**  
确认工具已将会话写入[支持的目录](#支持的历史会话)，清除项目筛选，选择 **全部对话**，再按 `Ctrl+R`。插件跳过无法读取的文件、符号链接文件和超过 24 MiB 的单个会话文件。

**能找到会话，但搜不到其中的一句话？**  
每条会话最多搜索 256 KiB 的标题和正文。超长会话保留开头和结尾，中间的内容可能搜不到。只读预览最多显示最近 400 条消息、共 128 KiB。查看完整记录请用原工具打开。

**删除项目会删除文件或聊天记录吗？**  
不会。**删除项目** 只移除项目定义和关联，批量操作也一样。重新添加目录后仍能查找匹配的会话。

**数据存在哪里？**  
项目、置顶顺序、自定义会话标题和设置保存在 Tern 的插件数据目录中。会话文件仍由对应的 AI 工具管理。

## English

**Tern Projects** is a pure Luau sidebar for [Tern](https://stencil.so/tern). Group live AI sessions by folder, focus an existing pane, or search and resume local OMP, Claude Code, Codex and Pi conversations.

1. Install the unzipped folder containing `plugin.toml` via Tern Settings → Plugins → Install. With Git, run `tern plugin install github.com/hal666/tern-projects`. No compiler or separate indexer is needed.
2. Press `Ctrl+Alt+B` on Windows/Linux or `⌥⌘B` on macOS. **Add folder** opens the Windows folder dialog on a local desktop. On other platforms, remote connections or when the dialog is unavailable, browse or paste a path in the sidebar.
3. Click **+** to start Tern’s default agent, **History** for closed chats, or the **pin** to keep a project at the top. Multiple pins are supported, newest first.
4. Click a live chat to focus it. Double-click a history entry to resume, or press `Space` in the project list for a read-only preview.

**Search:** Press `/` in the sidebar, even if you haven't added a project. Enter a literal phrase such as `Error: [42]`. **Newest** sorts by update time. **Best match** puts title matches before body-only matches. Each page shows up to 50 results. For nested projects, history belongs to the most specific folder.

**Refresh:** While the sidebar is visible, it checks for new and recently updated sessions every two minutes. Press `Ctrl+R` to recheck older files after restoring a backup or editing them elsewhere. Search and preview read local files without uploading messages. Files over 24 MiB are skipped. For long chats, search covers the beginning and end, up to 256 KiB in total.

Older versions use the same plugin ID. Back up local edits before using `--force` to update. The first desktop launch imports local project definitions from the old library without changing the original database or transcripts.

Maintained independently by [@hal666](https://github.com/hal666). Please use [Issues](https://github.com/hal666/tern-projects/issues) for bug reports and feature requests. Pull requests are disabled.

## 反馈与许可

[提交 Issue](https://github.com/hal666/tern-projects/issues/new) 时，请写明操作系统、Tern 和插件版本、复现步骤、预期与实际结果。建议注明使用的会话工具。请隐去令牌、私有路径及会话内容。

本项目采用 [MIT 许可证](LICENSE)。代码基于 [thegeneralist01/tern-projects v0.2.36](https://github.com/thegeneralist01/tern-projects/tree/v0.2.36)，保留原始版权与许可声明。

[本地开发与测试](CONTRIBUTING.md) · [行为与安全约束](docs/invariants.md) · [接入新工具](docs/adding-a-harness.md)
