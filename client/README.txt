一键连接 Chrome 远程桌面（Windows）

1. 本机 Tailscale 需登录与工作流相同的网络。
2. 双击 Start-ChromeRDP.cmd。脚本会找出在线 Chrome 桌面的 Tailscale IP，自动填写 runneradmin 及本机加密密码，再启动 Windows 远程桌面。
3. 如果桌面未启动，脚本会打开 GitHub 工作流页面；手动 Run workflow，verify_only 不要勾选。脚本会继续等待桌面上线。

当前电脑的密码已用 Windows DPAPI 加密保存到 rdp-password.dpapi，脚本不包含明文密码。该文件只能由同一台电脑、同一 Windows 用户解密。换电脑后首次运行需输入密码。

首次连接或云端换机时，Windows 可能要求确认远程证书；脚本保留证书验证。
如需手动指定地址：powershell -File .\Connect-ChromeRDP.ps1 -Address 100.x.x.x
如需重设本机保存的密码：powershell -File .\Connect-ChromeRDP.ps1 -UpdatePassword

工作流：https://github.com/sky-beta/tailscale-remote-desktop/actions/workflows/chrome-rdp.yml
