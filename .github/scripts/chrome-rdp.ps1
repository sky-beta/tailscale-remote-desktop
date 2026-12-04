param([Parameter(Mandatory)][ValidateSet('Prepare','Restore','Serve','Finalize','Verify')][string]$Mode)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$script:ChromeProfileRoot = if ($env:CHROME_PROFILE) { $env:CHROME_PROFILE } else { 'C:\ChromeRdpProfile' }
$script:Port = 9222
$script:CacheTag = 'chrome-state-cache'
$script:CacheIndex = 'cache/manifest.json'
$script:PruneCache = $true
$script:ReadyFile = Join-Path $env:RUNNER_TEMP 'chrome-rdp-configured'

function Invoke-GhJson([string[]]$Arguments) {
    $lines = & gh @Arguments 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Private repository operation failed; check cache token permissions.' }
    $text = $lines -join "`n"
    if ($text.Trim()) { return ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 }
}
function Test-Configuration {
    if (!$env:CHROME_CACHE_REPO -or $env:CHROME_CACHE_REPO -notmatch '^[\w.-]+/[\w.-]+$') { throw 'CHROME_RDP_CACHE_REPO is missing.' }
    if (!$env:GH_TOKEN) { throw 'CHROME_RDP_CACHE_TOKEN is missing.' }
    if (!$env:CHROME_CACHE_KEY -or [Convert]::FromBase64String($env:CHROME_CACHE_KEY).Length -ne 32) { throw 'CHROME_RDP_CACHE_KEY must contain a base64 32-byte key.' }
    $repo = Invoke-GhJson @('api', "repos/$env:CHROME_CACHE_REPO")
    if (!$repo.private) { throw 'Session cache repository must be PRIVATE.' }
}
function Get-Chrome {
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if ($root) { $path = Join-Path $root 'Google\Chrome\Application\chrome.exe'; if (Test-Path -LiteralPath $path) { return $path } }
    }
    throw 'Google Chrome is not installed.'
}
function Install-Chrome {
    try { $null = Get-Chrome; return } catch { }
    $msi = Join-Path $env:RUNNER_TEMP 'chrome-enterprise.msi'
    Invoke-WebRequest 'https://dl.google.com/dl/chrome/install/googlechromestandaloneenterprise64.msi' -OutFile $msi
    $signature = Get-AuthenticodeSignature -LiteralPath $msi
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Google') { throw 'Chrome installer signature verification failed.' }
    $process = Start-Process msiexec.exe -ArgumentList @('/i', "`"$msi`"", '/qn', '/norestart') -WindowStyle Hidden -Wait -PassThru
    if ($process.ExitCode -notin @(0,3010)) { throw 'Chrome installation failed.' }
    $null = Get-Chrome
}

function Open-Cdp {
    $version = Invoke-RestMethod "http://127.0.0.1:$script:Port/json/version" -TimeoutSec 3
    $uri = [Uri]$version.webSocketDebuggerUrl
    if ($uri.Host -notin @('127.0.0.1','localhost') -or $uri.Port -ne $script:Port) { throw 'Unexpected Chrome debugger address.' }
    $ws = [System.Net.WebSockets.ClientWebSocket]::new()
    $cts = [Threading.CancellationTokenSource]::new(10000)
    try { [void]$ws.ConnectAsync($uri,$cts.Token).GetAwaiter().GetResult() } finally { $cts.Dispose() }
    return @{ Socket=$ws; NextId=0 }
}
function Close-Cdp($Cdp) { if ($Cdp) { $Cdp.Socket.Dispose() } }
function Invoke-Cdp($Cdp,[string]$Method,[System.Collections.IDictionary]$Params=@{},[string]$Session='') {
    $Cdp.NextId++
    $id = $Cdp.NextId
    $command = @{ id=$id; method=$Method; params=$Params }
    if ($Session) { $command.sessionId=$Session }
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $command -Depth 100 -Compress))
    $cts = [Threading.CancellationTokenSource]::new(20000)
    try {
        [void]$Cdp.Socket.SendAsync([ArraySegment[byte]]::new($bytes),[Net.WebSockets.WebSocketMessageType]::Text,$true,$cts.Token).GetAwaiter().GetResult()
        while ($true) {
            $stream = [IO.MemoryStream]::new()
            try {
                do {
                    $buffer = [byte[]]::new(65536)
                    $part = $Cdp.Socket.ReceiveAsync([ArraySegment[byte]]::new($buffer),$cts.Token).GetAwaiter().GetResult()
                    if ($part.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { throw 'Chrome debugger closed.' }
                    $stream.Write($buffer,0,$part.Count)
                    if ($stream.Length -gt 32MB) { throw 'Chrome session state exceeds the export limit.' }
                } while (!$part.EndOfMessage)
                $message = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($stream.ToArray())) -AsHashtable -Depth 100
            } finally { $stream.Dispose() }
            if ($message.ContainsKey('id') -and $message.id -eq $id) {
                if ($message.ContainsKey('error')) { throw "Chrome command failed: $Method" }
                return $message.result
            }
        }
    } finally { $cts.Dispose() }
}
function Start-Headless([string]$ProfilePath) {
    New-Item -ItemType Directory -Path $ProfilePath -Force | Out-Null
    Start-Process (Get-Chrome) -WindowStyle Hidden -ArgumentList @("--user-data-dir=`"$ProfilePath`"", "--remote-debugging-port=$script:Port", '--remote-debugging-address=127.0.0.1', '--headless=new', '--no-first-run', '--no-default-browser-check','about:blank') | Out-Null
    for ($i=0; $i -lt 30; $i++) {
        try { $cdp=Open-Cdp; Close-Cdp $cdp; return } catch { Start-Sleep -Seconds 1 }
    }
    throw 'Chrome debugger did not start.'
}
function Stop-Chrome {
    $cdp=$null
    try { $cdp=Open-Cdp; $null=Invoke-Cdp $cdp 'Browser.close' } catch { } finally { Close-Cdp $cdp }
    for ($i=0; $i -lt 20; $i++) {
        $alive=Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($script:ChromeProfileRoot) }
        if (!$alive) { return }
        Start-Sleep -Milliseconds 500
    }
    throw 'Chrome did not finish closing; full-profile cache will not be written.'
}
function Export-PortableState {
    $cdp=Open-Cdp
    try {
        $cookies=@((Invoke-Cdp $cdp 'Storage.getCookies').cookies | Where-Object { $null -ne $_ })
        $targets=(Invoke-Cdp $cdp 'Target.getTargets').targetInfos
        $pages=[Collections.Generic.List[object]]::new()
        foreach ($target in $targets) {
            if ($target.type -ne 'page' -or $target.url -notmatch '^https?://') { continue }
            $session=$null
            try {
                $session=(Invoke-Cdp $cdp 'Target.attachToTarget' @{ targetId=$target.targetId; flatten=$true }).sessionId
                $expression='JSON.stringify({url:location.href,origin:location.origin,local:Object.fromEntries(Object.entries(localStorage)),session:Object.fromEntries(Object.entries(sessionStorage))})'
                $result=Invoke-Cdp $cdp 'Runtime.evaluate' @{ expression=$expression; returnByValue=$true } $session
                if ($result.ContainsKey('exceptionDetails') -or !$result.result.ContainsKey('value')) { continue }
                $value=ConvertFrom-Json $result.result.value -AsHashtable -Depth 100
                if ($value.url -match '^https?://' -and $value.origin -ne 'null') { $pages.Add($value) }
            } catch { Write-Warning 'One tab could not export its storage; the previous complete profile remains available.' }
            finally { if ($session) { try { $null=Invoke-Cdp $cdp 'Target.detachFromTarget' @{ sessionId=$session } } catch { } } }
        }
        return @{ format=1; savedAt=[DateTimeOffset]::UtcNow.ToString('o'); cookies=@($cookies); pages=$pages.ToArray() }
    } finally { Close-Cdp $cdp }
}
function Restore-PortableState($State) {
    if (!$State -or $State.format -ne 1) { return }
    $cdp=Open-Cdp
    try {
        $cookies=[Collections.Generic.List[object]]::new()
        foreach ($cookie in $State.cookies) {
            if ($null -eq $cookie) { continue }
            if ($cookie.ContainsKey('partitionKeyOpaque') -and $cookie.partitionKeyOpaque) { continue }
            $item=@{}
            foreach ($field in @('name','value','domain','path','secure','httpOnly','sameSite','priority','sameParty','sourceScheme','sourcePort','partitionKey')) {
                if ($cookie.ContainsKey($field)) { $item[$field]=$cookie[$field] }
            }
            if ($cookie.ContainsKey('expires') -and $cookie.expires -gt 0) { $item.expires=$cookie.expires }
            $cookies.Add($item)
        }
        if ($cookies.Count) { $null=Invoke-Cdp $cdp 'Storage.setCookies' @{ cookies=$cookies.ToArray() } }
        foreach ($page in $State.pages) {
            if ($page.url -notmatch '^https?://') { continue }
            $target=(Invoke-Cdp $cdp 'Target.createTarget' @{ url='about:blank' }).targetId
            $session=(Invoke-Cdp $cdp 'Target.attachToTarget' @{ targetId=$target; flatten=$true }).sessionId
            try {
                $json=ConvertTo-Json $page -Depth 100 -Compress
                $source="(()=>{const s=$json;if(location.origin===s.origin){localStorage.clear();sessionStorage.clear();for(const [k,v] of Object.entries(s.local))localStorage.setItem(k,v);for(const [k,v] of Object.entries(s.session))sessionStorage.setItem(k,v);}})()"
                $null=Invoke-Cdp $cdp 'Page.enable' @{} $session
                $null=Invoke-Cdp $cdp 'Page.addScriptToEvaluateOnNewDocument' @{ source=$source } $session
                $null=Invoke-Cdp $cdp 'Page.navigate' @{ url=$page.url } $session
            } finally { $null=Invoke-Cdp $cdp 'Target.detachFromTarget' @{ sessionId=$session } }
        }
    } finally { Close-Cdp $cdp }
}

function Protect-State([byte[]]$Bytes,[string]$Path) {
    if ($Bytes.Length -gt 250MB) { throw 'Full profile exceeds 250 MB; portable session cache remains available.' }
    $key=[Convert]::FromBase64String($env:CHROME_CACHE_KEY)
    $nonce=[byte[]]::new(12); [Security.Cryptography.RandomNumberGenerator]::Fill($nonce)
    $tag=[byte[]]::new(16); $cipher=[byte[]]::new($Bytes.Length)
    $aes=[Security.Cryptography.AesGcm]::new($key,16)
    try { $aes.Encrypt($nonce,$Bytes,$cipher,$tag,[Text.Encoding]::UTF8.GetBytes('chrome-rdp-cache-v1')) }
    finally { $aes.Dispose(); [Array]::Clear($key,0,$key.Length) }
    [IO.File]::WriteAllBytes($Path,([Text.Encoding]::ASCII.GetBytes('CRDPC01')+$nonce+$tag+$cipher))
}
function Unprotect-State([string]$Path) {
    $bytes=[IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 35 -or [Text.Encoding]::ASCII.GetString($bytes,0,7) -ne 'CRDPC01') { throw 'Invalid encrypted cache format.' }
    $key=[Convert]::FromBase64String($env:CHROME_CACHE_KEY)
    $plain=[byte[]]::new($bytes.Length-35)
    $aes=[Security.Cryptography.AesGcm]::new($key,16)
    try { $aes.Decrypt([byte[]]$bytes[7..18],[byte[]]$bytes[35..($bytes.Length-1)],[byte[]]$bytes[19..34],$plain,[Text.Encoding]::UTF8.GetBytes('chrome-rdp-cache-v1')) }
    finally { $aes.Dispose(); [Array]::Clear($key,0,$key.Length) }
    return ,$plain
}
function Get-Manifest {
    $text=& gh api "repos/$env:CHROME_CACHE_REPO/contents/$script:CacheIndex" 2>$null
    if ($LASTEXITCODE -ne 0) {
        $repo=Invoke-GhJson @('api',"repos/$env:CHROME_CACHE_REPO")
        if (!$repo.private) { throw 'Private cache is unavailable.' }
        return @{ value=@{format=1}; sha=$null }
    }
    $file=ConvertFrom-Json ($text -join "`n") -AsHashtable
    return @{ value=(ConvertFrom-Json ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($file.content))) -AsHashtable -Depth 100); sha=$file.sha }
}
function Ensure-CacheRelease {
    & gh release view $script:CacheTag --repo $env:CHROME_CACHE_REPO --json id 1>$null 2>$null
    if ($LASTEXITCODE -ne 0) {
        & gh release create $script:CacheTag --repo $env:CHROME_CACHE_REPO --target main --title 'Encrypted Chrome session cache' --notes 'AES-256-GCM session snapshots. No unencrypted credentials.' 1>$null 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Cannot create private session cache release.' }
    }
}
function Publish-Cache([string]$Kind,[byte[]]$Bytes) {
    Ensure-CacheRelease
    $asset="chrome-$Kind-$env:GITHUB_RUN_ID-$([Guid]::NewGuid().ToString('N')).enc"
    $path=Join-Path $env:RUNNER_TEMP $asset
    Protect-State $Bytes $path
    & gh release upload $script:CacheTag $path --repo $env:CHROME_CACHE_REPO 1>$null 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Encrypted Chrome cache upload failed; the previous cache was retained.' }
    $entry=@{ asset=$asset; sha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash; savedAt=[DateTimeOffset]::UtcNow.ToString('o') }
    $written=$false
    for ($attempt=0; $attempt -lt 3; $attempt++) {
        $current=Get-Manifest
        if ($current.value.ContainsKey($Kind)) { $current.value["previous_$Kind"]=$current.value[$Kind] }
        $current.value[$Kind]=$entry
        $body=@{ message="Update encrypted Chrome $Kind cache"; branch='main'; content=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $current.value -Depth 100))) }
        if ($current.sha) { $body.sha=$current.sha }
        $bodyPath=Join-Path $env:RUNNER_TEMP 'chrome-cache-manifest-request.json'
        [IO.File]::WriteAllText($bodyPath,(ConvertTo-Json $body -Depth 100))
        & gh api --method PUT "repos/$env:CHROME_CACHE_REPO/contents/$script:CacheIndex" --input $bodyPath 1>$null 2>$null
        if ($LASTEXITCODE -eq 0) { $written=$true; break }
    }
    if (!$written) { throw 'Cache pointer update failed; the old snapshot remains valid.' }
    $keep=@($current.value.Values | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.Contains('asset') } | ForEach-Object { $_.asset })
    $release=Invoke-GhJson @('api',"repos/$env:CHROME_CACHE_REPO/releases/tags/$script:CacheTag")
    foreach ($old in $release.assets) {
        if (!$script:PruneCache) { break }
        if ($old.name -match '^chrome-(portable|full)-[0-9a-z-]+\.enc$' -and $old.name -notin $keep) {
            & gh api --method DELETE "repos/$env:CHROME_CACHE_REPO/releases/assets/$($old.id)" 1>$null 2>$null
        }
    }
    Write-Output "Encrypted $Kind session snapshot saved to PRIVATE repository."
}
function Read-Cache($Entry) {
    if (!$Entry -or $Entry.asset -notmatch '^chrome-(portable|full)-[0-9a-z-]+\.enc$') { throw 'Invalid cache asset reference.' }
    $dir=Join-Path $env:RUNNER_TEMP ('chrome-restore-'+[Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    & gh release download $script:CacheTag --repo $env:CHROME_CACHE_REPO --pattern $Entry.asset --dir $dir 1>$null 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot download private Chrome cache.' }
    $path=Join-Path $dir $Entry.asset
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $Entry.sha256) { throw 'Chrome cache SHA256 mismatch.' }
    return ,(Unprotect-State $path)
}
function New-ProfileArchive {
    $path=Join-Path $env:RUNNER_TEMP ('chrome-profile-'+[Guid]::NewGuid().ToString('N')+'.zip')
    $archive=[IO.Compression.ZipFile]::Open($path,[IO.Compression.ZipArchiveMode]::Create)
    $root=[IO.Path]::GetFullPath($script:ChromeProfileRoot).TrimEnd('\')+'\'
    try {
        foreach ($file in Get-ChildItem -LiteralPath $script:ChromeProfileRoot -File -Recurse -Force) {
            if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $relative=$file.FullName.Substring($root.Length)
            if ($relative -match '(^|\\)(Cache|Code Cache|GPUCache|ShaderCache|DawnCache|Crashpad)(\\|$)' -or $relative -match '(^|\\)Singleton') { continue }
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive,$file.FullName,$relative.Replace('\','/'),[IO.Compression.CompressionLevel]::Optimal) | Out-Null
        }
    } finally { $archive.Dispose() }
    return ,([IO.File]::ReadAllBytes($path))
}
function Restore-ProfileArchive([byte[]]$Bytes) {
    $stream=[IO.MemoryStream]::new($Bytes,$false)
    $archive=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Read)
    $root=[IO.Path]::GetFullPath($script:ChromeProfileRoot).TrimEnd('\')+'\'
    try {
        $expanded=0L
        foreach ($entry in $archive.Entries) {
            $expanded+=$entry.Length
            if ($expanded -gt 2GB) { throw 'Expanded browser cache exceeds the restore limit.' }
            $destination=[IO.Path]::GetFullPath((Join-Path $root $entry.FullName))
            if (!$destination.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe browser archive path.' }
            if ($entry.FullName.EndsWith('/')) { New-Item -ItemType Directory -Path $destination -Force | Out-Null; continue }
            New-Item -ItemType Directory -Path ([IO.Path]::GetDirectoryName($destination)) -Force | Out-Null
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$destination,$true)
        }
    } finally { $archive.Dispose(); $stream.Dispose() }
}

function Restore-Browser {
    $manifest=(Get-Manifest).value
    New-Item -ItemType Directory -Path $script:ChromeProfileRoot -Force | Out-Null
    if ($manifest.ContainsKey('full')) {
        try { Restore-ProfileArchive (Read-Cache $manifest.full) }
        catch { if (!$manifest.ContainsKey('previous_full')) { throw }; Restore-ProfileArchive (Read-Cache $manifest.previous_full) }
    }
    Start-Headless $script:ChromeProfileRoot
    try {
        if ($manifest.ContainsKey('portable')) {
            try { $state=ConvertFrom-Json ([Text.Encoding]::UTF8.GetString((Read-Cache $manifest.portable))) -AsHashtable -Depth 100 }
            catch { if (!$manifest.ContainsKey('previous_portable')) { throw }; $state=ConvertFrom-Json ([Text.Encoding]::UTF8.GetString((Read-Cache $manifest.previous_portable))) -AsHashtable -Depth 100 }
            Restore-PortableState $state
            Start-Sleep -Seconds 2
            Write-Output 'Saved Chrome cookies, tabs and website storage restored.'
        } else { Write-Output 'No previous portable snapshot; a new browser session is ready.' }
    } finally { Stop-Chrome }
}
function Configure-Desktop {
    if (!$env:DESKTOP_PASSWORD) { throw 'CHROME_RDP_DESKTOP_PASSWORD is missing.' }
    Set-LocalUser -Name 'runneradmin' -Password (ConvertTo-SecureString $env:DESKTOP_PASSWORD -AsPlainText -Force)
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name UserAuthentication -Value 1
    Set-Service TermService -StartupType Automatic
    Start-Service TermService
    Get-NetFirewallRule -Name 'RemoteDesktop*' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
    $ts=Get-NetAdapter | Where-Object { $_.InterfaceDescription -like '*Tailscale*' } | Select-Object -First 1
    if (!$ts) { throw 'Tailscale interface was not found.' }
    $address=Get-NetIPAddress -InterfaceIndex $ts.ifIndex -AddressFamily IPv4 | Where-Object { $_.IPAddress -like '100.*' } | Select-Object -First 1 -ExpandProperty IPAddress
    if (!$address) { throw 'Tailscale IPv4 is not ready.' }
    New-NetFirewallRule -Name 'ChromeRdpTailnet' -DisplayName 'Chrome RDP through Tailscale only' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -LocalAddress $address -RemoteAddress '100.64.0.0/10' -InterfaceAlias $ts.Name | Out-Null
    $chromeArgs="--user-data-dir=`"$script:ChromeProfileRoot`" --remote-debugging-port=$script:Port --remote-debugging-address=127.0.0.1 --restore-last-session --no-first-run --no-default-browser-check"
    $action=New-ScheduledTaskAction -Execute (Get-Chrome) -Argument $chromeArgs
    $trigger=New-ScheduledTaskTrigger -AtLogOn -User 'runneradmin'
    $principal=New-ScheduledTaskPrincipal -UserId 'runneradmin' -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName 'ChromeRdpBrowser' -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null
    $shortcut=(New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Chrome Session.lnk'))
    $shortcut.TargetPath=Get-Chrome; $shortcut.Arguments=$chromeArgs; $shortcut.Save()
    @"
## Chrome 远程桌面已就绪
- RDP 地址：``$address``
- 用户名：``runneradmin``
- 密码：使用已配置的 CHROME_RDP_DESKTOP_PASSWORD
- 先将 RDP 客户端设备加入同一 Tailscale 网络。
- Chrome 将在登录桌面后自动打开，也可点击桌面 Chrome Session。
- 每 5 分钟加密保存会话；无定时和自动重启，结束后需手动再次启动。
- 缓存仓库：$env:CHROME_CACHE_REPO（私有）
"@ | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
    Set-Content -LiteralPath $script:ReadyFile -Value 'ready'
}
function Save-Portable {
    $state=Export-PortableState
    $json=ConvertTo-Json $state -Depth 100 -Compress
    Publish-Cache 'portable' ([Text.Encoding]::UTF8.GetBytes($json))
}
function Verify-Cache {
    $original=$script:ChromeProfileRoot
    $script:ChromeProfileRoot=Join-Path $env:RUNNER_TEMP ('chrome-verify-'+[Guid]::NewGuid().ToString('N'))
    $expected=[Text.Encoding]::UTF8.GetBytes('{"format":1,"cookies":[],"pages":[]}')
    $encrypted=Join-Path $env:RUNNER_TEMP 'chrome-verify.enc'
    Protect-State $expected $encrypted
    $actual=Unprotect-State $encrypted
    if ([Convert]::ToBase64String($actual) -ne [Convert]::ToBase64String($expected)) { throw 'AES-GCM round trip failed.' }
    $tampered=[IO.File]::ReadAllBytes($encrypted); $tampered[$tampered.Length-1]=$tampered[$tampered.Length-1] -bxor 1
    $tamperFile=Join-Path $env:RUNNER_TEMP 'chrome-tampered.enc'; [IO.File]::WriteAllBytes($tamperFile,$tampered)
    $rejected=$false
    try { $null=Unprotect-State $tamperFile } catch { $rejected=$true }
    if (!$rejected) { throw 'AES-GCM did not reject a corrupted snapshot.' }
    $listener=[Net.HttpListener]::new()
    $tcp=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0); $tcp.Start()
    $testPort=$tcp.LocalEndpoint.Port; $tcp.Stop()
    $testUrl="http://127.0.0.1:$testPort/"
    $listener.Prefixes.Add($testUrl); $listener.Start()
    $server=Start-ThreadJob -ArgumentList $listener -ScriptBlock {
        param($listener)
        try {
            while ($listener.IsListening) {
                $context=$listener.GetContext()
                $bytes=[Text.Encoding]::UTF8.GetBytes('<!doctype html><title>Session cache test</title>')
                $context.Response.ContentType='text/html'; $context.Response.ContentLength64=$bytes.Length
                $context.Response.OutputStream.Write($bytes,0,$bytes.Length); $context.Response.Close()
            }
        } catch { }
    }
    try {
        Start-Headless $script:ChromeProfileRoot
        $cdp=Open-Cdp
        try {
            $null=Invoke-Cdp $cdp 'Storage.setCookies' @{ cookies=@(@{name='chrome_rdp_probe';value='portable';domain='example.invalid';path='/';secure=$true;httpOnly=$true}) }
            $target=(Invoke-Cdp $cdp 'Target.createTarget' @{url=$testUrl}).targetId
            $session=(Invoke-Cdp $cdp 'Target.attachToTarget' @{targetId=$target;flatten=$true}).sessionId
            try {
                $stored=$false
                for ($i=0; $i -lt 20; $i++) {
                    $result=Invoke-Cdp $cdp 'Runtime.evaluate' @{expression="location.origin==='$($testUrl.TrimEnd('/'))' && (localStorage.setItem('probe','local-ok'),sessionStorage.setItem('probe','session-ok'),true)";returnByValue=$true} $session
                    if ($result.result.ContainsKey('value') -and $result.result.value -eq $true) { $stored=$true; break }
                    Start-Sleep -Milliseconds 250
                }
                if (!$stored) { throw 'Local test page storage setup failed.' }
            } finally { $null=Invoke-Cdp $cdp 'Target.detachFromTarget' @{sessionId=$session} }
        } finally { Close-Cdp $cdp }
        $state=Export-PortableState
        if (!($state.cookies | Where-Object { $_.name -eq 'chrome_rdp_probe' -and $_.value -eq 'portable' })) { throw 'Chrome cookie export failed.' }
        if (!($state.pages | Where-Object { $_.url -eq $testUrl -and $_.local['probe'] -eq 'local-ok' -and $_.session['probe'] -eq 'session-ok' })) { throw 'Website storage export failed.' }
        Stop-Chrome
        $archive=New-ProfileArchive
        $script:ChromeProfileRoot=Join-Path $env:RUNNER_TEMP ('chrome-verify-restored-'+[Guid]::NewGuid().ToString('N'))
        Restore-ProfileArchive $archive
        Start-Headless $script:ChromeProfileRoot
        Restore-PortableState $state
        $restored=$null
        for ($i=0; $i -lt 20; $i++) {
            $restored=Export-PortableState
            if ($restored.pages | Where-Object { $_.url -eq $testUrl -and $_.local['probe'] -eq 'local-ok' -and $_.session['probe'] -eq 'session-ok' }) { break }
            Start-Sleep -Milliseconds 250
        }
        if (!($restored.cookies | Where-Object { $_.name -eq 'chrome_rdp_probe' -and $_.value -eq 'portable' })) { throw 'Chrome cookie restore on new profile failed.' }
        if (!($restored.pages | Where-Object { $_.url -eq $testUrl -and $_.local['probe'] -eq 'local-ok' -and $_.session['probe'] -eq 'session-ok' })) { throw 'Website storage restore failed.' }
        Ensure-CacheRelease
        $name='chrome-probe-'+[Guid]::NewGuid().ToString('N')+'.enc'
        $probe=Join-Path $env:RUNNER_TEMP $name
        Protect-State $expected $probe
        & gh release upload $script:CacheTag $probe --repo $env:CHROME_CACHE_REPO 1>$null 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Private encrypted storage write failed.' }
        $download=Join-Path $env:RUNNER_TEMP ('chrome-probe-download-'+[Guid]::NewGuid().ToString('N'))
        & gh release download $script:CacheTag --repo $env:CHROME_CACHE_REPO --pattern $name --dir $download 1>$null 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Private encrypted storage read failed.' }
        if ([Convert]::ToBase64String((Unprotect-State (Join-Path $download $name))) -ne [Convert]::ToBase64String($expected)) { throw 'Private storage round trip failed.' }
        $release=Invoke-GhJson @('api',"repos/$env:CHROME_CACHE_REPO/releases/tags/$script:CacheTag")
        $asset=$release.assets | Where-Object { $_.name -eq $name } | Select-Object -First 1
        if ($asset) { $null=Invoke-GhJson @('api','--method','DELETE',"repos/$env:CHROME_CACHE_REPO/releases/assets/$($asset.id)") }
        $script:CacheIndex="cache/validation-$env:GITHUB_RUN_ID.json"; $script:PruneCache=$false
        Publish-Cache 'portable' $expected
        $manifest=Get-Manifest
        if ([Convert]::ToBase64String((Read-Cache $manifest.value.portable)) -ne [Convert]::ToBase64String($expected)) { throw 'Cache manifest round trip failed.' }
        $release=Invoke-GhJson @('api',"repos/$env:CHROME_CACHE_REPO/releases/tags/$script:CacheTag")
        $asset=$release.assets | Where-Object { $_.name -eq $manifest.value.portable.asset } | Select-Object -First 1
        if ($asset) { $null=Invoke-GhJson @('api','--method','DELETE',"repos/$env:CHROME_CACHE_REPO/releases/assets/$($asset.id)") }
        $request=Join-Path $env:RUNNER_TEMP 'chrome-validation-cleanup.json'
        [IO.File]::WriteAllText($request,(ConvertTo-Json @{message='Remove completed cache validation pointer';sha=$manifest.sha;branch='main'}))
        $null=Invoke-GhJson @('api','--method','DELETE',"repos/$env:CHROME_CACHE_REPO/contents/$script:CacheIndex",'--input',$request)
        Write-Output 'Verified: cookies, localStorage, sessionStorage, profile archive, authenticated encryption, PRIVATE asset and manifest round trips. No RDP was opened.'
        'Cookie、网页本地存储、会话存储、完整配置归档、加密和私有缓存索引测试通过；未开放 RDP。' | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
    } finally {
        try { Stop-Chrome } catch { }
        $listener.Stop(); $listener.Close()
        $server | Stop-Job; $server | Remove-Job -Force
        $script:ChromeProfileRoot=$original
        $script:CacheIndex='cache/manifest.json'; $script:PruneCache=$true
    }
}

switch ($Mode) {
    'Prepare' { Test-Configuration; Install-Chrome; Write-Output 'Chrome and PRIVATE encrypted cache configuration are ready.' }
    'Verify' { Test-Configuration; Verify-Cache }
    'Restore' { Test-Configuration; Restore-Browser; Configure-Desktop }
    'Serve' {
        if (!(Test-Path -LiteralPath $script:ReadyFile)) { throw 'Desktop setup did not complete.' }
        $minutes=0
        if (![int]::TryParse($env:DESKTOP_MINUTES,[ref]$minutes) -or $minutes -lt 1 -or $minutes -gt 330) { throw 'Desktop duration must be 1..330 minutes.' }
        $end=[DateTimeOffset]::UtcNow.AddMinutes($minutes)
        $next=[DateTimeOffset]::UtcNow.AddMinutes(5)
        while ([DateTimeOffset]::UtcNow -lt $end) {
            if ([DateTimeOffset]::UtcNow -ge $next) {
                try { Save-Portable } catch { Write-Warning 'Chrome was closed or a checkpoint failed; previous snapshots were retained.' }
                $next=[DateTimeOffset]::UtcNow.AddMinutes(5)
            }
            Start-Sleep -Seconds 5
        }
    }
    'Finalize' {
        if (Test-Path -LiteralPath $script:ReadyFile) {
            try {
                $cdp=$null
                try { $cdp=Open-Cdp } catch { Start-Headless $script:ChromeProfileRoot } finally { Close-Cdp $cdp }
                Save-Portable
                Stop-Chrome
                Publish-Cache 'full' (New-ProfileArchive)
            } finally {
                Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 1
                Get-NetFirewallRule -Name 'ChromeRdpTailnet' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
            }
        }
    }
}
