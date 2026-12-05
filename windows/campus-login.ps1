param(
    [switch]$Once,
    [switch]$Install,
    [switch]$RemoveStartup,
    [switch]$Background
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Numerics
Add-Type -TypeDefinition @'
using System;
using System.Net;
public static class CampusNetworkBinding {
    public static IPAddress Address;
    public static IPEndPoint Bind(ServicePoint servicePoint, IPEndPoint remote, int retry) {
        return new IPEndPoint(Address, 0);
    }
    public static void Apply(ServicePoint servicePoint) {
        servicePoint.BindIPEndPointDelegate = Bind;
    }
}
'@
$portal = 'http://172.18.18.61:8080'
$expectedModulus = '94dd2a8675fb779e6b9f7103698634cd400f27a154afa67af6166a43fc26417222a79506d34cacc7641946abda1785b7acf9910ad6a0978c91ec84d40b71d2891379af19ffb333e7517e390bd26ac312fe940c340466b4a5d4af1d65c3b5944078f96a1a51a5a53e4bc302818b7c9f63c4a1b07bd7d874cef1c3d4b2f5eb7871'
$configDir = Join-Path $env:LOCALAPPDATA 'CampusLogin'
$configFile = Join-Path $configDir 'config.json'
$logFile = Join-Path $configDir 'campus-login.log'
$startupFile = Join-Path ([Environment]::GetFolderPath('Startup')) 'CampusLogin.lnk'

function Write-Status([string]$Message) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    try { Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8 } catch { }
}

function Get-FailureReason($ErrorRecord) {
    $exception = $ErrorRecord.Exception
    while ($exception) {
        if ($exception -is [System.Net.WebException]) {
            $reason = '网络状态=' + $exception.Status
            if ($exception.Response -and $exception.Response -is [System.Net.HttpWebResponse]) {
                $reason += ', HTTP=' + [int]$exception.Response.StatusCode
            }
            return $reason
        }
        if ($exception -is [System.Net.Sockets.SocketException]) {
            return '套接字错误=' + $exception.SocketErrorCode
        }
        $last = $exception.GetType().Name
        $exception = $exception.InnerException
    }
    return '错误类型=' + $last
}

function Get-CampusWifiAddress {
    $interfaces = & netsh.exe wlan show interfaces 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $interfaceGuid = $null
    foreach ($line in $interfaces) {
        if ($line -match '^\s*GUID\s*:\s*([0-9a-fA-F-]+)\s*$') { $interfaceGuid = $Matches[1] }
        if ($line -match '^\s*SSID\s*:\s*(.*?)\s*$' -and
            ($Matches[1] -ceq 'HUST_WIRELESS' -or $Matches[1] -ceq 'HUST_WIRELESS_2.4G')) {
            if (-not $interfaceGuid) { return $null }
            $adapter = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { [guid]$_.InterfaceGuid -eq [guid]$interfaceGuid })
            if ($adapter.Count -ne 1) { return $null }
            $address = @(Get-NetIPAddress -InterfaceIndex $adapter[0].ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.AddressState -eq 'Preferred' -and $_.IPAddress -notlike '169.254.*' } |
                Select-Object -First 1)
            if ($address.Count) { return $address[0].IPAddress }
            return $null
        }
    }
    return $null
}

function Invoke-PortalRequest([string]$Url, [string]$Body = $null) {
    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Proxy = $null
    $request.AllowAutoRedirect = $false
    $request.KeepAlive = $false
    $request.Timeout = 10000
    $request.ReadWriteTimeout = 10000
    [CampusNetworkBinding]::Apply($request.ServicePoint)
    if ($null -ne $Body) {
        $request.Method = 'POST'
        $request.ContentType = 'application/x-www-form-urlencoded; charset=UTF-8'
        $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
        $request.ContentLength = $bytes.Length
        $stream = $request.GetRequestStream()
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
    }
    $response = $request.GetResponse()
    try {
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
        return @{ Status = [int]$response.StatusCode; Location = $response.Headers['Location']; Body = $text }
    } finally { $response.Dispose() }
}

function Invoke-CurlProbe([string]$Address, [string]$Url) {
    $bodyFile = [IO.Path]::GetTempFileName()
    try {
        $info = @(& curl.exe --noproxy '*' -4 --interface $Address --max-time 10 -s `
            -o $bodyFile -w "%{http_code}`n%{redirect_url}`n" $Url)
        $code = $LASTEXITCODE
        if ($code -ne 0 -or $info.Count -lt 1) {
            Write-Status ("备用探测连接失败（curl={0}）。" -f $code)
            return $null
        }
        $location = if ($info.Count -gt 1) { $info[1] } else { '' }
        return @{ Status = [int]$info[0]; Location = $location; Body = [IO.File]::ReadAllText($bodyFile) }
    } finally {
        Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-CurlPost([string]$Address, [string]$Url, [string]$Body) {
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = "$env:SystemRoot\System32\curl.exe"
    $start.Arguments = '--noproxy * -4 --interface ' + $Address +
        ' --max-time 15 -sS --fail --header "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" --data-binary @- "' + $Url + '"'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw 'Unable to start curl.' }
        $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.Close()
        $response = $process.StandardOutput.ReadToEnd()
        $null = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw ("curl exit code " + $process.ExitCode) }
        return $response
    } finally { $process.Dispose() }
}

function Read-LoginConfig {
    if (-not (Test-Path -LiteralPath $configFile)) { throw '配置文件不存在。' }
    $config = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $config.username -or -not $config.password -or
        $config.username -eq 'YOUR_ACCOUNT' -or $config.password -eq 'YOUR_PASSWORD') {
        throw '请在 config.json 填写账号和密码。'
    }
    return $config
}

function Convert-HexInteger([string]$Hex) {
    return [System.Numerics.BigInteger]::Parse('0' + $Hex, [System.Globalization.NumberStyles]::AllowHexSpecifier)
}

function Get-EncryptedPassword([string]$Text, [string]$Modulus, [string]$Exponent) {
    $mod = Convert-HexInteger $Modulus
    $exp = Convert-HexInteger $Exponent
    $digits = [Math]::Ceiling($Modulus.TrimStart('0').Length / 4.0)
    $chunkSize = 2 * ($digits - 1)
    if ($chunkSize -lt 2) { throw 'Invalid portal public key.' }
    $chars = $Text.ToCharArray()
    [array]::Reverse($chars)
    $blocks = @()
    for ($offset = 0; $offset -lt $chars.Length; $offset += $chunkSize) {
        $number = [System.Numerics.BigInteger]::Zero
        for ($i = 0; $i -lt $chunkSize; $i += 2) {
            $a = if ($offset + $i -lt $chars.Length) { [int][char]$chars[$offset + $i] } else { 0 }
            $b = if ($offset + $i + 1 -lt $chars.Length) { [int][char]$chars[$offset + $i + 1] } else { 0 }
            $number += [System.Numerics.BigInteger]($a + ($b -shl 8)) * [System.Numerics.BigInteger]::Pow(256, $i)
        }
        $hex = [System.Numerics.BigInteger]::ModPow($number, $exp, $mod).ToString('x').TrimStart('0')
        if (-not $hex) { $hex = '0' }
        $blocks += $hex.PadLeft([int]([Math]::Ceiling($hex.Length / 4.0) * 4), '0')
    }
    return $blocks -join ' '
}

function Encode-Form($Values) {
    return (($Values.GetEnumerator() | ForEach-Object {
        [Uri]::EscapeDataString([string]$_.Key) + '=' + [Uri]::EscapeDataString([string]$_.Value)
    }) -join '&')
}

function Invoke-Login($Credential) {
    $address = Get-CampusWifiAddress
    if (-not $address) { Write-Status '未连接指定校园网 Wi-Fi，或尚未获得 IPv4 地址。'; return }
    [CampusNetworkBinding]::Address = [Net.IPAddress]::Parse($address)
    $script:requestStage = '联网探测'
    try {
        $probe = Invoke-PortalRequest 'http://connectivitycheck.gstatic.com/generate_204'
    } catch {
        Write-Status ("主要探测失败（{0}），正在尝试备用探测。" -f (Get-FailureReason $_))
        $probe = $null
        foreach ($url in @(
            'http://connectivitycheck.gstatic.com/generate_204',
            'http://www.msftconnecttest.com/connecttest.txt',
            'http://captive.apple.com/hotspot-detect.html'
        )) {
            $candidate = Invoke-CurlProbe $address $url
            if ($candidate -and ($candidate.Status -eq 204 -or $candidate.Location -or
                $candidate.Body -match 'location\.href\s*=\s*[''"]')) {
                $probe = $candidate
                break
            }
        }
        if (-not $probe) { Write-Status '备用探测未发现认证页面。'; return }
    }
    if ($probe.Status -eq 204) { Write-Status '网络已连接。'; return }
    $redirect = $probe.Location
    if (-not $redirect -and $probe.Status -eq 200 -and $probe.Body -match 'location\.href\s*=\s*[''"]([^''"]+)[''"]') {
        $redirect = $Matches[1]
    }
    if (-not $redirect) { Write-Status '未检测到校园网认证页面。'; return }
    $uri = $null
    if (-not [Uri]::TryCreate($redirect, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'http' -or $uri.Host -ne '172.18.18.61' -or
        $uri.Port -ne 8080 -or $uri.AbsolutePath -cne '/eportal/index.jsp' -or -not $uri.Query) {
        Write-Status '跳转地址不符合预期，已跳过。'; return
    }
    $query = $uri.Query.Substring(1)
    $macPart = @($query -split '&' | Where-Object { $_ -cmatch '^mac=' })
    if ($macPart.Count -ne 1) { Write-Status '认证地址缺少有效的 MAC 参数。'; return }
    $mac = [Uri]::UnescapeDataString($macPart[0].Substring(4))
    if (-not $mac) { Write-Status '认证地址的 MAC 参数为空。'; return }
    $encodedQuery = [Uri]::EscapeDataString($query)
    $script:requestStage = '获取认证信息'
    $page = Invoke-CurlPost $address "$portal/eportal/InterFace.do?method=pageInfo" (Encode-Form @{ queryString = $encodedQuery })
    if (-not $page) { Write-Status '认证服务器返回了空信息，未提交登录。'; return }
    $info = $page | ConvertFrom-Json
    if ($info.passwordEncrypt -ne 'true' -or $info.publicKeyExponent -ne '10001' -or
        $info.publicKeyModulus -ne $expectedModulus) {
        Write-Status '认证公钥或加密方式已变化，已停止登录，请检查认证页面。'; return
    }
    $cipher = Get-EncryptedPassword ([string]$Credential.password + '>' + $mac) $info.publicKeyModulus $info.publicKeyExponent
    Write-Status '正在尝试校园网登录...'
    $form = Encode-Form @{
        userId = $Credential.username; password = $cipher; service = ''; queryString = $encodedQuery
        operatorPwd = ''; operatorUserId = ''; validcode = ''; passwordEncrypt = 'true'
    }
    $script:requestStage = '提交登录'
    $response = Invoke-CurlPost $address "$portal/eportal/InterFace.do?method=login" $form
    $result = $response | ConvertFrom-Json
    if ($result.result -eq 'success') {
        Write-Status '认证服务器报告登录成功。'
    } else {
        Write-Status '登录未成功，请检查账号、密码或打开校园网认证页查看提示。'
    }
}

if ($RemoveStartup) {
    if (Test-Path -LiteralPath $startupFile) { Remove-Item -LiteralPath $startupFile -Force }
    Write-Host '已移除自动启动项，已保存的账号密码未删除。'
    exit 0
}

if (-not (Test-Path -LiteralPath $configFile)) {
    New-Item -ItemType Directory -Force -Path $configDir | Out-Null
    $template = @'
{
  "username": "YOUR_ACCOUNT",
  "password": "YOUR_PASSWORD"
}
'@
    $template | Set-Content -LiteralPath $configFile -Encoding UTF8
}
if ($Install) {
    try { $credential = Read-LoginConfig } catch {
        Write-Host "请先修改配置文件中的账号和密码，再重新运行安装：$configFile"
        exit 1
    }
}

if ($Install) {
    $installedScript = Join-Path $configDir 'campus-login.ps1'
    if ([IO.Path]::GetFullPath($PSCommandPath) -ne [IO.Path]::GetFullPath($installedScript)) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
    }
    $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($startupFile)
    $shortcut.TargetPath = Join-Path $PSHOME 'powershell.exe'
    $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $installedScript + '" -Background'
    $shortcut.WorkingDirectory = $configDir
    $shortcut.Save()
    Write-Host '正在立即检查当前网络...'
    try { Invoke-Login $credential } catch {
        Write-Status ("{0}失败（{1}）。" -f $script:requestStage, (Get-FailureReason $_))
    }
    Start-Process -FilePath $shortcut.TargetPath -ArgumentList $shortcut.Arguments -WindowStyle Hidden
    Write-Host '安装完成：当前 Windows 用户登录后自动启动，现已在后台运行。'
    exit 0
}

$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\CampusLogin-Auto', [ref]$created)
if (-not $created) {
    Write-Host '自动登录已在运行。'
    $mutex.Dispose()
    exit 0
}
try {
    Write-Status '自动登录已启动，仅在指定校园网 Wi-Fi 上检查。'
    do {
        try {
            $script:requestStage = '读取配置'
            $credential = Read-LoginConfig
            Invoke-Login $credential
        } catch {
            Write-Status ("{0}失败（{1}）。" -f $script:requestStage, (Get-FailureReason $_))
        }
        if (-not $Once) { Start-Sleep -Seconds 120 }
    } while (-not $Once)
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
