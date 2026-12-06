# 安装：经中转服务器把 Mac 当作访问 Claude 的出口

客户端 Mac 不能直接访问 Claude，家里的出口 Mac 可以。两台都没有公网 IP，所以借一台有公网 IP 的中转服务器：

- 出口 Mac 上跑一个只监听本机的 HTTP 代理，用反向 SSH 隧道映射到服务器的 `localhost:8888`。
- 服务器上跑一个带密码的 HTTP 代理，对公网开放 `23128`，收到的请求全部转给 `localhost:8888`。
- 客户端 Mac 只要让 Claude Code 走服务器的 `23128`，见 [usage.md](usage.md)。

```
客户端 Mac                 中转服务器                                     出口 Mac
Claude Code ──HTTP 代理──▶ :23128 tinyproxy（带密码）
                                │ Upstream
                                ▼
                          localhost:8888 ══反向 SSH 隧道══▶ 127.0.0.1:8888 tinyproxy ──▶ Claude
                                               ▲
                                出口 Mac 主动连出去，断线自动重连
```

Claude 看到的是出口 Mac 的 IP。对话内容在客户端和 Claude 之间端到端加密，两个代理只转发。

## 约定

| 名称 | 含义 |
|---|---|
| 出口 Mac | 能直接访问 Claude 的那台 Mac |
| `SERVER_IP` | 中转服务器的公网 IP |
| `8888` | 出口 Mac 上代理的端口，也是它在服务器本机的映射端口 |
| `23128` | 服务器上对公网开放的代理端口 |
| `tunnel` | 服务器上隧道专用的账号 |

- 每一步都标了在哪台机器上执行。
- 服务器上的命令以 root 身份运行。示例按 RHEL 系写，Rocky Linux 9 和 CentOS Stream 9 都实测过。
- 出口 Mac 要能直接访问 Claude：`curl -s -o /dev/null -w "%{http_code}\n" https://api.anthropic.com/` 输出 `404`。出口 Mac 上要装好 Homebrew。
- 真实 IP、密码和密钥不要写进仓库。

## 第 1 步（出口 Mac）：安装 HTTP 代理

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
curl -s -o /dev/null -w "%{http_code}\n" -x http://127.0.0.1:8888 https://api.anthropic.com/
# 404
```

- `Listen 127.0.0.1`、`Allow`：只接受本机连接。经隧道进来的连接，在出口 Mac 看来也来自本机。
- `ConnectPort 443`：HTTPS 只放行 443 端口。
- `LogLevel Connect`：日志里记录每次连接的目标域名，方便排查。
- 改过配置后，用 `brew services restart tinyproxy` 生效。

## 第 2 步（出口 Mac）：生成隧道密钥

已经有 `~/.ssh/id_ed25519_relay` 的话，跳过这一步。

```bash
ssh-keygen -t ed25519 -N '' -C mac-relay -f ~/.ssh/id_ed25519_relay
cat ~/.ssh/id_ed25519_relay.pub
```

这把密钥没有口令，因为隧道要在无人值守时自动连接。下一步会在服务器上把它的权限限制到最小。

## 第 3 步（服务器）：创建隧道账号

`echo` 那一行里的公钥，换成第 2 步输出的那一行：

```bash
id tunnel >/dev/null 2>&1 || useradd -m -s /usr/sbin/nologin -c "reverse ssh tunnel" tunnel
usermod -p '*' tunnel
install -d -m 700 -o tunnel -g tunnel /home/tunnel/.ssh
echo 'restrict,port-forwarding,permitlisten="localhost:8888",command="/bin/false" ssh-ed25519 AAAA...出口 Mac 的隧道公钥... mac-relay' >> /home/tunnel/.ssh/authorized_keys
chown tunnel:tunnel /home/tunnel/.ssh/authorized_keys
chmod 600 /home/tunnel/.ssh/authorized_keys

if ! grep -q '^Match User tunnel' /etc/ssh/sshd_config; then
  cp -p /etc/ssh/sshd_config /etc/ssh/sshd_config.bak.$(date +%Y%m%d-%H%M%S)
  cat >> /etc/ssh/sshd_config <<'EOF'

# Reverse SSH tunnel account
Match User tunnel
    ClientAliveInterval 30
    ClientAliveCountMax 3
    AllowTcpForwarding remote
    PasswordAuthentication no
    PermitTTY no
    X11Forwarding no
    AllowAgentForwarding no
EOF
fi
sshd -t && systemctl reload sshd
```

- 公钥前面的选项限制这把密钥只能在服务器上监听 `localhost:8888`，拿不到 shell。出口 Mac 的私钥泄露，对方也只能占用这一个端口。
- 同一把密钥还用于远程 SSH 登录的 2222 隧道（见 [docs/reverse-ssh-tunnel.md](../docs/reverse-ssh-tunnel.md)）的话，一把密钥只写一行，选项写成 `permitlisten="localhost:2222",permitlisten="localhost:8888"`。
- `ClientAliveInterval 30`、`ClientAliveCountMax 3`：出口 Mac 断网后留下的旧会话，服务器大约 90 秒内清掉。不加的话，重连时 8888 还被旧会话占着。
- `sshd -t` 检查配置语法，通过了才重载，重载不会断开已有的连接。报错的话，用备份的 `sshd_config.bak.*` 还原。
- 服务器开着 SELinux、公钥登录被拒时，执行 `restorecon -R /home/tunnel/.ssh`。Debian / Ubuntu 上服务名是 `ssh`。

## 第 4 步（出口 Mac）：手动连一次

先设置服务器地址。第 5 步也要用这个变量，所以两步在同一个终端里执行：

```bash
SERVER_IP=203.0.113.10   # 换成实际的 IP
ssh -NT -i ~/.ssh/id_ed25519_relay -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -R localhost:8888:127.0.0.1:8888 tunnel@$SERVER_IP
```

第一次连接会让你确认服务器的主机指纹。在服务器上用 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 查看，一致后输入 `yes`。后台服务不会做交互确认，所以这一步不能跳过。

命令没有任何输出、一直挂着，就是连上了。这时在服务器上看：

```bash
ss -ltn | grep 8888
# LISTEN 0  128  127.0.0.1:8888  0.0.0.0:*
# LISTEN 0  128      [::1]:8888     [::]:*
```

只监听 `127.0.0.1` 和 `::1`，说明 8888 没有暴露到公网。确认后回到出口 Mac，按 Ctrl+C 结束。

## 第 5 步（出口 Mac）：把隧道装成后台服务

```bash
mkdir -p ~/Library/LaunchAgents ~/Library/Logs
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

plutil -lint ~/Library/LaunchAgents/local.ssh-proxy-tunnel.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.ssh-proxy-tunnel.plist
launchctl print gui/$(id -u)/local.ssh-proxy-tunnel | grep -E 'state|pid'
```

看到 `state = running` 就是启动了。日志在 `~/Library/Logs/ssh-proxy-tunnel.log`，正常时是空的。

| 参数 | 作用 |
|---|---|
| `ExitOnForwardFailure=yes` | 8888 没占上就退出，交给 launchd 重试，避免出现“连着但不通”的状态 |
| `ServerAliveInterval=30`、`ServerAliveCountMax=3` | 大约 90 秒收不到服务器回应就断开，然后重连 |
| `BatchMode=yes`、`StrictHostKeyChecking=yes` | 后台运行，不弹任何提示；服务器的主机密钥对不上就拒绝连接 |
| `KeepAlive`、`ThrottleInterval` | ssh 一退出，launchd 就重新拉起，最快每 15 秒一次 |

## 第 6 步（出口 Mac）：保持在线

代理和隧道都是用户级服务，出口 Mac 要开着、联着网、有人登录着桌面。

```bash
sudo pmset -a sleep 0 womp 1 autorestart 1
```

这条命令关闭自动睡眠，并让 Mac 在断电恢复后自动开机。Mac 重启后要有人登录桌面，服务才会起来。可以在“系统设置 → 用户与群组”里打开自动登录；开了 FileVault 的话不能自动登录。

## 第 7 步（服务器）：搭建带密码的公网代理

安装 tinyproxy，它在 EPEL 里：

```bash
dnf -y install epel-release || dnf -y install https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm
dnf -y install tinyproxy
```

CentOS Stream 9 的有些镜像里找不到 `epel-release`，这时会改用 `||` 后面的官方地址安装。

在国内的服务器上，EPEL 的官方源可能慢到装不上。腾讯云的机器可以临时改用内网镜像：

```bash
dnf -y --disablerepo="epel*" \
  --repofrompath=epel-tx,https://mirrors.tencentyun.com/epel/9/Everything/x86_64/ \
  --setopt=epel-tx.gpgcheck=1 --setopt=epel-tx.gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-EPEL-9 \
  install tinyproxy
```

生成随机的用户名和密码，写入配置并启动：

```bash
C=/etc/tinyproxy/tinyproxy.conf
cp -n $C $C.orig
U=u$(tr -dc a-z0-9 </dev/urandom | head -c 8)
P=$(tr -dc A-Za-z0-9 </dev/urandom | head -c 32)

cat > $C <<EOF
User tinyproxy
Group tinyproxy
Port 23128
Timeout 600
MaxClients 50
DefaultErrorFile "/usr/share/tinyproxy/default.html"
LogLevel Warning
BasicAuth $U $P
ConnectPort 443
DisableViaHeader Yes
Upstream http 127.0.0.1:8888
EOF
chown root:tinyproxy $C
chmod 640 $C

systemctl enable --now tinyproxy
systemctl restart tinyproxy
grep ^BasicAuth $C
```

最后一行输出的就是客户端要用的用户名和密码。

| 设置 | 作用 |
|---|---|
| 不写 `Listen` 和 `Allow` | 监听所有地址、接受任何来源，全靠密码保护 |
| `BasicAuth` | 必须带用户名和密码。密码只用字母和数字，因为它要写进网址 |
| `Upstream http 127.0.0.1:8888` | 所有请求都转给出口 Mac 的隧道，服务器自己不直接访问外网 |
| `ConnectPort 443` | HTTPS 只放行 443 端口 |
| `LogLevel Warning` | 不记录每次连接，服务器上不留客户端的 IP |
| `chmod 640` | 配置里有明文密码，只让 root 和 tinyproxy 读 |

在云平台的安全组里放行 TCP `23128`。服务器开了 firewalld 的话，还要执行：

```bash
firewall-cmd --permanent --add-port=23128/tcp && firewall-cmd --reload
```

## 验证

在服务器上测试：

```bash
C=/etc/tinyproxy/tinyproxy.conf
U=$(awk '/^BasicAuth/{print $2}' $C); P=$(awk '/^BasicAuth/{print $3}' $C)
curl -s -o /dev/null -w "%{http_connect}\n" -x http://127.0.0.1:23128 https://api.anthropic.com/
# 407（没带密码，被拒）
curl -s -o /dev/null -w "connect=%{http_connect} code=%{http_code}\n" -x http://$U:$P@127.0.0.1:23128 https://api.anthropic.com/
# connect=200 code=404（通了）
curl -s -x http://$U:$P@127.0.0.1:23128 https://api.ipify.org; echo
# 应该是出口 Mac 所在网络的公网 IP，而不是服务器的
```

然后在任意一台外网的机器上，按 [usage.md](usage.md) 的第 1 步验证，确认从外面能连上 23128。

## 排错

| 现象 | 原因 | 处理 |
|---|---|---|
| 出口 Mac 的隧道日志里有 `remote port forwarding failed for listen port 8888` | 服务器上没放行 8888，或旧会话还占着端口 | 检查第 3 步那一行；等 90 秒左右，仍不行就在服务器上执行 `pkill -u tunnel`，隧道会自动重连 |
| 服务器上 8888 没人监听（客户端看到 `connect=502`） | 出口 Mac 的隧道没连上 | 在出口 Mac 上看隧道状态和日志；确认它没睡眠、没断网、有人登录着 |
| 8888 在监听，但请求被断开（客户端看到 `Proxy CONNECT aborted`） | 出口 Mac 上的 tinyproxy 没在运行 | 在出口 Mac 上执行 `brew services restart tinyproxy` |
| 外面连不上 23128，服务器本机能连 | 安全组或防火墙没放行 | 安全组放行 TCP 23128；开了 firewalld 的话也要放行 |
| `launchctl bootstrap` 报 `Bootstrap failed: 5: Input/output error` | 服务已经加载过 | 先执行 `launchctl bootout gui/$(id -u)/local.ssh-proxy-tunnel`，再加载 |

常用命令：

| 目的 | 命令 |
|---|---|
| 出口 Mac：代理状态和日志 | `brew services list \| grep tinyproxy`、`tail -f ~/Library/Logs/tinyproxy.log` |
| 出口 Mac：隧道状态和日志 | `launchctl print gui/$(id -u)/local.ssh-proxy-tunnel \| grep state`、`tail -f ~/Library/Logs/ssh-proxy-tunnel.log` |
| 出口 Mac：重启隧道 | `launchctl kickstart -k gui/$(id -u)/local.ssh-proxy-tunnel` |
| 服务器：看端口 | `ss -ltnp \| grep -E '8888\|23128'` |
| 服务器：公网代理状态和日志 | `systemctl status tinyproxy`、`journalctl -u tinyproxy -n 50` |

## 安全

- **公网代理的密码是它唯一的保护。** 23128 对整个公网开放，一定会被扫到，所以要用随机生成的长密码。密码泄露了，别人就能用出口 Mac 的 IP 上网。换密码时，重新执行第 7 步里生成密码和写配置的那段，再更新客户端的 `settings.json`。
- **8888 永远不要对公网开放。** 它没有密码。不要打开服务器的 `GatewayPorts`，不要在安全组里放行 8888，也不要把出口 Mac 上 tinyproxy 的 `Listen` 改成 `0.0.0.0`。
- **服务器是整套方案的要害。** 代理密码明文存在服务器上。root 要用强密码，最好只允许密钥登录。

## 卸载

出口 Mac：

```bash
launchctl bootout gui/$(id -u)/local.ssh-proxy-tunnel
rm ~/Library/LaunchAgents/local.ssh-proxy-tunnel.plist
brew services stop tinyproxy
brew uninstall tinyproxy
```

服务器：

```bash
systemctl disable --now tinyproxy
dnf -y remove tinyproxy
```

再删掉 `/home/tunnel/.ssh/authorized_keys` 里出口 Mac 的那一行。如果这把密钥还用于 2222 隧道，只删掉那一行里的 `permitlisten="localhost:8888",`，不要删整行。最后到安全组里删掉 23128 的放行规则。
