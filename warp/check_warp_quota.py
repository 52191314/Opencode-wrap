import json
import os
import sqlite3
import subprocess
import sys

proxy = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:40000"
db_path = os.environ.get("OPENCODE_DB_PATH") or os.path.join(
    os.path.expanduser("~"), ".local", "share", "opencode", "opencode.db"
)
try:
    conn = sqlite3.connect(db_path)
    row = conn.execute("SELECT value FROM credential WHERE integration_id='opencode'").fetchone()
    if not row:
        sys.exit(0)
    val = json.loads(row[0])
    tok = val.get("access") or val.get("key") or ""
    org = (val.get("metadata") or {}).get("orgID", "")
    if not tok:
        sys.exit(0)
    payload = json.dumps({
        "model": "deepseek-v4.1-flash-free",
        "messages": [{"role": "user", "content": "1"}],
        "max_tokens": 1,
    })
    cmd = [
        "curl.exe", "-sS", "--max-time", "5", "-x", proxy,
        "https://opencode.ai/zen/v1/chat/completions",
        "-H", f"Authorization: Bearer {tok}",
        "-H", "Content-Type: application/json",
        "-H", "User-Agent: opencode/latest/2.6.7/opencode",
        "-H", "x-opencode-client: opencode",
    ]
    if org:
        cmd += ["-H", f"x-opencode-org-id: {org}"]
    cmd += ["-d", payload]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if "FreeUsageLimitError" in r.stdout:
        sys.exit(42)
    sys.exit(0)
except Exception:
    sys.exit(0)
