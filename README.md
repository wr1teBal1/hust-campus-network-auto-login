# 校园网自动登录

用于 OpenWrt 路由器的校园网自动登录脚本。它定时检查联网状态，识别校园网认证服务器返回的 HTTP 重定向或页面内 JavaScript 跳转，然后提交认证请求。

也提供 Windows 电脑直接连接校园网时使用的脚本，见下方说明。

该脚本针对当前校园网的 ePortal 认证接口编写，并非所有学校都能直接使用。项目中的 `172.18.18.61:8080` 是此环境的内网认证服务器地址；其他校园网需要根据实际认证流程调整脚本。

## 工作方式

- 依次直连 `223.5.5.5` 和备用地址 `119.29.29.29`，不依赖 DNS 或代理；探测返回 HTTP 404 时视为在线，不重复登录。
- 探测失败或返回意外响应时尝试备用地址；两个地址都无法确认状态时不提交登录请求。
- 识别认证服务器的 302 跳转，或 HTTP 200 页面中的 `location.href` 跳转。
- 核对跳转地址中的 `mac` 参数与配置值，仅一致时提交登录请求。
- 保留认证页面所需的 `queryString` 双重 URL 编码。
- 使用 `flock` 避免并发运行，并通过系统日志记录登录尝试和结果。
- 脚本在 00:00–06:59 不执行登录；系统时间不可靠时也会跳过。

## 文件

- `campus-login.sh`：登录脚本。
- `campus-login-test.sh`：使用模拟响应检查脚本行为，不会连接校园网。
- `campus-login.conf.example`：配置示例，不包含真实凭据。
- `windows/`：Windows 电脑自动登录脚本及启动文件。

## Windows 电脑使用

首次双击 `windows/安装自动启动.cmd` 后，在 `%LOCALAPPDATA%\CampusLogin\config.json` 填写自己的 `username` 和 `password`，保存后再次运行安装文件。安装时会立即检查并显示结果：若已在线则不重复登录，若检测到认证页面则尝试登录。安装后，程序在当前 Windows 用户登录时自动后台启动，并每两分钟检查一次；只有 Wi-Fi 名称为 `HUST_WIRELESS` 或 `HUST_WIRELESS_2.4G` 时才会探测和登录，请求绑定该 Wi-Fi 的 IPv4 地址，不支持通过有线网络自动登录。

`config.json` 中的密码是明文，请不要分享或上传该文件。运行日志在同目录下的 `campus-login.log`。自动启动项使用安装时复制到该目录的脚本，更新项目后需重新运行安装文件，并重新登录 Windows 以启用更新。

双击 `windows/关闭自动启动.cmd` 可移除自动启动项；已经运行的后台程序会在退出 Windows 时结束，账号密码仍保留。`windows/启动校园网自动登录.cmd` 用于手动前台运行，关闭窗口即可停止该前台进程。

修改账号或密码：编辑 `%LOCALAPPDATA%\CampusLogin\config.json`，后台程序每轮检查时会重新读取。删除保存的账号密码：删除这个 JSON 文件。旧版使用过的 `credentials.xml` 可在确认不再需要后自行删除。

电脑脚本根据每次认证跳转中的 MAC 参数和认证服务器公钥计算密码密文，公钥与脚本记录的值不一致时会停止。它不使用路由器保存的账号或密文；校园网要求验证码、选择服务或其他额外认证时，需要手动登录。认证服务器使用 HTTP，当前网络中有人冒充服务器时仍存在风险，请仅在可信校园网使用。

## 路由器配置

需要 OpenWrt shell、`curl`、`lua`、`jsonfilter`、`flock`、`logger` 和 `cron`。请先确认路由器具备这些命令。

1. 将 `campus-login.sh` 放到路由器 `/usr/bin/campus-login`，赋予执行权限：`chmod 755 /usr/bin/campus-login`。
2. 以示例为参考，在路由器创建 `/etc/campus-login.conf`，填入自己的 `USER_ID`、`PASSWORD_CIPHER` 和 `MAC_TOKEN`，然后执行 `chmod 600 /etc/campus-login.conf`。配置文件会作为 shell 脚本读取，请只使用可信内容。
3. 确保路由器时间已同步，时区与当地时间一致；中国大陆可使用 `CST-8`。在 `/etc/crontabs/root` 添加以下任务，并重启 cron：`/etc/init.d/cron restart`。

```cron
*/2 7-23 * * * /usr/bin/campus-login
```

`PASSWORD_CIPHER` 是认证流程使用的加密密码，并非明文密码，也不是通用的密码哈希。它必须与学校认证页面的加密方式、公钥和当前认证参数相匹配；更换密码、认证参数或服务器公钥后，可能需要重新取得。`MAC_TOKEN` 是认证跳转 URL 中的 `mac` 参数，不一定是设备的明文 MAC 地址。获取和使用这些参数时，请确保它们属于自己的账号及网络。

固定密文、账号和 MAC token 都应视为敏感信息，不要提交到 GitHub，也不要公开含认证跳转参数的诊断记录。`.gitignore` 只能避免常见误提交，发布前仍需检查待提交文件和 Git 历史。

## 查看日志

```sh
logread | grep campus-login
```

`Attempting portal login` 表示已发起登录请求；`Portal reported login success` 表示认证服务器报告成功。可再用联网探测确认实际访问状态。在线时脚本通常安静退出。

## 测试

在具备上述依赖的路由器上运行：

```sh
sh campus-login-test.sh ./campus-login.sh
```

模拟测试覆盖在线、夜间、备用探测、探测均失败、JS 跳转、302 跳转和 MAC 不匹配等情况。实际使用时可检查系统日志，确认认证服务器报告登录成功。
