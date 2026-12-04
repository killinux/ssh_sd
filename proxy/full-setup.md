# 经中转服务器把 Mac 当作 HTTP 代理：完整配置

一台 Windows 不能直接访问 Claude，家里的 Mac 可以。Mac 在路由器后面，没有公网 IP，所以借一台有公网 IP 的服务器中转：Mac 上跑一个 HTTP 代理，通过反向 SSH 隧道把它映射到服务器的本机端口；Windows 再用 SSH 把自己的本机端口转到服务器的那个端口。

```
Windows                         中转服务器                       Mac
127.0.0.1:8888 ══ ssh -L ══▶ localhost:8888 ══ ssh -R ══▶ 127.0.0.1:8888 (tinyproxy) ──▶ Claude
                                                   ▲
                                 Mac 主动连出去并保持连接，断线自动重连
```

三段都只监听各自的本机地址，代理端口不暴露到公网，Windows 到服务器、服务器到 Mac 的流量都在 SSH 里加密。

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP |
| `8888` | 代理端口，三台机器上用同一个数字。要换端口，文中所有 `8888` 一起换 |
| `tunnel` | 服务器上隧道专用的账号 |
| `~/.ssh/id_ed25519_relay` | Mac 上隧道专用的密钥 |
| `local.ssh-proxy-tunnel` | Mac 上代理隧道服务的名字 |

- 每一步都标了在哪台机器上执行。服务器上的命令以 root 身份运行。
- Mac 上的命令通过 shell 变量 `$SERVER_IP` 引用服务器地址，第 3 步会设置它。
- 本文不记录真实 IP、密码和密钥，这些内容也不要提交到仓库。

## 前提条件

本文建立在 [反向 SSH 隧道](../docs/reverse-ssh-tunnel.md) 的基础上，需要先做完那篇文档的第 2 到第 5 步，也就是已经具备：

- Mac 上有隧道专用密钥 `~/.ssh/id_ed25519_relay`。
- 服务器上有 `tunnel` 账号，它的 `authorized_keys` 里有上面那把密钥的公钥，`sshd_config` 里有 `Match User tunnel` 配置块。
- Mac 的 `~/.ssh/known_hosts` 里有服务器的主机密钥记录。

另外：

- Mac 能直接访问 Claude。执行 `curl -s -o /dev/null -w "%{http_code}\n" https://api.anthropic.com/`，输出 `404` 即可。
- Mac 上装了 Homebrew。
- 服务器和 Mac 的 8888 端口都没被占用。

## 第 1 步（Mac）：安装并配置 HTTP 代理

```bash
brew install tinyproxy

CONF=$(brew --prefix)/etc/tinyproxy/tinyproxy.conf
cp -n "$CONF" "$CONF.orig"

cat > "$CONF" <<EOF
Port 8888
Listen 127.0.0.1
Timeout 600
MaxClients 100
Allow 127.0.0.1
Allow ::1
DisableViaHeader Yes
LogLevel Connect
LogFile "$HOME/Library/Logs/tinyproxy.log"
ConnectPort 443
EOF

brew services start tinyproxy
```

| 设置 | 作用 |
|---|---|
| `Listen 127.0.0.1` | 只监听本机，局域网里的其他设备连不上 |
| `Allow 127.0.0.1`、`Allow ::1` | 只接受来自本机的请求。经隧道进来的连接在 Mac 看来来源是本机 |
| `ConnectPort 443` | HTTPS 走的是 CONNECT 隧道，这一项限制它只能连 443 端口，不能拿代理去连 SSH 之类的其他端口。普通 HTTP 请求不受这一项限制 |
| `DisableViaHeader Yes` | 不在请求里加 `Via` 头 |
| `LogLevel Connect` | 日志里记录每次连接的目标域名，方便排查 |

`brew services start` 会把 tinyproxy 装成用户级服务（`~/Library/LaunchAgents/sh.brew.tinyproxy.plist`），登录桌面后自动启动。

验证代理在监听并且能用：

```bash
lsof -nP -iTCP:8888 -sTCP:LISTEN
curl -s -o /dev/null -w "%{http_code}\n" -x http://127.0.0.1:8888 https://api.anthropic.com/
# 404
```

改过配置后用 `brew services restart tinyproxy` 生效。

## 第 2 步（服务器）：放行代理端口

`tunnel` 账号的密钥原来只允许监听 2222，要加上 8888：

```bash
F=/home/tunnel/.ssh/authorized_keys
cp -p $F $F.bak.$(date +%Y%m%d)
sed -i 's/permitlisten="localhost:2222"/permitlisten="localhost:2222",permitlisten="localhost:8888"/' $F
cut -c1-110 $F
```

改完后这一行的开头应该是：

```
restrict,port-forwarding,permitlisten="localhost:2222",permitlisten="localhost:8888",command="/bin/false" ssh-ed25519 ...
```

`authorized_keys` 是每次登录时读取的，不用重载 sshd，已经连着的隧道也不受影响。

## 第 3 步（Mac）：手动连一次，确认隧道能通

先设置服务器地址，把 `203.0.113.10` 换成实际的 IP：

```bash
SERVER_IP=203.0.113.10
```

```bash
ssh -NT -i ~/.ssh/id_ed25519_relay -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -R localhost:8888:127.0.0.1:8888 tunnel@$SERVER_IP
```

命令没有任何输出、一直挂着，就是连上了。如果报 `remote port forwarding failed for listen port 8888`，说明第 2 步没改对。

这时在服务器上测试：

```bash
ss -ltn | grep 8888
# LISTEN 0  128  127.0.0.1:8888  0.0.0.0:*
# LISTEN 0  128      [::1]:8888     [::]:*

curl -s -o /dev/null -w "%{http_code}\n" -x http://127.0.0.1:8888 https://api.anthropic.com/
# 404
```

只监听 `127.0.0.1` 和 `::1`，说明端口没有暴露到公网，云安全组不用放行 8888。确认后回到 Mac，按 Ctrl+C 结束这条命令。

## 第 4 步（Mac）：把隧道装成后台服务

在第 3 步的同一个终端里执行（要用到 `SERVER_IP` 变量）：

```bash
cat > ~/Library/LaunchAgents/local.ssh-proxy-tunnel.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.ssh-proxy-tunnel</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-NT</string>
    <string>-i</string><string>$HOME/.ssh/id_ed25519_relay</string>
    <string>-o</string><string>IdentitiesOnly=yes</string>
    <string>-o</string><string>BatchMode=yes</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=30</string>
    <string>-o</string><string>ServerAliveCountMax=3</string>
    <string>-o</string><string>ConnectTimeout=20</string>
    <string>-o</string><string>StrictHostKeyChecking=yes</string>
    <string>-o</string><string>UserKnownHostsFile=$HOME/.ssh/known_hosts</string>
    <string>-R</string><string>localhost:8888:127.0.0.1:8888</string>
    <string>tunnel@$SERVER_IP</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/ssh-proxy-tunnel.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/ssh-proxy-tunnel.log</string>
</dict>
</plist>
EOF

launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.ssh-proxy-tunnel.plist
launchctl print gui/$(id -u)/local.ssh-proxy-tunnel | grep -E 'state|pid'
```

看到 `state = running` 就是启动了。日志在 `~/Library/Logs/ssh-proxy-tunnel.log`，正常时是空的。各参数的含义和 [反向 SSH 隧道](../docs/reverse-ssh-tunnel.md) 第 6 步相同。

代理隧道是一个独立的服务，没有和原来 2222 的隧道（`local.ssh-relay-tunnel`）合并成一条连接。这样两条隧道互不影响：配置或重启代理隧道时，不会把正在用的 SSH 会话断掉；其中一个端口占不上，也不会连累另一个。

## 第 5 步（Mac）：保持在线

代理和隧道都是用户级服务，只有这个用户登录桌面之后才会运行，Mac 睡眠时也不工作。

- 关闭自动睡眠，并让 Mac 在断电恢复后自动开机：

  ```bash
  sudo pmset -a sleep 0 womp 1 autorestart 1
  ```

  用 `pmset -g | grep -E ' sleep|autorestart'` 查看当前值。显示器睡眠（`displaysleep`）不影响代理。

- Mac 重启后要有人登录桌面，服务才会起来。可以在“系统设置 → 用户与群组”里打开自动登录。开了 FileVault 的话不能自动登录，重启后必须有人在本机输入密码。

## 第 6 步（Windows）：连接并使用

开隧道：

```cmd
ssh -N -L 8888:127.0.0.1:8888 root@SERVER_IP
```

让 Claude Code 走代理，在 `C:\Users\用户名\.claude\settings.json` 里写入：

```json
{
  "env": {
    "HTTPS_PROXY": "http://127.0.0.1:8888",
    "HTTP_PROXY": "http://127.0.0.1:8888"
  }
}
```

详细步骤、登录方法、密钥登录和排错见 [windows-usage.md](windows-usage.md)。

## 验证

从外到内逐段检查，哪一段不通，问题就在那一段：

| 位置 | 命令 | 正常结果 |
|---|---|---|
| Mac：代理本身 | `curl -s -o /dev/null -w "%{http_code}\n" -x http://127.0.0.1:8888 https://api.anthropic.com/` | `404` |
| Mac：隧道服务 | `launchctl print gui/$(id -u)/local.ssh-proxy-tunnel \| grep state` | `state = running` |
| 服务器：端口 | `ss -ltn \| grep 8888` | 有 `127.0.0.1:8888` 和 `[::1]:8888` 两行 |
| 服务器：经隧道访问 | `curl -s -o /dev/null -w "%{http_code}\n" -x http://127.0.0.1:8888 https://api.anthropic.com/` | `404` |
| Windows：全链路 | `curl -s -o NUL -w "%{http_code}" -x http://127.0.0.1:8888 https://api.anthropic.com/` | `404` |

确认出口是 Mac 的网络，在服务器上执行：

```bash
curl -s -x http://127.0.0.1:8888 https://api.ipify.org; echo
```

输出应该是 Mac 所在网络的公网 IP，而不是服务器的 IP。

## 排错

常用命令：

| 目的 | 命令 |
|---|---|
| 看代理服务状态 | `brew services list \| grep tinyproxy` |
| 看代理日志（能看到每次连接的目标域名） | `tail -f ~/Library/Logs/tinyproxy.log` |
| 重启代理 | `brew services restart tinyproxy` |
| 看隧道服务状态 | `launchctl print gui/$(id -u)/local.ssh-proxy-tunnel` |
| 看隧道日志 | `tail -f ~/Library/Logs/ssh-proxy-tunnel.log` |
| 重启隧道 | `launchctl kickstart -k gui/$(id -u)/local.ssh-proxy-tunnel` |
| 服务器上看端口 | `ss -ltnp \| grep 8888` |
| 服务器上看登录日志 | `journalctl -u sshd --since "10 min ago" \| grep tunnel` |

常见问题：

| 现象 | 原因 | 处理 |
|---|---|---|
| 隧道日志里有 `remote port forwarding failed for listen port 8888` | 服务器的 `authorized_keys` 里没放行 8888；或服务器上的旧会话还占着端口 | 检查第 2 步；等 90 秒左右让服务器清理，仍不行就在服务器上执行 `pkill -u tunnel`，两条隧道都会自动重连 |
| 服务器上 8888 没人监听 | Mac 的隧道没连上 | 看 Mac 上的隧道状态和日志；确认 Mac 没睡眠、没断网 |
| 服务器上 8888 在监听，但 `curl` 输出 `000` | 隧道通了，Mac 上的 tinyproxy 没在运行 | `brew services restart tinyproxy`，再用 `lsof -nP -iTCP:8888 -sTCP:LISTEN` 确认 |
| 代理返回 `403 Access violation` | 请求的是 443 以外端口的 HTTPS 地址，被 `ConnectPort` 拦了 | 这是预期行为。确实需要别的端口，就在配置里再加一行 `ConnectPort 端口号` |
| Mac 重启后不通 | 没人登录桌面，用户级服务没启动 | 登录桌面，或打开自动登录 |
| 过一段时间就不通 | Mac 睡眠了 | 做第 5 步 |
| `launchctl bootstrap` 报 `Bootstrap failed: 5: Input/output error` | 服务已经加载过 | 先执行 `launchctl bootout gui/$(id -u)/local.ssh-proxy-tunnel` 再加载 |

Windows 一侧的问题见 [windows-usage.md](windows-usage.md)。

## 安全注意事项

- 代理本身没有密码。服务器上的任何本机用户，以及任何能 SSH 登录服务器的人，都能通过 `localhost:8888` 用 Mac 的网络访问外网。所以服务器的登录凭据要管好：用强密码，条件允许时只用密钥登录。
- 不要打开服务器的 `GatewayPorts`，不要在云安全组里放行 8888，也不要把 tinyproxy 的 `Listen` 改成 `0.0.0.0`。任何一项都会把一个没有密码的代理暴露出去。
- 给 Windows 配密钥时，用带 `permitopen` 和 `command="/bin/false"` 限制的写法（见 [windows-usage.md](windows-usage.md)），这样密钥泄露也只能用来连代理。
- 服务器上如果还有别的机器在用密码登录，关闭密码登录（`PasswordAuthentication no`）之前要先给每台机器配好密钥，否则它们会全部连不上。
- 密码和私钥不要写进文档，也不要提交到仓库。

## 卸载

Mac：

```bash
launchctl bootout gui/$(id -u)/local.ssh-proxy-tunnel
rm ~/Library/LaunchAgents/local.ssh-proxy-tunnel.plist

brew services stop tinyproxy
brew uninstall tinyproxy
```

服务器，去掉 8888 的放行：

```bash
sed -i 's/,permitlisten="localhost:8888"//' /home/tunnel/.ssh/authorized_keys
```

Windows：删掉 `settings.json` 里的 `env` 代理设置，关掉隧道窗口。配过密钥的话，再把服务器 `authorized_keys` 里对应的那一行删掉。
