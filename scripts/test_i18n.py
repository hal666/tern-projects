#!/usr/bin/env python3
"""Validate localization catalogs and runtime locale adaptation without a model or network."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


REQUIRED_MANIFEST_KEYS = {
    "manifest.name",
    "manifest.description",
    "manifest.blocks.panel.title",
}

DYNAMIC_KEY_PREFIXES = (
    "time.months.",
    "editor.icon.",
    "panel.placement.",
)

STATIC_KEY_RE = re.compile(r'i18n\.(?:t|plural)\(\s*"([^"]+)"')
MSG_KEY_RE = re.compile(r'\bmsg\(\s*"([^"]+)"')
MENU_META_KEY_RE = re.compile(r'\{key = "([^"]+)", label =')
ICU_BLOCK_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*),\s*(?:plural|select)\s*,")
I18N_USE_RE = re.compile(r"\bi18n\.")
I18N_IMPORT_RE = re.compile(r"local\s+i18n\s*=\s*require\(")


def flatten(obj: dict, prefix: str = "") -> dict[str, str]:
    out: dict[str, str] = {}
    for key, value in obj.items():
        full = f"{prefix}.{key}" if prefix else key
        if isinstance(value, dict):
            out.update(flatten(value, full))
        elif isinstance(value, str):
            out[full] = value
        else:
            raise ValueError(f"Catalog value at {full!r} must be string or object, got {type(value).__name__}")
    return out


def placeholders(text: str) -> set[str]:
    names = set(ICU_BLOCK_RE.findall(text))
    stripped = re.sub(r"\{[A-Za-z_][A-Za-z0-9_]*,\s*(?:plural|select)\s*,", "{", text)
    for match in re.finditer(r"\{([A-Za-z_][A-Za-z0-9_]*)\}", stripped):
        names.add(match.group(1))
    return names


def check_catalogs(root: Path) -> dict[str, dict[str, str]]:
    locales_dir = root / "locales"
    files = sorted(locales_dir.glob("*.json"))
    if not files:
        raise AssertionError("No JSON catalogs found under locales/")
    catalogs: dict[str, dict[str, str]] = {}
    for path in files:
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise AssertionError(f"{path.name}: top-level JSON must be an object")
        catalogs[path.stem] = flatten(data)

    if "en" not in catalogs:
        raise AssertionError("Missing required base catalog locales/en.json")
    en = catalogs["en"]
    en_keys = set(en.keys())
    missing_manifest = REQUIRED_MANIFEST_KEYS - en_keys
    if missing_manifest:
        raise AssertionError(f"en.json missing manifest keys: {sorted(missing_manifest)}")

    for locale, entries in catalogs.items():
        keys = set(entries.keys())
        missing = sorted(en_keys - keys)
        extra = sorted(keys - en_keys)
        if missing or extra:
            raise AssertionError(f"{locale}.json key mismatch: missing={missing[:10]}, extra={extra[:10]}")
        for key, value in entries.items():
            if value == "":
                raise AssertionError(f"{locale}.json has empty translation for {key!r}")
            en_vars = placeholders(en[key])
            loc_vars = placeholders(value)
            if en_vars != loc_vars:
                raise AssertionError(
                    f"{locale}.json placeholder mismatch at {key!r}: en={sorted(en_vars)}, {locale}={sorted(loc_vars)}"
                )

    referenced: set[str] = set(REQUIRED_MANIFEST_KEYS)
    runtime_files = [
        *(root / "lib").glob("*.luau"),
        *(root / "blocks").glob("*.luau"),
        root / "window.luau",
        root / "host.luau",
    ]
    missing_imports = []
    for path in runtime_files:
        text = path.read_text(encoding="utf-8")
        if path.name != "i18n.luau" and I18N_USE_RE.search(text) and not I18N_IMPORT_RE.search(text):
            missing_imports.append(path.relative_to(root).as_posix())
        referenced.update(
            key for key in STATIC_KEY_RE.findall(text)
            if not key.endswith(".")
        )
        referenced.update(MSG_KEY_RE.findall(text))
        referenced.update(MENU_META_KEY_RE.findall(text))

    if missing_imports:
        raise AssertionError(f"Luau files use i18n without importing ./i18n: {missing_imports}")

    for key in en_keys:
        if any(key.startswith(prefix) for prefix in DYNAMIC_KEY_PREFIXES):
            referenced.add(key)

    missing_refs = sorted(referenced - en_keys)
    if missing_refs:
        raise AssertionError(f"Luau references missing catalog keys: {missing_refs}")

    unused = sorted(en_keys - referenced)
    if unused:
        raise AssertionError(f"Unused catalog keys in en.json: {unused}")

    print(
        f"Localization catalogs: {len(catalogs)} locales, {len(en_keys)} keys verified "
        f"({', '.join(sorted(catalogs.keys()))})"
    )
    return catalogs


def run_luau_checks(root: Path, runtime: str, catalogs: dict[str, dict[str, str]]) -> int:
    catalog_lua_parts = []
    for locale, entries in catalogs.items():
        items = ",\n".join(
            f"        [{json.dumps(k, ensure_ascii=False)}] = {json.dumps(v, ensure_ascii=False)}"
            for k, v in sorted(entries.items())
        )
        catalog_lua_parts.append(f"    [{json.dumps(locale)}] = {{\n{items}\n    }}")
    catalog_lua = "{\n" + ",\n".join(catalog_lua_parts) + "\n}"

    fixture = r'''
local assertions = 0
local function check(value, message)
    assert(value, message)
    assertions += 1
end

local catalogs = __CATALOGS__
local active_locale = "en"
local handlers = {}
local registered_commands = {}
local widgets = {}
local kv = {}
local function node(kind, props, children)
    return {kind = kind, props = props or {}, children = children or {}}
end

local function mock_format(template, args)
    if type(args) ~= "table" then return template end
    local out = string.gsub(template, "{(%w+),%s*plural,%s*one%s*{([^}]*)}%s*other%s*{([^}]*)}}", function(var, one, other)
        local n = args[var]
        local picked = if n == 1 then one else other
        return (string.gsub(picked, "#", tostring(n)))
    end)
    return (string.gsub(out, "{([%w_]+)}", function(name)
        local v = args[name]
        if v == nil then return "{" .. name .. "}" end
        return tostring(v)
    end))
end

local fake_i18n = {
    locale = function() return active_locale end,
    has = function(key)
        local cat = catalogs[active_locale] or catalogs.en
        return cat ~= nil and cat[key] ~= nil
    end,
    t = function(key, args)
        local cat = catalogs[active_locale] or catalogs.en
        local tpl = cat[key] or (catalogs.en and catalogs.en[key])
        if tpl == nil then return key end
        return mock_format(tpl, args)
    end,
}

tern = {
    ui = {
        node = node,
        el = node,
        col = function(children) return node("col", nil, children) end,
        span = function(text) return node("span", {text = text}) end,
        link = function(text, href) return node("span", {text = text, href = href}) end,
        md = function(text) return node("md", {text = text}) end,
    },
    json = {
        array = function(v) return v end,
        null = false,
        decode = function(v) return {} end,
        encode = function(v) return "" end,
    },
    fs = {exists = function() return true end, write = function() end, read = function() return "" end, list = function() return {} end},
    pane = {list = function() return {{pane = 1}} end},
    plugin = {data = "/tmp/i18n-test"},
    runtime = {os = "windows"},
    getenv = function() return nil end,
    now = function() return 1000 end,
    timer = function() return {cancel = function() end} end,
    kv = {get = function(k) return kv[k] end, set = function(k, v) kv[k] = v end},
    on = function(name, fn) handlers[name] = fn end,
    command = function(spec) registered_commands[spec.id] = spec end,
    chrome = {widget = function(id, spec) widgets[id] = spec end},
    route = {link = function() end},
    log = {error = function() end},
}

local modules = {
    resume = {},
    updates = {
        get = function() return {status = "idle", current_version = "0.2.25", automatic = true, auto_install = false, command = "cmd"} end,
        subscribe = function() return function() end end,
        tern_executable = function() return "tern" end,
    },
    ["follow-cwd"] = {start = function() end, track = function() end},
    ["live-agents"] = {start = function() end},
    sidebar = {start = function() end, toggle = function() end, show = function() end, hide = function() end},
    ["import-projects"] = {start = function() end},
    ["open-chats"] = {list = function() return {} end, cycle = function() end, focus = function() end},
    workspace = {
        revision = function() return 0 end,
        scan = function(cb) cb({}) end,
        request = function(_, cb) if cb then cb({}) end end,
    },
}

local function require(path)
    local name = string.match(path, "([^/]+)$")
    return assert(modules[name], "unknown fixture dependency: " .. path)
end

__MODULES__

-- 1. Fallback without tern.i18n
tern.i18n = nil
check(modules.i18n.locale() == "en", "fallback locale is en")
check(modules.i18n.t("panel.nav.projects", "Projects") == "Projects", "fallback returns English default")
check(modules.i18n.plural("panel.bar.chat_count", 1, "{count} chat", "{count} chats") == "1 chat", "fallback singular pluralizes")
check(modules.i18n.plural("panel.bar.chat_count", 3, "{count} chat", "{count} chats") == "3 chats", "fallback pluralizes")
check(modules.fmt.age(os.time() * 1000 - 5000) == "now", "fmt.age fallback now")
check(modules.fmt.ago(os.time() * 1000 - 120000) == "2 minutes ago", "fmt.ago fallback minutes")
check(modules["sidebar-view"].status_label({state = "working"}) == "Working", "sidebar-view fallback working")

-- 2. Active tern.i18n with zh-Hans
tern.i18n = fake_i18n
active_locale = "zh-Hans"
check(modules.i18n.locale() == "zh-Hans", "active locale is zh-Hans")
check(modules.fmt.age(os.time() * 1000 - 5000) == "刚刚", "fmt.age zh-Hans now")
check(modules.fmt.ago(os.time() * 1000 - 120000) == "2 分钟前", "fmt.ago zh-Hans minutes")
check(modules["sidebar-view"].status_label({state = "working"}) == "运行中", "sidebar-view zh-Hans working")

-- 3. window.luau re-registers localized command titles on locale event
active_locale = "en"
__WINDOW__
check(registered_commands.projects.title == "Projects", "window registers English command title initially")
check(widgets.projects.name == "Projects" and widgets.projects.render(nil).text == "Projects", "the Projects widget has a label even without a focused pane")
check(registered_commands.search.title == "Projects: Search", "window registers English search command title")
check(type(handlers.locale) == "function", "window subscribes to locale event")
active_locale = "zh-Hans"
handlers.locale({locale = "zh-Hans", prev = "en", dir = "ltr"})
check(registered_commands.projects.title == "工作区", "window updates command title to zh-Hans on locale change")
local widget = widgets.projects.render({program = "shell"})
check(widgets.projects.name == "工作区" and widget.text == "工作区" and widget.title == "显示或隐藏工作区侧边栏", "the widget picker, button and tooltip switch to Chinese together")
check(registered_commands.search.title == "工作区：搜索", "window updates search command title to zh-Hans")

-- 4. panel.luau rebuilds cached rows automatically when locale changes before view()
local opened_urls = {}
local cx = {pane = 1, render = function() end, frame = function() end, toast = function() end, open = function(_, url) table.insert(opened_urls, url) end, copy = function() end}
active_locale = "en"
local s = modules.panel.init(cx, {"projects", "/tmp"}, nil)
check(not s.rows["h:live"] and not s.rows["h:recent"], "the project list is not duplicated by chat feeds at startup")
check(s.rows["card:first"].ref.title == "No projects yet", "panel starts in English")
check(modules.panel.title(s) == "Projects", "panel title in English")

active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.rows["card:first"].ref.title == "暂无项目", "panel rebuilds the empty state in zh-Hans")
check(modules.panel.title(s) == "工作区", "panel title switches to zh-Hans")

active_locale = "en"
modules.panel.view(s, cx)
check(s.rows["card:first"].ref.title == "No projects yet", "panel switches the empty state back to English")
check(modules.panel.title(s) == "Projects", "panel title switches back to English")

-- 5. Native right-click menus (actions.menu) use localized labels and preserve action IDs
local function find_item(node, target_key)
    if type(node) ~= "table" then return nil end
    if node.kind == "item" and node.props and node.props.key == target_key then return node end
    if type(node.children) == "table" then
        for _, child in node.children do
            local found = find_item(child, target_key)
            if found then return found end
        end
    else
        for _, child in node do
            if type(child) == "table" then
                local found = find_item(child, target_key)
                if found then return found end
            end
        end
    end
    return nil
end

local function find_menu_entry(menu, id)
    for _, entry in menu do
        if type(entry) == "table" and entry.id == id then return entry end
    end
    return nil
end

local function has_separator(menu)
    for _, entry in menu do
        if entry == "-" then return true end
    end
    return false
end

local function check_structured_menu(menu, label)
    check(type(menu) == "table" and #menu > 0, label .. " menu is non-empty")
    for _, entry in menu do
        check(
            entry == "-" or (type(entry) == "table" and type(entry.id) == "string" and type(entry.label) == "string" and entry.label ~= ""),
            label .. " uses structured menu entries or separators"
        )
    end
end

local function check_english_menus(v, prefix, proj_key)
    local live_node = find_item(v.main, proj_key .. ":live:7")
    check(live_node ~= nil, prefix .. " live row rendered")
    local live_menu = live_node.props.actions.menu
    check_structured_menu(live_menu, prefix .. " live")
    check(find_menu_entry(live_menu, "live-focus").label == "Focus agent", prefix .. " live-focus label")
    check(find_menu_entry(live_menu, "live-copy-cwd").label == "Copy folder", prefix .. " live-copy-cwd label")

    local pin_node = find_item(v.main, "pin:s1")
    check(pin_node ~= nil, prefix .. " session row rendered")
    local pin_menu = pin_node.props.actions.menu
    check_structured_menu(pin_menu, prefix .. " session")
    check(find_menu_entry(pin_menu, "unpin").label == "Unpin", prefix .. " session unpin label")
    check(has_separator(pin_menu), prefix .. " session has separator")
    check(find_menu_entry(pin_menu, "rename").label == "Rename" and find_menu_entry(pin_menu, "copy-chat-id").label == "Copy Session ID", prefix .. " session rename and copy labels")

    local proj_node = find_item(v.main, proj_key)
    check(proj_node ~= nil, prefix .. " project row rendered")
    local proj_menu = proj_node.props.actions.menu
    check_structured_menu(proj_menu, prefix .. " project")
    check(find_menu_entry(proj_menu, "show-folder").label == "Show in folder", prefix .. " project folder label")
    check(find_menu_entry(proj_menu, "copy-relative-path").label == "Copy relative path" and find_menu_entry(proj_menu, "copy-absolute-path").label == "Copy absolute path", prefix .. " project copy labels")
    local rm = find_menu_entry(proj_menu, "remove-project…")
    check(rm ~= nil and rm.label == "Remove project" and rm.danger == true, prefix .. " project remove label and danger flag")
end

modules.panel.event(s, {ev = "action", id = "main", act = "show-pinned"}, cx)
s.live = {{pane = 7, title = "Live agent", cwd = "/tmp/app", state = "idle", focused = true}}
s.live_index = modules["sidebar-view"].index_live(s.live)
s.pinned = {{uid = "s1", agent = "codex", title = "Pinned chat", cwd = "/tmp/app", updated_ms = 1000, pinned = true}}
s.projects = {{id = "p1", name = "Demo", folders = {"/tmp/app"}, count = 1, sessions = {}}}

-- Trigger rebuild via locale transition to discover actual project row key, then expand it.
active_locale = "zh-Hans"
modules.panel.view(s, cx)
local proj_key = nil
for _, k in s.order do
    if s.rows[k] and s.rows[k].kind == "project" then proj_key = k; break end
end
check(proj_key ~= nil, "project row key discovered")
s.expanded[proj_key] = true

active_locale = "en"
local view_en = modules.panel.view(s, cx)
check_english_menus(view_en, "en", proj_key)

active_locale = "zh-Hans"
local view_zh = modules.panel.view(s, cx)
local live_zh = find_item(view_zh.main, proj_key .. ":live:7").props.actions.menu
check_structured_menu(live_zh, "zh-Hans live")
check(find_menu_entry(live_zh, "live-focus").label == "聚焦智能体", "zh-Hans live-focus label")
check(find_menu_entry(live_zh, "live-copy-cwd").label == "复制文件夹路径", "zh-Hans live-copy-cwd label")

local pin_zh = find_item(view_zh.main, "pin:s1").props.actions.menu
check_structured_menu(pin_zh, "zh-Hans session")
check(find_menu_entry(pin_zh, "unpin").label == "取消置顶", "zh-Hans session unpin label")
check(has_separator(pin_zh), "zh-Hans session has separator")
check(find_menu_entry(pin_zh, "rename").label == "重命名" and find_menu_entry(pin_zh, "copy-chat-id").label == "复制 Session ID", "zh-Hans session rename and copy labels")


local proj_zh = find_item(view_zh.main, proj_key).props.actions.menu
check_structured_menu(proj_zh, "zh-Hans project")
check(find_menu_entry(proj_zh, "show-folder").label == "在文件夹显示", "zh-Hans project folder label")
check(find_menu_entry(proj_zh, "copy-relative-path").label == "复制相对路径" and find_menu_entry(proj_zh, "copy-absolute-path").label == "复制绝对路径", "zh-Hans project copy labels")
local rm_zh = find_menu_entry(proj_zh, "remove-project…")
check(rm_zh ~= nil and rm_zh.label == "删除项目" and rm_zh.danger == true, "zh-Hans project remove label and danger flag")

-- Fallback without tern.i18n (transition from zh-Hans so view() rebuilds)
tern.i18n = nil
local view_fb = modules.panel.view(s, cx)
check_english_menus(view_fb, "fallback", proj_key)
tern.i18n = fake_i18n

-- Right-click action dispatch still maps live-focus to the clicked row's pane
modules.panel.event(s, {ev = "action", id = "main.rows." .. proj_key .. ":live:7", act = "live-focus"}, cx)
check(opened_urls[#opened_urls] == "tern-projects://focus?pane=7", "live-focus right-click action opens focused pane")

-- 6. Real lib/sidebar.luau imports ./i18n and localizes remote-host and unavailable toasts
local real_sidebar = (function()
__SIDEBAR__
end)()
local sb_toasts = {}
local sb_host = {id = 1, name = "devbox", kind = "remote", sessions = {99}}
local sb_block_types = {}
local sb_cx = {
    hosts = {current = function() return sb_host end},
    session = {
        block_types = function() return sb_block_types end,
        tabs = function() return {{id = 1, session = 1, shown = true}} end,
        panes = function() return {{pane = 10, tab = 1, block = "terminal", cwd = "/tmp"}} end,
        pane = function() return {pane = 10, tab = 1, block = "terminal", cwd = "/tmp"} end,
        tab = function() return {tab = 1, root = {pane = 10}, floats = {}, zoomed = false, focus = 10} end,
        layout = function() return {tab = 1, root = {pane = 10}, floats = {}, zoomed = false, focus = 10} end,
        read = function() return nil end,
        tab_of = function() return 1 end,
        focused = function() return 10 end,
        event = function() end,
    },
    layout = {focus = function() end, close = function() end, move = function() end, ratio = function() end, set_ratio = function() end, split = function() return nil end},
    new_block = function() return nil end,
    toast = function(_, level, title, body) table.insert(sb_toasts, {level = level, title = title, body = body}) end,
}

active_locale = "en"
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/remote") == nil, "remote sidebar returns nil when host lacks plugin")
check(#sb_toasts == 1 and sb_toasts[1].title == "Projects isn't available on devbox", "sidebar remote unavailable toast in en")

active_locale = "zh-Hans"
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/remote") == nil, "remote sidebar returns nil in zh-Hans")
check(#sb_toasts == 1 and sb_toasts[1].title == "工作区插件在 devbox 上不可用", "sidebar remote unavailable toast in zh-Hans")

sb_host = {id = 2, kind = "remote", sessions = {99}}
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/remote") == nil, "unnamed remote sidebar returns nil in zh-Hans")
check(#sb_toasts == 1 and sb_toasts[1].title == "工作区插件在 此主机 上不可用", "sidebar unnamed remote fallback host label in zh-Hans")

sb_host = {id = 0, name = "local", kind = "local", sessions = {1}}
sb_block_types = {{kind = "tern-projects.panel"}}
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/tmp") == nil, "local unavailable sidebar returns nil when panel creation fails")
check(#sb_toasts == 1 and sb_toasts[1].title == "工作区侧边栏不可用", "sidebar local unavailable toast in zh-Hans")

-- 7. Open pickers, confirms, options menu, and editor browser refresh in place on locale change
local function find_picker_item(p, id)
    for _, it in p.items or {} do if it.id == id then return it end end
    return nil
end
local function find_picker_action(p, id)
    for _, a in p.actions or {} do if a.id == id then return a end end
    return nil
end
local function find_button_by_id(btns, id)
    for _, b in btns or {} do if b.id == id then return b end end
    return nil
end

-- 7a. new-chat picker
active_locale = "en"
s.ctx_cwd = "/tmp/demo"
modules.panel.view(s, cx)
modules.panel.event(s, {ev = "action", id = "main", act = "new-chat-launcher", value = '{"cwd":"/tmp/demo","choose":false}'}, cx)
local nc_ref = s.picker
check(nc_ref ~= nil and nc_ref.kind == "new-chat", "new-chat picker opened")
nc_ref.selected = "local"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.picker == nc_ref, "new-chat picker object identity preserved")
check(nc_ref.selected == "local", "new-chat picker selection preserved on en -> zh-Hans")
check(nc_ref.title == "新建对话", "new-chat picker title switched to zh-Hans")
check(nc_ref.subtitle == "选择对话运行位置", "new-chat picker subtitle switched to zh-Hans")
check(find_picker_item(nc_ref, "suggested").label == "当前目录" and find_picker_item(nc_ref, "suggested").group == "本地", "new-chat suggested item localized")
check(find_picker_item(nc_ref, "local").label == "选择其他文件夹…", "new-chat local item localized")
check(not find_picker_item(nc_ref, "add-host"), "new chat offers local folders only")
check(find_picker_action(nc_ref, "close").label == "取消" and find_picker_action(nc_ref, "choose").label == "开始对话", "new-chat actions localized to zh-Hans")

nc_ref.query.text = "demo"
nc_ref.query.cursor = 2
nc_ref.selected = "suggested"
active_locale = "en"
modules.panel.view(s, cx)
check(nc_ref.query.text == "demo" and nc_ref.query.cursor == 2, "new-chat query text and cursor preserved")
check(nc_ref.selected == "suggested", "new-chat selection preserved on zh-Hans -> en")
check(nc_ref.title == "New chat", "new-chat picker title switched back to en")
check(find_picker_action(nc_ref, "close").label == "Cancel" and find_picker_action(nc_ref, "choose").label == "Start chat", "new-chat actions switched back to en")

-- 7b. custom-command picker preserves typed command
s.picker = nil
modules.panel.event(s, {ev = "action", id = "main", act = "default-picker"}, cx)
s.picker.selected = "add-custom"
modules.panel.event(s, {ev = "action", id = "layer.picker:default-harness", act = "choose"}, cx)
local cc_ref = s.picker
check(cc_ref ~= nil and cc_ref.kind == "custom-command", "custom-command picker opened")
cc_ref.query.text = "omp-astra --fast"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(cc_ref.query.text == "omp-astra --fast", "custom-command query preserved")
check(cc_ref.title == "添加自定义命令", "custom-command title localized")
check(find_picker_action(cc_ref, "save").label == "保存命令", "custom-command save button localized")

-- 7c. resume-placement picker preserves selected placement
active_locale = "en"
modules.panel.view(s, cx)
s.picker = nil
modules.panel.event(s, {ev = "action", id = "main", act = "resume-placement"}, cx)
local pl_ref = s.picker
check(pl_ref ~= nil and pl_ref.kind == "resume-placement", "resume-placement picker opened")
pl_ref.selected = "right"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(pl_ref.selected == "right", "resume-placement selection preserved")
check(pl_ref.title == "恢复对话位置", "resume-placement title localized")
check(find_picker_item(pl_ref, "right").label == "向右分屏", "resume-placement item localized")

-- 7d. Remove project confirmation
active_locale = "en"
modules.panel.view(s, cx)
s.picker = nil
active_locale = "en"
modules.panel.view(s, cx)
s.confirm = nil
modules.panel.event(s, {ev = "action", id = "main.rows." .. proj_key, act = "remove-project…"}, cx)
local rm_ref = s.confirm
check(rm_ref ~= nil and rm_ref.kind == "remove", "remove confirm opened")
rm_ref.focus = 2
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.confirm == rm_ref and rm_ref.focus == 2, "remove confirm identity and focus preserved")
check(rm_ref.title == "删除项目“Demo”？", "remove confirm title localized")
check(find_button_by_id(rm_ref.buttons, "cancel").label == "取消" and find_button_by_id(rm_ref.buttons, "remove-confirm").label == "删除项目", "remove confirm buttons localized")

-- The launch confirmation must preserve literal folder names across locale changes.
do
    s.confirm = nil
    local request = modules.workspace.request
    modules.workspace.request = function(_, cb)
        cb({cwd = "/tmp/app", command = "", omitted = {"/tmp/extra"}, missing = {"/tmp/test (old)"}})
    end
    modules.panel.event(s, {ev = "action", id = "main", act = "quick-chat", value = proj_key}, cx)
    modules.workspace.request = request
    local launch = s.confirm
    check(launch and launch.title:find("Demo", 1, true) and launch.title:find("Tern", 1, true), "extra folders require confirmation")
    local function includes(tree, text)
        if type(tree) ~= "table" then return false end
        if tree.props and tree.props.text == text then return true end
        for _, child in tree.children or tree do if includes(child, text) then return true end end
        return false
    end
    check(includes(launch.body, "/tmp/extra") and includes(launch.body, "/tmp/test (old)") and includes(launch.body, "未包含"),
        "both omitted and missing folder paths are shown intact")
    active_locale = "en"
    modules.panel.view(s, cx)
    check(s.confirm == launch and includes(launch.body, "Not included") and includes(launch.body, "Unavailable"),
        "the same launch warnings adapt to a locale switch")
    modules.panel.event(s, {ev = "action", id = "main", act = "confirm", value = "cancel"}, cx)
end

-- A language switch must not overwrite a half-written local title.
active_locale = "en"
s.confirm = nil
modules.panel.view(s, cx)
modules.panel.event(s, {ev = "action", id = "main.rows.pin:s1", act = "rename"}, cx)
local rename = s.confirm
check(rename and rename.field.text == "Pinned chat", "rename opens on the clicked chat")
modules.panel.key(s, {name = "x", text = "草稿"}, cx)
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.confirm == rename and rename.field.text == "草稿", "rename preserves the draft across languages")
check(rename.title == "重命名" and find_button_by_id(rename.buttons, "rename-confirm").label == "保存", "localized rename confirmation")

-- 7e. Options menu title refreshes on locale switch
active_locale = "en"
s.confirm = nil
modules.panel.view(s, cx)
modules.panel.event(s, {ev = "action", id = "main", act = "panel-options"}, cx)
check(s.menu ~= nil and s.menu.title == "View options", "options menu starts in English")
active_locale = "zh-Hans"
local menu_view_zh = modules.panel.view(s, cx)
check(s.menu.title == "视图选项" and menu_view_zh.layer.children[1].props.head == "视图选项", "options menu title and overlay head localized")

-- On a Windows drive the root separator is not optional. Display paths may
-- differ in case and slash direction from the canonical path in the draft.
local editor = modules["project-editor"]
local parent, part = editor.split([[D:\work\客户端]])
check(parent == "D:/work" and part == "客户端", "Windows paths split at a backslash")
parent, part = editor.split([[D:\work]])
check(parent == "D:/" and part == "work", "a folder under a drive keeps its absolute parent")
parent, part = editor.split("D:/")
check(parent == "D:/" and part == "", "the drive root stays absolute")
parent, part = editor.split([[\\host\share\src]])
check(parent == "//host/share" and part == "src", "UNC paths retain the share")
check(editor.is_listing({listing = [[D:\work\client]]}, "d:/WORK/client"), "typing on Windows filters the listed parent")
check(not editor.is_listing({listing = [[D:\work\client]]}, "D:/work/other"), "a different parent requires a fresh listing")
check(modules.fmt.error("error: unavailable\r\nstack traceback:\r\n\tat lib/folders.luau") == "Unavailable", "picker errors omit host stack frames")
tern.runtime.os = "linux"
parent, part = editor.split([[/work/a\b]])
check(parent == "/work" and part == [[a\b]], "a backslash in a Unix filename is not a separator")
tern.runtime.os = "windows"

-- 7f. Editor folder browser refreshes while keeping typed query
active_locale = "en"
s.menu = nil
modules.panel.view(s, cx)
s.editor = modules["project-editor"].new({name = "", folders = {}})
s.editor.launch_only = true
modules["project-editor"].open_browser(s.editor, nil)
s.editor.browser.picker.query.text = "/tmp/foo"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.editor.browser.picker.query.text == "/tmp/foo", "editor browser query preserved")
check(s.editor.browser.picker.title == "新建对话", "editor browser title localized")
check(s.editor.browser.picker.placeholder == "输入路径，如 ~/work/app", "editor browser placeholder localized")


-- 8. Real lib/updates.luau stores structured message keys across locale switches & reload (simulated HTTP 503)
local updates_kv = {}
local saved_kv_api = tern.kv
local saved_fs = tern.fs
local saved_fetch = tern.fetch
local saved_plugin = tern.plugin
tern.kv = {get = function(k) return updates_kv[k] end, set = function(k, v) updates_kv[k] = v end}
tern.plugin = {data = "/tmp/i18n-test", dir = "/tmp/i18n-plugin"}
tern.fs = {
    exists = function() return true end,
    write = function() end,
    list = function() return {} end,
    read = function(path)
        if path == "/tmp/i18n-plugin/plugin.toml" then
            return 'schema = 1\nid = "tern-projects"\nversion = "0.2.26"\n'
        end
        return ""
    end,
}
local checked_url
tern.fetch = function(url, _, cb) checked_url = url; cb({status = 503, body = ""}) end

local function load_updates()
__UPDATES__
end

active_locale = "zh-Hans"
updates_kv["plugin-updates:v1"] = {schema = 1, automatic = true, auto_install = true}
local u1 = load_updates()
u1.start()
u1.check()
local s1_zh = u1.get()
check(not s1_zh.auto_install and updates_kv["plugin-updates:v1"].auto_install, "upstream consent does not grant or lose permission when switching forks")
check(checked_url == "https://raw.githubusercontent.com/hal666/tern-projects/main/plugin.toml" and s1_zh.command == "tern plugin install github.com/hal666/tern-projects --force", "the update check and manual install target the same fork")
check(s1_zh.status == "error", "updates check 503 sets error status")
check(s1_zh.message == "更新检查返回 HTTP 503。", "failure omits the separate terminal command in zh-Hans")

active_locale = "en"
local s1_en = u1.get()
check(s1_en.message == "Update check returned HTTP 503.", "failure switches language without repeating terminal help")

local u2 = load_updates()
u2.start()
local s2_en = u2.get()
check(s2_en.status == "error", "reloaded updates restores error status")
check(s2_en.message == "Update check returned HTTP 503.", "reloaded updates renders persisted 503 in en")

active_locale = "zh-Hans"
local s2_zh = u2.get()
check(s2_zh.message == "更新检查返回 HTTP 503。", "reloaded updates switches back to zh-Hans")

local prefs = updates_kv["plugin-updates:hal666:v1"]
prefs.failure = {key = "updates.manual_hint", args = {message = prefs.failure, command = s2_zh.command}}
local old_failure = load_updates()
old_failure.start()
check(old_failure.get().message == s2_zh.message, "errors saved by earlier versions omit the redundant command")

-- Legacy string failure remains readable
updates_kv["plugin-updates:hal666:v1"].failure = "Legacy error text"
local u3 = load_updates()
u3.start()
check(u3.get().status == "error" and u3.get().message == "Legacy error text", "legacy string failure remains compatible")

-- Windows cannot move the existing package aside while it is the installer's cwd.
local saved_process = tern.process
local remote = 'schema = 1\nid = "tern-projects"\nversion = "1.0.2"\n'
local installs = 0
tern.fetch = function(_, _, cb) cb({status = 200, body = remote}) end
tern.process = {run = function(_, options, cb)
    installs += 1
    local cwd = options.cwd or tern.plugin.dir
    if cwd == tern.plugin.dir then
        cb({status = 1, stderr = "Sharing violation (os error 32)"})
        return
    end
    tern.fs.read = function() return remote end
    cb({status = 0})
end}
u3.check()
check(u3.get().status == "available" and installs == 0, "checking after failure still requires approval")
u3.install("1.0.2")
local installed = u3.get()
check(installed.status == "updated" and installed.current_version == "1.0.2", "Windows can replace the installed package after approval")
tern.process = saved_process

tern.kv = saved_kv_api
tern.fs = saved_fs
tern.fetch = saved_fetch
tern.plugin = saved_plugin

-- panel.view() refreshes s.update_snapshot on locale switch
local saved_get = modules.updates.get
modules.updates.get = function()
    return {status = "error", current_version = "0.2.26", automatic = true, auto_install = false, install_blocked = false, command = "cmd", message = fake_i18n.t("updates.check_http", {status = "503"})}
end
active_locale = "zh-Hans"
modules.panel.view(s, cx)
active_locale = "en"
modules.panel.view(s, cx)
check(s.update_snapshot.message == "Update check returned HTTP 503.", "panel.view refreshes update_snapshot in en")
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.update_snapshot.message == "更新检查返回 HTTP 503。", "panel.view refreshes update_snapshot in zh-Hans")
modules.updates.get = saved_get

-- Review is only a keyboard stop when there is a version to approve.
local function update_controls(snapshot)
    local settings = modules.panel.init(cx, {"settings"}, nil)
    settings.update_snapshot = snapshot
    local controls = {}
    local function collect(n)
        local act = n.props.actions and n.props.actions.click
        if act then controls[act] = true end
        for _, child in n.children do collect(child) end
    end
    collect(modules.panel.view(settings, cx).main)
    return controls, settings
end
local normal, settings = update_controls(installed)
check(normal["update-check"] and normal["update-copy"] and not normal["update-install"], "no install action after a completed update")
settings.settings_focus = "resume-placement"
modules.panel.key(settings, {name = "down"}, cx)
check(settings.settings_focus == "update-check", "no hidden install stop after a completed update")
local available = {status = "available", current_version = "1.0.1", latest_version = "1.0.2", automatic = true, auto_install = false}
local ready, review = update_controls(available)
check(ready["update-install"] and ready["update-check"], "manual recheck remains available alongside review")
review.settings_focus = "resume-placement"
modules.panel.key(review, {name = "down"}, cx)
modules.updates.get = function() return available end
modules.panel.key(review, {name = "enter"}, cx)
modules.updates.get = saved_get
check(review.confirm and review.confirm.version == "1.0.2" and review.confirm.focus == 1, "review opens a version-bound prompt with cancellation selected")

print("i18n runtime: " .. tostring(assertions) .. " assertions passed (no model or network)")
'''
    names = ("i18n", "textfield", "fmt", "input", "ui", "batch", "picker", "project-editor", "chat-launch", "sidebar-view", "panel")
    module_chunks = []
    for name in names:
        path = root / ("blocks/panel.luau" if name == "panel" else f"lib/{name}.luau")
        source = path.read_text(encoding="utf-8")
        module_chunks.append(f'modules["{name}"] = (function()\n{source}\nend)()')
    window_source = (root / "window.luau").read_text(encoding="utf-8")
    sidebar_source = (root / "lib/sidebar.luau").read_text(encoding="utf-8")
    updates_source = (root / "lib/updates.luau").read_text(encoding="utf-8")
    fixture = fixture.replace("__CATALOGS__", catalog_lua)
    fixture = fixture.replace("__MODULES__", "\n".join(module_chunks))
    fixture = fixture.replace("__WINDOW__", f"(function()\n{window_source}\nend)()")
    fixture = fixture.replace("__SIDEBAR__", sidebar_source)
    fixture = fixture.replace("__UPDATES__", updates_source)

    with tempfile.TemporaryDirectory(prefix="tern-i18n-") as directory:
        file = Path(directory) / "i18n_test.luau"
        file.write_text(fixture, encoding="utf-8")
        return subprocess.run([runtime, str(file)], check=False).returncode


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    args = parser.parse_args()
    runtime = shutil.which(args.runtime)
    if runtime is None:
        parser.error(f"Luau runtime not found: {args.runtime}")
    root = Path(__file__).resolve().parent.parent
    catalogs = check_catalogs(root)
    return run_luau_checks(root, runtime, catalogs)


if __name__ == "__main__":
    sys.exit(main())
