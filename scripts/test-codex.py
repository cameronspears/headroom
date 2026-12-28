"""Run with python3 scripts/test-codex.py path/to/headroom. No real settings changed."""
import json, os, pathlib, select, shutil, subprocess, sys, tempfile
binary = pathlib.Path(sys.argv[1]).resolve()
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
