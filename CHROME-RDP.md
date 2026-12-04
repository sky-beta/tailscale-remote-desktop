# 按需 Chrome 远程桌面

在 Actions 手动运行 **Chrome RDP (on demand)**。默认可用 120 分钟，可选 30–330 分钟；没有 cron、自动循环或完成后重新启动。Windows GitHub 托管镜像自带的软件仍然存在，本工作流只额外配置 Chrome、Tailscale 和 RDP，不安装 QQ、AList 或开发环境。

RDP 地址在运行摘要中，用户名 `runneradmin`，密码复用 `CHROME_RDP_DESKTOP_PASSWORD`。客户端需在同一个 Tailscale 网络；3389 仅向 Tailscale 网卡及网段开放。登录桌面后 Chrome 自动启动，使用独立 `C:\ChromeRdpProfile`。

每 5 分钟通过 Chrome DevTools 导出 Cookie、当前标签页及对应来源的 localStorage/sessionStorage，AES-256-GCM 加密后上传私有仓库 Release。结束前正常关闭 Chrome，再保存完整配置（含 IndexedDB 等，排除可重建缓存）。下一次先恢复完整配置，再导入最新可迁移会话状态，以应对 Windows DPAPI 跨机器限制。浏览器进程、内存、Passkey 和网站的设备绑定登录不保证能跨机器恢复；服务器也可能要求重新验证。

私有仓库只保存密文和小型索引，保留每类最新及上一份快照。明文 Cookie、会话和加密密钥不写入工作流日志或公开 Artifact。正常结束会保存完整配置；强制取消或平台异常中断时以最近一次成功检查点为准。

配置项：

- 既有 Secret：`TAILSCALE_AUTHKEY`、`CHROME_RDP_DESKTOP_PASSWORD`。
- 新 Secret：`CHROME_RDP_CACHE_TOKEN`（有目标私有仓库读写权限）、`CHROME_RDP_CACHE_KEY`（32 字节 AES 密钥的 Base64）。
- Variable：`CHROME_RDP_CACHE_REPO`（缓存私有仓库 owner/name）。

勾选 `verify_only` 可测试 Chrome 跨配置 Cookie 恢复、AES-GCM 及私有仓库存取，不开放 RDP，也不替换正式缓存索引。
