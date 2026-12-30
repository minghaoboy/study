# SS2022、Snell v6 与 Surge DNS 分流

在 Debian VPS 上安装 [SS2022](./ss2022.sh) 或 [Snell v6](./snell-v6.sh)。只想设置 DNS 分流，可以直接跳到 [Surge 模块](#surge-dns-模块)。

## 一键安装

适用于 **Debian 12 / 13**（amd64 或 arm64，使用 systemd）。以 `root` 登录 SSH，在 `/root` 目录下执行所选服务的命令。首次安装会随机生成密钥，并从 **10000–60000** 中选择可用端口。重复运行同一脚本会保留已有端口和密钥。

| 服务 | 默认配置 | 安装后需放行的入站端口 |
| --- | --- | --- |
| SS2022 | `2022-blake3-aes-256-gcm` | 实际监听端口的 TCP 和 UDP |
| Snell v6 | `mode=default`，仅 IPv4 | 实际监听端口的 TCP |

脚本不会修改防火墙。请按安装结果检查 VPS 防火墙和云端安全组，**只放行实际端口**。如果提示 `curl: command not found`，先执行 `apt-get update && apt-get install -y curl ca-certificates`。

### SS2022

```bash
curl -fsSL https://raw.githubusercontent.com/minghaoboy/study/main/ss2022.sh -o /root/ss2022.sh &&
  bash /root/ss2022.sh --show
```

### Snell v6

```bash
curl -fsSL https://raw.githubusercontent.com/minghaoboy/study/main/snell-v6.sh -o /root/snell-v6.sh &&
  bash /root/snell-v6.sh --show
```

> [!WARNING]
> `--show` 和 `info` 会显示密钥。请在自己的 SSH 终端查看，不要将输出、截图或导入链接发到公开仓库。

## 生成客户端配置

把 `example.com` 换成 VPS 的公网 IPv4 或域名。直连时默认使用脚本显示的监听端口。

**SS2022** · 生成 `ss://` 导入链接

```bash
bash /root/ss2022.sh info --entry example.com
```

**Snell v6** · 生成可粘贴到 Surge `[Proxy]` 段的节点配置

```bash
bash /root/snell-v6.sh info --entry example.com
```

### 端口转发示例

假设入口是 `entry.example.com:25000`，VPS 实际监听 `37621`。在转发平台将入口端口 `25000` 转到 VPS 的 `37621`，客户端填写入口地址和端口。下面以 SS2022 为例，使用时请替换域名和端口。

```bash
bash /root/ss2022.sh info --entry entry.example.com --entry-port 25000
```

Snell v6 使用相同参数，把脚本名换成 `snell-v6.sh` 即可。`info` 只生成客户端配置，不会改动监听端口或建立转发。

## 常用命令

| 操作 | SS2022 | Snell v6 |
| --- | --- | --- |
| 查看端口和状态 | `bash /root/ss2022.sh status` | `bash /root/snell-v6.sh status` |
| 查看密钥 | `bash /root/ss2022.sh info` | `bash /root/snell-v6.sh info` |
| 重启服务 | `systemctl restart ss2022` | `systemctl restart snell-server` |
| 查看最近 30 条日志 | `journalctl -u ss2022 -n 30 --no-pager` | `journalctl -u snell-server -n 30 --no-pager` |

## Surge DNS 模块

在 Surge 的 **模块** 页面选择 **安装新模块**，粘贴下面的网址，安装后启用。此模块可单独使用，无需安装上面的服务。

```text
https://raw.githubusercontent.com/minghaoboy/study/main/Surge-CN-DNS.sgmodule
```

[查看模块规则](./Surge-CN-DNS.sgmodule) · 共 237 个基础域名，含子域名共 474 条映射。淘宝、支付宝等使用 `223.5.5.5`，京东、微信、QQ 等使用 `119.29.29.29`。模块只调整 Surge 的本地 DNS 解析，保留原有直连和代理策略。
