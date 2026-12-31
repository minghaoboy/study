#!/bin/bash
# Managed CLI | ss2022 | systemd-menu-v1
# Debian 12/13 · SS2022 管理脚本
# bash 'ss2022(1).sh'                    打开菜单，以后直接输入 ss2022
# ss2022 install [--port PORT] [--entry HOST] [--entry-port PORT] [--show]
# ss2022 info [--entry HOST] [--entry-port PORT]
# ss2022 status | start | stop | restart | uninstall
# 首次安装随机选择 10000–60000 内的可用端口。已有安装保留原配置。
# 从 shadowsocks-rust 官方仓库下载并校验 SHA-256。

ss2022_manager() {
    set -euo pipefail
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    local command_name='ss2022' title='SS2022' service='ss2022.service'
    local shortcut="/usr/local/bin/$command_name" marker='# Managed CLI | ss2022 | systemd-menu-v1'
    local unit="/etc/systemd/system/$service"
    local choice action state active enabled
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
    save_ss2022_command() (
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
            declare -f ss2022_manager
            printf '%s\n' 'ss2022_manager "$@"'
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
    run_ss2022_action() {
        if [[ "$1" == install ]] && {
            ! /usr/bin/python3 -I -c 'import ssl, lzma, tarfile, fcntl, urllib.request' 2>/dev/null ||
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
        /usr/bin/python3 -I -X utf8 - "$@" <<'SS2022_PY'
import argparse
import base64
import errno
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
        raise RuntimeError("为防止密钥写入日志，请在交互式 SSH 窗口执行 ss2022 info。")
    method, key = config["method"], config["password"]
    print("\n以下含密钥，请勿截图或转发。")
    print(f"加密方式  {method}\n密钥      {key}")
    if entry:
        print(f"客户端    {entry}:{outside}")
        print(f"ss://{quote(method, safe='')}:{quote(key, safe='')}@{entry}:{outside}#SS2022")
    else:
        print("未指定入口。生成链接时使用 ss2022 info --entry 入口地址 --entry-port 入口端口")

# 识别本脚本及同系列旧版本创建的服务，拒绝同名的第三方程序。
COMMAND = "ss2022"
PRODUCT = "SS2022"
MANAGED_FILES = (CONF, CLIENT, BIN, UNIT)
MANAGED_DIRS = (HOME, LIB)

def installed_here():
    return (all(d.is_dir() and not d.is_symlink() for d in MANAGED_DIRS)
            and all(f.is_file() and not f.is_symlink() for f in MANAGED_FILES)
            and UNIT.read_bytes() == UNIT_TEXT.encode())

def require_service():
    if not installed_here():
        raise RuntimeError("没有找到本脚本管理的完整安装，未操作同名服务。")
    fragment = run("systemctl", "show", SERVICE, "-p", "FragmentPath", "--value")
    if fragment != str(UNIT):
        raise RuntimeError("systemd 实际加载的服务路径与脚本不一致，操作已取消。")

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
    p.add_argument("--entry", type=hostname, help="入口 IPv4 或域名")
    p.add_argument("--entry-port", type=port_number, help="入口端口，默认与本机一致")
    p.add_argument("--show", action="store_true", help="安装后在终端显示含密钥的配置")
    args = p.parse_args()
    action = args.action
    show = action == "info" or args.show
    if action != "install" and (args.port is not None or args.show):
        p.error("请只在安装时指定监听端口、安装选项或 --show。")
    if action not in ("install", "info") and (args.entry or args.entry_port):
        p.error("入口参数只能配合 install 或 info 使用。")
    if show and not sys.stdout.isatty():
        raise RuntimeError("为防止密钥写入日志，请在交互式 SSH 终端查看配置。")
    installed = installed_here()
    if action == "uninstall":
        uninstall()
        return
    if not installed:
        if action != "install":
            raise RuntimeError("没有找到本脚本管理的完整安装。请先安装或检查服务文件。")
        port = args.port or random_port()
        create(port, args.entry, args.entry_port or port)
    elif action == "install":
        print("检测到已有安装，保留原端口、密钥、配置和运行状态。")
    config = json.loads(CONF.read_text())
    ep = json.loads(CLIENT.read_text())
    port = port_number(str(config["server_port"]), 1024)
    entry = args.entry or ep["entry"]
    outside = args.entry_port or ep["entry_port"]
    if installed and (args.entry or args.entry_port):
        print("本次指定的入口仅用于显示，不改已保存的参数。")
    if args.port is not None and args.port != port:
        raise RuntimeError(f"已有安装使用端口 {port}，未修改。")
    control(action, port)
    if action == "stop":
        return
    if action == "status":
        status_line()
    ready = health(port)
    print(f"本机 IPv4 端口 {port}   TCP + UDP {'监听正常' if ready else '未全部就绪'}")
    if entry:
        print(f"请确认 {entry}:{outside} 已转发到本机端口 {port}（TCP 和 UDP）。")
    if show:
        show_info(config, entry, outside)
    elif action == "install":
        print("请放行上述端口的 TCP 和 UDP。选择 3 或执行 ss2022 info 查看密钥。")
    if not ready and action == "status":
        # 保留命令行状态码，便于其他脚本判断服务是否就绪。
        raise SystemExit(3)
    if not ready and action != "info":
        raise RuntimeError(f"服务未就绪。可执行 {COMMAND} start 或 systemctl status {SERVICE} --no-pager 检查。")

if __name__ == "__main__":
    import fcntl
    try:
        with open("/run/ss2022-installer.lock", "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("已有管理操作在运行，请稍后重试。")
            os.umask(0o077)
            main()
    except (RuntimeError, OSError, ValueError, TypeError, KeyError, argparse.ArgumentTypeError, tarfile.TarError) as e:
        sys.exit(f"错误：{e}")
    except KeyboardInterrupt:
        sys.exit("操作已中止。")
SS2022_PY
    }

    # 明确指定操作时直接执行，兼容之前的命令行用法。
    case "${1:-}" in
        '') ;;
        menu) shift ;;
        -h|--help) run_ss2022_action "$@"; return ;;
        --*)
            if [[ ! -t 1 ]]; then
                save_ss2022_command
                run_ss2022_action install "$@"
                return
            fi ;;
        *)
            if [[ "$1" == install ]]; then save_ss2022_command; fi
            run_ss2022_action "$@"
            return ;;
    esac
    if [[ ! -t 1 ]] || ! { exec 3</dev/tty; } 2>/dev/null; then
        printf '菜单需要交互终端。通过 SSH 登录后请重试，或指定 install、status 等操作。\n' >&2
        return 1
    fi
    save_ss2022_command
    while true; do
        if [[ -L "$unit" || ( -e "$unit" && ! -f "$unit" ) ]]; then
            state='服务路径冲突'
        elif [[ ! -f "$unit" ]]; then
            state='未安装'
        elif [[ "$(head -n 1 "$unit")" != '# Managed by ss2022.sh' ]]; then
            state='发现其他同名服务'
        else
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
        run_ss2022_action "$action" "${options[@]}" 3>&- || continue
    done
}

ss2022_manager "$@"
