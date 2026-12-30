#!/usr/bin/env bash
# Debian 12/13 · Snell v6 · snell-server · systemd
# bash snell-v6.sh [--port PORT] [--show]
# bash snell-v6.sh info [--entry HOST] [--entry-port PORT]
# bash snell-v6.sh status
# bash snell-v6.sh restart
# 如有可信的官方压缩包摘要，可指定 SNELL_SHA256 环境变量进行校验。
# 首次安装随机选择 10000–60000 的可用端口。再次安装保留端口和密钥。
# systemctl restart snell-server   |   systemctl disable --now snell-server
# 仅使用 Debian 仓库和 Surge 官方下载站。不改 SSH、路由、DNS 和防火墙。
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ "$(id -u)" != 0 ]; then echo '请以 root 运行。' >&2; exit 1; fi
if [ ! -d /run/systemd/system ] || ! grep -Eq '^ID="?debian"?$' /etc/os-release ||
   ! grep -Eq '^VERSION_ID="?(12|13)"?$' /etc/os-release; then
    echo '需要 Debian 12/13 并使用 systemd。' >&2
    exit 1
fi
if ! /usr/bin/python3 -I -c 'import ssl, zlib, zipfile, fcntl, urllib.request' 2>/dev/null ||
   [ ! -s /etc/ssl/certs/ca-certificates.crt ] || ! command -v ss >/dev/null; then
    echo '正在从 Debian 软件源补齐 Python 3、CA 证书和 iproute2…'
    apt-get --error-on=any update
    apt-get install -y --no-install-recommends python3 ca-certificates iproute2
fi

exec /usr/bin/python3 -I -X utf8 - "$@" <<'SNELL_V6_PY'
import argparse
import configparser
import hashlib
import io
import ipaddress
import os
import platform
import re
import secrets
import socket
import subprocess
import sys
import zipfile
import time
import urllib.error
import urllib.request
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit

TAG = "v6.0.0"
MIN_PORT, MAX_PORT = 10000, 60000
SERVICE = "snell-server.service"
UNIT = Path("/etc/systemd/system") / SERVICE
HOME = Path("/etc/snell")
CONF = HOME / "snell-server.conf"
BIN = Path("/usr/local/bin/snell-server")
RELEASE = "https://dl.nssurge.com/snell/"
UNIT_TEXT = f"""# Managed by snell-v6.sh
[Unit]
Description=Snell v6 (snell-server)
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
DynamicUser=yes
LoadCredential=snell.conf:{CONF}
ExecStart={BIN} -c %d/snell.conf
Restart=on-failure
RestartSec=5s
UMask=0077
LimitNOFILE=65536
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectHome=yes
ProtectSystem=strict
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_NETLINK
CapabilityBoundingSet=
RestrictSUIDSGID=yes
LockPersonality=yes
LimitCORE=0

[Install]
WantedBy=multi-user.target
"""

def run(*args, check=True):
    p = subprocess.run(args, capture_output=True, text=True, errors="replace")
    if check and p.returncode:
        raise RuntimeError(f"{args[0]} {args[1]} 失败。{p.stderr.strip()[:360]}")
    return p.stdout.strip()

def port_number(value, low=1):
    if not re.fullmatch(r"[0-9]{1,5}", value) or not low <= int(value) <= 65535:
        raise argparse.ArgumentTypeError(f"端口范围为 {low}–65535")
    return int(value)

def hostname(value):
    try:
        ip = ipaddress.ip_address(value)
        if ip.version == 4 and not (ip.is_unspecified or ip.is_multicast):
            return str(ip)
    except ValueError:
        if (len(value) <= 253 and not re.fullmatch(r"[0-9.]+", value)
                and all(re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", s)
                        for s in value.split("."))):
            return value.lower()
    raise argparse.ArgumentTypeError("入口应为 IPv4 或域名，请勿带协议、路径或端口。")

class HTTPSOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urlsplit(newurl).scheme != "https":
            raise RuntimeError("拒绝非 HTTPS 下载跳转。")
        return super().redirect_request(req, fp, code, msg, headers, newurl)

def fetch(url, limit):
    opener = urllib.request.build_opener(HTTPSOnly)
    req = urllib.request.Request(url, headers={"User-Agent": "snell-server-debian-installer/1"})
    for attempt in range(3):
        try:
            with opener.open(req, timeout=45) as r:
                data = r.read(limit + 1)
            if not 0 < len(data) <= limit:
                raise RuntimeError("下载文件为空或超出大小限制。")
            return data
        except (OSError, urllib.error.URLError) as exc:
            if attempt == 2:
                raise RuntimeError(f"无法下载 {url} 。请检查服务器的 DNS、时间和 Surge 下载站连通性。{exc}") from exc
            time.sleep(2 ** attempt)

def download():
    arch, machine = {"x86_64": ("amd64", 62), "aarch64": ("aarch64", 183)}.get(
        platform.machine(), (None, None))
    if not arch:
        raise RuntimeError("只支持 Debian amd64 和 arm64。")
    asset = f"snell-server-{TAG}-linux-{arch}.zip"
    print(f"从 Surge 官方下载 {asset}…", flush=True)
    archive = fetch(RELEASE + asset, 64 * 1024**2)
    digest = hashlib.sha256(archive).hexdigest()
    expected = os.environ.get("SNELL_SHA256")
    if expected is not None and digest != expected.lower():
        raise RuntimeError("下载包与 SNELL_SHA256 不一致。")
    print("下载包 SHA-256  " + digest)
    with zipfile.ZipFile(io.BytesIO(archive)) as z:
        members = [m for m in z.infolist()
                   if not m.is_dir() and PurePosixPath(m.filename).name == "snell-server"]
        if len(members) != 1 or not 64 <= members[0].file_size <= 100 * 1024**2:
            raise RuntimeError("压缩包中没有唯一有效的 snell-server。")
        binary = z.read(members[0])
    if binary[:6] != b"\x7fELF\x02\x01" or int.from_bytes(binary[18:20], "little") != machine:
        raise RuntimeError("程序格式或 CPU 架构不匹配。")
    return binary

def free_port(port):
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("0.0.0.0", port))
    except OSError as exc:
        raise RuntimeError(f"TCP {port} 无法绑定。请检查占用或使用 --port 指定其他端口。") from exc

def random_port():
    # 不重复尝试同一端口。安装时还会复查，启动后验证实际监听进程。
    for port in secrets.SystemRandom().sample(range(MIN_PORT, MAX_PORT + 1), 512):
        try:
            free_port(port)
        except RuntimeError:
            continue
        return port
    raise RuntimeError("未找到可用端口，请检查端口占用或用 --port 指定端口。")

def health(port):
    pid = run("systemctl", "show", SERVICE, "-p", "MainPID", "--value")
    if not pid.isdigit() or int(pid) < 1:
        return False
    return f"pid={pid}," in run("ss", "-4Hlnpt", "sport", "=", f":{port}")

def create(port):
    for path in (HOME, BIN, UNIT):
        if os.path.lexists(path):
            raise RuntimeError(f"{path} 已存在，未覆盖。")
    for service in (SERVICE, "snell.service"):
        state = run("systemctl", "show", service, "-p", "LoadState", "--value", check=False)
        if state != "not-found":
            raise RuntimeError(f"已存在 {service} 或 systemd 状态未知，未覆盖。")
    free_port(port)
    binary = download()
    free_port(port)
    psk = "".join(secrets.choice("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") for _ in range(32))
    config = (f"[snell-server]\nlisten = 0.0.0.0:{port}\npsk = {psk}\n"
              "mode = default\ndns-ip-preference = ipv4-only\n")
    files, dirs = [], []
    activating = False

    def save(path, data, mode):
        with path.open("xb") as out:
            files.append(path)
            out.write(data)
        path.chmod(mode)

    try:
        if not BIN.parent.exists():
            BIN.parent.mkdir(mode=0o755, parents=True)
            BIN.parent.chmod(0o755)
        HOME.mkdir(mode=0o700)
        dirs.append(HOME)
        save(BIN, binary, 0o755)
        save(CONF, config.encode(), 0o600)
        save(UNIT, UNIT_TEXT.encode(), 0o644)
        run("systemctl", "daemon-reload")
        activating = True
        run("systemctl", "start", SERVICE)
        for _ in range(24):
            time.sleep(0.5)
            if health(port):
                time.sleep(0.5)
                if health(port):
                    break
        else:
            raise RuntimeError("服务未监听指定 IPv4 TCP 端口。请查 journalctl -u snell-server -n 30 --no-pager")
        run("systemctl", "enable", SERVICE)
    except BaseException:
        print("安装未完成，正在回退本次创建的服务和文件。", file=sys.stderr)
        if activating:
            run("systemctl", "disable", "--now", SERVICE, check=False)
        for path in reversed(files):
            path.unlink(missing_ok=True)
        for directory in reversed(dirs):
            directory.rmdir()
        if UNIT in files:
            run("systemctl", "daemon-reload", check=False)
        raise
    print(f"已安装 snell-server {TAG}，已启用开机启动。")

def main():
    p = argparse.ArgumentParser(prog="bash snell-v6.sh", description="Debian 12/13 · Snell v6")
    p.add_argument("action", nargs="?", choices=("install", "status", "info", "restart"), default="install")
    p.add_argument("--port", type=lambda v: port_number(v, 1024), help="指定端口，默认随机 10000–60000")
    p.add_argument("--entry", type=hostname, help="生成 Surge 配置时使用的入口 IPv4 或域名")
    p.add_argument("--entry-port", type=port_number, help="入口端口，默认与本机一致")
    p.add_argument("--show", action="store_true", help="在交互式终端显示 PSK 和 Surge 配置")
    args = p.parse_args()
    if args.action != "install" and (args.port is not None or args.show):
        p.error("--port 和 --show 仅用于安装。")
    show = args.action == "info" or args.show
    if not show and (args.entry or args.entry_port):
        p.error("入口参数用于显示配置，请使用 info 或 --show。")
    if show and not sys.stdout.isatty():
        raise RuntimeError("请在交互式 SSH 终端查看密钥。")
    installed = (UNIT.is_file() and UNIT.read_text() == UNIT_TEXT and
                 all(f.is_file() and not f.is_symlink() for f in (BIN, CONF)))
    if not installed:
        if args.action != "install":
            raise RuntimeError("未找到本脚本管理的完整安装。")
        create(args.port or random_port())
    elif args.action == "install":
        print("检测到已有安装，保留端口、密钥和运行状态。")
    cfg = configparser.ConfigParser(interpolation=None)
    cfg.read_string(CONF.read_text())
    section = cfg["snell-server"]
    port = int(section["listen"].rsplit(":", 1)[1])
    if args.port is not None and args.port != port:
        raise RuntimeError(f"已安装的监听端口为 {port}，未修改。")
    if args.action == "restart":
        run("systemctl", "restart", SERVICE)
        for _ in range(24):
            time.sleep(0.5)
            if health(port):
                break
    ready = health(port)
    print(f"本机 IPv4 端口 {port}   TCP {'监听正常' if ready else '未就绪'}")
    if args.action == "install":
        print(f"请放行 TCP {port}。执行 bash snell-v6.sh info 查看配置。")
    if show:
        addr = args.entry or "YOUR_SERVER_IP"
        outside = args.entry_port or port
        if not args.entry:
            print("请将 YOUR_SERVER_IP 替换为 VPS 公网 IPv4 或入口域名。")
        print("以下含密钥，请勿截图、公开或转发。")
        print(f"Snell-v6 = snell, {addr}, {outside}, psk={section['psk']}, version=6, mode={section['mode']}")
    if not ready:
        raise RuntimeError("请运行 systemctl status snell-server --no-pager 检查服务。")

if __name__ == "__main__":
    import fcntl
    try:
        with open("/run/snell-server-installer.lock", "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("已有安装任务在运行。")
            os.umask(0o077)
            main()
    except (configparser.Error, IndexError):
        sys.exit("配置文件格式错误，请检查 /etc/snell/snell-server.conf。")
    except (RuntimeError, OSError, ValueError, KeyError, zipfile.BadZipFile) as e:
        sys.exit(f"错误：{e}")
    except KeyboardInterrupt:
        sys.exit("操作已中止。")
SNELL_V6_PY
