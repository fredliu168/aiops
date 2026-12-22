# 星巡手机协助

协助人用电脑或手机浏览器发出邀请。对方在安卓手机上确认后，双方一边通电话，一边看同一个画面。需要帮助的人只需安装「星巡手机协助」，不用安装星巡运维客户端，也不用接触服务器密钥。

![协助人在浏览器中用橙色圆圈指向安卓计时器的数字 5](images/guide.png)

## 两个人如何使用

1. **协助人**打开管理员提供的 HTTPS 地址，填写对方认识的名字和独立的协助密钥，点「生成邀请链接」。把链接私发给对方，保持网页打开。邀请码为 8 位数字，5 分钟内有效，手机连接后只能使用这一次。
2. **手机持有人**打开邀请，点「打开星巡手机协助」。若聊天软件没有打开应用，可复制完整链接，在应用里点「粘贴邀请链接」，或手动输入协助地址和邀请码。点「下一步」后，先通过电话核对协助人和中转地址。名字由协助人填写，不代表经过身份认证。
3. **手机持有人**选择下表中的方式，点同意，在系统弹窗中确认共享整个屏幕。配对后有 5 分钟确认时间。可先用「只看屏幕」，需要更高权限时再结束并重新邀请。
4. **协助人**点击画面标出位置，或按对方授予的权限操作。比如教对方设置计时器，先圈出要点的数字，让对方自己点一次。横竖屏切换后等画面更新再继续。

| 手机端选择 | 协助人能做什么 | 手机端授权 |
| --- | --- | --- |
| 只看屏幕（默认） | 看画面，配合电话讲解 | 屏幕共享 |
| 圈点指引 | 在手机上短暂显示一个橙色圆圈，点击由本人完成 | 屏幕共享、无障碍 |
| 允许代操作 | 在「指引」「操作」之间切换，点击、拖动滑动、返回或回到桌面 | 屏幕共享、无障碍 |

**随时可以停止。** 手机可锁屏、在应用中点「结束协助」，或在通知中结束。指引和代操作时还可点红色悬浮按钮，长按可把它移到另一侧。协助人可以点网页上的「结束协助」。每次连接从配对起最长 30 分钟。断开后不会自动重连。

指引或代操作需要本人在系统无障碍设置中开启「星巡指引与操作」，再返回应用。服务只在本次会话使用，结束时自行关闭。若系统或企业策略不允许开启，请用只看模式。通知权限被拒绝时，可返回应用或锁屏结束。

### 隐私与使用限制

- **只使用可信的中转和协助人。** HTTPS/WSS 分别保护两端到中转的连接。中转能看到画面和指令，这套软件没有端到端加密。中转程序在内存中转发，不保存录像或协助历史。对方仍可能自行截图。
- 共享范围是整个主屏幕，可能包含通知、聊天和个人信息。输密码、收验证码、付款或打开敏感资料前请先结束协助。软件不传语音、不读剪贴板内容用于远程操作。只有本人点击粘贴时才读取邀请链接。
- 只支持单指操作。部分应用可能黑屏。识别到 Android 系统设置、系统界面、权限或安装窗口时，客户端会忽略远程点击和滑动，请改用指引。各厂商系统窗口不同，无法识别所有敏感页面。
- 画面长边最多 1280 像素，每秒最多 6 帧，适合日常操作指导。网络较慢时会丢弃旧帧，画面超时暂停操作。锁屏、撤销录屏、检测到断线或服务被系统终止后，需重新邀请并授权。
- Android 8.0 及以上，实际权限界面因厂商和版本而异。实现使用系统的 [MediaProjection 屏幕共享](https://developer.android.com/media/grow/media-projection) 和 [AccessibilityService 无障碍服务](https://developer.android.com/reference/android/accessibilityservice/AccessibilityService)。只申请手势能力，不读取控件树，不需要 Root、USB 调试或无人值守权限。

## 管理员部署

### 启动中转

准备一台双方都能通过 HTTPS 访问的主机。星巡手机协助独立运行，不需要启动运维 API。解压安装包后进入包含 `start.sh` 的目录运行以下命令。源码用户进入仓库的 `android_assist` 目录运行相同命令，脚本会使用 Rust 2024 工具链编译。

```sh
sh start.sh
```

安装包内含 Linux x86_64、Linux ARM64 和 Apple 芯片 Mac 的中转程序及内嵌网页。若解压工具未保留执行权限，可运行 `chmod +x bin/*/xingxun-assist`。首次启动通过 OpenSSL 生成独立密钥，默认保存在 `~/.config/xingxun-assist/key`。脚本会打印实际路径。只向可信协助人提供文件中的密钥，不要发给受助人，不要复用星巡运维密钥。

- 默认只监听 `127.0.0.1:8030`。用 `curl -fsS http://127.0.0.1:8030/health` 检查，预期返回 `ok`。用 Ctrl+C 停止，现有协助会断开。
- 可通过 `ASSIST_LISTEN` 调整监听地址。设置 `ASSIST_KEY` 后脚本直接使用该值，至少 32 个字符，建议用 `openssl rand -hex 32` 生成。更换密钥后重启服务。
- 单个进程最多容纳 32 个等待中或已连接的会话。若 60 秒内全局密钥或邀请码错误达到 60 次，会暂时限制新连接。邀请码只存于当前进程，请将双方的连接转发给同一个中转实例。

### 配置 HTTPS

使用独立域名，例子中的 `help.example.com` 需替换为自己的域名并解析到中转主机。反向代理和中转放在同一台主机，只对外提供受信任证书的 HTTPS 入口。保留原始 Host 和端口，允许 `/ws` 升级为 WebSocket。请使用网站根路径。

若已安装 Caddy，可在 Caddyfile 中加入以下站点并重载。若使用自动签发证书，请确保域名和所需端口可用。

```caddyfile
help.example.com {
    reverse_proxy 127.0.0.1:8030
}
```

若已有 Nginx HTTPS 站点，可在对应的 `server` 块中配置以下内容。

```nginx
location / {
    proxy_pass http://127.0.0.1:8030;
    proxy_http_version 1.1;
    proxy_set_header Host $http_host;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 90s;
    proxy_send_timeout 90s;
}
```

使用外部网络访问 `https://help.example.com/health` 和首页，生成一次邀请并验证连接。正式构建的手机端只接受 HTTPS 地址，不接受明文局域网 IP 或无效证书。不要把服务器的回环地址发给异地手机。

### 分发手机应用

向手机持有人提供可信渠道的已签名 APK 和对应的 SHA-256，建议在第一次协助前安装。预览安装包只供测试。正式分发请使用自己保管的签名密钥重新构建，更新时要沿用同一签名。切换签名可能需要先卸载测试版。

## 从源码构建与测试

下列命令从仓库根目录运行。Android 需要 JDK 21、Android SDK Platform 36、Build Tools 36.0.0，配置 `ANDROID_HOME` 或 `android_assist/android/local.properties` 中的 `sdk.dir`。也可在 Android Studio 打开 `android_assist/android`。

```sh
cd android_assist/android
./gradlew :app:assembleDebug :app:testDebugUnitTest :app:lintDebug :app:assembleRelease
```

调试安装包位于 `app/build/outputs/apk/debug/app-debug.apk`。正式构建输出位于 `app/build/outputs/apk/release/app-release-unsigned.apk`，需使用 Android Studio 或 apksigner 签名后安装。

```sh
cargo test --locked --manifest-path android_assist/relay/Cargo.toml
cargo build --locked --manifest-path android_assist/relay/Cargo.toml
npm install --prefix android_assist/web --no-save --no-package-lock playwright-core
node --test android_assist/web/tests/helper.cjs
```

浏览器测试使用 Node.js 22 及以上、Chrome 和真实的本机中转，手机端由测试模拟。改动网页后要重新构建中转。调试版额外允许通过回环地址联调，可在自己创建的模拟器上运行 `adb reverse tcp:8030 tcp:8030`，用电脑浏览器打开 `http://127.0.0.1:8030`，把地址和邀请码输入模拟器。请依次验证拒绝录屏、三种授权、转屏、锁屏和任一方断开。
