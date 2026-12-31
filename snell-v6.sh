#!/bin/bash
# Managed CLI | snell | systemd-menu-v1
# Debian 12/13 · Snell v6 管理脚本
# bash 'snell-v6.sh'                    打开菜单，以后直接输入 snell
# snell install [--port PORT] [--mode MODE] [--show]
# snell info [--entry HOST] [--entry-port PORT]
# snell status | start | stop | restart | uninstall
# 兼容早期用 -c 直接指定配置文件的版本。查看配置不会更改服务。
# 首次安装随机选择 10000–60000 内的可用端口。已有安装保留原配置。
# 保留三种传输模式。可设置 SNELL_SHA256 校验官方压缩包。

snell_manager() {
    set -euo pipefail
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    local command_name='snell' title='Snell v6' service='snell-server.service'
    local shortcut="/usr/local/bin/$command_name" marker='# Managed CLI | snell | systemd-menu-v1'
    local unit="/etc/systemd/system/$service"
    local choice action state active enabled layout
    local -a options=()
    if (( EUID != 0 )); then
        printf '请以 root 运行。\n' >&2
        return 1
    fi
    if [[ ! -d /run/systemd/system ]] || ! grep -Eq '^ID="?debian"?$' /etc/os-release ||
       ! grep -Eq '^VERSION_ID="?(12|13)"?$' /etc/os-release; then
        printf '需要 Debian 12/13 并使用 systemd。\n' >&2
        return 1
    fi

    # 将已载入的完整函数保存为独立命令。源脚本可来自文件、管道或进程替换。
    save_snell_command() (
        umask 077
        local target_dir="${shortcut%/*}" tmp existing=''
        if [[ -L "$shortcut" || ( -e "$shortcut" && ! -f "$shortcut" ) ]]; then
            printf '发现同名链接或特殊文件 %s，未覆盖。仍可从原脚本打开菜单。\n' "$shortcut" >&2
            exit 0
        fi
        if [[ -f "$shortcut" ]]; then
            if [[ ! -O "$shortcut" || "$(sed -n '2p;2q' "$shortcut")" != "$marker" ]]; then
                printf '已有其他程序 %s，未覆盖。仍可从原脚本打开菜单。\n' "$shortcut" >&2
                exit 0
            fi
            if [[ "$0" -ef "$shortcut" && -x "$shortcut" ]]; then exit 0; fi
            existing=1
        elif type -P "$command_name" >/dev/null; then
            printf '系统已有同名命令 %s，未创建快捷命令。\n' "$command_name" >&2
            exit 0
        fi
        if [[ ! -d "$target_dir" ]]; then install -d -m 0755 "$target_dir"; fi
        tmp=$(mktemp "$target_dir/.$command_name.XXXXXXXX")
        trap 'rm -f -- "$tmp"' EXIT
        {
            printf '%s\n' '#!/bin/bash' "$marker"
            declare -f snell_manager
            printf '%s\n' 'snell_manager "$@"'
        } > "$tmp"
        /bin/bash -n "$tmp"
        chmod 0755 "$tmp"
        if [[ -n "$existing" ]]; then
            if [[ -x "$shortcut" ]] && cmp -s "$tmp" "$shortcut"; then exit 0; fi
            mv -fT -- "$tmp" "$shortcut"
        else
            ln -T -- "$tmp" "$shortcut"
        fi
        printf '已保存管理命令 %s，以后直接输入 %s。\n' "$shortcut" "$command_name"
    )

    # 只在执行安装时补齐依赖。打开菜单和退出都不会安装软件包。
    run_snell_action() {
        if [[ "$1" == install ]] && {
            ! /usr/bin/python3 -I -c 'import ssl, zlib, zipfile, fcntl, urllib.request' 2>/dev/null ||
            [[ ! -s /etc/ssl/certs/ca-certificates.crt ]] || ! command -v ss >/dev/null
        }; then
            printf '正在从 Debian 软件源补齐 Python 3、CA 证书和 iproute2…\n'
            apt-get --error-on=any update </dev/null || return 1
            apt-get install -y --no-install-recommends python3 ca-certificates iproute2 </dev/null || return 1
        fi
        if [[ ! -x /usr/bin/python3 ]]; then
            printf '未找到 Python 3，选择安装可补齐所需依赖。\n' >&2
            return 1
        fi
        /usr/bin/python3 -I -X utf8 - "$@" <<'SNELL_V6_PY'
import argparse
import configparser
import errno
import hashlib
import io
import ipaddress
import os
import platform
import re
import secrets
import socket
import stat
import subprocess
import sys
import zipfile
import time
import urllib.error
import urllib.request
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit

TAG = "v6.0.0"
MODES = ("default", "unshaped", "unsafe-raw")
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

def choose_mode(requested):
    if requested in ("default", "unshaped"):
        return requested

    # Python 源码占用了标准输入，直接读写 SSH 控制终端，避免把脚本当成回答。
    try:
        terminal = open("/dev/tty", "r", encoding="utf-8")
    except OSError as exc:
        if exc.errno not in (errno.ENXIO, errno.ENODEV, errno.ENOENT, errno.ENOTTY):
            raise
        if requested == "unsafe-raw":
            raise RuntimeError("unsafe-raw 需要在交互式终端确认，安装已取消。") from exc
        print("未检测到交互式终端，使用 default 模式。", flush=True)
        return "default"

    with terminal, open("/dev/tty", "w", encoding="utf-8") as screen:
        def ask(prompt):
            print(prompt, end="", file=screen, flush=True)
            reply = terminal.readline()
            if not reply or reply.strip().lower() in ("q", "quit"):
                raise SystemExit("已取消安装。")
            return reply.strip().lower()

        choices = {str(i): name for i, name in enumerate(MODES, 1)}
        while True:
            mode = requested
            if mode is None:
                print("\n请选择 Snell v6 传输模式\n"
                      "  1) default      加密并启用流量整形（推荐）\n"
                      "  2) unshaped     保留加密，关闭流量整形\n"
                      "  3) unsafe-raw   关闭加密和流量整形（有风险）", file=screen)
                choice = ask("输入 1、2 或 3，回车选 1，q 退出 > ") or "1"
                mode = choices.get(choice, choice)
                if mode not in MODES:
                    print("选择无效，请重新输入。", file=screen)
                    continue
            if mode != "unsafe-raw":
                return mode
            print("警告！Snell 将不再加密流量。仅用于调试或已有加密隧道的环境。", file=screen)
            if ask("输入 YES 确认使用 unsafe-raw，其他输入取消此选择 > ") == "yes":
                return mode
            if requested is not None:
                raise SystemExit("已取消安装。")

def create(port, requested_mode):
    for path in (HOME, BIN, UNIT):
        if os.path.lexists(path):
            raise RuntimeError(f"{path} 已存在，未覆盖。")
    for service in (SERVICE, "snell.service"):
        state = run("systemctl", "show", service, "-p", "LoadState", "--value", check=False)
        if state != "not-found":
            raise RuntimeError(f"已存在 {service} 或 systemd 状态未知，未覆盖。")
    free_port(port)
    mode = choose_mode(requested_mode)
    print(f"已选择 Snell v6 模式 {mode}。", flush=True)
    binary = download()
    free_port(port)
    psk = "".join(secrets.choice("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") for _ in range(32))
    config = (f"[snell-server]\nlisten = 0.0.0.0:{port}\npsk = {psk}\n"
              f"mode = {mode}\ndns-ip-preference = ipv4-only\n")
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

# 旧版 Bash 安装器直接用 -c 指定配置，没有新版的文件头和 LoadCredential。
LEGACY_UNIT = f"""[Unit]
Description=Snell v6 Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
LimitNOFILE=65535
ExecStart={BIN} -c {CONF}
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
"""
COMMAND = "snell"
PRODUCT = "Snell v6"
MANAGED_FILES = (CONF, BIN, UNIT)
MANAGED_DIRS = (HOME,)

def ordinary_file(path):
    return not path.is_symlink() and path.is_file()

def config_available():
    return not HOME.is_symlink() and HOME.is_dir() and ordinary_file(CONF)

def unit_fields(text):
    # 允许注释、空行和等号两侧空格。重复项、续行和额外指令不视为本脚本创建。
    fields = {}
    section = None
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if line in ("[Unit]", "[Service]", "[Install]"):
            section = line
            continue
        key, sep, value = line.partition("=")
        field = (section, key.strip())
        if not section or not sep or field in fields or line.endswith("\\"):
            return None
        fields[field] = value.strip()
    return fields

def service_layout():
    if not any(os.path.lexists(p) for p in (UNIT, HOME, BIN)):
        return "absent"
    if not (config_available() and ordinary_file(UNIT) and ordinary_file(BIN)):
        return "readonly"
    try:
        if UNIT.stat().st_size > 128 * 1024:
            return "readonly"
        fields = unit_fields(UNIT.read_text(encoding="utf-8-sig", errors="replace"))
    except OSError:
        return "readonly"
    if fields == unit_fields(UNIT_TEXT):
        return "current"
    if fields == unit_fields(LEGACY_UNIT):
        return "legacy"
    return "readonly"

def installed_here():
    return service_layout() in ("current", "legacy")

def read_settings():
    # 只打开固定位置的普通文件，永远不执行服务文件中的命令或跟随配置链接。
    if not config_available():
        raise RuntimeError(f"未找到可安全读取的普通配置文件 {CONF}。请选择 5 查看检查结果。")
    with os.fdopen(os.open(CONF, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise RuntimeError("配置路径不是普通文件。")
        data = stream.read(1024 * 1024 + 1)
    if len(data) > 1024 * 1024:
        raise RuntimeError("配置文件异常大，已停止读取。")
    cfg = configparser.ConfigParser(interpolation=None)
    try:
        cfg.read_string(data.decode("utf-8-sig"))
        section = cfg["snell-server"]
        port = port_number(section["listen"].rsplit(":", 1)[1].strip())
        mode = section.get("mode", "default").strip()
        key = section["psk"].strip()
        if not key or not key.isprintable() or mode not in MODES:
            raise ValueError()
    except (KeyError, IndexError, ValueError, configparser.Error, argparse.ArgumentTypeError):
        raise RuntimeError(f"无法解析 {CONF}。请检查 [snell-server] 下的 listen、psk、mode。") from None
    return port, mode, key

def show_client(args, port, mode, key, recognized):
    print("以下含密钥，请勿截图、公开或转发。")
    if not recognized:
        print(f"PSK  {key}")
        print("服务版本待核对，未自动生成客户端节点。")
        return
    addr = args.entry or "YOUR_SERVER_IP"
    outside = args.entry_port or port
    if not args.entry:
        print("请将 YOUR_SERVER_IP 替换为 VPS 公网 IPv4 或入口域名。")
    print(f"Snell-v6 = snell, {addr}, {outside}, psk={key}, version=6, mode={mode}")

def diagnose(layout):
    # 状态页不输出原始配置、启动参数、环境变量或日志。
    label = {"legacy": "旧版兼容", "current": "新版", "readonly": "仅查看，服务模板待核对",
             "absent": "未发现标准安装文件"}[layout]
    print(f"安装识别  {label}")
    for path in (UNIT, BIN, CONF):
        if path.is_symlink() or (path == CONF and HOME.is_symlink()):
            state = "符号链接，已跳过"
        else:
            state = "存在" if ordinary_file(path) else "缺失或类型不符"
        print(f"{path}  {state}")
    status_line()

def require_service():
    if not installed_here():
        raise RuntimeError("未识别为本脚本的完整安装，未操作同名服务。可选 3 读取原配置，选 5 查看状态。")
    fragment = run("systemctl", "show", SERVICE, "-p", "FragmentPath", "--value")
    if fragment != str(UNIT):
        raise RuntimeError("systemd 实际加载的服务路径与脚本不一致，操作已取消。")
    if run("systemctl", "show", SERVICE, "-p", "DropInPaths", "--value"):
        raise RuntimeError("服务有额外的 systemd 覆盖配置，未修改。仍可查看原配置。")
    if run("systemctl", "show", SERVICE, "-p", "NeedDaemonReload", "--value") == "yes":
        raise RuntimeError("磁盘上的服务文件与 systemd 当前加载的版本不同，未修改。")
    if any(p.stat().st_uid != os.geteuid() or p.stat().st_mode & 0o022 for p in MANAGED_FILES):
        raise RuntimeError("服务文件、配置或程序的所有者或写入权限异常，未修改。")

def uninstall():
    require_service()
    if not sys.stdout.isatty():
        raise RuntimeError("卸载需要在 SSH 交互终端确认。")
    print(f"将停止 {PRODUCT}，取消开机自启，并删除下列文件（包括密钥）。")
    for path in MANAGED_FILES:
        print(f"  {path}")
    print(f"保留 {COMMAND} 管理命令，方便日后重装。重新安装会生成新密钥。")
    with open("/dev/tty", "r", encoding="utf-8") as terminal:
        print("输入 YES 确认卸载，直接回车取消 > ", end="", flush=True)
        reply = terminal.readline().strip()
    if reply != "YES":
        print("已取消卸载，未改动服务。")
        return
    require_service()
    run("systemctl", "disable", "--now", SERVICE)
    state = run("systemctl", "show", SERVICE, "-p", "ActiveState", "--value")
    if state not in ("inactive", "failed"):
        raise RuntimeError("未确认服务已停止，已保留程序和配置。")
    if not installed_here():
        raise RuntimeError("卸载期间安装文件发生变化，已停止清理。")
    for path in MANAGED_FILES:
        path.unlink()
    run("systemctl", "daemon-reload")
    for directory in MANAGED_DIRS:
        try:
            directory.rmdir()
        except OSError as exc:
            if exc.errno not in (errno.ENOTEMPTY, errno.EEXIST):
                raise
            print(f"{directory} 还有其他文件，已保留。")
    print(f"{PRODUCT} 服务已卸载。")

def control(action, port):
    if action not in ("start", "stop", "restart"):
        return
    require_service()
    run("systemctl", action, SERVICE)
    if action == "stop":
        state = run("systemctl", "show", SERVICE, "-p", "ActiveState", "--value")
        if state not in ("inactive", "failed"):
            raise RuntimeError("服务尚未停止，请查看状态。")
        print(f"{PRODUCT} 已停止，开机自启设置保持不变。")
        return
    for _ in range(24):
        time.sleep(0.5)
        if health(port):
            print(PRODUCT + (" 已重启。" if action == "restart" else " 已启动。"))
            return
    raise RuntimeError(f"未在预期端口检测到服务。请检查 journalctl -u {SERVICE} -n 30 --no-pager")

def status_line():
    active = run("systemctl", "show", SERVICE, "-p", "ActiveState", "--value", check=False)
    enabled = run("systemctl", "is-enabled", SERVICE, check=False)
    state = {"active": "运行中", "inactive": "已停止", "failed": "运行失败",
             "activating": "启动中", "deactivating": "停止中"}.get(active, active or "未知")
    boot = {"enabled": "已开启", "disabled": "已关闭"}.get(enabled, enabled or "未知")
    print(f"服务 {SERVICE}   状态 {state}   开机自启 {boot}")

def main():
    p = argparse.ArgumentParser(prog=COMMAND, description=f"{PRODUCT} 管理工具，无参数时显示菜单。")
    p.add_argument("action", choices=("install", "uninstall", "info", "status", "start", "stop", "restart"))
    p.add_argument("--port", type=lambda v: port_number(v, 1024), help="本机监听端口，默认随机 10000–60000")
    p.add_argument("--mode", choices=MODES, help="指定首次安装模式，unsafe-raw 需在终端确认")
    p.add_argument("--entry", type=hostname, help="入口 IPv4 或域名")
    p.add_argument("--entry-port", type=port_number, help="入口端口，默认与本机一致")
    p.add_argument("--show", action="store_true", help="安装后在终端显示含密钥的配置")
    args = p.parse_args()
    action = args.action
    show = action == "info" or args.show
    if action != "install" and (args.port is not None or args.show or args.mode is not None):
        p.error("请只在安装时指定监听端口、安装选项或 --show。")
    if action not in ("install", "info") and (args.entry or args.entry_port):
        p.error("入口参数只能配合 install 或 info 使用。")
    if not show and (args.entry or args.entry_port):
        p.error("入口参数用于显示配置，请使用 info 或 --show。")
    if show and not sys.stdout.isatty():
        raise RuntimeError("为防止密钥写入日志，请在交互式 SSH 终端查看配置。")
    layout = service_layout()
    installed = layout in ("current", "legacy")
    if action == "uninstall":
        uninstall()
        return
    if action == "status":
        diagnose(layout)
        if layout == "absent":
            raise RuntimeError("请先安装或检查现有服务的配置路径。")
    if action == "install" and not installed:
        if layout == "readonly":
            raise RuntimeError("检测到已有文件，未覆盖。请选 3 查看配置或选 5 检查状态。")
        create(args.port or random_port(), args.mode)
        installed = True
    elif action == "install":
        print("检测到已有安装，保留原端口、密钥、配置和运行状态。")
    elif not installed and action not in ("info", "status"):
        raise RuntimeError("服务未通过识别，未操作同名服务。请选 5 检查状态。")
    if action == "info":
        print(f"配置文件  {CONF}")
        if not installed:
            print("仅查看磁盘上的配置，尚未确认运行中的服务使用这个文件。")
    port, mode, key = read_settings()
    if args.mode is not None and args.mode != mode:
        raise RuntimeError(f"已安装的模式为 {mode}，未修改。--mode 仅用于首次安装。")
    if args.port is not None and args.port != port:
        raise RuntimeError(f"已有安装使用端口 {port}，未修改。")
    if action == "info":
        # 即使服务已停止或 ss 不可用，仍可独立查看磁盘上的配置。
        print(f"配置端口 {port}   模式 {mode}")
        show_client(args, port, mode, key, installed)
        return
    control(action, port)
    if action == "stop":
        return
    ready = health(port)
    print(f"本机 IPv4 端口 {port}   TCP {'监听正常' if ready else '未就绪'}   模式 {mode}")
    if action == "install":
        print(f"客户端要使用相同模式。Surge 用 mode={mode}，Stash 用 mode: {mode}。")
        print(f"请放行 TCP {port}。选择 3 或执行 snell info 查看配置。")
        if args.show:
            show_client(args, port, mode, key, installed)
    if not ready and action == "status":
        # 保留命令行状态码，便于其他脚本判断服务是否就绪。
        raise SystemExit(3)
    if not ready:
        raise RuntimeError(f"服务未就绪。可执行 {COMMAND} start 或 systemctl status {SERVICE} --no-pager 检查。")

if __name__ == "__main__":
    import fcntl
    try:
        if sys.argv[1:] == ["_layout"]:
            print(service_layout())
            sys.exit(0)
        with open("/run/snell-server-installer.lock", "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("已有管理操作在运行，请稍后重试。")
            os.umask(0o077)
            main()
    except (configparser.Error, IndexError):
        sys.exit("配置文件格式错误，请检查 /etc/snell/snell-server.conf。")
    except (RuntimeError, OSError, ValueError, TypeError, KeyError, argparse.ArgumentTypeError, zipfile.BadZipFile) as e:
        sys.exit(f"错误：{e}")
    except KeyboardInterrupt:
        sys.exit("操作已中止。")
SNELL_V6_PY
    }

    # 明确指定操作时直接执行，兼容之前的命令行用法。
    case "${1:-}" in
        '') ;;
        menu) shift ;;
        -h|--help) run_snell_action "$@"; return ;;
        --*)
            if [[ ! -t 1 ]]; then
                save_snell_command
                run_snell_action install "$@"
                return
            fi ;;
        *)
            if [[ "$1" == install ]]; then save_snell_command; fi
            run_snell_action "$@"
            return ;;
    esac
    if [[ ! -t 1 ]] || ! { exec 3</dev/tty; } 2>/dev/null; then
        printf '菜单需要交互终端。通过 SSH 登录后请重试，或指定 install、status 等操作。\n' >&2
        return 1
    fi
    save_snell_command
    while true; do
        if [[ -x /usr/bin/python3 ]]; then
            layout=$(run_snell_action _layout 2>/dev/null) || layout=readonly
        elif [[ ! -e "$unit" && ! -e /etc/snell && ! -e /usr/local/bin/snell-server ]]; then
            layout=absent
        else
            layout=readonly
        fi
        if [[ "$layout" == absent ]]; then
            state='未安装'
        elif [[ "$layout" == current || "$layout" == legacy ]]; then
            active=$(systemctl is-active "$service" 2>/dev/null || true)
            case "$active" in
                active) state='运行中' ;;
                inactive) state='已停止' ;;
                failed) state='运行失败' ;;
                activating) state='启动中' ;;
                *) state='已安装，状态未知' ;;
            esac
            enabled=$(systemctl is-enabled "$service" 2>/dev/null || true)
            case "$enabled" in
                enabled) state+='  ·  开机自启' ;;
                disabled) state+='  ·  未开启自启' ;;
            esac
            if [[ "$layout" == legacy ]]; then state="旧版兼容  ·  $state"; fi
        else
            state='只读检查  ·  3 查看配置 / 5 查看状态'
        fi
        printf '\n  %s 管理菜单   ·   %s\n\n' "$title" "$state"
        printf '  1) 安装服务\n  2) 卸载服务\n  3) 查看配置（含密钥）\n  4) 重启服务\n'
        printf '  5) 查看状态\n  6) 启动服务\n  7) 停止服务\n  0) 退出\n\n'
        printf '请选择 [0-7] > '
        IFS= read -r choice <&3 || { printf '\n'; return 0; }
        case "$choice" in
            1) action=install ;;
            2) action=uninstall ;;
            3) action=info ;;
            4) action=restart ;;
            5) action=status ;;
            6) action=start ;;
            7) action=stop ;;
            0|q|Q|exit) return 0 ;;
            *) printf '选择无效，请输入 0 到 7。\n'; continue ;;
        esac
        options=()
        if [[ "$action" == install ]]; then options=("$@"); fi
        printf '\n'
        # 各操作会显示具体结果。取消或失败时回到菜单，不退出管理器。
        run_snell_action "$action" "${options[@]}" 3>&- || continue
    done
}

snell_manager "$@"
