param(
    [string]$Address = '',
    [switch]$UpdatePassword,
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'
$passwordFile = Join-Path $PSScriptRoot 'rdp-password.dpapi'
$userName = 'chromeuser'

function Get-TailscalePath {
    $command = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $candidate = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    throw '未找到 Tailscale。请先安装并登录与工作流相同的 Tailscale 网络。'
}
function Test-TailnetAddress([string]$Value) {
    $ip = $null
    if (![Net.IPAddress]::TryParse($Value,[ref]$ip)) { return $false }
    $bytes = $ip.GetAddressBytes()
    return $bytes.Length -eq 4 -and $bytes[0] -eq 100 -and $bytes[1] -ge 64 -and $bytes[1] -le 127
}
function Find-ChromeDesktop([string]$Tailscale) {
    $json = & $Tailscale status --json 2>$null
    if ($LASTEXITCODE -ne 0) { throw '无法读取 Tailscale 状态，请确认本机已经登录。' }
    $state = ($json -join "`n") | ConvertFrom-Json
    if ($state.BackendState -ne 'Running') { throw '本机 Tailscale 尚未连接，请先在 Tailscale 中登录。' }
    $peers = @($state.Peer.PSObject.Properties | ForEach-Object { $_.Value } |
        Where-Object { $_.Online -eq $true -and $_.HostName -match '^linux-chrome-rdp-[0-9]+$' } |
        Sort-Object { [UInt64]($_.HostName -replace '^linux-chrome-rdp-','') } -Descending)
    foreach ($peer in $peers) {
        foreach ($ip in $peer.TailscaleIPs) { if (Test-TailnetAddress $ip) { return $ip } }
    }
    return ''
}
function Test-RdpReady([string]$Ip) {
    $probe = New-Object Net.Sockets.TcpClient
    try {
        $pending = $probe.BeginConnect($Ip,3389,$null,$null)
        if (!$pending.AsyncWaitHandle.WaitOne(1500)) { return $false }
        $probe.EndConnect($pending)
        return $probe.Connected
    } catch { return $false } finally { $probe.Close() }
}
function Get-GitHubCli {
    $command = Get-Command gh.exe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $path = Join-Path $env:ProgramFiles 'GitHub CLI\gh.exe'
    if (Test-Path -LiteralPath $path) { return $path }
    throw '未找到本机连接组件 gh.exe，请先安装并登录 GitHub CLI。'
}
function Read-DesktopRuns([string]$Gh) {
    $result = @(& $Gh run list --repo sky-beta/tailscale-remote-desktop --workflow linux-chrome-rdp.yml --limit 10 --json databaseId,status,conclusion,createdAt,url 2>&1)
    if ($LASTEXITCODE -ne 0) { throw '无法读取远程机器状态，请确认本机 GitHub CLI 已登录并有仓库访问权限。' }
    $parsedRuns = ($result -join "`n") | ConvertFrom-Json
    foreach ($run in $parsedRuns) { Write-Output $run }
}
function Wait-ChromeDesktop([string]$Tailscale) {
    $gh = $null
    $requested = $false
    $previousRunIds = @()
    $requestedAt = [DateTimeOffset]::MinValue
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(12)
    $lastCheck = [DateTimeOffset]::MinValue
    while ([DateTimeOffset]::UtcNow -lt $deadline) {
        $ip = Find-ChromeDesktop $Tailscale
        if ($ip -and (Test-RdpReady $ip)) { return $ip }
        if (([DateTimeOffset]::UtcNow - $lastCheck).TotalSeconds -ge 15) {
            $lastCheck = [DateTimeOffset]::UtcNow
            if (!$gh) { $gh = Get-GitHubCli }
            $runs = @(Read-DesktopRuns $gh)
            $active = @($runs | Where-Object { $_.status -in @('queued','in_progress','waiting','pending','requested') })
            if ($active.Count -gt 0) {
                Write-Host '远程机器正在准备，等待 Tailscale 和 RDP 就绪…'
            } elseif (!$requested) {
                Write-Host '正在自动准备 Chrome 远程桌面…'
                $previousRunIds = @($runs | ForEach-Object { [string]$_.databaseId })
                $requestedAt = [DateTimeOffset]::UtcNow
                $output = @(& $gh workflow run linux-chrome-rdp.yml --repo sky-beta/tailscale-remote-desktop --ref main -f duration_minutes=120 2>&1)
                $dispatchExit = $LASTEXITCODE
                $requested = $true
                if ($dispatchExit -ne 0) {
                    Start-Sleep -Seconds 5
                    $seen = @(Read-DesktopRuns $gh | Where-Object { [string]$_.databaseId -notin $previousRunIds })
                    if ($seen.Count -eq 0) { throw '远程机器启动请求尚未确认，已停止重复创建；请稍后重新双击。' }
                }
            } else {
                $own = @($runs | Where-Object { [string]$_.databaseId -notin $previousRunIds })
                if ($own.Count -gt 0 -and $own[0].status -eq 'completed') {
                    throw ('远程机器准备失败或已经停止：' + $own[0].url)
                }
                if (([DateTimeOffset]::UtcNow - $requestedAt).TotalSeconds -gt 120 -and $own.Count -eq 0) {
                    throw '没有找到刚启动的远程机器，已停止重复创建。'
                }
                Write-Host '正在等待远程机器上线…'
            }
        }
        Start-Sleep -Seconds 5
    }
    throw '远程机器准备超时；请确认本机和远端在同一个 Tailscale 网络。'
}
function Get-SavedPassword {
    if (!$UpdatePassword -and (Test-Path -LiteralPath $passwordFile)) {
        try { return ((Get-Content -LiteralPath $passwordFile -Raw).Trim() | ConvertTo-SecureString) }
        catch { if ($CheckOnly) { throw }; Write-Host '此加密密码属于另一台电脑或 Windows 用户，需要重新输入。' }
    }
    if ($CheckOnly) { throw '没有可由当前 Windows 用户解密的密码。' }
    $secure = Read-Host '请输入远程桌面密码（输入不显示）' -AsSecureString
    if ($secure.Length -eq 0) { throw '密码不能为空。' }
    $secure | ConvertFrom-SecureString | Set-Content -LiteralPath $passwordFile -Encoding ASCII
    return $secure
}

if (-not ('ChromeRdp.NativeCredential' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security;
namespace ChromeRdp {
    public static class NativeCredential {
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        private struct CREDENTIAL {
            public uint Flags;
            public uint Type;
            public string TargetName;
            public string Comment;
            public long LastWritten;
            public uint CredentialBlobSize;
            public IntPtr CredentialBlob;
            public uint Persist;
            public uint AttributeCount;
            public IntPtr Attributes;
            public string TargetAlias;
            public string UserName;
        }
        [DllImport("advapi32.dll", EntryPoint="CredWriteW", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool CredWrite(ref CREDENTIAL credential, uint flags);
        public static void Save(string address, string username, SecureString password) {
            IntPtr buffer = Marshal.SecureStringToCoTaskMemUnicode(password);
            try {
                var credential = new CREDENTIAL {
                    Type=1, TargetName="TERMSRV/"+address, UserName=username,
                    Comment="Chrome RDP via Tailscale", CredentialBlobSize=(uint)(password.Length*2),
                    CredentialBlob=buffer, Persist=2
                };
                if (!CredWrite(ref credential, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
            } finally { Marshal.ZeroFreeCoTaskMemUnicode(buffer); }
        }
    }
}
'@
}

try {
    $tailscale = Get-TailscalePath
    $securePassword = Get-SavedPassword
    if ($CheckOnly) {
        Write-Output '检查通过：Tailscale 已安装，本机加密密码可读取；未启动工作流或远程桌面。'
        exit 0
    }
    if (!$Address) { $Address = Wait-ChromeDesktop $tailscale }
    if (!(Test-TailnetAddress $Address)) { throw '只允许使用 Tailscale 的 100.64.0.0/10 地址，不会把保存的凭据发送到公网 IP。' }
    Write-Host "正在连接 $Address，账号 $userName；自动填入本机加密保存的密码。"
    $test = [Net.Sockets.TcpClient]::new()
    try {
        $connecting = $test.ConnectAsync($Address,3389)
        if (!$connecting.Wait(15000) -or !$test.Connected) { throw 'RDP 端口尚未就绪，或 Tailscale 访问规则不允许连接。' }
    } finally { $test.Dispose() }
    [ChromeRdp.NativeCredential]::Save($Address,$userName,$securePassword)
    $rdp = Join-Path $PSScriptRoot 'Linux-Chrome-Desktop.rdp'
    @"
full address:s:${Address}:3389
username:s:$userName
prompt for credentials:i:0
enablecredsspsupport:i:1
authentication level:i:2
screen mode id:i:2
session bpp:i:32
autoreconnection enabled:i:1
redirectclipboard:i:1
audiomode:i:0
audioqualitymode:i:1
audiocapturemode:i:0
compression:i:1
networkautodetect:i:1
bandwidthautodetect:i:1
bitmapcachepersistenable:i:1
disable wallpaper:i:1
disable full window drag:i:1
disable menu anims:i:1
gatewayusagemethod:i:0
"@ | Set-Content -LiteralPath $rdp -Encoding Unicode
    Start-Process (Join-Path $env:SystemRoot 'System32\mstsc.exe') -ArgumentList "`"$rdp`""
} catch {
    Write-Host ('连接失败：' + $_.Exception.Message) -ForegroundColor Red
    if (!$CheckOnly) { Read-Host '按回车关闭' | Out-Null }
    exit 1
} finally { if ($securePassword) { $securePassword.Dispose() } }
