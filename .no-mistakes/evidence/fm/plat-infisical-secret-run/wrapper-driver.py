"""Drive the loopback-patched copy of bin/fm-secret-run against a local dummy Infisical API."""
import hashlib, http.server, json, os, subprocess, sys, tempfile, threading
from pathlib import Path

WT = Path(sys.argv[1])
ORIGIN = "https://bbchat-ci.tail7f759.ts.net"
CID, CSEC, TOKEN = "dummy-cid-7f3a", "dummy-csec-9b1c", "dummy-token-44e2"
VALUE = "dummy-smoke-value-XYZ"

class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body):
        self.send_response(code); self.end_headers(); self.wfile.write(json.dumps(body).encode())
    def do_POST(self):
        self.server.log.append(("POST", self.path))
        n = int(self.headers.get("Content-Length", 0)); body = json.loads(self.rfile.read(n))
        if self.server.mode == "login-fail":
            return self.send(401, {"message": "leak:" + CSEC + VALUE})
        ok = body == {"clientId": CID, "clientSecret": CSEC}
        self.send(200 if ok else 401, {"accessToken": TOKEN} if ok else {})
    def do_GET(self):
        self.server.log.append(("GET", self.path))
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            return self.send(403, {})
        if self.server.mode == "fetch-500":
            return self.send(500, {"message": VALUE})
        secrets = [{"secretKey": "SMOKE_DUMMY", "secretValue": VALUE}]
        if self.server.mode == "debug-key":
            secrets.append({"secretKey": "DEBUG", "secretValue": "1"})
        self.send(200, {"secrets": secrets})

def serve():
    s = http.server.HTTPServer(("127.0.0.1", 0), API); s.log = []; s.mode = "ok"
    threading.Thread(target=s.serve_forever, daemon=True).start(); return s

api, decoy = serve(), serve()
tmp = Path(tempfile.mkdtemp(prefix="fmsr-home."))
home = tmp / "home"
auth = home / ".config/factory/infisical/sm-platform"; auth.mkdir(parents=True)
(auth / "client-id").write_text(CID + "\n"); (auth / "client-secret").write_text(CSEC + "\n")
for f in auth.iterdir(): f.chmod(0o600)
src = (WT / "bin/fm-secret-run").read_text()
assert src.count(ORIGIN) == 1
wrapper = tmp / "fm-secret-run"
wrapper.write_text(src.replace(ORIGIN, f"http://127.0.0.1:{api.server_port}")); wrapper.chmod(0o700)
probe = tmp / "probe.py"; marker = tmp / "child-ran"
probe.write_text(f"""import os, sys, pathlib
pathlib.Path({str(marker)!r}).write_text('ran')
env = dict(os.environ)
blob = '\\n'.join([*env.values(), *sys.argv, open('/proc/self/cmdline','rb').read().decode(errors='replace')])
print('child: SMOKE_DUMMY present =', env.get('SMOKE_DUMMY') == {VALUE!r})
print('child: FM_SECRET_RUN_ACTIVE =', env.get('FM_SECRET_RUN_ACTIVE'))
print('child: client-id/client-secret/token visible in env or argv =', any(x in blob for x in {[CID, CSEC, TOKEN]!r}))
print('child: env keys =', sorted(env))
""")

def tree(p):
    return sorted((str(f.relative_to(p)), hashlib.sha256(f.read_bytes()).hexdigest()[:12], f.stat().st_mtime_ns)
                  for f in p.rglob('*') if f.is_file())

BASE = {"HOME": str(home), "PATH": "/usr/bin:/bin"}
def run(title, cmd=None, opts=(), extra=None, mode="ok"):
    api.mode = mode; api.log.clear(); decoy.log.clear()
    if marker.exists(): marker.unlink()
    cmd = cmd or [sys.executable, "-I", str(probe)]
    env = dict(BASE, **(extra or {}))
    before = tree(home)
    r = subprocess.run([str(wrapper), "sm-platform", "smoke", "dev", "/", *opts, "--", *cmd],
                       env=env, capture_output=True, text=True, timeout=20)
    print(f"\n=== {title}")
    print(f"$ fm-secret-run sm-platform smoke dev / {' '.join(opts)} -- {' '.join(cmd[-3:]) if cmd else ''}")
    if extra: print("  extra env:", {k: v for k, v in extra.items()})
    print("exit =", r.returncode)
    print("stdout:", r.stdout.rstrip() or "(empty)")
    print("stderr lines =", len(r.stderr.splitlines()), "| stderr:", r.stderr.rstrip() or "(empty)")
    print("dummy secrets in stderr/stdout-outside-child:", any(x in r.stderr for x in (CID, CSEC, TOKEN, VALUE)))
    print("API requests:", [p.split('?')[0] for _, p in api.log], "| decoy endpoint hits:", len(decoy.log))
    print("child started:", marker.exists(), "| HOME tree unchanged (no cache/temp written):", tree(home) == before)
    return r

run("S2 happy path")
run("S3 login failure, no fallback (401 body carries dummy secret)", mode="login-fail")
run("S3b fetch failure 500, no fallback (body carries dummy value)", mode="fetch-500")
fb = tmp / "fallback.env"; fb.write_text(f"# dummy\nexport SMOKE_DUMMY='{VALUE}'\n")
h0 = (hashlib.sha256(fb.read_bytes()).hexdigest(), fb.stat().st_mtime_ns, fb.stat().st_mode)
run("S4 login failure with explicit --fallback-file", opts=("--fallback-file", str(fb)), mode="login-fail")
print("fallback file unchanged (sha256, mtime, mode):", h0 == (hashlib.sha256(fb.read_bytes()).hexdigest(), fb.stat().st_mtime_ns, fb.stat().st_mode), "| still at original path:", fb.exists())
run("S4b login failure, fallback file missing", opts=("--fallback-file", str(tmp / "nope.env")), mode="login-fail")
print("missing fallback not created:", not (tmp / "nope.env").exists())
run("S4c success with fallback given -> fallback not used", opts=("--fallback-file", str(fb)))
for title, cmd, extra in [
    ("S5 refuse bash -x", ["bash", "-x", "-c", "true"], None),
    ("S5 refuse sh -c 'set -x'", ["sh", "-c", "set -x; true"], None),
    ("S5 refuse bash -c 'shopt -so xtrace'", ["bash", "-c", "shopt -so xtrace; true"], None),
    ("S5 refuse DEBUG=1", None, {"DEBUG": "1"}),
    ("S5 refuse SHELLOPTS=xtrace", None, {"SHELLOPTS": "braceexpand:xtrace"}),
    ("S5 refuse SSLKEYLOGFILE", None, {"SSLKEYLOGFILE": str(tmp / "keys")}),
]:
    run(title, cmd, extra=extra)
dec = f"http://127.0.0.1:{decoy.server_port}"
run("S6 adversarial: proxy/endpoint env overrides are ignored",
    extra={"HTTPS_PROXY": dec, "https_proxy": dec, "HTTP_PROXY": dec, "http_proxy": dec, "ALL_PROXY": dec,
           "INFISICAL_API_URL": dec, "INFISICAL_DOMAIN": dec, "PYTHONPATH": str(tmp)})
run("S6 adversarial: fetched key DEBUG refused before exec", mode="debug-key")
print("\n=== S6 unpatched real bin/fm-secret-run with EMPTY temp HOME (no credentials -> no network)")
empty = tmp / "empty"; empty.mkdir()
r = subprocess.run([str(WT / "bin/fm-secret-run"), "sm-platform", "smoke", "dev", "/", "--", "true"],
                   env={"HOME": str(empty), "PATH": "/usr/bin:/bin"}, capture_output=True, text=True, timeout=20)
print("exit =", r.returncode, "| stderr:", r.stderr.rstrip())
api.shutdown(); decoy.shutdown()
import shutil; shutil.rmtree(tmp)
print("\nfixture removed:", not tmp.exists())
