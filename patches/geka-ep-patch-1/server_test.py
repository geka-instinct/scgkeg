import importlib.util, json, os, shutil, subprocess, sys, tempfile, threading, time, http.client

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = tempfile.mkdtemp(prefix="scgkeg-server-test.")
SRC = os.path.join(HERE, "webroot", "server.py")
# On the device index.html sits next to server.py; a stub is enough here
# because the cookie and auth behaviour is what is under test.
os.makedirs(os.path.join(WORK, "webroot"), exist_ok=True)
shutil.copy(SRC, os.path.join(WORK, "webroot", "server.py"))
with open(os.path.join(WORK, "webroot", "index.html"), "w") as f:
    f.write("<!DOCTYPE html><html><body><p>SCGKEG test page</p></body></html>")

MOCK = os.path.join(WORK, "scgkeg")
with open(MOCK, "w") as f:
    f.write("""#!/bin/sh
case "$1" in
  status) echo "Hotspot Interface : wlan0"; echo "Active Limit      : 2048 kbps"; echo "Devices Connected : 1"; exit 0;;
  show-log) echo "log line"; exit 0;;
  show-settings) echo "settings"; exit 0;;
  *) echo "Applied global limit $1"; exit 0;;
esac
""")
os.chmod(MOCK, 0o755)

os.environ["SCGKEG_WEBUI_TOKEN_FILE"] = os.path.join(WORK, "webui.token")
os.environ.pop("SCGKEG_WEBUI_TOKEN", None)
os.environ.pop("SCGKEG_WEBUI_BIND", None)

spec = importlib.util.spec_from_file_location("srv", os.path.join(WORK, "webroot", "server.py"))
srv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(srv)

os.environ["SCGKEG_BIN"] = MOCK

PORT = 18080
t = threading.Thread(target=srv.start_server, kwargs={"port": PORT}, daemon=True)
t.start()
time.sleep(1.5)

TOKEN = srv.API_TOKEN
results = []
def check(name, ok, detail=""):
    results.append((name, ok, detail))
    print(("PASS " if ok else "FAIL ") + name + (("  [" + detail + "]") if detail and not ok else ""))

def post(body, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
    h = {"Content-Type": "application/json"}
    if headers:
        h.update(headers)
    conn.request("POST", "/api/execute", json.dumps(body), h)
    r = conn.getresponse()
    data = r.read().decode()
    conn.close()
    return r.status, data, dict(r.getheaders())

def get(path="/", headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
    conn.request("GET", path, None, headers or {})
    r = conn.getresponse()
    data = r.read().decode()
    conn.close()
    return r.status, data, dict(r.getheaders())

# token file created with 0600
mode = oct(os.stat(os.path.join(WORK, "webui.token")).st_mode & 0o777)
check("token file created 0600", mode == "0o600", mode)
check("token is 64 hex chars", len(TOKEN) == 64 and all(c in "0123456789abcdef" for c in TOKEN), TOKEN[:8])

# binds loopback only
ss = subprocess.run(["ss", "-ltn"], capture_output=True, text=True).stdout
listening = [l for l in ss.splitlines() if ":" + str(PORT) in l]
check("listens on 127.0.0.1 only", bool(listening) and all("127.0.0.1:" + str(PORT) in l for l in listening), "; ".join(listening))

# unauthenticated API call refused
st, body, _ = post({"command": "status"})
check("POST without auth -> 401", st == 401, str(st))
check("401 body has no data", "connectedDevices" not in body)

# index page issues a session cookie
st, html, hdrs = get("/")
cookie = hdrs.get("Set-Cookie", "")
check("GET / -> 200", st == 200, str(st))
check("index served", "<html" in html.lower())
check("session cookie set", "scgkeg_session=" in cookie and "HttpOnly" in cookie and "SameSite=Strict" in cookie, cookie)
sess = cookie.split("scgkeg_session=")[1].split(";")[0]

# authenticated with the cookie
st, body, _ = post({"command": "status"}, {"Cookie": "scgkeg_session=" + sess})
check("POST with session cookie -> 200", st == 200, str(st))
check("status command ran", '"success": true' in body.lower() and "wlan0" in body, body[:120])

# cross-origin refused even with a valid cookie
st, body, _ = post({"command": "status"}, {"Cookie": "scgkeg_session=" + sess, "Origin": "http://evil.example"})
check("cross-origin POST -> 403", st == 403, str(st))

# token header path
st, body, _ = post({"command": "status"}, {"X-SCGKEG-Token": TOKEN})
check("POST with X-SCGKEG-Token -> 200", st == 200, str(st))
st, body, _ = post({"command": "status"}, {"X-SCGKEG-Token": "wrong"})
check("POST with wrong token -> 401", st == 401, str(st))

# forged cookie refused
st, body, _ = post({"command": "status"}, {"Cookie": "scgkeg_session=deadbeef"})
check("forged cookie -> 401", st == 401, str(st))

# argument validation
st, body, _ = post({"command": "apply-global-limit", "params": {"rate": "2048; reboot"}}, {"X-SCGKEG-Token": TOKEN})
check("bad rate refused", st == 200 and '"success": false' in body.lower() and "reboot" not in body.lower(), body[:140])
st, body, _ = post({"command": "apply-global-limit", "params": {"rate": "2048", "minutes": "abc"}}, {"X-SCGKEG-Token": TOKEN})
check("bad minutes refused", '"success": false' in body.lower(), body[:140])
st, body, _ = post({"command": "apply-global-limit", "params": {"rate": "2048", "minutes": "30"}}, {"X-SCGKEG-Token": TOKEN})
check("good rate accepted", '"success": true' in body.lower(), body[:140])
st, body, _ = post({"command": "apply-device-limit", "params": {"ip": "192.168.43.5; id", "rate": "512"}}, {"X-SCGKEG-Token": TOKEN})
check("bad ip refused", '"success": false' in body.lower(), body[:140])
st, body, _ = post({"command": "apply-device-limit", "params": {"ip": "192.168.43.5", "rate": "512"}}, {"X-SCGKEG-Token": TOKEN})
check("good ip accepted", '"success": true' in body.lower(), body[:140])
st, body, _ = post({"command": "remove-device-limit", "params": {"ip": "nonsense"}}, {"X-SCGKEG-Token": TOKEN})
check("bad ip on remove refused", '"success": false' in body.lower(), body[:140])
st, body, _ = post({"command": "rm -rf /"}, {"X-SCGKEG-Token": TOKEN})
check("unknown command refused", '"success": false' in body.lower() and "unknown command" in body.lower(), body[:140])

# no wildcard CORS header anywhere
st, body, hdrs = post({"command": "status"}, {"X-SCGKEG-Token": TOKEN})
check("no Access-Control-Allow-Origin", "Access-Control-Allow-Origin" not in hdrs, str(hdrs))
check("nosniff on API", hdrs.get("X-Content-Type-Options") == "nosniff", str(hdrs))

# oversized body refused
big = json.dumps({"command": "status", "params": {"pad": "x" * 70000}})
conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
conn.request("POST", "/api/execute", big, {"Content-Type": "application/json", "X-SCGKEG-Token": TOKEN})
r = conn.getresponse()
check("oversized body -> 413", r.status == 413, str(r.status))
conn.close()

# non-loopback bind refused
srv2 = subprocess.run([sys.executable, "-c",
    "import os,importlib.util;os.environ['SCGKEG_WEBUI_BIND']='0.0.0.0';"
    "spec=importlib.util.spec_from_file_location('s','" + os.path.join(WORK, "webroot", "server.py") + "');"
    "m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);m.start_server(18099)"],
    capture_output=True, text=True, timeout=20)
check("0.0.0.0 bind refused", "Refusing to listen" in srv2.stdout, srv2.stdout.strip()[:120] + srv2.stderr.strip()[:120])

fails = [r for r in results if not r[1]]
print("\n%d checks, %d failed" % (len(results), len(fails)))
sys.exit(1 if fails else 0)
