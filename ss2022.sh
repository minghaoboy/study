#!/usr/bin/env bash
# Debian 12/13 · Shadowsocks 2022 · shadowsocks-rust · systemd
# bash ss2022.sh --entry 203.0.113.10 [--port PORT] [--entry-port 25554] [--show]
# bash ss2022.sh info [--entry HOST] [--entry-port PORT]
# bash ss2022.sh status
# 首次安装随机选择 10000–60000 的可用端口。再次安装保留端口和密钥。
# systemctl restart ss2022   |   systemctl disable --now ss2022
# 仅使用 Debian 仓库和项目官方 GitHub Release。不改 SSH、路由、DNS 和防火墙。
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ "$(id -u)" != 0 ]; then echo '请以 root 运行。' >&2; exit 1; fi
if [ ! -d /run/systemd/system ] || ! grep -Eq '^ID="?debian"?$' /etc/os-release ||
   ! grep -Eq '^VERSION_ID="?(12|13)"?$' /etc/os-release; then
    echo '需要 Debian 12/13 并使用 systemd。' >&2
    exit 1
fi
if ! /usr/bin/python3 -I -c 'import ssl, lzma, tarfile, fcntl, urllib.request' 2>/dev/null ||
   [ ! -s /etc/ssl/certs/ca-certificates.crt ] || ! command -v ss >/dev/null; then
    echo '正在从 Debian 软件源补齐 Python 3、CA 证书和 iproute2…'
    apt-get --error-on=any update
    apt-get install -y --no-install-recommends python3 ca-certificates iproute2
fi

exec /usr/bin/python3 -I -X utf8 - "$@" <<'SS2022_PY'
import argparse
import base64
import hashlib
import io
import ipaddress
import json
import os
import platform
import re
import secrets
import socket
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request
from pathlib import Path, PurePosixPath
from urllib.parse import quote, urlsplit

TAG = "v1.25.0"
METHOD = "2022-blake3-aes-256-gcm"
MIN_PORT, MAX_PORT = 10000, 60000
SERVICE = "ss2022.service"
UNIT = Path("/etc/systemd/system") / SERVICE
HOME = Path("/etc/ss2022")
CONF = HOME / "config.json"
CLIENT = HOME / "endpoint.json"
LIB = Path("/usr/local/lib/ss2022")
BIN = LIB / "ssserver"
RELEASE = "https://github.com/shadowsocks/shadowsocks-rust/releases/download/" + TAG + "/"
UNIT_TEXT = f"""# Managed by ss2022.sh
[Unit]
Description=Shadowsocks 2022 (shadowsocks-rust)
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
DynamicUser=yes
LoadCredential=config.json:{CONF}
ExecStart={BIN} -c %d/config.json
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
    req = urllib.request.Request(url, headers={"User-Agent": "ss2022-debian-installer/1"})
    for attempt in range(3):
        try:
            with opener.open(req, timeout=45) as r:
                data = r.read(limit + 1)
            if not 0 < len(data) <= limit:
                raise RuntimeError("下载文件为空或超出大小限制。")
            return data
        except (OSError, urllib.error.URLError) as exc:
            if attempt == 2:
                raise RuntimeError(f"无法下载 {url} 。请检查服务器的 DNS、时间和 GitHub 连通性。{exc}") from exc
            time.sleep(2 ** attempt)

def download():
    arch = {"x86_64": "x86_64", "aarch64": "aarch64"}.get(platform.machine())
    if not arch:
        raise RuntimeError("只支持 Debian amd64 和 arm64。")
    asset = f"shadowsocks-{TAG}.{arch}-unknown-linux-gnu.tar.xz"
    print(f"从官方 GitHub 下载 {asset} 并检查 SHA-256…", flush=True)
    checkfile = fetch(RELEASE + asset + ".sha256", 4096)
    match = re.search(rb"(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])", checkfile)
    if not match:
        raise RuntimeError("无法识别官方 SHA-256 文件，已停止。")
    archive = fetch(RELEASE + asset, 64 * 1024**2)
    if hashlib.sha256(archive).hexdigest() != match[0].decode().lower():
        raise RuntimeError("SHA-256 不一致，已拒绝安装。")
    # 不把压缩包中的路径写入文件系统。只读取一个普通文件。
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:xz") as tf:
        members = [m for m in tf if m.isfile() and PurePosixPath(m.name).name == "ssserver"]
        if len(members) != 1 or not 0 < members[0].size <= 100 * 1024**2:
            raise RuntimeError("发布包内没有唯一、有效的 ssserver。")
        binary = tf.extractfile(members[0]).read()
    if not binary.startswith(b"\x7fELF"):
        raise RuntimeError("服务器程序格式不正确。")
    return binary

def free_port(port):
    for proto, kind in [("TCP", socket.SOCK_STREAM), ("UDP", socket.SOCK_DGRAM)]:
        try:
            with socket.socket(socket.AF_INET, kind) as s:
                s.bind(("0.0.0.0", port))
        except OSError as exc:
            raise RuntimeError(f"{proto} {port} 无法绑定。请检查端口占用或使用 --port 指定其他端口。") from exc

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
    return all(f"pid={pid}," in run("ss", flags, "sport", "=", f":{port}")
               for flags in ("-4Hlnpt", "-4Hlnpu"))

def create(port, entry, outside):
    for path in (HOME, LIB, UNIT):
        if os.path.lexists(path):
            raise RuntimeError(f"{path} 已存在，未覆盖。")
    state = run("systemctl", "show", SERVICE, "-p", "LoadState", "--value", check=False)
    if state != "not-found":
        raise RuntimeError("已有同名服务，或 systemd 状态未知。未覆盖。")
    free_port(port)
    binary = download()
    free_port(port)
    config = dict(server="0.0.0.0", server_port=port, mode="tcp_and_udp",
                  method=METHOD, password=base64.b64encode(secrets.token_bytes(32)).decode())
    endpoint = dict(entry=entry, entry_port=outside, tag=TAG)
    files, dirs = [], []
    activating = False

    def save(path, data, mode):
        with path.open("xb") as out:
            files.append(path)
            out.write(data)
        path.chmod(mode)

    try:
        if not LIB.parent.exists():
            LIB.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
            LIB.parent.chmod(0o755)
        for directory, mode in ((LIB, 0o755), (HOME, 0o700)):
            directory.mkdir(mode=mode)
            dirs.append(directory)
            directory.chmod(mode)
        save(BIN, binary, 0o755)
        for path, obj in ((CONF, config), (CLIENT, endpoint)):
            save(path, (json.dumps(obj, indent=2) + "\n").encode(), 0o600)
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
            raise RuntimeError("服务未同时监听 TCP 和 UDP。请查 journalctl -u ss2022 -n 30 --no-pager")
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
    print(f"已安装 shadowsocks-rust {TAG}，已启用开机启动。")

def show_info(config, entry, outside):
    if not sys.stdout.isatty():
        raise RuntimeError("为防止密钥写入日志，请在交互式 SSH 窗口执行 bash ss2022.sh info。")
    method, key = config["method"], config["password"]
    print("\n以下含密钥，请勿截图或转发。")
    print(f"加密方式  {method}\n密钥      {key}")
    if entry:
        print(f"客户端    {entry}:{outside}")
        print(f"ss://{quote(method, safe='')}:{quote(key, safe='')}@{entry}:{outside}#SS2022")
    else:
        print("未指定入口。生成链接时使用 bash ss2022.sh info --entry 入口地址 --entry-port 入口端口")

def main():
    p = argparse.ArgumentParser(prog="bash ss2022.sh", description="Debian 12/13 · SS2022 安装与检查")
    p.add_argument("action", nargs="?", choices=("install", "status", "info"), default="install")
    p.add_argument("--port", type=lambda v: port_number(v, 1024), help="指定本机端口，默认随机选取 10000–60000")
    p.add_argument("--entry", type=hostname, help="客户端使用的入口 IPv4 或域名")
    p.add_argument("--entry-port", type=port_number, help="入口端口，默认与本机一致")
    p.add_argument("--show", action="store_true", help="安装后在交互终端显示密钥和导入链接")
    args = p.parse_args()
    if args.action != "install" and (args.port is not None or args.show):
        p.error("--port 和 --show 仅用于安装。")
    installed = (UNIT.is_file() and UNIT.read_text() == UNIT_TEXT and
                 all(f.is_file() for f in (BIN, CONF, CLIENT)))
    if not installed:
        if args.action != "install":
            raise RuntimeError("未找到本脚本管理的完整安装。")
        port = args.port or random_port()
        create(port, args.entry, args.entry_port or port)
    elif args.action == "install":
        print("检测到已有安装，保留原密钥、配置和运行状态。")
    config = json.loads(CONF.read_text())
    ep = json.loads(CLIENT.read_text())
    port = config["server_port"]
    if args.port is not None and args.port != port:
        raise RuntimeError(f"现有监听端口为 {port}。为防止误改，未切换端口。")
    entry = args.entry or ep["entry"]
    outside = args.entry_port or ep["entry_port"]
    if installed and (args.entry or args.entry_port):
        print("本次指定的入口仅用于显示，不改已保存的参数。")
    ready = health(port)
    print(f"本机 IPv4 端口 {port}   TCP + UDP {'监听正常' if ready else '未全部就绪'}")
    if entry:
        print(f"请确认商家转发 {entry}:{outside} → 本机 {port}（TCP 和 UDP）。")
    if args.action == "info" or args.show:
        show_info(config, entry, outside)
    elif args.action == "install":
        print("请放行上述端口的 TCP 和 UDP。执行 bash ss2022.sh info 查看密钥。")
    if not ready:
        raise RuntimeError("请运行 systemctl status ss2022 --no-pager 检查服务。")

if __name__ == "__main__":
    import fcntl
    try:
        with open("/run/ss2022-installer.lock", "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("已有安装任务在运行。")
            os.umask(0o077)
            main()
    except (RuntimeError, OSError, ValueError, KeyError, tarfile.TarError) as e:
        sys.exit(f"错误：{e}")
    except KeyboardInterrupt:
        sys.exit("操作已中止。")
SS2022_PY
