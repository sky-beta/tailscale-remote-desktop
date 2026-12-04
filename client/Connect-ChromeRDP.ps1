param(
    [string]$Address = '',
    [switch]$UpdatePassword,
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'
$workflowUrl = 'https://github.com/sky-beta/tailscale-remote-desktop/actions/workflows/chrome-rdp.yml'
$passwordFile = Join-Path $PSScriptRoot 'rdp-password.dpapi'
$userName = 'runneradmin'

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
        Where-Object { $_.Online -eq $true -and $_.HostName -match '^chrome-rdp-[0-9]+$' } |
        Sort-Object { [UInt64]($_.HostName -replace '^chrome-rdp-','') } -Descending)
    foreach ($peer in $peers) {
        foreach ($ip in $peer.TailscaleIPs) { if (Test-TailnetAddress $ip) { return $ip } }
    }
    return ''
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
    if (!$Address) {
        $Address = Find-ChromeDesktop $tailscale
        if (!$Address) {
            Write-Host '未发现在线 Chrome 桌面。请在打开的工作流页面点击 Run workflow，不要勾选 verify_only。'
            Start-Process $workflowUrl
            Write-Host '正在等待桌面进入同一 Tailscale 网络，最长等待 12 分钟；Ctrl+C 可停止。'
            $deadline = [DateTimeOffset]::UtcNow.AddMinutes(12)
            while (!$Address -and [DateTimeOffset]::UtcNow -lt $deadline) {
                Start-Sleep -Seconds 5
                $Address = Find-ChromeDesktop $tailscale
            }
        }
    }
    if (!$Address) { throw '仍未发现在线桌面。确认工作流运行成功、verify_only 未勾选，并且两端位于同一 Tailscale 网络。' }
    if (!(Test-TailnetAddress $Address)) { throw '只允许使用 Tailscale 的 100.64.0.0/10 地址，不会把保存的凭据发送到公网 IP。' }
    Write-Host "正在连接 $Address，账号 $userName；自动填入本机加密保存的密码。"
    $test = [Net.Sockets.TcpClient]::new()
    try {
        $connecting = $test.ConnectAsync($Address,3389)
        if (!$connecting.Wait(15000) -or !$test.Connected) { throw 'RDP 端口尚未就绪，或 Tailscale 访问规则不允许连接。' }
    } finally { $test.Dispose() }
    [ChromeRdp.NativeCredential]::Save($Address,$userName,$securePassword)
    $rdp = Join-Path $PSScriptRoot 'Chrome-Desktop.rdp'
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
gatewayusagemethod:i:0
"@ | Set-Content -LiteralPath $rdp -Encoding Unicode
    Start-Process (Join-Path $env:SystemRoot 'System32\mstsc.exe') -ArgumentList "`"$rdp`""
} catch {
    Write-Host ('连接失败：' + $_.Exception.Message) -ForegroundColor Red
    if (!$CheckOnly) { Read-Host '按回车关闭' | Out-Null }
    exit 1
} finally { if ($securePassword) { $securePassword.Dispose() } }
