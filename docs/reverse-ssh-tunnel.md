# 用反向 SSH 隧道远程访问内网里的 Mac

Mac 放在家里的路由器后面，没有公网 IP，路由器上又不方便配端口转发时，可以借一台有公网 IP 的服务器中转：Mac 主动连到服务器并保持连接，让服务器在自己身上开一个端口，其他电脑通过这个端口就能 SSH 到 Mac。路由器不需要任何配置。

```
其他电脑 ──ssh──▶ 中转服务器 ──▶ 服务器的 localhost:2222 ══隧道══▶ Mac 的 22 端口
                      ▲
Mac ──── ssh -R ──────┘    Mac 主动连出去并保持连接，断线自动重连
```

如果能配路由器端口转发，或者愿意装 Tailscale 这类组网工具，就用不着这套方案。

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP |
| `MAC_USER` | Mac 上的登录用户名 |
| `2222` | 服务器上的隧道端口，只监听服务器本机。要换端口，文中所有 `2222` 一起换 |
| `tunnel` | 服务器上隧道专用的账号 |
| `local.ssh-relay-tunnel` | Mac 上隧道服务的名字 |

- `SERVER_IP` 和 `MAC_USER` 出现在配置文件里时，要手动换成实际值。Mac 上的命令通过 shell 变量 `$SERVER_IP` 引用服务器地址，第 5 步会设置它。
- 每一步都标了在哪台机器上执行。服务器上的命令以 root 身份运行。
- 本文不记录真实 IP、密码和密钥，这些内容也不要提交到仓库。

前提条件：

- 服务器的 OpenSSH 不低于 7.8（`ssh -V`），并且没有禁用端口转发（`sshd -T | grep -i allowtcpforwarding` 的结果不是 `no`）。
- 服务器的 2222 端口没被占用（`ss -ltn | grep 2222` 没有输出）。
- Mac 能访问服务器的 SSH 端口。

## 第 1 步（Mac）：打开远程登录

系统设置 → 通用 → 共享 → 打开“远程登录”。确认 SSH 已经在监听：

```bash
nc -z 127.0.0.1 22 && echo "SSH 已开启"
```

## 第 2 步（Mac）：生成隧道专用密钥

```bash
ssh-keygen -t ed25519 -N '' -C mac-relay -f ~/.ssh/id_ed25519_relay
cat ~/.ssh/id_ed25519_relay.pub
```

这把密钥没有口令，因为隧道要在无人值守时自动连接。所以下一步要在服务器上把它的权限限制到最小。

## 第 3 步（服务器）：创建隧道账号

```bash
useradd -m -s /usr/sbin/nologin -c "reverse ssh tunnel" tunnel
usermod -p '*' tunnel
install -d -m 700 -o tunnel -g tunnel /home/tunnel/.ssh

# 把 ssh-ed25519 开头的那一段换成第 2 步输出的公钥，整条内容必须在同一行
cat > /home/tunnel/.ssh/authorized_keys <<'EOF'
restrict,port-forwarding,permitlisten="localhost:2222",command="/bin/false" ssh-ed25519 AAAA...第2步的公钥... mac-relay
EOF
chown tunnel:tunnel /home/tunnel/.ssh/authorized_keys
chmod 600 /home/tunnel/.ssh/authorized_keys
```

公钥前面的选项决定了这把密钥能做什么：

| 选项 | 作用 |
|---|---|
| `restrict` | 先关掉全部能力：终端、端口转发、agent 转发、X11 |
| `port-forwarding` | 只把端口转发重新放开 |
| `permitlisten="localhost:2222"` | 反向转发只允许监听服务器本机的 2222 |
| `command="/bin/false"` | 有人拿这把密钥请求执行命令时，只会运行 `/bin/false` |

这样即使 Mac 上的私钥泄露，对方也只能占用服务器的 2222 端口，拿不到服务器的 shell。

`usermod -p '*'` 让账号没有可用的密码，同时不会被当成“已锁定”而拒绝公钥登录。

如果服务器开着 SELinux，后面公钥登录被拒时，执行 `restorecon -R /home/tunnel/.ssh`。

## 第 4 步（服务器）：给隧道账号加 sshd 设置

```bash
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

sshd -t && systemctl reload sshd
```

- `Match` 块要放在文件末尾。它后面的设置只对匹配的用户生效，直到下一个 `Match` 或文件结束。
- `ClientAliveInterval` 和 `ClientAliveCountMax` 是关键设置。Mac 断网时旧连接不会正常关闭，服务器默认不做检测，旧会话会一直占着 2222 端口，Mac 重连时就会报端口转发失败。加上之后，服务器大约 90 秒内会清掉死连接。
- `sshd -t` 检查配置语法，通过了才重载。重载不会断开已有的连接。
- Debian / Ubuntu 上服务名是 `ssh`，命令换成 `systemctl reload ssh`。

确认这些设置只对 `tunnel` 生效：

```bash
sshd -T -C user=tunnel,host=localhost,addr=127.0.0.1 | grep -Ei '^(clientaliveinterval|allowtcpforwarding|passwordauthentication) '
# clientaliveinterval 30
# passwordauthentication no
# allowtcpforwarding remote
```

## 第 5 步（Mac）：手动连一次，确认隧道能通

先设置服务器地址，把 `203.0.113.10` 换成实际的 IP：

```bash
SERVER_IP=203.0.113.10
```

然后手动建立隧道：

```bash
ssh -NT -i ~/.ssh/id_ed25519_relay -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -R localhost:2222:127.0.0.1:22 tunnel@$SERVER_IP
```

第一次连接会让你确认服务器的主机指纹，核对后输入 `yes`。指纹在服务器上用 `ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub` 查看。这一步不能跳过：后面的后台服务不会做交互确认，Mac 的 `~/.ssh/known_hosts` 里必须先有服务器的记录。

命令没有任何输出、一直挂着，就是连上了。这时在服务器上能看到端口：

```bash
ss -ltnp | grep 2222
# LISTEN 0  128  127.0.0.1:2222  0.0.0.0:*  users:(("sshd",...))
# LISTEN 0  128      [::1]:2222     [::]:*  users:(("sshd",...))
```

只监听 `127.0.0.1` 和 `::1`，说明端口没有暴露到公网，云安全组也不用放行 2222。确认后回到 Mac，按 Ctrl+C 结束这条命令。

## 第 6 步（Mac）：装成后台服务，自动连接、断线重连

在第 5 步的同一个终端里执行（要用到 `SERVER_IP` 变量）：

```bash
mkdir -p ~/Library/LaunchAgents
cat > ~/Library/LaunchAgents/local.ssh-relay-tunnel.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.ssh-relay-tunnel</string>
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
    <string>-R</string><string>localhost:2222:127.0.0.1:22</string>
    <string>tunnel@$SERVER_IP</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/ssh-relay-tunnel.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/ssh-relay-tunnel.log</string>
</dict>
</plist>
EOF
```

launchd 不会展开 `~`，所以文件里写的是绝对路径，上面的命令用 `$HOME` 自动填好。加载并查看状态：

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.ssh-relay-tunnel.plist
launchctl print gui/$(id -u)/local.ssh-relay-tunnel | grep -E 'state|pid'
```

看到 `state = running` 就是启动了。日志在 `~/Library/Logs/ssh-relay-tunnel.log`，正常时是空的。

几个参数的作用：

| 参数 | 作用 |
|---|---|
| `-NT` | 不执行远程命令、不分配终端，只做转发 |
| `-R localhost:2222:127.0.0.1:22` | 让服务器监听自己的 2222，转到 Mac 的 22 端口 |
| `ExitOnForwardFailure=yes` | 端口没占上就直接退出，交给 launchd 重试，避免出现“连着但不通”的状态 |
| `ServerAliveInterval=30`、`ServerAliveCountMax=3` | 大约 90 秒收不到服务器回应就断开，然后重连 |
| `BatchMode=yes` | 后台运行，不弹任何交互提示 |
| `StrictHostKeyChecking=yes` | 服务器的主机密钥对不上就拒绝连接 |
| `KeepAlive` | ssh 进程一退出，launchd 就把它重新拉起来 |
| `ThrottleInterval` | 连续失败时，最快每 15 秒重试一次 |

## 第 7 步（Mac）：开机自启和防睡眠

上一步装的是用户级服务（LaunchAgent），只有这个用户登录桌面之后才会运行。Mac 没开自动登录的话，重启后隧道起不来，人在外面就连不上了。把它改成系统级服务（LaunchDaemon），开机就启动，不需要有人登录：

```bash
LABEL=local.ssh-relay-tunnel
AGENT=~/Library/LaunchAgents/$LABEL.plist
DAEMON=/Library/LaunchDaemons/$LABEL.plist

sudo cp "$AGENT" "$DAEMON"
sudo /usr/libexec/PlistBuddy -c "Add :UserName string $(whoami)" "$DAEMON"
sudo chown root:wheel "$DAEMON"
sudo chmod 644 "$DAEMON"

launchctl bootout gui/$(id -u)/$LABEL
rm "$AGENT"
sudo launchctl bootstrap system "$DAEMON"
sudo launchctl print system/$LABEL | grep -E 'state|pid'
```

- `UserName` 让服务以普通用户的身份运行，而不是 root。
- 要先停掉并删除用户级服务，否则两个实例会抢同一个 2222 端口。

关闭自动睡眠（睡眠后隧道会断），并让 Mac 在断电恢复后自动开机：

```bash
sudo pmset -a sleep 0 womp 1 autorestart 1
```

如果开了 FileVault（`fdesetup status` 查看），重启后要先有人在本机输入密码解锁磁盘，隧道才会启动。

## 第 8 步：让服务器能直接登录 Mac（可选）

做完这一步，在服务器上执行 `ssh mac` 就能进 Mac。代价是服务器上会有一把能登录 Mac 的密钥，**服务器被攻破就等于 Mac 被攻破**。如果只需要从自己的电脑连 Mac，可以跳过这一步，只做第 9 步。

在服务器上生成专用密钥，并添加 `mac` 这个别名（把 `MAC_USER` 换成 Mac 的用户名）：

```bash
ssh-keygen -t ed25519 -N '' -C relay-to-mac -f ~/.ssh/id_ed25519_mac
cat ~/.ssh/id_ed25519_mac.pub

cat >> ~/.ssh/config <<'EOF'
Host mac
    HostName localhost
    Port 2222
    User MAC_USER
    IdentityFile ~/.ssh/id_ed25519_mac
    IdentitiesOnly yes
    HostKeyAlias mac-mini
EOF
chmod 600 ~/.ssh/config
```

在 Mac 上把服务器的公钥加进 `authorized_keys`，前面带上来源限制：

```bash
echo 'from="127.0.0.1,::1" ssh-ed25519 AAAA...服务器的公钥... relay-to-mac' >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
```

再在 Mac 上取出自己的主机公钥：

```bash
cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub
```

把输出写进服务器的 `known_hosts`，名字用 `mac-mini`：

```bash
echo "mac-mini ssh-ed25519 AAAA...Mac的主机公钥..." >> ~/.ssh/known_hosts
```

然后在服务器上测试：

```bash
ssh mac
```

- `from="127.0.0.1,::1"`：经隧道进来的连接，在 Mac 看来来源地址是本机，所以这把密钥只能经隧道使用。
- `HostKeyAlias mac-mini`：连接目标写的是 `localhost`，用别名单独记录 Mac 的主机密钥，不会和服务器自己的 `localhost` 记录混在一起。
- 预先写入 Mac 的主机公钥后，第一次连接不会弹指纹确认，也能防止连到冒充的主机。

## 第 9 步：从其他电脑经服务器连到 Mac

在要用来连接的电脑上生成密钥（已有可以跳过）并显示公钥。Windows PowerShell：

```powershell
ssh-keygen -t ed25519
type $env:USERPROFILE\.ssh\id_ed25519.pub
```

macOS / Linux 上用 `cat ~/.ssh/id_ed25519.pub` 显示公钥。

在 Mac 上把这把公钥追加到 `authorized_keys`，一行一把：

```bash
echo 'ssh-ed25519 AAAA...客户端的公钥... 备注' >> ~/.ssh/authorized_keys
```

在客户端的 `~/.ssh/config`（Windows 上是 `C:\Users\用户名\.ssh\config`）里加上：

```
Host relay
    HostName SERVER_IP
    User root

Host mac
    HostName localhost
    Port 2222
    User MAC_USER
    HostKeyAlias mac-mini
    ProxyJump relay
```

之后执行 `ssh mac` 就能连上。`scp`、`sftp`、VS Code Remote-SSH 也可以直接用 `mac` 这个名字。

- 这里的 `localhost` 是在中转服务器上解析的，指的是服务器的 2222 端口。
- 登录 Mac 的认证发生在客户端和 Mac 之间。服务器只转发加密后的流量，不需要保存任何能登录 Mac 的密钥。
- `User root` 换成你登录中转服务器用的账号。
- 第一次连接会提示确认 Mac 的主机指纹，在 Mac 上用 `ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub` 查看并核对。
- 不写配置文件的等价命令：`ssh -J root@SERVER_IP -p 2222 MAC_USER@localhost`
- Windows 自带的 OpenSSH 如果报 `CreateProcessW failed` 或 `posix_spawn: No such file or directory`，把 `ProxyJump relay` 换成 `ProxyCommand C:\Windows\System32\OpenSSH\ssh.exe -W %h:%p relay`。

## 验证

服务器上确认端口在监听，并登录 Mac（需要做过第 8 步）：

```bash
ss -ltnp | grep 2222
ssh mac 'hostname; whoami'
```

测试自动重连。在 Mac 上杀掉隧道进程：

```bash
pkill -f 'id_ed25519_relay.*tunnel@'
```

等几秒再连一次，应该已经恢复。

## 排错

常用命令：

| 目的 | 命令 |
|---|---|
| 看隧道服务状态（用户级） | `launchctl print gui/$(id -u)/local.ssh-relay-tunnel` |
| 看隧道服务状态（系统级） | `sudo launchctl print system/local.ssh-relay-tunnel` |
| 看 Mac 端日志 | `tail -f ~/Library/Logs/ssh-relay-tunnel.log` |
| 重启隧道（用户级） | `launchctl kickstart -k gui/$(id -u)/local.ssh-relay-tunnel` |
| 重启隧道（系统级） | `sudo launchctl kickstart -k system/local.ssh-relay-tunnel` |
| 服务器上看端口 | `ss -ltnp \| grep 2222` |
| 服务器上看登录日志 | `journalctl -u sshd --since "10 min ago" \| grep tunnel` |

常见问题：

| 现象 | 原因 | 处理 |
|---|---|---|
| Mac 日志里有 `remote port forwarding failed for listen port 2222` | 服务器上的旧会话还占着端口；或 `permitlisten` 和 `-R` 的端口不一致；或端口被别的程序占用 | 等 90 秒左右让服务器清理，或在服务器上执行 `pkill -u tunnel`；检查各处端口是否一致 |
| Mac 日志里有 `Permission denied (publickey)` | 服务器上 `authorized_keys` 的权限或属主不对；公钥贴错；选项拼错导致整行失效 | 检查目录 700、文件 600、属主是 `tunnel`；看服务器的 `journalctl -u sshd` |
| Mac 日志里有 `Host key verification failed` | Mac 的 `known_hosts` 里没有服务器的记录，或服务器重装过 | 重做第 5 步的手动连接 |
| 服务器上 `ssh mac` 报 `Connection refused` | 隧道没连上，2222 没人监听 | 看 Mac 上的服务状态和日志；确认 Mac 没睡眠、没断网 |
| `ssh mac` 报 `Connection closed` 或 `kex_exchange_identification` | 隧道通了，但 Mac 的 22 端口连不上，通常是“远程登录”被关了 | 在 Mac 的系统设置里重新打开远程登录 |
| Mac 重启后连不上 | 还是用户级服务，重启后没人登录 | 做第 7 步 |
| 过一段时间就连不上 | Mac 睡眠了 | 做第 7 步的防睡眠设置 |
| `launchctl bootstrap` 报 `Bootstrap failed: 5: Input/output error` | 服务已经加载过 | 先执行 `launchctl bootout gui/$(id -u)/local.ssh-relay-tunnel` 再加载 |

## 安全注意事项

- 中转服务器是通往 Mac 的入口，它的安全直接决定 Mac 的安全。服务器要用强密码，最好只允许密钥登录（`PasswordAuthentication no`）。做了第 8 步的话，尤其如此。
- 不要打开服务器的 `GatewayPorts`，也不要在云安全组里放行 2222。隧道端口只需要服务器本机能访问。
- 密码和私钥不要写进文档，也不要提交到仓库。
- Mac 上确认密钥登录没问题之后，建议关掉密码登录：

```bash
sudo tee /etc/ssh/sshd_config.d/000-hardening.conf <<EOF
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AllowUsers $(whoami)
EOF
sudo sshd -t
```

执行前先确认至少有一把密钥能登录，否则会把自己锁在外面。macOS 的 sshd 是每个连接单独启动的，新配置对之后的新连接自动生效，不用重启服务。文件名用 `000-` 开头，是因为 sshd 对同一项设置只取最先读到的值。

## 卸载

Mac（用户级服务）：

```bash
launchctl bootout gui/$(id -u)/local.ssh-relay-tunnel
rm ~/Library/LaunchAgents/local.ssh-relay-tunnel.plist
```

Mac（系统级服务）：

```bash
sudo launchctl bootout system/local.ssh-relay-tunnel
sudo rm /Library/LaunchDaemons/local.ssh-relay-tunnel.plist
```

然后删除隧道密钥，并从 `~/.ssh/authorized_keys` 里删掉服务器那一行：

```bash
rm ~/.ssh/id_ed25519_relay ~/.ssh/id_ed25519_relay.pub
```

服务器：

```bash
pkill -u tunnel
userdel -r tunnel
rm -f ~/.ssh/id_ed25519_mac ~/.ssh/id_ed25519_mac.pub
```

再手动做三处清理：删掉 `/etc/ssh/sshd_config` 末尾的 `Match User tunnel` 块，然后执行 `sshd -t && systemctl reload sshd`；删掉 `~/.ssh/config` 里的 `Host mac` 段；删掉 `~/.ssh/known_hosts` 里 `mac-mini` 开头的那一行。

## 验证记录

2026-12-04 按本文部署过一次。环境：Mac mini（macOS 27.0.1，OpenSSH 10.3），中转服务器 Rocky Linux 9.5（OpenSSH 8.7，SELinux 关闭）。

已经实测：

- 第 1–4、6、8 步。在服务器上执行 `ssh mac` 登录成功。
- 杀掉 Mac 上的隧道进程后，约 1 秒自动重连，再次登录成功。
- 第 7 步的防睡眠设置已生效。

没有实测：

- 第 5 步里首次确认主机指纹的交互。那条 ssh 命令和第 6 步服务运行的是同一条，已随服务验证；部署时服务器的主机密钥是在另一次登录中记录的。
- 第 7 步改成系统级服务的那组命令。只在副本上验证过给 plist 加 `UserName` 的操作，其余没有实际执行。
- 第 9 步在 Windows 上经 `ProxyJump` 登录。
- Mac 断网这类非正常断线之后的恢复。`ClientAliveInterval` 是按原理配置的。
- “安全注意事项”里关闭 Mac 密码登录的配置。
- SELinux 开启的服务器。
