# 使用：在 Mac 上经代理使用 Claude

客户端 Mac 只需要让 Claude Code 走中转服务器上的代理，不用装 SSH 隧道，也不用改系统设置。服务器和出口 Mac 的配置见 [install.md](install.md)。

```
客户端 Mac 上的 Claude Code ──▶ 中转服务器:23128 ══隧道══▶ 出口 Mac ──▶ Claude
```

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP |
| `PROXY_USER`、`PROXY_PASS` | 代理的用户名和密码。在服务器上用 `grep ^BasicAuth /etc/tinyproxy/tinyproxy.conf` 查看 |

下面的命令都在客户端 Mac 的同一个终端窗口里执行。先设置代理地址：

```bash
PROXY='http://PROXY_USER:PROXY_PASS@SERVER_IP:23128'
```

## 第 1 步：验证代理

```bash
curl -sS -m 20 -o /dev/null -w "connect=%{http_connect} code=%{http_code}\n" -x "$PROXY" https://api.anthropic.com/
```

输出 `connect=200 code=404` 就是整条链路通了。这个地址本身没有页面，能拿到 404，说明已经连到了 Claude 的服务器。其他结果看后面的排错。

## 第 2 步：安装 Claude Code

已经装了的话，跳过这一步。客户端 Mac 直连不了 Claude，安装也要走代理：

```bash
curl -fsSL -x "$PROXY" https://claude.ai/install.sh | HTTPS_PROXY="$PROXY" bash
```

`-x` 让下载安装脚本这一步走代理，`HTTPS_PROXY=` 让脚本里面的下载也走代理。这一步还没实测过。

## 第 3 步：让 Claude Code 走代理

在 `~/.claude/settings.json` 里写入：

```json
{
  "env": {
    "HTTPS_PROXY": "http://PROXY_USER:PROXY_PASS@SERVER_IP:23128",
    "HTTP_PROXY": "http://PROXY_USER:PROXY_PASS@SERVER_IP:23128"
  }
}
```

文件里已经有别的设置的话，不要整个覆盖，用下面这段命令合并。它会保留原有的设置；原文件格式有错时直接报错，不改文件：

```bash
mkdir -p ~/.claude
osascript -l JavaScript - "$PROXY" "$HOME/.claude/settings.json" <<'EOF'
function run(argv) {
  ObjC.import('Foundation');
  var proxy = argv[0], f = argv[1];
  var s = $.NSString.stringWithContentsOfFileEncodingError(f, $.NSUTF8StringEncoding, null);
  var text = s.isNil() ? '' : s.js.trim();
  var o = text ? JSON.parse(text) : {};
  o.env = o.env || {};
  o.env.HTTPS_PROXY = proxy;
  o.env.HTTP_PROXY = proxy;
  $(JSON.stringify(o, null, 2) + '\n').writeToFileAtomicallyEncodingError(f, true, $.NSUTF8StringEncoding, null);
  return 'OK: ' + f;
}
EOF
chmod 600 ~/.claude/settings.json
```

- 不要写成 `~/.zshrc` 里的 `export HTTPS_PROXY=...`，那样终端里的所有程序都会走这个代理。
- 不要设置 `NO_PROXY`，它会让指定的域名绕过代理直连。

## 第 4 步：登录

运行 `claude`，首次启动会进入登录流程，终端里会显示一个登录网址：

1. 客户端 Mac 上自动弹出的浏览器窗口直接关掉。浏览器不走这个代理，打不开登录页，还会暴露客户端的 IP。
2. 把网址复制到能访问 Claude 的设备上打开（比如远程桌面到出口 Mac），登录并授权。
3. 把网页上显示的授权码粘贴回客户端 Mac 的终端。

凭据会存进客户端 Mac 的钥匙串，以后直接运行 `claude` 就行。

## 哪些流量走代理

- Claude Code 自己的请求都走代理。它替你执行的命令（curl、npm、git 的 https 等）也会继承 `settings.json` 里的设置，同样从出口 Mac 出去。代理只放行 443 端口。
- 浏览器和 Claude 桌面版不读 `settings.json`，不走这个代理。
- 代理断了的时候，Claude Code 会直接报连接失败，不会改走直连。

## 排错

重新运行第 1 步的命令，看 `connect=` 后面的值：

| 输出 | 原因 | 处理 |
|---|---|---|
| `connect=200 code=404` | 正常 | |
| `connect=407` | 没带用户名和密码。tinyproxy 1.11.3 以后，用户名或密码错误也返回 407 | 检查 `PROXY` 里的 `PROXY_USER:PROXY_PASS@` |
| `connect=401` | 用户名或密码错误（tinyproxy 1.11.2 这样返回） | 到服务器上核对 `BasicAuth` 那一行 |
| `connect=502` | 服务器上的 8888 没人监听，也就是出口 Mac 的隧道断了 | 检查出口 Mac 是不是睡眠、断网，或者重启后没人登录 |
| `connect=000`，报错 `Proxy CONNECT aborted` | 隧道是通的，但出口 Mac 上的 tinyproxy 没在运行 | 在出口 Mac 上执行 `brew services restart tinyproxy` |
| `connect=403` | 访问的是 443 以外端口的 HTTPS 地址 | 这是预期行为，代理只放行 443 |
| `connect=000`，报错 `Failed to connect` 或超时 | 连不上服务器的 23128 | 服务器上执行 `systemctl status tinyproxy`；检查安全组；客户端所在的网络可能封了这个端口 |
| 验证通过，但 `claude` 连不上 | `settings.json` 没生效 | 检查文件路径和 JSON 格式；改完要重新启动 `claude` |

不要只看 `code`：代理拒绝请求时，它一律是 `000`，原因只能从 `connect` 的值和 curl 的报错里看出来。

## 隐私和速度

- 对话内容在 Claude Code 和 Claude 之间端到端加密，服务器和出口 Mac 都看不到。Claude 看到的是出口 Mac 的 IP。
- 客户端到服务器这一段是明文的 HTTP 代理协议。客户端所在的网络能看到你连了服务器、访问的域名，以及代理的用户名和密码。
- 速度取决于客户端到服务器、服务器到出口 Mac 这两段的延迟之和。
  - 客户端到服务器的延迟到了几百毫秒，每次请求都要多等一会儿，新建连接要多等好几个来回。
  - 如果还丢包，晚高峰可能卡住或断流。
  - 用 `ping -c 30 SERVER_IP` 看延迟和丢包，尽量选一台到客户端线路好的服务器。
