# Windows 上通过代理使用 Claude

这台 Windows 不能直接访问 Claude，也没有公网 IP。中转服务器上有一个带密码的 HTTP 代理，它把请求经隧道转给 Mac，由 Mac 代为访问 Claude。Windows 这边只需要把 Claude Code 的代理设成这个地址，不用开 SSH 隧道，也不用一直开着窗口。

```
Windows 上的 Claude Code ──HTTP 代理（带密码）──▶ 中转服务器 ══隧道══▶ Mac ──▶ Claude 服务
```

服务器和 Mac 那边的配置见 [full-setup.md](full-setup.md)，本文假设它们已经配好。整条链路的工作原理见 [how-it-works.md](how-it-works.md)。客户端是 Mac 的话见 [mac-client.md](mac-client.md)。

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP |
| `23128` | 中转服务器上代理的端口 |
| `PROXY_USER`、`PROXY_PASS` | 代理的用户名和密码，在服务器上用 `grep ^BasicAuth /etc/tinyproxy/tinyproxy.conf` 查看 |

- 命令和配置里的这几项都要换成实际值。
- 命令按 cmd 写。用 PowerShell 的话，把 `curl` 换成 `curl.exe`，把 `%USERPROFILE%` 换成 `$env:USERPROFILE`。`NUL` 不用换，curl 在 PowerShell 里也认它；不要换成 `$null`，PowerShell 不会把 `$null` 传给 curl，`-o` 会把下一个参数当成文件名。
- 本文不记录真实 IP 和密码，它们也不要提交到仓库。

## 第 1 步：验证代理

```cmd
curl -sS -m 20 -o NUL -w "connect=%{http_connect} code=%{http_code}\n" -x http://PROXY_USER:PROXY_PASS@SERVER_IP:23128 https://api.anthropic.com/
```

输出 `connect=200 code=404` 就是通了（这个地址本身没有页面，能拿到 404 说明已经连到 Claude 的服务器）。其他结果看后面的排错。

`connect` 是代理对 CONNECT 请求的回应，`code` 是 Claude 服务器的回应。代理拒绝请求时（比如密码不对、Mac 那边断了），`code` 一律是 `000`，原因只能从 `connect` 的值和 curl 的报错里看出来。

## 第 2 步：让 Claude Code 走代理

用记事本打开 Claude Code 的配置文件，文件不存在时选择新建：

```cmd
mkdir %USERPROFILE%\.claude 2>NUL
notepad %USERPROFILE%\.claude\settings.json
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
- 以前用 `setx` 设过 `HTTPS_PROXY` 或 `HTTP_PROXY` 的话，在“系统属性 → 环境变量”里删掉，免得和这里的设置冲突。
- 不要设置 `NO_PROXY`，它会让指定的域名绕过代理直连。

## 第 3 步：登录 Claude

代理只解决网络问题，账号还是要在这台 Windows 上登录一次。运行：

```cmd
claude
```

首次启动会进入登录流程（也可以在里面输入 `/login`），终端里会显示一个登录网址。

**不要在 Windows 的浏览器里打开这个网址**：浏览器不走这个代理，打不开登录页，而且会直接暴露 Windows 的 IP。把网址复制到能访问 Claude 的设备上打开（比如那台 Mac），登录并授权后，把网页显示的授权码粘贴回 Windows 的终端。

登录成功后凭据存在 Windows 本地，以后不用再登。

## 日常使用

直接运行 `claude` 即可，不需要任何准备。

## 隐私

| 谁 | 能看到什么 |
|---|---|
| Claude 的服务器 | Mac 的公网 IP，看不到 Windows 的 IP |
| Mac | 来源只有 `127.0.0.1`，看不到 Windows 的 IP |
| 中转服务器 | 连接期间能看到 Windows 的公网出口 IP。代理日志只记警告，不记录每次连接 |
| Windows 所在网络（公司网络、运营商） | 你连了中转服务器；你在访问 `api.anthropic.com`；**代理的用户名和密码（明文）**。看不到对话内容，内容是 HTTPS 加密的 |

- 隧道或代理断了的时候，Claude Code 会直接报连接失败，不会改走直连。
- 会暴露 Windows IP 的情况：在 Windows 浏览器里直接访问 Claude；开了系统代理后用浏览器访问 Claude（浏览器的 WebRTC 功能可以绕过代理）；Claude Code 替你运行的少数命令不认 `HTTPS_PROXY`，会从 Windows 直连目标网站。
- 代理只隐藏 IP。Claude Code 会上报一些环境信息（比如操作系统类型），账号本身也是身份标识，代理改变不了这些。
- 代理密码是这个代理唯一的保护。密码泄露后，别人能用 Mac 的 IP 上网。不要把它发给别人，怀疑泄露了就在服务器上换一个（见 [full-setup.md](full-setup.md) 的第 5 步）。

Windows 所在网络不可信时，可以改用后面的 SSH 隧道方式，那样本地网络只能看到一条加密的 SSH 连接。

## 其他程序走代理

Claude 桌面版和浏览器不读 `settings.json`，要用系统代理：设置 → 网络和 Internet → 代理 → 手动设置代理，地址填 `SERVER_IP`，端口填 `23128`。第一次使用时会弹窗要求输入代理的用户名和密码。

打开系统代理后，浏览器的所有流量都会经过 Mac 出去，Mac 的网络可能因此被网站风控。HTTPS 地址只能连 443 端口，其他端口会被代理拒绝。用完后把代理开关关掉。

## 另一种方式：SSH 隧道

不想让本地网络看到代理密码和目标域名，可以不用上面的公网代理，改用 SSH 隧道连到服务器本机的 `8888`：

```cmd
ssh -N -L 8888:127.0.0.1:8888 root@SERVER_IP
```

输入服务器密码后窗口保持开着，`settings.json` 里的代理地址改成 `http://127.0.0.1:8888`。缺点是每次使用前都要先开隧道，而且服务器的 SSH 登录日志里会留下 Windows 的 IP。

第一次连接会让你确认服务器的主机指纹，在服务器上用 `ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub` 查看并核对。

想免密码的话，可以给 Windows 配一把只能转发 8888 的密钥。在 Windows 上生成：

```cmd
ssh-keygen -t ed25519
type %USERPROFILE%\.ssh\id_ed25519.pub
```

在服务器上追加到 `~/.ssh/authorized_keys`，整条内容在同一行：

```bash
echo 'restrict,port-forwarding,permitopen="127.0.0.1:8888",command="/bin/false" ssh-ed25519 AAAA...Windows的公钥... windows-proxy' >> ~/.ssh/authorized_keys
```

`permitopen` 限制只能转发到 8888，`command="/bin/false"` 让它拿不到 shell。只写 `restrict` 不够，它不拦执行命令。

## 排错

| 现象 | 原因 | 处理 |
|---|---|---|
| 验证命令输出 `connect=200 code=404` | 正常 | |
| `connect=407` | 没带用户名和密码。服务器上的 tinyproxy 升级到 1.11.3 以后，用户名或密码错误也返回 `407` | 检查地址里有没有 `PROXY_USER:PROXY_PASS@`，再到服务器上核对 `BasicAuth` 那一行 |
| `connect=401` | 用户名或密码错误（服务器上的 tinyproxy 1.11.2 这样返回） | 在服务器上核对 `BasicAuth` 那一行 |
| `connect=502` | Windows 到服务器是通的，但服务器本机的 8888 没人监听，也就是 Mac 的隧道断了 | 在 Mac 上检查隧道，见 [full-setup.md](full-setup.md) 的排错部分；最常见的原因是 Mac 睡眠或断网 |
| `connect=000`，报错 `Proxy CONNECT aborted` | Mac 的隧道是通的，但 Mac 上的 tinyproxy 没在运行 | 在 Mac 上执行 `brew services restart tinyproxy` |
| `connect=403` | 访问的是 443 以外端口的 HTTPS 地址 | 这是预期行为，代理只放行 443 |
| `connect=000`，报错 `Failed to connect` 或 `timed out` | 连不上服务器的 23128 端口 | 服务器上 `systemctl status tinyproxy` 看代理是否在运行；检查腾讯云安全组是否放行了 23128；Windows 所在网络可能禁止访问外部非常用端口 |
| 验证通过，但 `claude` 连不上 | `settings.json` 没生效 | 检查文件路径和 JSON 格式（逗号、引号）；改完要重新启动 `claude` |
| 密码里有 `@`、`:`、`/` 之类的字符导致解析出错 | 这些字符在 URL 里有特殊含义 | 换一个只含字母和数字的密码 |
| SSH 方式报 `REMOTE HOST IDENTIFICATION HAS CHANGED` | 本机存着这个 IP 的旧主机密钥 | 核对指纹后执行 `ssh-keygen -R SERVER_IP` 再连 |
