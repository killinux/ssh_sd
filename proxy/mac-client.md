# Mac 客户端通过代理使用 Claude

客户端换成一台 Mac 时，整套方案照样成立：中转服务器和出口 Mac 两端什么都不用改，客户端只需要让 Claude Code 走 HTTP 代理。和 Windows 一样，有两种方式：

| 方式 | 客户端要做的 | 适合 |
|---|---|---|
| 公网代理（推荐先用这个） | 只在 `settings.json` 里填代理地址 | 想要最省事 |
| SSH 隧道 | 用 launchd 跑一条常驻的 SSH 隧道 | 客户端所在网络不可信，不想让代理密码和目标域名以明文经过它 |

在 Mac 上，SSH 隧道可以做成开机自动连接、断线重连的后台服务，比 Windows 方便得多，所以对隐私要求高时更推荐。

服务器和出口 Mac 的配置见 [full-setup.md](full-setup.md)，本文假设它们已经配好。整条链路的原理见 [how-it-works.md](how-it-works.md)。

## 约定

| 名称 | 含义 |
|---|---|
| 出口 Mac | 能直接访问 Claude 的那台 Mac，也就是 [full-setup.md](full-setup.md) 里配置的那台 |
| 客户端 Mac | 本文要配置的这台，它不能直接访问 Claude |
| `SERVER_IP` | 中转服务器的公网 IP |
| `23128` | 中转服务器上公网代理的端口 |
| `PROXY_USER`、`PROXY_PASS` | 公网代理的用户名和密码，在服务器上用 `grep ^BasicAuth /etc/tinyproxy/tinyproxy.conf` 查看 |

- 命令和配置里的这几项都要换成实际值。
- 不要拿出口 Mac 自己当客户端：它本来就能直连 Claude，绕服务器一圈回来只会更慢。
- 本文不记录真实 IP 和密码，它们也不要提交到仓库。

## 方式一：公网代理

### 第 1 步：验证代理

```bash
curl -sS -m 20 -o /dev/null -w "connect=%{http_connect} code=%{http_code}\n" -x http://PROXY_USER:PROXY_PASS@SERVER_IP:23128 https://api.anthropic.com/
```

输出 `connect=200 code=404` 就是通了（这个地址本身没有页面，能拿到 404 说明已经连到 Claude 的服务器）。其他结果看后面的排错。

`connect` 是代理对 CONNECT 请求的回应，`code` 是 Claude 服务器的回应。代理拒绝请求时（比如密码不对、出口断了），`code` 一律是 `000`，原因只能从 `connect` 的值和 curl 的报错里看出来。

### 第 2 步：让 Claude Code 走代理

```bash
mkdir -p ~/.claude
touch ~/.claude/settings.json
open -e ~/.claude/settings.json
```

文件是空的就写入：

```json
{
  "env": {
    "HTTPS_PROXY": "http://PROXY_USER:PROXY_PASS@SERVER_IP:23128",
    "HTTP_PROXY": "http://PROXY_USER:PROXY_PASS@SERVER_IP:23128"
  }
}
```

- 文件里已经有内容的话，不要整个覆盖，只在最外层的 `{ }` 里加上 `"env": { ... }` 这一段，和前后的项用逗号隔开。
- 这个设置只对 Claude Code 生效，不影响浏览器和其他程序。
- 不要把代理写进 `~/.zshrc` 的 `export HTTPS_PROXY=...`：那样终端里的所有程序都会走这个代理，代理密码也会出现在每个子进程的环境变量里。`~/.zshrc` 里已经有的话，删掉它。
- 不要设置 `NO_PROXY`，它会让指定的域名绕过代理直连。

### 第 3 步：登录 Claude

运行：

```bash
claude
```

首次启动会进入登录流程（也可以在里面输入 `/login`），终端里会显示一个登录网址，并尝试自动打开浏览器。

**不要在客户端 Mac 的浏览器里完成登录**：浏览器不走这个代理，打不开登录页，而且会直接暴露客户端的 IP。自动弹出的浏览器窗口直接关掉，把终端里的网址复制到能访问 Claude 的设备上打开（比如出口 Mac），登录并授权后，把网页显示的授权码粘贴回终端。

登录成功后凭据存在客户端 Mac 的钥匙串里，以后不用再登。

之后每次直接运行 `claude` 即可。

## 方式二：SSH 隧道（开机自动连接）

客户端 Mac 用 SSH 连到中转服务器，把本机的 `127.0.0.1:8888` 转到服务器本机的 `8888`，也就是出口 Mac 的隧道入口。不经过公网代理，也不需要代理密码。

```
客户端 Mac 127.0.0.1:8888 ══SSH══▶ 中转服务器 localhost:8888 ══SSH 隧道══▶ 出口 Mac:8888 ──▶ Claude
```

### 第 1 步（客户端 Mac）：生成专用密钥

```bash
ssh-keygen -t ed25519 -N '' -C claude-proxy-client -f ~/.ssh/id_ed25519_claude_proxy
cat ~/.ssh/id_ed25519_claude_proxy.pub
```

这把密钥没有口令，因为后台服务要在无人值守时自动连接。所以下一步要在服务器上把它的权限限制到最小。

### 第 2 步（服务器）：添加受限的公钥

把公钥追加到 root 的 `authorized_keys`，整条内容必须在同一行：

```bash
echo 'restrict,port-forwarding,permitopen="127.0.0.1:8888",command="/bin/false" ssh-ed25519 AAAA...第1步的公钥... claude-proxy-client' >> ~/.ssh/authorized_keys
```

| 选项 | 作用 |
|---|---|
| `restrict` | 先关掉终端、端口转发、agent 转发、X11 |
| `port-forwarding` | 只把端口转发重新放开 |
| `permitopen="127.0.0.1:8888"` | 只允许转发到服务器本机的 8888，转不到别的端口 |
| `command="/bin/false"` | 拿这把密钥请求执行命令时，只会运行 `/bin/false` |

只写 `restrict` 不够，它不拦执行命令，必须同时写 `command="/bin/false"`。这样即使客户端 Mac 上的私钥泄露，对方也只能用它连代理，拿不到服务器的 shell。

### 第 3 步（客户端 Mac）：手动连一次

先设置服务器地址，把 `203.0.113.10` 换成实际的 IP：

```bash
SERVER_IP=203.0.113.10
```

```bash
ssh -N -i ~/.ssh/id_ed25519_claude_proxy -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -L 127.0.0.1:8888:127.0.0.1:8888 root@$SERVER_IP
```

第一次连接会让你确认服务器的主机指纹，在服务器上用 `ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub` 查看并核对，一致后输入 `yes`。这一步不能跳过：后面的后台服务不会做交互确认，`~/.ssh/known_hosts` 里必须先有服务器的记录。

命令没有任何输出、一直挂着，就是连上了。另开一个终端验证：

```bash
curl -sS -m 20 -o /dev/null -w "connect=%{http_connect} code=%{http_code}\n" -x http://127.0.0.1:8888 https://api.anthropic.com/
# connect=200 code=404
```

确认后回到第一个终端，按 Ctrl+C 结束。

### 第 4 步（客户端 Mac）：装成后台服务

在第 3 步的同一个终端里执行（要用到 `SERVER_IP` 变量）：

```bash
mkdir -p ~/Library/LaunchAgents ~/Library/Logs
cat > ~/Library/LaunchAgents/local.claude-proxy-tunnel.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.claude-proxy-tunnel</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-N</string>
    <string>-i</string><string>$HOME/.ssh/id_ed25519_claude_proxy</string>
    <string>-o</string><string>IdentitiesOnly=yes</string>
    <string>-o</string><string>BatchMode=yes</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=30</string>
    <string>-o</string><string>ServerAliveCountMax=3</string>
    <string>-o</string><string>ConnectTimeout=20</string>
    <string>-o</string><string>StrictHostKeyChecking=yes</string>
    <string>-o</string><string>UserKnownHostsFile=$HOME/.ssh/known_hosts</string>
    <string>-L</string><string>127.0.0.1:8888:127.0.0.1:8888</string>
    <string>root@$SERVER_IP</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/claude-proxy-tunnel.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/claude-proxy-tunnel.log</string>
</dict>
</plist>
EOF

plutil -lint ~/Library/LaunchAgents/local.claude-proxy-tunnel.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.claude-proxy-tunnel.plist
launchctl print gui/$(id -u)/local.claude-proxy-tunnel | grep -E 'state|pid'
```

看到 `state = running` 就是启动了。日志在 `~/Library/Logs/claude-proxy-tunnel.log`，正常时是空的。

| 参数 | 作用 |
|---|---|
| `-L 127.0.0.1:8888:127.0.0.1:8888` | 本机 `127.0.0.1:8888` 收到的连接，经 SSH 转到服务器本机的 8888。前面写明 `127.0.0.1`，局域网里的其他设备就连不上这个端口 |
| `ExitOnForwardFailure=yes` | 本机 8888 被占用时直接退出，交给 launchd 重试，避免出现“连着但不通”的状态 |
| `ServerAliveInterval=30`、`ServerAliveCountMax=3` | 大约 90 秒收不到服务器回应就断开，然后重连。换网络、合盖再打开之后能自己恢复 |
| `BatchMode=yes` | 后台运行，不弹任何交互提示 |
| `StrictHostKeyChecking=yes` | 服务器的主机密钥对不上就拒绝连接 |
| `KeepAlive` | ssh 进程一退出，launchd 就把它重新拉起来 |
| `ThrottleInterval` | 连续失败时，最快每 15 秒重试一次 |

这是用户级服务，登录桌面后自动启动。

### 第 5 步：让 Claude Code 走隧道

`~/.claude/settings.json` 里写入：

```json
{
  "env": {
    "HTTPS_PROXY": "http://127.0.0.1:8888",
    "HTTP_PROXY": "http://127.0.0.1:8888"
  }
}
```

然后按方式一的第 3 步登录。之后每次直接运行 `claude` 即可。

## 隐私

| 谁 | 方式一（公网代理）能看到 | 方式二（SSH 隧道）能看到 |
|---|---|---|
| Claude 的服务器 | 出口 Mac 的公网 IP | 出口 Mac 的公网 IP |
| 出口 Mac | 来源只有 `127.0.0.1` | 来源只有 `127.0.0.1` |
| 中转服务器 | 连接期间能看到客户端的公网出口 IP，代理日志不记录 | 连接期间能看到；SSH 登录日志会记下客户端 IP |
| 客户端所在网络 | 你连了中转服务器；目标域名 `api.anthropic.com`；**代理用户名和密码（明文）** | 只能看到一条连到中转服务器的 SSH 连接 |

两种方式下，对话内容都是 Claude Code 和 Claude 之间端到端的 HTTPS 加密，中间各环节都看不到。

- 隧道或代理断了的时候，Claude Code 会直接报连接失败，不会改走直连。
- 会暴露客户端 IP 的情况：在客户端浏览器里直接访问 Claude；开了系统代理后用浏览器访问 Claude（浏览器的 WebRTC 功能可以绕过代理）；Claude Code 替你运行的少数命令不认 `HTTPS_PROXY`，会从客户端直连目标网站。
- 代理只隐藏 IP。Claude Code 会上报一些环境信息（比如操作系统类型），账号本身也是身份标识，代理改变不了这些。

## 其他程序走代理

Claude 桌面版和浏览器不读 `settings.json`，要用系统代理。

在“系统设置 → 网络 → 当前使用的网络 → 详细信息 → 代理”里打开“安全网页代理（HTTPS）”：

- 方式一：服务器填 `SERVER_IP`，端口填 `23128`，打开“代理服务器要求密码”，填上用户名和密码。
- 方式二：服务器填 `127.0.0.1`，端口填 `8888`，不用密码。

也可以用命令设置，`Wi-Fi` 换成 `networksetup -listallnetworkservices` 列出的实际网络名：

```bash
# 方式一
networksetup -setsecurewebproxy "Wi-Fi" SERVER_IP 23128 on PROXY_USER PROXY_PASS
# 方式二
networksetup -setsecurewebproxy "Wi-Fi" 127.0.0.1 8888
# 关闭
networksetup -setsecurewebproxystate "Wi-Fi" off
```

打开系统代理后，浏览器的所有 HTTPS 流量都会经过出口 Mac 出去，出口 Mac 的网络可能因此被网站风控。HTTPS 地址只能连 443 端口，其他端口会被代理拒绝。用完后关掉。

## 排错

方式一，按第 1 步验证命令的输出对照：

| 输出 | 原因 | 处理 |
|---|---|---|
| `connect=200 code=404` | 正常 | |
| `connect=407` | 没带用户名和密码。服务器上的 tinyproxy 升级到 1.11.3 以后，用户名或密码错误也返回 `407` | 检查地址里有没有 `PROXY_USER:PROXY_PASS@`，再到服务器上核对 `BasicAuth` 那一行 |
| `connect=401` | 用户名或密码错误（服务器上的 tinyproxy 1.11.2 这样返回） | 在服务器上核对 `BasicAuth` 那一行 |
| `connect=502` | 客户端到服务器是通的，但服务器本机的 8888 没人监听，也就是出口 Mac 的隧道断了 | 在出口 Mac 上检查隧道，见 [full-setup.md](full-setup.md) 的排错部分；最常见的原因是出口 Mac 睡眠或断网 |
| `connect=000`，报错 `Proxy CONNECT aborted` | 出口 Mac 的隧道是通的，但出口 Mac 上的 tinyproxy 没在运行 | 在出口 Mac 上执行 `brew services restart tinyproxy` |
| `connect=403` | 访问的是 443 以外端口的 HTTPS 地址 | 这是预期行为，代理只放行 443 |
| `connect=000`，报错 `Failed to connect` 或 `timed out` | 连不上服务器的 23128 端口 | 服务器上 `systemctl status tinyproxy` 看代理是否在运行；检查云平台安全组是否放行了 23128；客户端所在网络可能禁止访问外部非常用端口，这种情况改用方式二 |

方式二：

| 现象 | 原因 | 处理 |
|---|---|---|
| 日志里有 `Host key verification failed` | `known_hosts` 里没有服务器的记录，或服务器重装过 | 重做第 3 步的手动连接；服务器重装过的话，核对指纹后先执行 `ssh-keygen -R SERVER_IP` |
| 日志里有 `Permission denied (publickey)` | 服务器上没加公钥，或那一行写错了 | 检查服务器 `~/.ssh/authorized_keys` 里的那一行，整条必须在同一行 |
| 日志里有 `bind [127.0.0.1]:8888: Address already in use` | 本机 8888 被别的程序占用 | `lsof -nP -iTCP:8888 -sTCP:LISTEN` 找出占用的程序；或者把 `-L` 和 `settings.json` 里的本机端口一起换掉 |
| 验证命令报错 `Failed to connect to 127.0.0.1 port 8888` | 本机的隧道服务没在运行，8888 没人监听 | 看隧道状态和日志，命令见下面的“常用命令” |
| 验证命令报错 `Proxy CONNECT aborted`，隧道日志里有 `open failed: connect failed: Connection refused` | 客户端到服务器是通的，但服务器本机的 8888 没人监听，也就是出口 Mac 的隧道断了 | 在出口 Mac 上检查隧道 |
| 验证命令报错 `Proxy CONNECT aborted`，隧道日志里有 `administratively prohibited` | 转发的目标和服务器上 `permitopen` 写的不一致 | 两边都要是 `127.0.0.1:8888` |
| 验证命令报错 `Proxy CONNECT aborted`，隧道日志里没有上面两种报错 | 两段隧道都是通的，但出口 Mac 上的 tinyproxy 没在运行 | 在出口 Mac 上执行 `brew services restart tinyproxy` |
| `launchctl bootstrap` 报 `Bootstrap failed: 5: Input/output error` | 服务已经加载过 | 先执行 `launchctl bootout gui/$(id -u)/local.claude-proxy-tunnel` 再加载 |

常用命令：

| 目的 | 命令 |
|---|---|
| 看隧道状态 | `launchctl print gui/$(id -u)/local.claude-proxy-tunnel \| grep -E 'state\|pid'` |
| 看隧道日志 | `tail -f ~/Library/Logs/claude-proxy-tunnel.log` |
| 重启隧道 | `launchctl kickstart -k gui/$(id -u)/local.claude-proxy-tunnel` |

两种方式通用：

| 现象 | 原因 | 处理 |
|---|---|---|
| 验证通过，但 `claude` 连不上 | `settings.json` 没生效 | 检查文件路径和 JSON 格式（逗号、引号）；改完要重新启动 `claude` |
| 密码里有 `@`、`:`、`/` 之类的字符导致解析出错 | 这些字符在 URL 里有特殊含义 | 换一个只含字母和数字的密码 |

## 卸载

客户端 Mac：

```bash
# 方式二的隧道服务
launchctl bootout gui/$(id -u)/local.claude-proxy-tunnel
rm ~/Library/LaunchAgents/local.claude-proxy-tunnel.plist
rm ~/.ssh/id_ed25519_claude_proxy ~/.ssh/id_ed25519_claude_proxy.pub
```

再删掉 `~/.claude/settings.json` 里的 `env` 代理设置；设过系统代理的话把它关掉。

服务器（方式二）：删掉 root `authorized_keys` 里带 `claude-proxy-client` 的那一行：

```bash
sed -i '/claude-proxy-client/d' ~/.ssh/authorized_keys
```
