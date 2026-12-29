#!/usr/bin/env bash
# Zabbix kiosk installer for Ubuntu Server 24.04 and 26.04 LTS (amd64)
# Usage:  sudo bash install-zabbix-kiosk.sh
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run this script with sudo."
[[ $(dpkg --print-architecture) == amd64 ]] || die "Google Chrome requires the amd64 architecture."
. /etc/os-release
[[ ${ID:-} == ubuntu && ${VERSION_ID:-} =~ ^(24|26)\.04$ ]] ||
    die "This script supports Ubuntu 24.04 and 26.04, found ${PRETTY_NAME:-unknown system}."

# ---------- Questions ----------
read -rp "Zabbix server address (e.g. zabbix.local or https://zabbix.example.com): " ZBX_ADDR
read -rp "Username: " ZBX_USER
read -rsp "Password: " ZBX_PASS; echo
read -rsp "Password again: " ZBX_PASS2; echo
read -rp "Dashboard ID [99]: " ZBX_DASH
ZBX_DASH=${ZBX_DASH:-99}
read -rp "Reload the dashboard every N minutes (0 = disabled) [5]: " ZBX_RELOAD
ZBX_RELOAD=${ZBX_RELOAD:-5}
read -rp "Display scale in percent (50-200) [100]: " ZBX_SCALE
ZBX_SCALE=${ZBX_SCALE:-100}

[[ -n $ZBX_ADDR && -n $ZBX_USER && -n $ZBX_PASS ]] || die "Address, username and password must not be empty."
[[ $ZBX_PASS == "$ZBX_PASS2" ]] || die "Passwords do not match."
[[ $ZBX_DASH =~ ^[0-9]+$ ]] || die "Dashboard ID must be a number."
[[ $ZBX_RELOAD =~ ^(0|[1-9][0-9]{0,3})$ ]] || die "Reload interval must be a whole number 0-9999."
[[ $ZBX_SCALE =~ ^[1-9][0-9]{1,2}$ ]] && (( ZBX_SCALE >= 50 && ZBX_SCALE <= 200 )) ||
    die "Scale must be a number 50-200."

# Add http:// and /zabbix if missing
ZBX_ADDR=${ZBX_ADDR%/}
[[ $ZBX_ADDR =~ ^https?:// ]] || ZBX_ADDR="http://$ZBX_ADDR"
[[ ${ZBX_ADDR#*://} == */* ]] || ZBX_ADDR="$ZBX_ADDR/zabbix"
echo "Using address: $ZBX_ADDR"

# ---------- Packages ----------
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends software-properties-common ca-certificates wget
add-apt-repository -y universe
apt-get update
apt-get install -y --no-install-recommends \
    cage python3 libgl1-mesa-dri libegl-mesa0 libpam-systemd dbus-user-session fonts-dejavu-core

if ! command -v google-chrome-stable >/dev/null; then
    TMP=$(mktemp -d)
    chmod 755 "$TMP"
    wget -O "$TMP/chrome.deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
    apt-get install -y --no-install-recommends "$TMP/chrome.deb"
    rm -rf "$TMP"
fi

# .local addresses: install mDNS support if the name does not resolve
ZBX_HOST=${ZBX_ADDR#*://}; ZBX_HOST=${ZBX_HOST%%/*}; ZBX_HOST=${ZBX_HOST%%:*}
if [[ $ZBX_HOST == *.local ]] && ! getent hosts "$ZBX_HOST" >/dev/null; then
    apt-get install -y --no-install-recommends avahi-daemon libnss-mdns
fi

# ---------- User and configuration ----------
id kiosk &>/dev/null || useradd --system --create-home \
    --home-dir /var/lib/zabbix-kiosk --shell /usr/sbin/nologin kiosk
usermod -aG video,render,input kiosk

install -d -m 750 -o root -g kiosk /etc/zabbix-kiosk
ZBX_ADDR="$ZBX_ADDR" ZBX_USER="$ZBX_USER" ZBX_PASS="$ZBX_PASS" ZBX_DASH="$ZBX_DASH" \
ZBX_RELOAD="$ZBX_RELOAD" ZBX_SCALE="$ZBX_SCALE" \
python3 - <<'PY'
import json, os
cfg = {"url": os.environ["ZBX_ADDR"], "user": os.environ["ZBX_USER"],
       "password": os.environ["ZBX_PASS"], "dashboard": os.environ["ZBX_DASH"],
       "reload_minutes": int(os.environ["ZBX_RELOAD"]),
       "scale": int(os.environ["ZBX_SCALE"])}
fd = os.open("/etc/zabbix-kiosk/config.json", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o640)
with os.fdopen(fd, "w") as f:
    json.dump(cfg, f)
PY
chown root:kiosk /etc/zabbix-kiosk/config.json
chmod 640 /etc/zabbix-kiosk/config.json

# ---------- Controller program ----------
cat > /usr/local/bin/zabbix-kiosk <<'PY'
#!/usr/bin/env python3
"""Run Chrome in kiosk mode, log in to Zabbix and watch the dashboard."""
import json, os, subprocess, sys, time
from urllib.parse import urlsplit, parse_qs

with open("/etc/zabbix-kiosk/config.json") as f:
    CFG = json.load(f)

BASE = CFG["url"]
LOGIN_URL = BASE + "/index.php"
DASH_URL = (BASE + "/zabbix.php?action=dashboard.view&dashboardid=" + CFG["dashboard"]
            + "&from=now-1h&to=now&kiosk=1")

RELOAD_MS = CFG.get("reload_minutes", 5) * 60000
SCALE = CFG.get("scale", 100) / 100

# Chrome is controlled through a pipe (fd 3 and 4), no network port is opened.
chrome = subprocess.Popen(
    ["sh", "-c", 'exec "$@" 3<&0 4>&1 0</dev/null 1>&2', "sh",
     "/usr/bin/google-chrome-stable",
     "--kiosk", f"--force-device-scale-factor={SCALE}", "--ozone-platform=wayland", "--remote-debugging-pipe",
     "--user-data-dir=/var/lib/zabbix-kiosk/chrome",
     "--no-first-run", "--no-default-browser-check", "--noerrdialogs",
     "--disable-session-crashed-bubble", "--disable-features=Translate",
     "--password-store=basic", "about:blank"],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE)

buf = b""
msg_id = 0

def cdp(method, params=None, session=None):
    global buf, msg_id
    msg_id += 1
    msg = {"id": msg_id, "method": method, "params": params or {}}
    if session:
        msg["sessionId"] = session
    chrome.stdin.write(json.dumps(msg).encode() + b"\0")
    chrome.stdin.flush()
    while True:
        while b"\0" not in buf:
            data = os.read(chrome.stdout.fileno(), 65536)
            if not data:
                sys.exit("Chrome has exited")
            buf += data
        raw, buf = buf.split(b"\0", 1)
        reply = json.loads(raw)
        if reply.get("id") == msg_id:
            if "error" in reply:
                raise RuntimeError(reply["error"].get("message"))
            return reply.get("result", {})

def attach():
    for _ in range(30):
        for t in cdp("Target.getTargets")["targetInfos"]:
            if t["type"] == "page":
                return cdp("Target.attachToTarget",
                           {"targetId": t["targetId"], "flatten": True})["sessionId"]
        time.sleep(1)
    sys.exit("Browser page not found")

session = attach()

def js(code):
    r = cdp("Runtime.evaluate",
            {"expression": code, "returnByValue": True, "awaitPromise": True}, session)
    return r.get("result", {}).get("value")

def goto(url):
    cdp("Page.navigate", {"url": url}, session)
    time.sleep(8)

def on_server():
    return js("location.hostname") == urlsplit(BASE).hostname

def on_dashboard():
    q = parse_qs(urlsplit(js("location.href") or "").query)
    return (q.get("action") == ["dashboard.view"]
            and q.get("dashboardid") == [CFG["dashboard"]])

def state():
    """'in' = logged in, 'out' = logged out, 'down' = server unreachable."""
    return js("""fetch(%s, {cache: 'no-store', signal: AbortSignal.timeout(15000)})
        .then(async r => !r.ok ? 'down' :
              (await r.text()).includes('id="password"') ? 'out' : 'in')
        .catch(() => 'down')""" % json.dumps(LOGIN_URL))

def login():
    goto(LOGIN_URL)
    if not on_server():
        print("Server redirected to another host, not entering the password.", flush=True)
        return
    js("""(() => {
        const n = document.querySelector('#name'), p = document.querySelector('#password');
        const b = document.querySelector('#enter'), a = document.querySelector('#autologin');
        if (!n || !p || !b) return false;
        n.value = %s; p.value = %s;
        if (a) a.checked = true;
        b.click();
        return true;
    })()""" % (json.dumps(CFG["user"]), json.dumps(CFG["password"])))
    time.sleep(8)

failures = 0
was_down = True

while True:
    try:
        if not on_server():
            goto(LOGIN_URL)
        if not on_server():
            was_down = True
        else:
            s = state()
            if s == "down":
                was_down = True
            elif s == "out":
                login()
                if state() == "out":
                    failures += 1
                    print("Login failed (check the username and password).", flush=True)
                    # wait longer so that Zabbix does not block the account
                    time.sleep(min(60 * failures, 600))
                else:
                    failures = 0
                    was_down = True
            else:
                # periodic reload so that dashboard changes show up
                expired = RELOAD_MS > 0 and js("performance.now()") > RELOAD_MS
                if was_down or expired or not on_dashboard():
                    goto(DASH_URL)
                    was_down = False
                # hide the mouse cursor
                js("""if (!document.getElementById('nocursor')) {
                    const s = document.createElement('style'); s.id = 'nocursor';
                    s.textContent = '* { cursor: none !important; }';
                    document.head.appendChild(s); }""")
    except RuntimeError as e:
        print("Browser error:", e, flush=True)
        session = attach()
    time.sleep(20)
PY
chmod 755 /usr/local/bin/zabbix-kiosk

# ---------- Autostart ----------
cat > /etc/pam.d/zabbix-kiosk <<'EOF'
auth     required pam_unix.so nullok
account  required pam_unix.so
session  required pam_unix.so
session  required pam_systemd.so
EOF

cat > /etc/systemd/system/zabbix-kiosk.service <<'EOF'
[Unit]
Description=Zabbix kiosk
After=systemd-user-sessions.service systemd-logind.service dbus.socket network-online.target getty@tty1.service
Wants=systemd-logind.service dbus.socket network-online.target
Conflicts=getty@tty1.service
StartLimitIntervalSec=0

[Service]
User=kiosk
PAMName=zabbix-kiosk
WorkingDirectory=/var/lib/zabbix-kiosk
Environment=XDG_SESSION_TYPE=wayland
TTYPath=/dev/tty1
TTYReset=yes
TTYVHangup=yes
TTYVTDisallocate=yes
StandardInput=tty-fail
StandardOutput=journal
StandardError=journal
UtmpIdentifier=tty1
UtmpMode=user
ExecStart=/usr/bin/cage -s -- /usr/local/bin/zabbix-kiosk
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# On Ubuntu Desktop, disable the login screen
if [[ -e /etc/systemd/system/display-manager.service ]]; then
    systemctl disable display-manager.service
fi
systemctl set-default multi-user.target
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
systemctl daemon-reload
systemctl enable zabbix-kiosk.service

echo
echo "Done. Reboot the computer with: sudo reboot"
echo "Kiosk log: journalctl -u zabbix-kiosk -f"
