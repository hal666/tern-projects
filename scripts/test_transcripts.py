#!/usr/bin/env python3
"""Run the local JSONL readers in Luau without opening real chat stores."""

import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


FIXTURES = {
    "tree": r'''
{"type":"title","v":1,"title":"Train timetable"}
{"type":"session","version":3,"id":"session-omp1","title":"Original","cwd":"D:\\work\\rail","timestamp":1717236000000}
{"type":"title_change","title":"Generated title"}
{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":[{"type":"text","text":"<system-reminder>hidden"},{"type":"text","text":"continued</system-reminder>When to travel?"}]}}
{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hidden"},{"type":"text","text":"Take the train."},{"type":"toolCall","name":"read"}]}}
{"type":"message","id":"c","parentId":"a","message":{"role":"assistant","content":"Take the bus."}}
{"type":"message","id":"d","parentId":"c","message":{"role":"user","content":"Bus stop?"}}
{"type":"branch_summary","id":"s","parentId":"b","fromId":"d","summary":"hidden: abandoned plans"}
{"type":"model_change","id":"m","parentId":"s","model":"gpt-4o","timestamp":1717236009000}
{"type":"model_usage","id":"late","parentId":"d","activeLeafId":"m"}
''',
    "dangling": r'''
{"type":"model_usage","id":"usage","parentId":"d","activeLeafId":"missing"}
''',
    "reset": r'''
{"type":"model_usage","id":"usage","parentId":"d","details":{"activeLeafId":null},"activeLeafId": null}
''',
    "tool": r'''
{"type":"message","id":"tool","parentId":"b","message":{"role":"toolResult","details":{"activeLeafId":null},"content":[{"type":"text","text":"hidden"}]}}
''',
    "after": r'''
{"type":"message","id":"after","parentId":"tool","message":{"role":"assistant","content":"Verified."}}
''',
    "linear": r'''
{"type":"session","id":"linear","cwd":"/home/me"}
{"type":"session_summary","title":"Summary label","summary":"Not a turn."}
{"type":"message","id":"a","role":"user","content":"Hi<system-reminder>hidden</system-reminder> there"}
{"type":"message","id":"b","message":{"role":"assistant","content":"Hello"}}
''',
    "pi": r'''
{"type":"session","version":3,"id":"pi-session1","cwd":"/repo","timestamp":"2024-06-01T15:30:00.123456+05:30"}
{"type":"model_change","id":"m1","parentId":null,"modelId":"pi-model"}
{"type":"message","id":"q","parentId":"m1","message":{"role":"user","content":"Explain pi"}}
{"type":"message","id":"bad","parentId":"q","message":{"role":"assistant","content":"abandoned"}}
{"type":"message","id":"r","parentId":"q","message":{"role":"assistant","timestamp":1717236000999,"content":[{"type":"thinking","text":"hidden"},{"type":"text","text":"A circle's ratio."}]}}
{"type":"session_info","id":"name","parentId":"r","name":"Pi planning session"}
''',
    "claude": r'''
{"type":"user","isSidechain":true,"cwd":"/elsewhere","message":{"content":"hidden"}}
{"type":"user","isMeta":true,"message":{"content":"hidden"}}
{"type":"user","isCompactSummary":true,"message":{"content":"hidden"}}
{"type":"user","origin":{"kind":"task-notification"},"message":{"content":"hidden"}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"hidden"},{"type":"text","text":"First question"}]},"cwd":"/repo","gitBranch":"feature","timestamp":"2024-06-01T10:00:00Z"}
{"type":"attachment","attachment":{"type":"queued_command","prompt":"hidden","commandMode":"task-notification"}}
{"type":"attachment","origin":{"kind":"human"},"attachment":{"type":"queued_command","prompt":"Another one","commandMode":"prompt"}}
{"type":"assistant","gitBranch":"HEAD","message":{"model":"opus","content":[{"type":"thinking","text":"hidden"},{"type":"tool_use","name":"hidden"},{"type":"text","text":"Real reply."}]},"timestamp":"2024-06-01T06:00:01.2-04:00"}
{"type":"assistant","message":{"model":"<synthetic>","content":"hidden"}}
{"type":"custom-title","message":{"customTitle":"  Custom\n  title "}}
{"type":"ai-title","aiTitle":"Automatic"}
''',
    "codex": r'''
{"type":"session_meta","payload":{"id":"thread-1","cwd":"C:\\repo","source":"cli","git":{"branch":"main"},"timestamp":"2024-06-01T10:00:00Z","base_instructions":{"text":"hidden"}}}
{"type":"turn_context","payload":{"model":"gpt-5"}}
{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"hidden"}]}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for C:\\repo\n<INSTRUCTIONS>hidden</INSTRUCTIONS>"},{"type":"input_text","text":"<environment_context>hidden</environment_context>Fix the parser"}]}}
{"type":"event_msg","payload":{"type":"user_message","message":"Fix the parser"}}
{"type":"response_item","payload":{"type":"reasoning","summary":[{"text":"hidden"}]}}
{"type":"response_item","payload":{"type":"function_call_output","output":"hidden"}}
{"type":"event_msg","payload":{"type":"agent_message","message":"Ready."}}
{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Ready."}]}}
{"type":"event_msg","payload":{"type":"user_message","message":"More?"}}
{"type":"response_item","timestamp":"2024-06-01T10:02:10.001Z","payload":{"type":"message","role":"assistant","output":[{"type":"output_text","text":"Done!"}]}}
''',
    "events": r'''
{"type":"turn_context","payload":{"cwd":"/repo","model":"gpt-5"}}
{"type":"event_msg","payload":{"type":"user_message","message":"Try again"}}
{"type":"event_msg","payload":{"type":"user_message","message":"Try again"}}
{"type":"event_msg","payload":{"type":"agent_message","message":"<think>hidden</think>OK"}}
''',
    "worker": r'''
{"type":"session_meta","payload":{"source":{"subagent":{"thread_spawn":{"parent_thread_id":"main"}}}}}
''',
    "noise": r'''
{"type":"session","id":"nested-sub","cwd":"/repo"}
{"type":"message","role":"user","content":"<command-name>nested tool call</command-name>"}
{"type":"message","role":"user","content":[{"type":"text","text":"<system-reminder>unfinished"}]}
{"type":"message","role":"assistant","content":"No user"}
''',
    "broken": r'''
{"type":"user","isMeta":true,"message":{"content":"hidden"}}
{"type":"user","cwd":{},"origin":false,"timestamp":"2024-02-30T10:00:00Z","message":{"content":[null,42,{},true,{"type":"text","text":false}]}}
{"type":"attachment","attachment":17,"timestamp":false}
{"type":"custom-title","message":{"customTitle":[]}}
{"type":"user","message":17,"timestamp":"2024-06-01T10:00:00+27:00"}
{"type":"assistant","message":{"content":{},"model":42}}
''',
    "question": '{"type":"user","message":{"content":"Question"}}',
    "reply": '{"type":"assistant","message":{"content":"Reply"}}',
    "large": json.dumps({"type": "assistant", "message": {"content": "界" * 100000 + "末尾"}}, ensure_ascii=False),
}


def lua(value):
    """Mirror tern.json.decode: object nulls disappear, array nulls survive."""
    if isinstance(value, dict):
        return "{" + ",".join(f"[{lua(k)}]={lua(v)}" for k, v in value.items() if v is not None) + "}"
    if isinstance(value, list):
        return "{" + ",".join(lua(item) for item in value) + "}"
    if value is None:
        return "NULL"
    return json.dumps(value, ensure_ascii=False)


CHECKS = r'''
local checks = 0
local function check(ok, reason)
    assert(ok, reason)
    checks += 1
end
local function read(agent, text, preview, checkpoint)
    return parse(agent, [[D:\sessions\abc-123.jsonl]], text, preview ~= false, checkpoint)
end
local function markdown(record)
    local parts = {}
    for _, turn in record.turns do table.insert(parts, turn.markdown) end
    return table.concat(parts, "|")
end
local omp = read("omp", cases.tree)
check(omp.id == "session-omp1" and omp.title == "Train timetable" and omp.cwd == [[D:\work\rail]], "OMP header and title precedence")
check(omp.model == "gpt-4o" and omp.created_ms == 1717236000000 and omp.updated_ms == 1717236009000, "active leaf model and time")
check(omp.messages == 2 and markdown(omp) == "When to travel?|Take the train.", "summary selected the train branch")
check(omp.body == "Train timetable\nWhen to travel?\nTake the train.", "abandoned and hidden text must not match search")
check(read("omp", cases.tree .. cases.dangling).body == omp.body, "missing leaf uses latest self-selected entry")
check(read("omp", cases.tree .. cases.reset) == nil, "explicitly cleared leaf is not a searchable chat")
check(read("omp", cases.tree .. cases.tool).body == omp.body, "nested null does not reset the session")
local huge = '{"type":"message","id":"tool","parentId":"b","message":{"role":"toolResult","content":"' .. string.rep("x", 2*1024*1024) .. '"}}\n'
local after = read("omp", cases.tree .. huge .. cases.after)
check(not decodedOversize and after.messages == 3 and after.last_assistant == "Verified.", "huge tool row bridges the tree without decoding its payload")
local linear = read("omp", cases.linear, false)
check(linear.title == "Summary label" and linear.body == "Summary label\nHi there\nHello", "linear OMP and summary metadata")
check(linear.turns == nil and linear.omitted == nil, "search does not retain preview data")
check(read("omp", cases.noise) == nil and read("other", cases.tree) == nil, "not an indexable session")
local pi = read("pi", cases.pi)
check(pi.model == "pi-model" and pi.title == "Pi planning session" and pi.id == "pi-session1", "Pi session_info and modelId")
check(pi.created_ms == 1717236000123 and pi.updated_ms == 1717236000999, "offset and fractional ISO versus numeric message timestamps")
check(markdown(pi) == "Explain pi|A circle's ratio.", "Pi branch, nested user string and assistant text blocks")
local claude = read("claude", cases.claude)
check(claude.id == "abc-123" and claude.cwd == "/repo" and claude.branch == "feature", "Claude path identity and main-chain location")
check(claude.title == "Custom title" and claude.model == "opus" and claude.updated_ms == 1717236001200, "Claude title, real model and negative timezone offset")
check(claude.messages == 3 and markdown(claude) == "First question\n\nAnother one|Real reply.", "queued prompt and text beside tool result survive")
check(not claude.body:find("hidden"), "no machine, synthetic, tool or sidechain content")
local codex = read("codex", cases.codex)
check(codex.title == "Fix the parser" and codex.id == "thread-1" and codex.cwd == [[C:\repo]], "Codex cleaned first prompt")
check(codex.model == "gpt-5" and codex.branch == "main" and codex.created_ms == 1717236000000 and codex.updated_ms == 1717236130001, "Codex rollout metadata")
check(codex.messages == 4 and markdown(codex) == "Fix the parser|Ready.|More?|Done!", "Codex mirrors deduplicated; output, content and event-only records supported")
check(not codex.body:find("hidden") and read("codex", cases.worker .. cases.codex) == nil, "Codex machine data and subagents excluded")
local uuid = "01940626-59f9-74cd-92b1-fd2134929c14"
local events = parse("codex", "rollout-2025-01-01T22-51-08-" .. uuid .. ".jsonl", cases.events, true)
check(events.id == uuid and events.cwd == "/repo" and events.messages == 3 and events.last_assistant == "OK", "event-only rollout recovers file id and keeps repeated human sends")
local damaged = "\239\187\191" .. cases.broken .. "not-json\n" .. cases.question:gsub("\n", "\r\n") .. '{"type":"assistant"'
local partial = read("claude", damaged)
check(partial.messages == 1 and partial.title == "Question" and partial.updated_ms == 0, "malformed records, fields and truncated trailing writes")
local long = read("claude", cases.question .. cases.large)
check(#long.body <= 256 * 1024 and utf8.len(long.body) and long.body:find("Question") and long.body:find("末尾"), "bounded first and last search content")
check(#markdown(long) <= 128 * 1024 and utf8.len(markdown(long)) and markdown(long):find("末尾"), "preview clipping stays UTF-8 safe and keeps newest text")
check(utf8.len(long.last_assistant) == 300 and long.last_assistant:sub(-3) == "…", "assistant snippet counts characters")
local slices, many = 0, nil
local task = coroutine.create(function()
    many = read("claude", string.rep(cases.question .. cases.reply, 250), true, coroutine.yield)
end)
while coroutine.status(task) ~= "dead" do
    local ok, err = coroutine.resume(task)
    assert(ok, err)
    slices += 1
end
check(slices > 2 and many.messages == 500 and many.omitted == 100 and #many.turns == 400, "cooperative scan with bounded newest turns")
check(many.turns[1].role == "user" and many.turns[400].markdown == "Reply", "ring returns chronological order")
print("Transcripts: " .. tostring(checks) .. " assertions passed")
'''


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    runtime = shutil.which(parser.parse_args().runtime)
    if runtime is None:
        parser.error("Luau runtime not found")
    root = Path(__file__).resolve().parent.parent
    source = (root / "lib/transcripts.luau").read_text(encoding="utf-8")
    cases = {key: raw.strip() + "\n" for key, raw in FIXTURES.items()}
    decoded = {line: json.loads(line) for raw in cases.values() for line in raw.splitlines()}
    harness = f'''local NULL = newproxy()
local cases = {lua(cases)}
local rows = {lua(decoded)}
local decodedOversize = false
local tern = {{json = {{decode = function(line)
    if #line > 1024 * 1024 then decodedOversize = true end
    return assert(rows[(line:gsub("\\r$", ""))], "invalid JSON")
end}}}}
local parse = (function()
{source}
end)().parse
{CHECKS}'''
    with tempfile.TemporaryDirectory(prefix="transcripts-") as directory:
        script = Path(directory) / "transcripts.luau"
        script.write_text(harness, encoding="utf-8")
        return subprocess.run([runtime, str(script)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
