# ALDI TALK 流量（Mac 菜单栏）

这是一个原生 macOS 菜单栏应用。它在后台打开 ALDI TALK 官方门户，显示德国境内套餐剩余流量。

打开用户「应用程序」文件夹里的 **ALDI TALK 流量.app**。菜单栏出现 **ALDI 登录** 时，点它，再选 **打开门户 / 登录…**。在应用内完成官网登录。选择 **Anmelden ohne Passwort** 可以按官网流程用短信登录；若官网限制某项功能，可改用账号密码登录。登录成功后关闭窗口，菜单栏继续显示德国境内的流量。首次可用「立即刷新」和官网读数对照。

- 剩余流量低于 1.20 GB 时约 25 秒检查一次，其余时候约两分钟一次。Mac 睡眠时暂停，唤醒后自动恢复。
- 菜单可以立即刷新、暂停监控、启用登录失效通知和设置随 Mac 登录启动。打开官网窗口时不会定时刷新打断操作。
- 自动续默认关闭。启用前，请关掉 Edge 中对应的油猴脚本，避免两个程序同时操作。应用只有在读到境内余额低于 1 GB、官方按钮可用、确认框明确显示免费 1 GB 时才尝试提交。如果没能确认成功，应用会暂停自动续。
- 应用使用自己的网页登录会话。不会读取 Edge 的登录信息。原油猴脚本未改动。

## 在自己的 Mac 上构建

需要 macOS 13 或更新版本，以及 Xcode Command Line Tools（可用 `xcode-select --install` 安装）。构建会生成适合当前 Mac 的应用。

```sh
git clone https://github.com/xiaorong117/aldi-talk.git
cd aldi-talk
./build.sh
open "$HOME/Applications/ALDI TALK 流量.app"
```

`ALDI_SELF_TEST=1 ./build.sh` 会编译、运行本地 WebKit 测试，然后安装至用户「应用程序」文件夹。若应用已经在运行，请先通过菜单退出。测试使用模拟页面，不登录或操作真实账户。
