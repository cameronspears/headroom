"""Run with python3 scripts/test-codex.py path/to/headroom. No real settings changed."""
import json, os, pathlib, select, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
binary = pathlib.Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    # Give the test room even when the real disk is full.
    env = dict(os.environ, HOME=tmp, CODEX_HOME=tmp, HEADROOM_STATE_DIR=tmp,
               HEADROOM_TEST_DISK_FREE_MB=str(1 << 32))
    config = pathlib.Path(tmp)/'hooks.json'
    def hook(*args, payload=None, ok=True):
        p = subprocess.run([binary,'hook',*args,'--codex'], env=env,
                           input=json.dumps(payload), text=True, capture_output=True)
        assert (p.returncode == 0) == ok, p
        return p.stdout
    original = {'hooks':{'PreToolUse':[{'matcher':'Bash','hooks':[{'type':'command','command':'echo other'}]}]}}
    config.write_text(json.dumps(original))
    hook('install')
    hook('install')
    pre = json.loads(config.read_text())['hooks']['PreToolUse']
    assert len(pre)==2 and pre[1]['hooks'][0]['command'].endswith('hook --codex')
    assert json.loads(config.with_suffix('.json.before-headroom').read_text()) == original
    for command in ['node tools/frame-bench.mjs','npx playwright test']:
        output = json.loads(hook(payload={'tool_name':'Bash','tool_input':{'command':command}}))
        info = output['hookSpecificOutput']
        assert 'permissionDecision' not in info and 'one browser' in info['additionalContext']
    assert 'one browser' not in hook(payload={'tool_input':{'command':'echo playwright'}})
    # Old profiles and cached warnings must not make checks look like a render.
    (pathlib.Path(tmp)/'heavy.tsv').write_text('3700000000\theadroom\n3500000000\tpython -c\n3300000000\trender\n')
    def note(command):
        return hook(payload={'tool_input':{'command':command}})
    for cmd in ['headroom check 3', 'headroom status', 'headroom hook --codex',
                'python3 -c "print(1)"', 'python3 - < test.py']:
        assert 'peaks at' not in note(cmd)
    for cmd in ['headroom check 3 && render', 'headroom run -- render scene']:
        result = note(cmd)
        assert 'render' in result and result.count('peaks at') == 1, result
    # Multiple agents can see the same low-space event at the same instant.
    fs = os.statvfs(tmp)
    limit = max(10240, fs.f_blocks * fs.f_frsize // 20 >> 20)
    env['HEADROOM_TEST_DISK_FREE_MB'] = str(3 * limit // 4)
    with ThreadPoolExecutor(max_workers=4) as pool:
        assert sum('Disk is nearly full' in s for s in pool.map(note, ['ls']*12)) == 1
    os.utime(pathlib.Path(tmp)/'disk-warned', (1, 1))
    assert 'Disk is nearly full' not in note('ls')
    env['HEADROOM_TEST_DISK_FREE_MB'] = str(limit + 100)
    assert 'Disk is nearly full' not in note('ls')
    env['HEADROOM_TEST_DISK_FREE_MB'] = str(3 * limit // 4)
    assert 'Disk is nearly full' not in note('ls')
    env['HEADROOM_TEST_DISK_FREE_MB'] = str(limit // 3)
    assert 'Disk is nearly full' in note('ls')
    assert 'Disk is nearly full' not in note('ls')
    env['HEADROOM_TEST_DISK_FREE_MB'] = '500'
    assert 'Disk is nearly full' in note('ls')
    assert 'Disk is nearly full' not in note('ls')
    env['HEADROOM_TEST_DISK_FREE_MB'] = str(limit + 2048)
    assert 'Disk is nearly full' not in note('ls')
    env['HEADROOM_TEST_DISK_FREE_MB'] = str(3 * limit // 4)
    assert 'Disk is nearly full' in note('ls')
    hook('uninstall')
    assert json.loads(config.read_text()) == original
    config.write_text('{"hooks":false}')
    hook('install',ok=False)
    assert config.read_text() == '{"hooks":false}'
    print('Codex hook checks passed')


# Only remove Headroom's own command, even inside a shared matcher.
with tempfile.TemporaryDirectory() as tmp:
    root = pathlib.Path(tmp)
    env = dict(os.environ, HOME=tmp, CODEX_HOME=str(root / ".codex"),
               HEADROOM_STATE_DIR=tmp, HEADROOM_TEST_DISK_FREE_MB=str(1 << 32))
    claude, agy = root / ".claude/settings.json", root / ".gemini/config/hooks.json"
    claude.parent.mkdir()
    agy.parent.mkdir(parents=True)
    real = root / "linked.json"
    real.write_text(json.dumps({"theme":"dark","hooks":{"Stop":[]}}))
    claude.symlink_to(real)
    agy.write_text('{"other":{"PreInvocation":[]}}')
    def configure(action):
        subprocess.run([binary, "hook", action], env=env, capture_output=True, check=True)
    configure("install")
    configure("install")
    app = json.loads(agy.read_text())
    assert len(app["headroom"]["PreInvocation"]) == 1
    assert app["headroom"]["PreToolUse"][0]["matcher"] == "run_command"
    settings = json.loads(claude.read_text())
    extra = {"type":"command","command":"echo other"}
    settings["hooks"]["PreToolUse"][0]["hooks"].append(extra)
    real.write_text(json.dumps(settings))
    configure("uninstall")
    assert claude.is_symlink() and not (root/".codex/hooks.json").exists()
    saved = json.loads(real.read_text())
    assert saved["theme"] == "dark" and saved["hooks"]["Stop"] == []
    assert saved["hooks"]["PreToolUse"] == [{"matcher":"Bash","hooks":[extra]}]
    assert json.loads(agy.read_text()) == {"other":{"PreInvocation":[]}}
    assert (root/"linked.json.before-headroom").exists()
    def notice(payload):
        response = subprocess.check_output([binary, "hook"], text=True, env=env, input=json.dumps(payload))
        return json.loads(response)
    tool = notice({"toolCall":{"name":"run_command","args":{"CommandLine":"npx playwright test"}}})
    assert "one browser" in tool["reason"] and not ({"decision","overwrite"} & tool.keys())
    env["HEADROOM_TEST_DISK_FREE_MB"] = "500"
    initial = notice({"hookEventName":"PreInvocation","invocationNum":0})
    assert "Disk is nearly full" in initial["injectSteps"][0]["systemMessage"]["systemMessage"]
    assert notice({"hookEventName":"PreInvocation","invocationNum":1}) == {}
    print("Claude Code and Antigravity hook checks passed")

# A launcher exits but leaves both ends of the connection with a live client.
# The fixture keeps running after EOF to reproduce a stuck stdio server.
with tempfile.TemporaryDirectory(prefix="headroom-proof.") as tmp:
    root = pathlib.Path(tmp).resolve()
    plugin = root / "plugins/cache/test/creative-production/1.0"
    (plugin / "mcp").mkdir(parents=True)
    (plugin / "mcp/server.bundle.mjs").write_text("""
        import fs from 'node:fs'
        const bytes = Buffer.alloc(24 * 1024 * 1024, 1)
        fs.writeSync(1, process.pid + '\\n')
        if (fs.readSync(0, Buffer.alloc(1)) === 1) fs.writeSync(1, 'alive\\n')
        setTimeout(() => process.exit(bytes[0]), 15000)
    """)
    env = dict(os.environ, CODEX_HOME=str(root), HEADROOM_STATE_DIR=str(root),
               XPC_SERVICE_NAME="0")
    node = shutil.which("node")
    assert node, "Install Node.js to run the Codex helper check."
    def state():
        return json.loads(subprocess.check_output([binary, "status", "--json"], env=env))
    def receive(f):
        assert select.select([f], [], [], 5)[0], "Helper stalled"
        return f.readline().strip()
    read_end, client = os.pipe()
    server, write_end = os.pipe()
    try:
        subprocess.run([sys.executable, "-c", "import subprocess,sys; subprocess.Popen(sys.argv[1:])",
                        node, "./mcp/server.bundle.mjs"], stdin=read_end, stdout=write_end,
                       env=env, cwd=plugin, check=True)
    finally:
        os.close(read_end)
        os.close(write_end)
    with os.fdopen(server, "rb") as incoming, os.fdopen(client, "wb", buffering=0) as outgoing:
        pid = int(receive(incoming))
        initial = state()
        helper, = [m["proc"] for g in initial["groups"] if g["title"] == "Creative Production"
                   for m in g["members"] if m["proc"]["pid"] == pid]
        assert helper["ppid"] == 1 and helper["cwd"] == str(plugin)
        def listed():
            return any(l["root"]["proc"]["pid"] == pid for l in state()["leftovers"])
        assert not listed(), "Open connection flagged for cleanup"
        assert subprocess.run([binary, "stop", str(pid)], env=env, capture_output=True).returncode == 1
        def report():
            return subprocess.check_output([binary, "report"], env=env, text=True).splitlines()[0]
        assert "closed 0 Codex helpers" in report()
        outgoing.write(b"?")
        assert receive(incoming) == b"alive"
        outgoing.close()
        assert not listed(), "One open connection must keep the server alive"
    assert listed(), "Both ends closed, but the abandoned helper was missed"
    result = subprocess.check_output([binary, "stop", str(pid)], env=env, text=True)
    assert not any(m["proc"]["pid"] == pid for g in state()["groups"] for m in g["members"])
    records = root / "logs/helper-exits.jsonl"
    record = json.loads(records.read_text())
    assert record["bytes"] >= 24 << 20 and set(record) == {"at", "bytes"}
    assert "closed 1 Codex helper " in report() and result.split()[1] + " MB" in report()
    print(f"Connected helper answered. Detached test helper used {record['bytes']} bytes. {result.strip()}")
    record["at"] -= 86401
    records.write_text(json.dumps(record))
    assert "closed 0 Codex helpers" in report()
