param([switch]$Stop, [switch]$Background, [switch]$Logs, [switch]$Status, [switch]$FindIp, [switch]$Setup, [switch]$Check, [switch]$SwapServers, [switch]$Summary, [switch]$ResetPac, [string]$CustomIp)
# -Setup, -FindIp (CF IP tester), -Check, -SwapServers, -Summary, -ResetPac, -Logs, -Status, -Stop, -Background
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$ListFile = Join-Path $Root 'lists\list-proxy.txt'
$LogFile = Join-Path $PSScriptRoot 'ws-proxy.log'
$RegPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'

$script:mutex = $null
$script:acquired = $false
function Fail([string]$msg) {
    Write-Host "ws-proxy: $msg" -ForegroundColor Red
    if ($logReady) { [WsProxy]::Log("ERR  $msg") }
    else { try { "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) $msg" | Out-File -LiteralPath $LogFile -Append -Encoding UTF8 } catch { } }
    if ($script:acquired -and $script:mutex) {
        try { $script:mutex.ReleaseMutex() } catch { }
        try { $script:mutex.Dispose() } catch { }
    }
    elseif ($script:mutex) {
        try { $script:mutex.Dispose() } catch { }
    }
    $script:acquired = $false
    $script:mutex = $null
    # pause in interactive modes so cls in service.bat won't wipe the error right away
    if (-not ($Background -or $Stop -or $Summary)) { Read-Host 'Press Enter to close' }
    exit 1
}
trap { Fail "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" }

function Test-NamedMutex([string]$name) {
    $m = $null
    try { if (-not [System.Threading.Mutex]::TryOpenExisting($name, [ref]$m)) { return $false }; $m.Dispose() } catch [System.UnauthorizedAccessException] { }
    return $true
}

if ($Status) {
    try { $on = Test-NamedMutex 'Local\zapret-ws-proxy' } catch { Write-Host 'Cannot check WS proxy status.'; exit 2 }
    if ($on) { Write-Host 'WS proxy is RUNNING.'; exit 0 } else { Write-Host 'WS proxy is NOT running.'; exit 1 }
}

if ($Logs) {
    $host.UI.RawUI.WindowTitle = 'zapret: ws-proxy log'
    # while this mutex exists, the proxy logs every connection
    $debug = New-Object System.Threading.Mutex($false, 'Local\zapret-ws-proxy-debug')
    Write-Host "Closing this window does not stop the proxy.`nPRX = proxy, DIR = direct.`n"
    $buf = New-Object byte[] 65536; $gen = $null; $pos = 0L; $was = $null
    while ($true) {
        $on = Test-NamedMutex 'Local\zapret-ws-proxy'
        if ($on -ne $was) { $was = $on; if ($on) { Write-Host 'WS proxy is running.' -ForegroundColor Green } else { Write-Host 'WS proxy is not running.' -ForegroundColor Yellow } }
        try {
            $f = [System.IO.File]::Open($LogFile, 'Open', 'Read', 'ReadWrite')
            try {
                # new creation time = proxy restarted, shorter file = log rotated: read from the beginning
                $ct = [System.IO.File]::GetCreationTimeUtc($LogFile)
                if ($ct -ne $gen -or $pos -gt $f.Length) { $gen = $ct; $pos = 0L }
                [void]$f.Seek($pos, 'Begin')
                $n = $f.Read($buf, 0, $buf.Length)
                $e = if ($n -gt 0) { [Array]::LastIndexOf($buf, [byte]10, $n - 1) } else { -1 }
                if ($e -ge 0) {
                    foreach ($l in [System.Text.Encoding]::UTF8.GetString($buf, 0, $e).Split([char]10)) {
                        $l = $l.TrimEnd([char]13)
                        if ($l -cmatch ' (ERR|FAIL) ') { Write-Host $l -ForegroundColor Red }
                        elseif ($l -cmatch ' WARN ') { Write-Host $l -ForegroundColor Yellow }
                        elseif ($l -cmatch '^\d{2}:\d{2}:\d{2} DIR  ') { Write-Host $l -ForegroundColor DarkGray }
                        else { Write-Host $l }
                    }
                    $pos += $e + 1
                }
            }
            finally { $f.Dispose() }
        }
        catch { }
        Start-Sleep -Milliseconds 250
    }
}

# validate worker URL, preserve port/path/query, and block reserved protocol params
function Resolve-WorkerUrl([string]$value, [switch]$FromSetup) {
    $s = "$value".Trim().Trim('"', "'").Trim()
    if (-not $s) { return $null }
    if ($FromSetup) {
        if ($s -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') { $s = "wss://$s" }
        $s = $s -replace '^https://', 'wss://'
    }
    $u = $null
    if (-not [Uri]::TryCreate($s, [UriKind]::Absolute, [ref]$u)) { return $null }
    if ($u.Scheme -ne 'wss' -or -not $u.Host -or $u.Port -lt 1 -or $u.UserInfo -or $u.Fragment) { return $null }
    $hn = $u.DnsSafeHost.ToLowerInvariant()
    if (-not $hn -or $hn -notmatch '^[a-z0-9.-]+$' -or -not $hn.Contains('.')) { return $null }
    if ($u.Query) {
        foreach ($pair in $u.Query.TrimStart('?').Split('&')) {
            if (-not $pair) { continue }
            $qk = [Uri]::UnescapeDataString($pair.Split('=')[0])
            if ($qk -in @('k', 'h', 'p')) { return $null }
        }
    }
    return $u
}

function Get-NormalizedWorkerHost([string]$raw) {
    $u = Resolve-WorkerUrl $raw -FromSetup
    if ($u) { return $u.DnsSafeHost.ToLowerInvariant() }
    return ''
}

function Set-IniValues([string]$path, [string]$section, [hashtable]$values) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($item in @(Get-Content -LiteralPath $path -Encoding UTF8)) { if ($null -ne $item) { $lines.Add([string]$item) } }
    $inSec = $false; $secFound = $false; $lastSecLine = -1
    $done = @{}
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[\s*([a-z]+)\s*\]\s*$') {
            if ($inSec) { break }
            $inSec = ($Matches[1].ToLower() -eq $section)
            if ($inSec) { $secFound = $true; $lastSecLine = $i }
            continue
        }
        if ($inSec) {
            # skip blank lines for $lastSecLine so new keys insert inside the section, not flush against the next one
            if ($lines[$i].Trim() -ne '') { $lastSecLine = $i }
            if ($lines[$i] -match '^\s*([a-z_]+)\s*=') {
                $k = $Matches[1].ToLower()
                if ($values.ContainsKey($k)) {
                    $lines[$i] = "$k=$($values[$k])"
                    $done[$k] = $true
                }
            }
        }
    }
    if (-not $secFound) { return $false }
    $insertAt = $lastSecLine + 1
    foreach ($k in $values.Keys) {
        if (-not $done.ContainsKey($k)) {
            $lines.Insert($insertAt, "$k=$($values[$k])")
            $insertAt++
        }
    }
    [System.IO.File]::WriteAllLines($path, $lines, (New-Object System.Text.UTF8Encoding($false)))
    return $true
}

function Add-HostToList([string]$file, [string]$hostName) {
    $dir = Split-Path -Parent $file
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # keep placeholder entry so winws2 won't fail on an empty list file
    $existing = if (Test-Path -LiteralPath $file -PathType Leaf) { @(Get-Content -LiteralPath $file -Encoding UTF8) } else { @('# Never leave this file empty', 'domain.example.abc') }
    foreach ($line in $existing) {
        if ($null -ne $line -and $line.Trim().ToLowerInvariant() -eq $hostName) { return $false }
    }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($line in $existing) { if ($null -ne $line) { $list.Add([string]$line) } }
    while ($list.Count -gt 0 -and $list[$list.Count - 1].Trim() -eq '') { $list.RemoveAt($list.Count - 1) }
    $list.Add($hostName)
    [System.IO.File]::WriteAllLines($file, $list, (New-Object System.Text.UTF8Encoding($false)))
    return $true
}

function Swap-IniSections([string]$path, [string]$secA, [string]$secB) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    $lines = @(Get-Content -LiteralPath $path -Encoding UTF8)
    $preamble = New-Object System.Collections.Generic.List[string]
    $blocks = New-Object System.Collections.Generic.List[object]
    $curName = $null
    $curLines = $null
    foreach ($raw in $lines) {
        $line = if ($null -eq $raw) { '' } else { [string]$raw }
        if ($line -match '^\s*\[\s*([a-z]+)\s*\]\s*$') {
            if ($null -ne $curName) {
                while ($curLines.Count -gt 0 -and $curLines[$curLines.Count - 1].Trim() -eq '') { $curLines.RemoveAt($curLines.Count - 1) }
                $blocks.Add([pscustomobject]@{ Name = $curName; Lines = $curLines.ToArray() })
            }
            $curName = $Matches[1].ToLower()
            $curLines = New-Object System.Collections.Generic.List[string]
            $curLines.Add($line)
            continue
        }
        if ($null -eq $curName) { $preamble.Add($line) }
        else { $curLines.Add($line) }
    }
    if ($null -ne $curName) {
        while ($curLines.Count -gt 0 -and $curLines[$curLines.Count - 1].Trim() -eq '') { $curLines.RemoveAt($curLines.Count - 1) }
        $blocks.Add([pscustomobject]@{ Name = $curName; Lines = $curLines.ToArray() })
    }
    $idxA = -1; $idxB = -1
    for ($i = 0; $i -lt $blocks.Count; $i++) {
        if ($blocks[$i].Name -eq $secA) { $idxA = $i }
        elseif ($blocks[$i].Name -eq $secB) { $idxB = $i }
    }
    if ($idxA -lt 0 -or $idxB -lt 0) { return $false }
    $tmp = $blocks[$idxA]; $blocks[$idxA] = $blocks[$idxB]; $blocks[$idxB] = $tmp
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($line in $preamble) { $out.Add($line) }
    for ($i = 0; $i -lt $blocks.Count; $i++) {
        if ($i -gt 0) { $out.Add('') }
        foreach ($line in $blocks[$i].Lines) { $out.Add($line) }
    }
    [System.IO.File]::WriteAllLines($path, $out, (New-Object System.Text.UTF8Encoding($false)))
    return $true
}

$cfg = @{ port = '1080'; setpac = '1'; verbose = '0' }
$srv = @{ cloudflare = @{ url = ''; key = ''; ip = '' }; deno = @{ url = ''; key = ''; ip = '' } }
$order = New-Object System.Collections.Generic.List[string]
$ini = Join-Path $PSScriptRoot 'ws-proxy-settings.txt'
if (Test-Path -LiteralPath $ini -PathType Leaf) {
    $sec = ''
    foreach ($l in Get-Content -LiteralPath $ini -Encoding UTF8) {
        if ($l -match '^\s*\[\s*([a-z]+)\s*\]\s*$') { $sec = $Matches[1].ToLower(); if ($srv.ContainsKey($sec) -and -not $order.Contains($sec)) { $order.Add($sec) }; continue }
        if ($l -match '^\s*([a-z_]+)\s*=\s*(.*?)\s*$') {
            if ($srv.ContainsKey($sec)) { $srv[$sec][$Matches[1].ToLower()] = $Matches[2] }
            else { $cfg[$Matches[1].ToLower()] = $Matches[2] }
        }
    }
}
$Port = 1080
if (-not [int]::TryParse($cfg.port, [ref]$Port) -or $Port -lt 1 -or $Port -gt 65535) {
    if (-not ($Stop -or $FindIp -or $Setup -or $SwapServers -or $Summary -or $ResetPac)) { Fail "invalid port '$($cfg.port)' in utils\ws-proxy\ws-proxy-settings.txt (must be 1..65535)" }
    $Port = 1080
}
$PacUrl = "http://127.0.0.1:$Port/proxy.pac"

function Test-ValidIp([string]$ip) {
    if ($ip.Trim() -eq '') { return $true }
    $parts = @($ip -split '[,\s]+' | Where-Object { $_ })
    if ($parts.Count -eq 0) { return $true }
    foreach ($p in $parts) {
        $parsedIp = $null
        if (-not (($p.Contains('.') -or $p.Contains(':')) -and [System.Net.IPAddress]::TryParse($p, [ref]$parsedIp))) {
            return $false
        }
    }
    return $true
}

function Get-ConfiguredServers([switch]$Quiet) {
    $list = @()
    foreach ($n in $order) {
        $u = $srv[$n].url; $k = $srv[$n].key; $ip = $srv[$n].ip
        if ($u -eq '' -and $k -eq '') { continue }
        if (-not (Resolve-WorkerUrl $u)) { if (-not $Quiet) { Write-Host "[$n] skipped - invalid url '$u'" -ForegroundColor Yellow }; continue }
        if ($k -eq '' -or $k.StartsWith('CHANGE-ME', [StringComparison]::OrdinalIgnoreCase)) { if (-not $Quiet) { Write-Host "[$n] skipped - key is empty" -ForegroundColor Yellow }; continue }
        if (-not (Test-ValidIp $ip)) { if (-not $Quiet) { Write-Host "[$n] skipped - invalid ip '$ip'" -ForegroundColor Yellow }; continue }
        $list += $n
    }
    return $list
}

# supports optional server preference after domain, e.g. chatgpt.com deno
function Get-ProxyRules {
    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $ListFile -PathType Leaf)) { return $map }
    foreach ($raw in @(Get-Content -LiteralPath $ListFile -Encoding UTF8)) {
        if ($null -eq $raw) { continue }
        $s = ($raw -replace '#.*$', '').Trim().ToLower()
        if ($s -eq '') { continue }
        $parts = $s -split '\s+'
        $dom = ($parts[0] -replace '^https?://', '' -replace '^\*\.', '' -replace '[/:?#].*$', '').Trim('.')
        if ($dom -notmatch '^[a-z0-9._-]+$') { continue }
        $pref = ''
        if ($parts.Count -gt 1) {
            $p = $parts[1].TrimStart('@')
            if ($srv.ContainsKey($p)) { $pref = $p }
        }
        $map[$dom] = $pref
    }
    return $map
}

$PacKey = 'HKCU:\Software\zapret-ws-proxy'
function Test-MyPac([string]$cur, $state) {
    if (-not $cur) { return $false }
    if ($state -and ($cur -ceq $state.Applied -or $cur -ceq $state.Pending)) { return $true }
    # legacy fallback for upgrades from PrevPac-only state, restricted to our exact port
    if ((-not $state -or $null -eq $state.Applied) -and $cur -match "^http://127\.0\.0\.1:$Port/proxy\.pac\?v=\d+$") { return $true }
    return $false
}

if ($Summary) {
    $valid = @(Get-ConfiguredServers -Quiet)
    $srvOut = if ($valid.Count -gt 0) { $valid -join ', ' } else { 'none' }
    $cfOut = '-'
    if ($valid -contains 'cloudflare') {
        $ipParts = @("$($srv.cloudflare.ip)" -split '[,\s]+' | Where-Object { $_ })
        $cfOut = if ($ipParts.Count -gt 0) { $ipParts -join ', ' } else { 'DNS' }
    }
    $runOut = 'stopped'
    try { if (Test-NamedMutex 'Local\zapret-ws-proxy') { $runOut = 'running' } } catch { }
    $pacOut = 'not set'
    if ($cfg.setpac -ne '1') {
        $pacOut = 'disabled'
    }
    else {
        $cur = (Get-ItemProperty -LiteralPath $RegPath -Name AutoConfigURL -ErrorAction SilentlyContinue).AutoConfigURL
        $state = if (Test-Path -LiteralPath $PacKey) { Get-ItemProperty -LiteralPath $PacKey -ErrorAction SilentlyContinue } else { $null }
        if (Test-MyPac "$cur" $state) { $pacOut = 'applied' }
        elseif ($cur) { $pacOut = 'external' }
    }
    $domOut = (Get-ProxyRules).Count
    Write-Output "$srvOut|$cfOut|$runOut|$Port|$pacOut|$domOut"
    if ($valid.Count -gt 0) { exit 0 } else { exit 1 }
}
function Refresh-Proxy {
    if ('WsProxy' -as [type]) { [WsProxy]::RefreshProxy(); return }
    if (-not ('WsProxyHelper.WinInet' -as [type])) {
        Add-Type -MemberDefinition '[DllImport("wininet.dll")]public static extern bool InternetSetOption(IntPtr h,int o,IntPtr b,int l);' -Name WinInet -Namespace WsProxyHelper
    }
    try {
        [void][WsProxyHelper.WinInet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)
        [void][WsProxyHelper.WinInet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)
    }
    catch { }
}
function Set-Pac([bool]$on, [bool]$reload) {
    $cur = (Get-ItemProperty -LiteralPath $RegPath -Name AutoConfigURL -ErrorAction SilentlyContinue).AutoConfigURL
    $state = if (Test-Path -LiteralPath $PacKey) { Get-ItemProperty -LiteralPath $PacKey -ErrorAction SilentlyContinue } else { $null }
    $mine = Test-MyPac "$cur" $state
    if (-not $on) {
        if (-not $mine) {
            if ($state -and -not $cur) { Remove-Item -LiteralPath $PacKey -ErrorAction SilentlyContinue }
            return
        }
        $prev = if ($state) { $state.PrevPac } else { $null }
        if ($null -ne $prev -and "$prev" -ne '') {
            Set-ItemProperty -LiteralPath $RegPath -Name AutoConfigURL -Value $prev
        }
        else {
            Remove-ItemProperty -LiteralPath $RegPath -Name AutoConfigURL -ErrorAction SilentlyContinue
        }
        Refresh-Proxy
        Remove-Item -LiteralPath $PacKey -ErrorAction SilentlyContinue
        return
    }
    if ($reload -and -not $mine) { [WsProxy]::Log('PAC setting changed externally, not overwriting it'); return }
    if (-not $mine) {
        if ($cur) { throw "another PAC is already set ($cur) - set setpac=0 or clear it first" }
        Remove-Item -LiteralPath $PacKey -ErrorAction SilentlyContinue
        [void](New-Item -Path $PacKey -Force)
        if ($null -ne $cur) { [void](New-ItemProperty -LiteralPath $PacKey -Name PrevPac -Value $cur -PropertyType String -Force) }
    }
    elseif (-not $state) {
        [void](New-Item -Path $PacKey -Force)
    }
    # ?v=ticks busts WinInet/browser PAC cache on start or list reload
    $next = "$PacUrl`?v=$([DateTime]::UtcNow.Ticks)"
    if ($mine) { Set-ItemProperty -LiteralPath $PacKey -Name Applied -Value "$cur" -Force }
    Set-ItemProperty -LiteralPath $PacKey -Name Pending -Value $next -Force
    Set-ItemProperty -LiteralPath $RegPath -Name AutoConfigURL -Value $next
    Set-ItemProperty -LiteralPath $PacKey -Name Applied -Value $next -Force
    Remove-ItemProperty -LiteralPath $PacKey -Name Pending -ErrorAction SilentlyContinue
    Refresh-Proxy
}

if ($ResetPac) {
    $cur = (Get-ItemProperty -LiteralPath $RegPath -Name AutoConfigURL -ErrorAction SilentlyContinue).AutoConfigURL
    $state = if (Test-Path -LiteralPath $PacKey) { Get-ItemProperty -LiteralPath $PacKey -ErrorAction SilentlyContinue } else { $null }
    if (Test-MyPac "$cur" $state) {
        Set-Pac $false
        Write-Host 'ws-proxy PAC removed and previous network setting restored.' -ForegroundColor Green
    }
    elseif ($cur) {
        Write-Host "Current PAC belongs to another app ($cur) - not modified." -ForegroundColor Yellow
    }
    else {
        Remove-Item -LiteralPath $PacKey -ErrorAction SilentlyContinue
        Refresh-Proxy
        Write-Host 'No ws-proxy PAC found. Network proxy settings refreshed.' -ForegroundColor Green
    }
    exit 0
}

if ($Stop) {
    # while this mutex exists, the running proxy exits by itself
    $request = New-Object System.Threading.Mutex($false, 'Local\zapret-ws-proxy-stop')
    for ($i = 0; (Test-NamedMutex 'Local\zapret-ws-proxy'); $i++) { if ($i -ge 200) { Fail 'did not stop in 50 s' }; Start-Sleep -Milliseconds 250 }
    if ($cfg.setpac -eq '1' -or (Test-Path -LiteralPath $PacKey)) { Set-Pac $false }
    Write-Host 'ws-proxy stopped'
    exit 0
}

$cs = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public class ServerAnswer : Exception
{
    public int Code;
    public ServerAnswer(string msg, int code = 0) : base(msg) { Code = code; }
}

public class Ws
{
    Stream st;
    TcpClient tcp;
    public string Server;
    public string WorkerVer;
    public string RemoteIp;
    public bool MultiIp;
    public volatile int RxSeq;
    byte[] pre = new byte[0];
    int preOff;
    byte[] sendBuf = new byte[65550];
    byte[] sendMask = new byte[4];
    SemaphoreSlim wl = new SemaphoreSlim(1, 1);
    static readonly System.Security.Cryptography.RandomNumberGenerator rnd =
        System.Security.Cryptography.RandomNumberGenerator.Create();
    static volatile SslProtocols tlsProto = SslProtocols.None;
    static object ipLock = new object();
    static Dictionary<string, DateTime> ipDownUntil = new Dictionary<string, DateTime>(StringComparer.Ordinal);

    public static async Task<SslStream> AuthTls(Stream st, string host, int ms, CancellationToken ct)
    {
        SslStream ssl = new SslStream(st, true);
        bool retry = false;
        try { await WsProxy.Timeout(ssl.AuthenticateAsClientAsync(host, null, tlsProto, false), ms, "TLS " + host, ct); }
        catch (ArgumentException) { try { ssl.Dispose(); } catch { } tlsProto = SslProtocols.Tls12; retry = true; }
        if (retry)
        {
            ssl = new SslStream(st, true);
            await WsProxy.Timeout(ssl.AuthenticateAsClientAsync(host, null, tlsProto, false), ms, "TLS " + host, ct);
        }
        return ssl;
    }

    static string ValidateUpgrade(string header, byte[] key)
    {
        string[] lines = header.Split(new[] { "\r\n" }, StringSplitOptions.RemoveEmptyEntries);
        string[] parts = lines[0].Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
        int code = 0;
        if (parts.Length < 2 || parts[0] != "HTTP/1.1" || !int.TryParse(parts[1], out code) || parts[1] != "101")
            throw new ServerAnswer("Server answered '" + lines[0] + "'", code);
        bool upgrade = false, connection = false;
        string accept = null, workerVer = null;
        for (int i = 1; i < lines.Length; i++)
        {
            int p = lines[i].IndexOf(':');
            if (p <= 0) throw new InvalidDataException("Bad WS header");
            string name = lines[i].Substring(0, p).ToLowerInvariant();
            string value = lines[i].Substring(p + 1).Trim();
            if (name == "upgrade")
                upgrade |= value.Equals("websocket", StringComparison.OrdinalIgnoreCase);
            else if (name == "connection")
                foreach (string tok in value.Split(','))
                    connection |= tok.Trim().Equals("upgrade", StringComparison.OrdinalIgnoreCase);
            else if (name == "sec-websocket-accept")
            {
                if (accept != null) throw new InvalidDataException("Duplicate WS accept");
                accept = value;
            }
            else if (name == "sec-websocket-extensions" || name == "sec-websocket-protocol")
                throw new InvalidDataException("Unexpected WS negotiation");
            else if (name == "x-wsproxy-ver")
                workerVer = value;
        }
        string input = Convert.ToBase64String(key) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
        using (System.Security.Cryptography.SHA1 sha = System.Security.Cryptography.SHA1.Create())
        {
            string expected = Convert.ToBase64String(sha.ComputeHash(Encoding.ASCII.GetBytes(input)));
            if (!upgrade || !connection || accept != expected)
                throw new InvalidDataException("Invalid WebSocket upgrade");
        }
        return workerVer;
    }
    static IPAddress[] ParseIpList(string raw)
    {
        List<IPAddress> list = new List<IPAddress>();
        string[] parts = raw.Split(new[] { ',', ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
        foreach (string p in parts)
        {
            IPAddress a = IPAddress.Parse(p);
            if (!list.Contains(a)) list.Add(a);
        }
        return list.ToArray();
    }

    public static int CountIps(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return 0;
        return ParseIpList(raw).Length;
    }

    static IPAddress[] OrderIps(string host, IPAddress[] addrs)
    {
        if (addrs.Length <= 1) return addrs;
        List<IPAddress> healthy = new List<IPAddress>(addrs.Length);
        List<IPAddress> cooling = new List<IPAddress>();
        DateTime now = DateTime.Now;
        lock (ipLock)
        {
            foreach (IPAddress a in addrs)
            {
                DateTime until;
                string k = host + "|" + a;
                if (ipDownUntil.TryGetValue(k, out until) && now < until) cooling.Add(a);
                else healthy.Add(a);
            }
        }
        // if every IP is in cooldown, keep the original order as last resort
        if (healthy.Count == 0) return addrs;
        healthy.AddRange(cooling);
        return healthy.ToArray();
    }

    public static async Task<Ws> Connect(Uri u, string ip, CancellationToken ct = default(CancellationToken), string[] stage = null, string serverName = null)
    {
        if (stage != null) stage[0] = "DNS";
        string hostKey = u.Host.ToLowerInvariant();
        IPAddress[] addrs;
        if (!string.IsNullOrWhiteSpace(ip))
        {
            // keep user order for comma-separated fallback IPs
            addrs = ParseIpList(ip);
        }
        else
        {
            addrs = await WsProxy.Timeout(Dns.GetHostAddressesAsync(u.Host), 8000, "DNS " + u.Host, ct);
            Array.Sort(addrs, (a, b) => a.AddressFamily.CompareTo(b.AddressFamily));
        }
        if (addrs.Length == 0) throw new Exception("no IP address found");
        bool multi = addrs.Length > 1;
        addrs = OrderIps(hostKey, addrs);
        string errs = "";
        int tcpMs = multi ? 2500 : 7000;
        int tlsMs = multi ? 5000 : 10000;
        for (int idx = 0; idx < addrs.Length; idx++)
        {
            IPAddress a = addrs[idx];
            string ipKey = hostKey + "|" + a;
            ct.ThrowIfCancellationRequested();
            Ws w = new Ws();
            TcpClient c = new TcpClient(a.AddressFamily);
            try
            {
                if (stage != null) stage[0] = "TCP " + a;
                await WsProxy.Timeout(c.ConnectAsync(a, u.Port), tcpMs, "TCP", ct);
                w.tcp = c;
                w.tcp.NoDelay = true;
                WsProxy.KeepAlive(w.tcp);
                w.st = w.tcp.GetStream();
                if (u.Scheme == "wss")
                {
                    if (stage != null) stage[0] = "TLS " + a;
                    w.st = await AuthTls(w.st, u.Host, tlsMs, ct);
                }
                if (stage != null) stage[0] = "HTTP " + a;
                byte[] key = new byte[16];
                lock (rnd) rnd.GetBytes(key);
                await WsProxy.Write(w.st, "GET " + u.PathAndQuery + " HTTP/1.1\r\nHost: " + (u.IsDefaultPort ? u.Host : u.Host + ":" + u.Port) +
                    "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " +
                    Convert.ToBase64String(key) + "\r\nSec-WebSocket-Version: 13\r\n\r\n");
                byte[] hb = new byte[16384];
                int hl = await WsProxy.Timeout(WsProxy.ReadHeader(w.st, hb), 15000, "Server response", ct);
                int he = WsProxy.HeaderEnd(hb, hl);
                string hdrText = Encoding.ASCII.GetString(hb, 0, he);
                try { w.WorkerVer = ValidateUpgrade(hdrText, key); }
                catch (ServerAnswer sa)
                {
                    string extra = Encoding.UTF8.GetString(hb, he, Math.Min(hl - he, 120)).Trim();
                    throw new ServerAnswer(sa.Message + (extra.Length > 0 ? " " + extra : ""), sa.Code);
                }
                w.pre = new byte[hl - he];
                Buffer.BlockCopy(hb, he, w.pre, 0, w.pre.Length);
                w.RemoteIp = a.ToString();
                w.MultiIp = multi;
                if (multi)
                {
                    bool back = false;
                    lock (ipLock) { back = ipDownUntil.Remove(ipKey); }
                    if (back && !string.IsNullOrEmpty(serverName)) WsProxy.Log(serverName + " " + a + " is back");
                }
                return w;
            }
            catch (OperationCanceledException) { if (w.tcp != null) w.Close(); else c.Close(); throw; }
            catch (ServerAnswer) { if (w.tcp != null) w.Close(); else c.Close(); throw; }
            catch (Exception e)
            {
                string em = e.GetBaseException().Message;
                errs += " " + a + ": " + em + ";";
                if (w.tcp != null) w.Close(); else c.Close();
                if (multi)
                {
                    bool show = false;
                    lock (ipLock)
                    {
                        DateTime until;
                        DateTime now = DateTime.Now;
                        show = !ipDownUntil.TryGetValue(ipKey, out until) || now >= until;
                        ipDownUntil[ipKey] = now.AddSeconds(60);
                    }
                    if (show && idx + 1 < addrs.Length && !string.IsNullOrEmpty(serverName))
                        WsProxy.Log("WARN " + serverName + " " + a + " failed, trying " + addrs[idx + 1] + " (" + em + ")");
                }
            }
        }
        throw new Exception("TCP/TLS connect failed:" + errs);
    }

    async Task Read(byte[] b, int len)
    {
        int off = 0;
        while (off < len)
        {
            int n;
            if (preOff < pre.Length)
            {
                n = Math.Min(len - off, pre.Length - preOff);
                Buffer.BlockCopy(pre, preOff, b, off, n);
                preOff += n;
            }
            else
            {
                n = await st.ReadAsync(b, off, len - off);
                if (n <= 0) throw new EndOfStreamException();
            }
            off += n;
        }
    }

    public async Task Send(byte[] data, int len, int op = 2)
    {
        int h = len < 126 ? 2 : len < 65536 ? 4 : 10;
        int total = h + 4 + len;
        await wl.WaitAsync();
        try
        {
            if (sendBuf.Length < total) sendBuf = new byte[total];
            byte[] f = sendBuf;
            f[0] = (byte)(0x80 | op);
            if (h == 2) f[1] = (byte)(0x80 | len);
            else if (h == 4) { f[1] = 0x80 | 126; f[2] = (byte)(len >> 8); f[3] = (byte)len; }
            else { f[1] = 0x80 | 127; Array.Clear(f, 2, 4); for (int i = 0; i < 4; i++) f[6 + i] = (byte)(len >> (24 - 8 * i)); }
            lock (rnd) rnd.GetBytes(sendMask);
            Buffer.BlockCopy(sendMask, 0, f, h, 4);
            for (int i = 0; i < len; i++) f[h + 4 + i] = (byte)(data[i] ^ sendMask[i & 3]);
            await st.WriteAsync(f, 0, total);
        }
        finally { wl.Release(); }
    }

    public async Task ReceiveTo(Stream to, int stopAfter = 0)
    {
        byte[] h = new byte[8], m = new byte[4], buf = new byte[65536];
        while (true)
        {
            await Read(h, 2);
            int op = h[0] & 15;
            bool masked = (h[1] & 128) != 0;
            long len = h[1] & 127;
            if (len == 126) { await Read(h, 2); len = (h[0] << 8) | h[1]; }
            else if (len == 127) { await Read(h, 8); len = 0; for (int i = 0; i < 8; i++) len = (len << 8) | h[i]; }
            if (len < 0 || len > 16 << 20) throw new Exception("WS frame too big");
            if (masked) await Read(m, 4);
            if (len > buf.Length) buf = new byte[len];
            int n = (int)len;
            await Read(buf, n);
            if (masked) for (int i = 0; i < n; i++) buf[i] ^= m[i & 3];
            if (op == 8) return;
            if (op == 9) await Send(buf, n, 10);
            else if (op != 10 && n > 0)
            {
                RxSeq++;
                await to.WriteAsync(buf, 0, n);
                if (stopAfter > 0 && to.Length >= stopAfter) return;
            }
        }
    }

    public void Close()
    {
        try { if (st != null) st.Dispose(); } catch { }
        try { if (tcp != null) tcp.Close(); } catch { }
    }
}

public class CfRes
{
    public string Ip, Colo;
    public bool Ru, DownOk;
    public int Code, Ms, Ok, Runs, Down;
    public double Speed;
}

public static class CfFind
{
    static readonly HashSet<string> ru = new HashSet<string>(new[] {
        "DME", "LED", "KJA", "SVX", "KZN", "OVB", "ROV", "KHV", "VVO", "GOJ", "UFA", "AER", "CEK", "KUF", "MSQ"
    }, StringComparer.OrdinalIgnoreCase);

    static string Colo(string hdr)
    {
        foreach (string l in hdr.Split(new[] { "\r\n" }, StringSplitOptions.RemoveEmptyEntries))
            if (l.StartsWith("cf-ray:", StringComparison.OrdinalIgnoreCase))
            {
                int d = l.LastIndexOf('-');
                if (d > 0 && d + 1 < l.Length) return l.Substring(d + 1).Trim().ToUpperInvariant();
            }
        return "?";
    }

    static int Code(string hdr)
    {
        int e = hdr.IndexOf("\r\n");
        string[] p = (e > 0 ? hdr.Substring(0, e) : hdr).Split(' ');
        int c = 0;
        if (p.Length > 1) int.TryParse(p[1], out c);
        return c;
    }

    static async Task<CfRes> Probe(string ip, string host, int ms)
    {
        CfRes r = new CfRes { Ip = ip, Colo = "?" };
        TcpClient c = new TcpClient(AddressFamily.InterNetwork);
        Stopwatch sw = Stopwatch.StartNew();
        using (CancellationTokenSource cts = new CancellationTokenSource(ms))
        using (cts.Token.Register(() => { try { c.Close(); } catch { } }))
        {
            try
            {
                await WsProxy.Timeout(c.ConnectAsync(IPAddress.Parse(ip), 443), Math.Min(2000, ms), "TCP", cts.Token);
                c.NoDelay = true;
                SslStream ssl = await Ws.AuthTls(c.GetStream(), host, ms, cts.Token);
                await WsProxy.Write(ssl, "HEAD / HTTP/1.1\r\nHost: " + host + "\r\nConnection: close\r\n\r\n");
                byte[] b = new byte[8192];
                int hl = await WsProxy.Timeout(WsProxy.ReadHeader(ssl, b), ms, "HTTP", cts.Token);
                string hdr = Encoding.ASCII.GetString(b, 0, WsProxy.HeaderEnd(b, hl));
                r.Code = Code(hdr); // worker answers 404 (or 200) to plain HEAD without WS upgrade, enough to confirm reachability
                r.Colo = Colo(hdr);
                r.Ru = ru.Contains(r.Colo);
                r.Ms = (int)sw.ElapsedMilliseconds;
            }
            catch { }
            finally { try { c.Close(); } catch { } }
        }
        return r;
    }

    static async Task Download(CfRes r, int bytes, int ms)
    {
        TcpClient c = new TcpClient(AddressFamily.InterNetwork);
        int got = 0;
        Stopwatch sw = null;
        using (CancellationTokenSource cts = new CancellationTokenSource(ms))
        using (cts.Token.Register(() => { try { c.Close(); } catch { } }))
        {
            try
            {
                await WsProxy.Timeout(c.ConnectAsync(IPAddress.Parse(r.Ip), 443), 2500, "TCP", cts.Token);
                c.NoDelay = true;
                SslStream ssl = await Ws.AuthTls(c.GetStream(), "speed.cloudflare.com", 3500, cts.Token);
                await WsProxy.Write(ssl, "GET /__down?bytes=" + bytes + " HTTP/1.1\r\nHost: speed.cloudflare.com\r\nConnection: close\r\n\r\n");
                byte[] b = new byte[65536];
                int hl = await WsProxy.Timeout(WsProxy.ReadHeader(ssl, b), 4000, "HTTP", cts.Token);
                int he = WsProxy.HeaderEnd(b, hl);
                if (Code(Encoding.ASCII.GetString(b, 0, he)) == 200)
                {
                    sw = Stopwatch.StartNew();
                    got = hl - he;
                    while (got < bytes)
                    {
                        int n = await ssl.ReadAsync(b, 0, b.Length);
                        if (n <= 0) break;
                        got += n;
                    }
                }
            }
            catch { }
            finally { if (sw != null) sw.Stop(); try { c.Close(); } catch { } }
        }
        r.Down = got;
        r.DownOk = got >= bytes;
        if (sw != null && sw.Elapsed.TotalSeconds > 0.01 && got > 0) r.Speed = (got / 1048576.0) / sw.Elapsed.TotalSeconds;
    }

    public static CfRes[] Scan(string[] ips, string host)
    {
        // cap at 20 concurrent probes; higher concurrency triggers Cloudflare error 1021
        SemaphoreSlim sem = new SemaphoreSlim(20, 20);
        Task<CfRes>[] tasks = new Task<CfRes>[ips.Length];
        for (int i = 0; i < ips.Length; i++)
        {
            string ip = ips[i];
            tasks[i] = Task.Run(async () =>
            {
                await sem.WaitAsync();
                try { return await Probe(ip, host, 3000); }
                finally { sem.Release(); }
            });
        }
        Task.WaitAll(tasks);
        CfRes[] res = new CfRes[ips.Length];
        for (int i = 0; i < ips.Length; i++) res[i] = tasks[i].Result;
        return res;
    }

    public static CfRes Stress(string ip, string host, int runs, int bytes)
    {
        CfRes r = new CfRes { Ip = ip, Colo = "?", Runs = runs };
        int sum = 0;
        int failStreak = 0;
        for (int i = 0; i < runs; i++)
        {
            if (i > 0) Thread.Sleep(60); // small gap so PoP does not rate-limit consecutive probes
            CfRes p = Probe(ip, host, 3000).GetAwaiter().GetResult();
            if (p.Code == 404 || p.Code == 200)
            {
                r.Ok++;
                failStreak = 0;
                r.Code = p.Code;
                if (p.Colo != "?") { r.Colo = p.Colo; r.Ru = p.Ru; }
                sum += p.Ms;
            }
            else
            {
                failStreak++;
                if (r.Ok == 0 && failStreak >= 3) break; // skip speed test if first 3 probes fail
            }
        }
        if (r.Ok > 0)
        {
            r.Ms = sum / r.Ok;
            Download(r, bytes, 8000).GetAwaiter().GetResult();
        }
        return r;
    }
}

public static class WsProxy
{
    public static string Pac = "";
    public static string[] Names = new string[0], Urls = new string[0], Keys = new string[0], Ips = new string[0];
    public static string ExpectedWorkerVer = "1.0.8";
    public static int SwitchTimeout = 5000;
    public static int Port = 1080;
    public static bool Verbose;
    static Dictionary<string, string> domains = new Dictionary<string, string>(StringComparer.Ordinal);
    public static void SetDomains(string[] list, string[] prefs)
    {
        Dictionary<string, string> d = new Dictionary<string, string>(list.Length, StringComparer.Ordinal);
        for (int i = 0; i < list.Length; i++) d[list[i]] = (prefs != null && i < prefs.Length && prefs[i] != null) ? prefs[i] : "";
        domains = d;
    }

    [DllImport("wininet.dll")]
    static extern bool InternetSetOption(IntPtr h, int opt, IntPtr buf, int len);
    public static void RefreshProxy()
    {
        try { InternetSetOption(IntPtr.Zero, 39, IntPtr.Zero, 0); InternetSetOption(IntPtr.Zero, 37, IntPtr.Zero, 0); } catch { }
    }

    static object logLock = new object();
    static List<string> held = null;
    static string logFile = null;
    public static void InitLog(string path, string first)
    {
        lock (logLock)
        {
            using (new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.ReadWrite)) { }
            try { File.SetCreationTimeUtc(path, DateTime.UtcNow); } catch { } // tells the log window that a new log has started
            logFile = path;
            WriteLog(first);
            Console.WriteLine(first);
        }
    }
    static void WriteLog(string l)
    {
        try
        {
            if (l.Length > 8192) l = l.Substring(0, 8192) + "...";
            byte[] b = Encoding.UTF8.GetBytes(l + "\r\n");
            using (FileStream f = new FileStream(logFile, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite))
            {
                if (f.Length + b.Length > 5 << 20) f.SetLength(0);
                f.Seek(0, SeekOrigin.End);
                f.Write(b, 0, b.Length);
            }
        }
        catch { } // logging must not break connections
    }
    static volatile int debugTick = unchecked(Environment.TickCount - 2000);
    static volatile bool debugCached;
    static bool DebugOpen()
    {
        int now = Environment.TickCount;
        if (unchecked((uint)(now - debugTick)) < 1000u) return debugCached;
        bool open = true;
        Mutex m;
        try { if (!Mutex.TryOpenExisting(@"Local\zapret-ws-proxy-debug", out m)) open = false; else m.Dispose(); } catch (UnauthorizedAccessException) { }
        debugCached = open;
        debugTick = now;
        return open;
    }
    public static void Hold() { lock (logLock) held = new List<string>(); }
    public static void Release()
    {
        lock (logLock) { foreach (string l in held) Console.WriteLine(l); held = null; }
    }
    public static void Log(string s)
    {
        string l = DateTime.Now.ToString("HH:mm:ss") + " " + s;
        lock (logLock) { if (logFile != null) WriteLog(l); if (held != null) held.Add(l); else Console.WriteLine(l); }
    }

    public static async Task<T> Timeout<T>(Task<T> t, int ms, string what, CancellationToken ct = default(CancellationToken))
    {
        using (CancellationTokenSource cts = CancellationTokenSource.CreateLinkedTokenSource(ct))
        {
            if (await Task.WhenAny(t, Task.Delay(ms, cts.Token)) != t)
            {
                t.ContinueWith(x => { var e = x.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
                if (ct.IsCancellationRequested) throw new OperationCanceledException();
                throw new TimeoutException(what + " timeout");
            }
            cts.Cancel();
            return await t;
        }
    }
    public static async Task Timeout(Task t, int ms, string what, CancellationToken ct = default(CancellationToken))
    {
        using (CancellationTokenSource cts = CancellationTokenSource.CreateLinkedTokenSource(ct))
        {
            if (await Task.WhenAny(t, Task.Delay(ms, cts.Token)) != t)
            {
                t.ContinueWith(x => { var e = x.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
                if (ct.IsCancellationRequested) throw new OperationCanceledException();
                throw new TimeoutException(what + " timeout");
            }
            cts.Cancel();
            await t;
        }
    }

    public static Task Write(Stream s, string text)
    {
        byte[] b = Encoding.ASCII.GetBytes(text);
        return s.WriteAsync(b, 0, b.Length);
    }

    public static int HeaderEnd(byte[] b, int len)
    {
        for (int i = 0; i + 3 < len; i++)
            if (b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10) return i + 4;
        return -1;
    }

    public static async Task<int> ReadHeader(Stream s, byte[] b)
    {
        int len = 0;
        while (HeaderEnd(b, len) < 0)
        {
            if (len == b.Length) throw new Exception("header too big");
            int n = await s.ReadAsync(b, len, b.Length - len);
            if (n <= 0) throw new EndOfStreamException();
            len += n;
        }
        return len;
    }

    static Uri TunUri(int i, string host, int port)
    {
        return new Uri(Urls[i] + (Urls[i].Contains("?") ? "&" : "?") + "k=" + Uri.EscapeDataString(Keys[i]) +
            "&h=" + Uri.EscapeDataString(host) + "&p=" + port);
    }

    static void Drop(Task<Ws> t)
    {
        t.ContinueWith(x => { if (x.IsFaulted) { var e = x.Exception; } else if (!x.IsCanceled) x.Result.Close(); });
    }

    static DateTime[] downUntil = new DateTime[0];
    static int[] ServerOrder(string pref)
    {
        int n = Urls.Length;
        int[] ord = new int[n];
        int p = -1;
        if (!string.IsNullOrEmpty(pref))
            for (int k = 0; k < n; k++) if (Names[k] == pref) { p = k; break; }
        int pos = 0;
        if (p >= 0) ord[pos++] = p;
        for (int k = 0; k < n; k++) if (k != p) ord[pos++] = k;
        return ord;
    }

    static int CalcSwitchTimeout(string ipCfg)
    {
        int n = Ws.CountIps(ipCfg);
        if (n <= 1) return SwitchTimeout;
        return Math.Min(SwitchTimeout + (n - 1) * 3500, 15000);
    }

    static async Task<Ws> Tunnel(string host, int port, string pref)
    {
        int[] ord = ServerOrder(pref);
        for (int step = 0; ; step++)
        {
            int i = ord[step];
            bool last = step == ord.Length - 1;
            int swMs = CalcSwitchTimeout(Ips[i]);
            bool down = false;
            if (!last) lock (downUntil)
            {
                DateTime now = DateTime.Now;
                if (now < downUntil[i]) down = true;
                else if (downUntil[i] != DateTime.MinValue) downUntil[i] = now.AddMilliseconds(swMs + 1000);
            }
            if (down) continue;
            if (last) { Ws w = await Ws.Connect(TunUri(i, host, port), Ips[i], default(CancellationToken), null, Names[i]); w.Server = Names[i]; return w; }
            using (CancellationTokenSource cts = new CancellationTokenSource())
            {
                string[] stage = new string[1];
                Task<Ws> t = Ws.Connect(TunUri(i, host, port), Ips[i], cts.Token, stage, Names[i]);
                try
                {
                    Ws w = await Timeout(t, swMs, "connect");
                    w.Server = Names[i];
                    bool back = false;
                    lock (downUntil) { if (downUntil[i] != DateTime.MinValue) { downUntil[i] = DateTime.MinValue; back = true; } }
                    if (back) Log(Names[i] + " is back");
                    return w;
                }
                catch (Exception e)
                {
                    cts.Cancel();
                    Drop(t);
                    ServerAnswer sa = e as ServerAnswer;
                    if (sa != null && sa.Code != 401 && sa.Code != 403 && sa.Code != 429) continue;
                    bool show;
                    lock (downUntil) { show = DateTime.Now >= downUntil[i]; downUntil[i] = DateTime.Now.AddSeconds(60); }
                    string msg = e.GetBaseException().Message;
                    if (e is TimeoutException && stage[0] != null) msg += " at " + stage[0];
                    if (show) Log(Names[i] + " didn't answer, trying " + Names[ord[step + 1]] + " (" + msg + ")");
                }
            }
        }
    }

    static readonly byte[] kaVals = InitKa();
    static byte[] InitKa()
    {
        byte[] b = new byte[12];
        BitConverter.GetBytes((uint)1).CopyTo(b, 0);
        BitConverter.GetBytes((uint)45000).CopyTo(b, 4);
        BitConverter.GetBytes((uint)5000).CopyTo(b, 8);
        return b;
    }
    public static void KeepAlive(TcpClient c)
    {
        try { c.Client.IOControl(IOControlCode.KeepAliveValues, kaVals, null); } catch { }
    }

    public static string[] CheckAll()
    {
        Task<string>[] tasks = new Task<string>[Urls.Length];
        for (int i = 0; i < Urls.Length; i++)
        {
            int idx = i;
            tasks[i] = Task.Run(() => Check(idx));
        }
        Task.WaitAll(tasks);
        string[] res = new string[Urls.Length];
        for (int i = 0; i < Urls.Length; i++) res[i] = tasks[i].Result;
        return res;
    }

    public static string Check(int i)
    {
        DateTime t0 = DateTime.Now;
        Ws ws = null;
        using (CancellationTokenSource cts = new CancellationTokenSource())
        {
            try
            {
                Task<string> t = Task.Run(async () =>
                {
                    ws = await Ws.Connect(TunUri(i, "www.google.com", 80), Ips[i], cts.Token);
                    byte[] req = Encoding.ASCII.GetBytes("HEAD / HTTP/1.1\r\nHost: www.google.com\r\nConnection: close\r\n\r\n");
                    await ws.Send(req, req.Length);
                    MemoryStream ms = new MemoryStream();
                    await Timeout(ws.ReceiveTo(ms, 5), 15000, "answer", cts.Token);
                    if (ms.Length < 5) throw new Exception("server closed the connection");
                    string ans = Encoding.ASCII.GetString(ms.ToArray(), 0, 5);
                    if (ans != "HTTP/") throw new Exception("strange answer from server");
                    string msg = "ok (" + (int)(DateTime.Now - t0).TotalMilliseconds + " ms)";
                    if (Names[i] == "cloudflare")
                    {
                        string wv = ws.WorkerVer;
                        Version curV, expV;
                        if (string.IsNullOrEmpty(wv))
                            msg += " - WARN worker outdated (no version, latest " + ExpectedWorkerVer + ")";
                        else if (Version.TryParse(wv, out curV) && Version.TryParse(ExpectedWorkerVer, out expV) && curV < expV)
                            msg += " - WARN worker outdated (" + wv + ", latest " + ExpectedWorkerVer + ")";
                    }
                    return msg;
                });
                if (!t.Wait(20000)) { cts.Cancel(); t.ContinueWith(x => { var e = x.Exception; }, TaskContinuationOptions.OnlyOnFaulted); throw new TimeoutException("no answer in 20 s"); }
                return t.Result;
            }
            catch (Exception e)
            {
                string m = e.GetBaseException().Message;
                m = m.Replace("  ", " ").Trim();
                if (m.Contains(" 403") || m.Contains(" 401")) m += " - check key";
                else if (m.Contains("end of the stream")) m = "connection closed before answer - server is blocked or url is wrong";
                else if (m.Contains("timeout") || m.Contains("connect failed")) m += " - server unreachable (try ws-proxy.ps1 -FindIp)";
                return "FAIL - " + m;
            }
            finally { if (ws != null) ws.Close(); }
        }
    }

    static string Match(string host)
    {
        Dictionary<string, string> map = domains;
        host = host.ToLowerInvariant().TrimEnd('.');
        int idx = 0;
        while (true)
        {
            string pref;
            if (map.TryGetValue(idx == 0 ? host : host.Substring(idx), out pref)) return pref;
            int dot = host.IndexOf('.', idx);
            if (dot < 0) return null;
            idx = dot + 1;
        }
    }

    static async Task Pump(Stream from, Stream to)
    {
        byte[] buf = new byte[65536];
        int n;
        while ((n = await from.ReadAsync(buf, 0, buf.Length)) > 0) await to.WriteAsync(buf, 0, n);
    }

    static async Task PumpWs(Stream from, Ws ws)
    {
        byte[] buf = new byte[65536];
        int n;
        while ((n = await from.ReadAsync(buf, 0, buf.Length)) > 0) await ws.Send(buf, n);
    }

    public static Task Run()
    {
        ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072;
        downUntil = new DateTime[Urls.Length];
        TcpListener l = new TcpListener(IPAddress.Loopback, Port);
        l.Start(512);
        return Accept(l);
    }

    static async Task Accept(TcpListener l)
    {
        while (true)
        {
            TcpClient c;
            try { c = await l.AcceptTcpClientAsync(); }
            catch (SocketException) { continue; }
            Task t = Handle(c);
        }
    }

    static async Task Handle(TcpClient c)
    {
        c.NoDelay = true;
        KeepAlive(c);
        string target = "?";
        bool connect = false, ok = false;
        Ws ws = null;
        TcpClient remote = null;
        NetworkStream ns = c.GetStream();
        try
        {
            byte[] hb = new byte[32768];
            int hl = await Timeout(ReadHeader(ns, hb), 15000, "read header");
            int he = HeaderEnd(hb, hl);
            string[] rl = Encoding.ASCII.GetString(hb, 0, he).Split('\r')[0].Split(' ');
            if (rl.Length < 3) return;
            string host;
            int port;
            byte[] first;
            if (rl[0] == "CONNECT")
            {
                connect = true;
                int i = rl[1].LastIndexOf(':');
                if (i <= 0 || !int.TryParse(rl[1].Substring(i + 1), out port) || port < 1 || port > 65535) return;
                host = rl[1].Substring(0, i).Trim('[', ']');
                first = new byte[hl - he];
                Buffer.BlockCopy(hb, he, first, 0, first.Length);
            }
            else if (rl[1].StartsWith("/"))
            {
                byte[] body = Encoding.UTF8.GetBytes(rl[1].StartsWith("/proxy.pac") ? Pac : "");
                await Write(ns, (body.Length > 0 ? "HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig" : "HTTP/1.1 404 Not Found") +
                    "\r\nCache-Control: no-cache\r\nConnection: close\r\nContent-Length: " + body.Length + "\r\n\r\n");
                await ns.WriteAsync(body, 0, body.Length);
                return;
            }
            else
            {
                Uri u;
                if (!Uri.TryCreate(rl[1], UriKind.Absolute, out u) || string.IsNullOrEmpty(u.Host) || u.Port < 1 || u.Port > 65535) return;
                host = u.Host.Trim('[', ']');
                port = u.Port;
                string hdr = Encoding.ASCII.GetString(hb, 0, he);
                int eol = hdr.IndexOf("\r\n");
                if (eol < 0) return;
                StringBuilder sb = new StringBuilder();
                sb.Append(rl[0]).Append(' ').Append(u.PathAndQuery).Append(' ').Append(rl[2]).Append("\r\n");
                foreach (string line in hdr.Substring(eol + 2).Split(new[] { "\r\n" }, StringSplitOptions.RemoveEmptyEntries))
                {
                    if (line.StartsWith("Proxy-Connection:", StringComparison.OrdinalIgnoreCase) ||
                        line.StartsWith("Connection:", StringComparison.OrdinalIgnoreCase)) continue;
                    sb.Append(line).Append("\r\n");
                }
                sb.Append("Connection: close\r\n\r\n");
                byte[] nh = Encoding.ASCII.GetBytes(sb.ToString());
                int bodyLen = hl - he;
                first = new byte[nh.Length + bodyLen];
                Buffer.BlockCopy(nh, 0, first, 0, nh.Length);
                Buffer.BlockCopy(hb, he, first, nh.Length, bodyLen);
            }
            target = host + ":" + port;
            string pref = Match(host);
            bool tun = pref != null;
            target = (tun ? "PRX  " : "DIR  ") + target;
            Stream rs = null;
            if (tun)
            {
                ws = await Tunnel(host, port, pref);
                target += " [" + ws.Server + (ws.MultiIp && ws.RemoteIp != null ? " " + ws.RemoteIp : "") + "]";
            }
            else
            {
                IPAddress ip;
                remote = IPAddress.TryParse(host, out ip) ? new TcpClient(ip.AddressFamily) : new TcpClient();
                remote.NoDelay = true;
                await Timeout(remote.ConnectAsync(host, port), 15000, "connect");
                KeepAlive(remote);
                rs = remote.GetStream();
            }
            if (Verbose || DebugOpen()) Log(target);
            if (connect) await Write(ns, "HTTP/1.1 200 Connection Established\r\n\r\n");
            ok = true;
            if (tun)
            {
                if (first.Length > 0) await ws.Send(first, first.Length);
                Task up = PumpWs(ns, ws), dn = ws.ReceiveTo(ns);
                Task done = await Task.WhenAny(up, dn);
                if (done == up && !up.IsFaulted)
                {
                    int seq;
                    do
                    {
                        seq = ws.RxSeq;
                        using (CancellationTokenSource cts = new CancellationTokenSource())
                        {
                            await Task.WhenAny(dn, Task.Delay(5000, cts.Token));
                            cts.Cancel();
                        }
                    } while (!dn.IsCompleted && ws.RxSeq != seq);
                }
                up.ContinueWith(x => { var e = x.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
                dn.ContinueWith(x => { var e = x.Exception; }, TaskContinuationOptions.OnlyOnFaulted);
                if (up.IsFaulted) await up;
                if (dn.IsFaulted) await dn;
            }
            else
            {
                if (first.Length > 0) await rs.WriteAsync(first, 0, first.Length);
                Task up = Pump(ns, rs).ContinueWith(x => { if (x.IsFaulted) { var e = x.Exception; try { remote.Close(); } catch { } } else { try { remote.Client.Shutdown(SocketShutdown.Send); } catch { } } });
                Task dn = Pump(rs, ns).ContinueWith(x => { if (x.IsFaulted) { var e = x.Exception; try { c.Close(); } catch { } } else { try { c.Client.Shutdown(SocketShutdown.Send); } catch { } } });
                await Task.WhenAll(up, dn);
            }
        }
        catch (Exception e)
        {
            if (target != "?") Log("ERR  " + target + " : " + e.GetBaseException().Message);
            if (connect && !ok) try { ns.Write(Encoding.ASCII.GetBytes("HTTP/1.1 502 Bad Gateway\r\n\r\n"), 0, 28); } catch { }
        }
        finally
        {
            if (ws != null) ws.Close();
            if (remote != null) remote.Close();
            c.Close();
        }
    }
}
'@

if (-not ('WsProxy' -as [type])) { Add-Type -TypeDefinition $cs -Language CSharp -IgnoreWarnings }

$script:lastCheckResults = @()
function Test-WsProxyServers([string[]]$names, [string[]]$urls, [string[]]$keys, [string[]]$ips) {
    [WsProxy]::Names = $names
    [WsProxy]::Urls = $urls
    [WsProxy]::Keys = $keys
    [WsProxy]::Ips = $ips
    $results = @([WsProxy]::CheckAll())
    $script:lastCheckResults = $results
    $allOk = $true
    for ($i = 0; $i -lt $names.Count; $i++) {
        $res = $results[$i]
        $ok = $res.StartsWith('ok')
        if (-not $ok) { $allOk = $false }
        $warnIdx = $res.IndexOf(' - WARN ')
        if ($ok -and $warnIdx -ge 0) {
            Write-Host "  checking $($names[$i])... $($res.Substring(0, $warnIdx))" -ForegroundColor Green
            Write-Host "    $($res.Substring($warnIdx + 3)) - update code from docs\WsProxy.md" -ForegroundColor Yellow
        }
        else {
            $col = if ($ok) { 'Green' } else { 'Yellow' }
            Write-Host "  checking $($names[$i])... $res" -ForegroundColor $col
        }
    }
    return $allOk
}

# split comma/space-separated IPv4 list into valid and invalid entries for -FindIp
function Parse-CustomIpList([string]$raw) {
    $valid = New-Object System.Collections.Generic.List[string]
    $invalid = New-Object System.Collections.Generic.List[string]
    foreach ($tok in ("$raw" -split '[,\s]+' | Where-Object { $_ })) {
        $ipObj = $null
        if ($tok.Contains('.') -and [System.Net.IPAddress]::TryParse($tok, [ref]$ipObj) -and $ipObj.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
            if (-not $valid.Contains($ipObj.ToString())) { $valid.Add($ipObj.ToString()) }
        }
        else {
            $invalid.Add($tok)
        }
    }
    return [pscustomobject]@{ Valid = @($valid); Invalid = @($invalid) }
}

$script:coloCountry = @{
    HEL = 'FI'; ARN = 'SE'; GOT = 'SE'; AMS = 'NL'
    FRA = 'DE'; BER = 'DE'; MUC = 'DE'; DUS = 'DE'; HAM = 'DE'; STR = 'DE'
    WAW = 'PL'; RIX = 'LV'; TLL = 'EE'; VNO = 'LT'
    PRG = 'CZ'; VIE = 'AT'; LHR = 'UK'; MAN = 'UK'
    CDG = 'FR'; MRS = 'FR'; LYS = 'FR'; ZRH = 'CH'; GVA = 'CH'
    BUD = 'HU'; OTP = 'RO'; SOF = 'BG'; CPH = 'DK'; OSL = 'NO'
    DUB = 'IE'; BRU = 'BE'; MXP = 'IT'; FCO = 'IT'; MAD = 'ES'
}

function Get-CountryCode([string]$colo) {
    if ($colo -and $script:coloCountry.ContainsKey($colo)) { return $script:coloCountry[$colo] }
    if ($colo -and $colo -ne '?') { return $colo }
    return 'UNK'
}

function Get-ColoLabel([string]$colo) {
    if ($colo -and $script:coloCountry.ContainsKey($colo)) { return "$colo ($($script:coloCountry[$colo]))" }
    return $colo
}

# sample 1 IP per /24 subnet because BGP routes normally stay identical inside a /24
function New-SampledCfIps([object[]]$ranges, [System.Collections.Generic.HashSet[string]]$seen24) {
    $rnd = New-Object System.Random
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($g in $ranges) {
        $span = ($g[2] - $g[1] + 1) * ($g[4] - $g[3] + 1)
        if ($span -le $g[5]) {
            for ($o2 = $g[1]; $o2 -le $g[2]; $o2++) {
                for ($o3 = $g[3]; $o3 -le $g[4]; $o3++) {
                    $p24 = "$($g[0]).$o2.$o3"
                    if ($seen24.Add($p24)) { $out.Add("$p24.$($rnd.Next(1, 255))") }
                }
            }
            continue
        }
        $added = 0; $tries = 0; $maxTries = $g[5] * 16
        while ($added -lt $g[5] -and $tries -lt $maxTries) {
            $tries++
            $p24 = "$($g[0]).$($rnd.Next($g[1], $g[2] + 1)).$($rnd.Next($g[3], $g[4] + 1))"
            if (-not $seen24.Add($p24)) { continue }
            $out.Add("$p24.$($rnd.Next(1, 255))")
            $added++
        }
    }
    return $out.ToArray()
}

# round-robin across countries so fastest local PoP does not crowd out other EU locations
function Select-DiverseIps([object[]]$okList, [int]$limit) {
    $buckets = [ordered]@{}
    foreach ($item in ($okList | Sort-Object Ms)) {
        $cc = Get-CountryCode $item.Colo
        if (-not $buckets.Contains($cc)) {
            $buckets[$cc] = New-Object System.Collections.Generic.Queue[object]
        }
        $buckets[$cc].Enqueue($item)
    }
    $picked = New-Object System.Collections.Generic.List[object]
    while ($picked.Count -lt $limit) {
        $any = $false
        foreach ($cc in @($buckets.Keys)) {
            if ($buckets[$cc].Count -gt 0) {
                $picked.Add($buckets[$cc].Dequeue())
                $any = $true
                if ($picked.Count -ge $limit) { break }
            }
        }
        if (-not $any) { break }
    }
    return $picked.ToArray()
}

function Get-PacWarnings([bool]$requireAutoConfig) {
    $warns = New-Object System.Collections.Generic.List[string]
    $inet = Get-ItemProperty $RegPath -ErrorAction SilentlyContinue
    if ($inet -and $inet.ProxyEnable -eq 1) {
        $psrv = if ($inet.ProxyServer) { " ($($inet.ProxyServer))" } else { '' }
        $warns.Add("Windows manual proxy is enabled$psrv - browsers may ignore PAC")
    }
    $pol = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\Internet Settings' -Name ProxySettingsPerUser -ErrorAction SilentlyContinue
    if ($pol -and $pol.ProxySettingsPerUser -eq 0) {
        $warns.Add('ProxySettingsPerUser=0 in Windows policy - HKCU PAC may be ignored')
    }
    if ($requireAutoConfig -and "$($inet.AutoConfigURL)" -notmatch "^http://127\.0\.0\.1:$Port/proxy\.pac") {
        $warns.Add('AutoConfigURL is not pointing to ws-proxy PAC')
    }
    return @($warns)
}

function Save-CloudflareIp([string]$ipValue, [string]$colo) {
    $saved = Set-IniValues $ini 'cloudflare' @{ ip = $ipValue }
    if ($saved) {
        $running = $false
        try { $running = Test-NamedMutex 'Local\zapret-ws-proxy' } catch { }
        # avoid showing "restart" on first setup when proxy isn't running yet
        $note = if ($running) { 'restart ws-proxy to apply (auto in service.bat)' } else { 'will apply when ws-proxy starts' }
        if ($ipValue) { Write-Host "saved ip=$ipValue ($colo) - $note" -ForegroundColor Green }
        else { Write-Host "cleared [cloudflare] ip (will use DNS) - $note" -ForegroundColor Green }
    }
    else { Write-Host 'section [cloudflare] not found in ws-proxy-settings.txt' -ForegroundColor Yellow }
    Read-Host 'Press Enter to close'
    if ($saved) { exit 10 } # 10 = IP saved or cleared
    exit 1
}

if ($SwapServers) {
    $configured = @(Get-ConfiguredServers)
    if ($configured.Count -lt 2) {
        Fail 'need both [cloudflare] and [deno] configured to swap main server'
    }
    $newMain = $configured[1]
    $newFallback = $configured[0]
    if (-not (Swap-IniSections $ini $configured[0] $configured[1])) {
        Fail 'could not swap sections in utils\ws-proxy\ws-proxy-settings.txt'
    }
    Write-Host "main server is now [$newMain] (fallback [$newFallback])" -ForegroundColor Green
    exit 10
}

if ($Setup) {
    Write-Host "  WS Proxy setup`n"
    Write-Host '  1. Cloudflare (default)'
    Write-Host '  2. Deno'
    $pick = (Read-Host "`nSelect server (1-2, Enter = 1)").Trim()
    $sec = if ($pick -eq '2') { 'deno' } else { 'cloudflare' }

    $curUrl = "$($srv[$sec].url)".Trim()
    $curKey = "$($srv[$sec].key)".Trim()
    $curIp = "$($srv[$sec].ip)".Trim()
    Write-Host ("`nEditing [{0}]" -f $sec) -ForegroundColor Cyan
    if ($curUrl) { Write-Host "  current url: $curUrl" -ForegroundColor DarkGray }
    if ($curKey) { Write-Host '  current key: (set)' -ForegroundColor DarkGray }
    if ($curIp) { Write-Host "  current ip: $curIp" -ForegroundColor DarkGray }

    while ($true) {
        $hint = if ($curUrl) { ' (Enter = keep current, 0 = cancel)' } else { ' (0 = cancel)' }
        $inUrl = (Read-Host "Worker URL or domain$hint").Trim()
        if ($inUrl -eq '0') { exit 3 } # 3 = cancelled by user (service.bat returns to menu without pause)
        $chosen = if ($inUrl -ne '') { $inUrl } elseif ($curUrl) { $curUrl } else { '' }
        $uri = Resolve-WorkerUrl $chosen -FromSetup
        if ($uri) {
            $hostName = $uri.DnsSafeHost.ToLowerInvariant()
            $newUrl = if ($inUrl -ne '') { $uri.AbsoluteUri } else { $curUrl }
            break
        }
        Write-Host 'Invalid URL/domain, example: https://my-proxy.name.workers.dev/' -ForegroundColor Yellow
    }

    while ($true) {
        $hint = if ($curKey -and -not $curKey.StartsWith('CHANGE-ME', [StringComparison]::OrdinalIgnoreCase)) { ' (Enter = keep current, 0 = cancel)' } else { ' (0 = cancel)' }
        $inKey = (Read-Host "Secret key$hint").Trim().Trim('"', "'").Trim()
        if ($inKey -eq '0') { exit 3 }
        if ($inKey -eq '' -and $curKey -and -not $curKey.StartsWith('CHANGE-ME', [StringComparison]::OrdinalIgnoreCase)) {
            $newKey = $curKey; break
        }
        if ($inKey -ne '' -and -not $inKey.StartsWith('CHANGE-ME', [StringComparison]::OrdinalIgnoreCase)) {
            $newKey = $inKey; break
        }
        Write-Host 'Key cannot be empty or CHANGE-ME' -ForegroundColor Yellow
    }

    # test before overwriting working settings
    $testIp = $curIp
    $sameHost = ($curUrl -and ((Get-NormalizedWorkerHost $curUrl) -ieq $hostName))
    if (-not $sameHost) {
        $testIp = ''
    }
    elseif ($testIp -and -not (Test-ValidIp $testIp)) {
        Write-Host "  saved ip '$testIp' is invalid - testing without it" -ForegroundColor Yellow
        $testIp = ''
    }
    if ($testIp) { Write-Host "Testing connection using saved ip $testIp..." }
    else { Write-Host 'Testing connection...' }
    $passed = Test-WsProxyServers @($sec) @($newUrl) @($newKey) @($testIp)
    $setupRes = if ($script:lastCheckResults.Count -gt 0) { "$($script:lastCheckResults[0])" } else { '' }
    $exitCode = if ($sec -eq 'deno') { 2 } elseif ($passed) { 0 } elseif ($setupRes -match '\b(401|403)\b') { 4 } else { 5 }

    if (-not $passed) {
        if ($exitCode -eq 4) {
            Write-Host 'Connection failed (check worker KEY).' -ForegroundColor Yellow
            $saveAns = (Read-Host 'Save anyway? (y/n, default: n)').Trim()
        }
        elseif ($exitCode -eq 5) {
            Write-Host 'Connection failed - your ISP may block the default Cloudflare IP.' -ForegroundColor Yellow
            $saveAns = (Read-Host 'Save anyway and find Cloudflare IP? (y/n, default: y)').Trim()
            if ($saveAns -eq '') { $saveAns = 'y' }
        }
        else {
            Write-Host 'Connection failed.' -ForegroundColor Yellow
            $saveAns = (Read-Host 'Save anyway? (y/n, default: n)').Trim()
        }
        if ($saveAns -ine 'y') {
            Write-Host 'Previous settings kept.' -ForegroundColor DarkGray
            exit 1
        }
    }

    if (-not (Set-IniValues $ini $sec @{ url = $newUrl; key = $newKey; ip = $testIp })) {
        Fail "section [$sec] not found in utils\ws-proxy\ws-proxy-settings.txt"
    }
    Write-Host "Saved [$sec] url=$newUrl" -ForegroundColor Green

    # add cloudflare worker host to list-general-user
    # and deno host to list-exclude-user
    # exit codes for service.bat (0 = CF ok, 4 = CF auth fail, 5 = CF net fail, 2 = Deno)
    if ($sec -eq 'cloudflare') {
        $listGenUser = Join-Path $Root 'lists\list-general-user.txt'
        if (Add-HostToList $listGenUser $hostName) {
            Write-Host "Added $hostName to lists\list-general-user.txt" -ForegroundColor Green
        }
        else {
            Write-Host "$hostName is already in lists\list-general-user.txt" -ForegroundColor DarkGray
        }
    }
    else {
        $listExUser = Join-Path $Root 'lists\list-exclude-user.txt'
        if (Add-HostToList $listExUser $hostName) {
            Write-Host "Added $hostName to lists\list-exclude-user.txt" -ForegroundColor Green
        }
        else {
            Write-Host "$hostName is already in lists\list-exclude-user.txt" -ForegroundColor DarkGray
        }
    }

    exit $exitCode
}

if ($FindIp) {
    $wh = ''
    if ($srv.cloudflare.url) { $wh = Get-NormalizedWorkerHost $srv.cloudflare.url }
    if (-not $wh) {
        $wh = Get-NormalizedWorkerHost (Read-Host 'cloudflare worker host (e.g. my-proxy.name.workers.dev)')
    }
    if (-not $wh) { Fail 'cloudflare worker url is empty or invalid' }

    $customIps = @()
    if ($CustomIp.Trim()) {
        $parsedCustom = Parse-CustomIpList $CustomIp
        if ($parsedCustom.Invalid.Count -gt 0) { Fail "invalid IPv4 - $($parsedCustom.Invalid -join ', ')" }
        $customIps = @($parsedCustom.Valid)
    }
    else {
        if ($srv.cloudflare.ip) { Write-Host "current saved ip=$($srv.cloudflare.ip)" -ForegroundColor Cyan }
        $clearOpt = if ($srv.cloudflare.ip) { ', 0 = clear saved ip' } else { '' }
        while ($true) {
            $pre = (Read-Host "Enter custom IP(s) to test$clearOpt, or Press Enter to scan random").Trim()
            if ($pre -eq '') { break }
            if ($pre -eq '0' -and $srv.cloudflare.ip) { Save-CloudflareIp '' '' }
            $parsedCustom = Parse-CustomIpList $pre
            if ($parsedCustom.Invalid.Count -gt 0) {
                Write-Host "Invalid IPv4 - $($parsedCustom.Invalid -join ', ')" -ForegroundColor Yellow
                continue
            }
            $customIps = @($parsedCustom.Valid)
            break
        }
    }

    if ($customIps.Count -gt 0) {
        Write-Host "worker: $wh`ntesting $($customIps.Count) custom IP(s)..."
        $scan = @([CfFind]::Scan([string[]]$customIps, $wh))
        foreach ($b in @($scan | Where-Object { $_.Code -ne 404 -and $_.Code -ne 200 })) {
            $why = if ($b.Code -gt 0) { "HTTP $($b.Code)" } else { 'timeout or TLS error' }
            Write-Host "  $($b.Ip) unreachable ($why)" -ForegroundColor Red
        }
        foreach ($rc in @($scan | Where-Object { ($_.Code -eq 404 -or $_.Code -eq 200) -and $_.Ru })) {
            Write-Host "  WARN $($rc.Ip) is in RU/BY PoP ($($rc.Colo))" -ForegroundColor Yellow
        }
        $top = @($scan | Where-Object { $_.Code -eq 404 -or $_.Code -eq 200 } | Sort-Object Ms)
    }
    else {
        $seen24 = New-Object 'System.Collections.Generic.HashSet[string]'
        # all 15 official CF IPv4 ranges with higher weight on RIPE and smaller blocks for EU variety
        $rangesMain = @(
            @(188, 114, 114, 96, 111, 14),  @(141, 101, 101, 64, 127, 18), @(198, 41, 41, 128, 255, 16),
            @(108, 162, 162, 192, 255, 14), @(173, 245, 245, 48, 63, 12),  @(190, 93, 93, 240, 255, 12),
            @(162, 159, 159, 192, 207, 12), @(162, 158, 159, 0, 255, 12),  @(104, 16, 23, 0, 255, 16),
            @(104, 24, 27, 0, 255, 12),     @(172, 64, 71, 0, 255, 16),    @(103, 21, 21, 244, 247, 4),
            @(103, 22, 22, 200, 203, 4),    @(103, 31, 31, 4, 7, 4),       @(197, 234, 234, 240, 243, 4),
            @(131, 0, 0, 72, 75, 4)
        )
        $ips = New-SampledCfIps $rangesMain $seen24
        Write-Host "worker: $wh`nscanning $($ips.Count) cloudflare IPs..."
        $scan = @([CfFind]::Scan($ips, $wh))
        $ru = @($scan | Where-Object { ($_.Code -eq 404 -or $_.Code -eq 200) -and $_.Ru })
        $ok = @($scan | Where-Object { ($_.Code -eq 404 -or $_.Code -eq 200) -and -not $_.Ru })

        $countries = @($ok | ForEach-Object { Get-CountryCode $_.Colo } | Where-Object { $_ -ne 'UNK' } | Select-Object -Unique)
        if ($countries.Count -lt 3) {
            Write-Host "found $($countries.Count) countries, scanning extra subnets for diversity..." -ForegroundColor DarkGray
            $rangesExtra = @(
                @(141, 101, 101, 64, 127, 24), @(198, 41, 41, 128, 255, 24),
                @(108, 162, 162, 192, 255, 20), @(104, 16, 27, 0, 255, 24),
                @(172, 64, 71, 0, 255, 24)
            )
            $ips2 = New-SampledCfIps $rangesExtra $seen24
            if ($ips2.Count -gt 0) {
                $scan2 = @([CfFind]::Scan($ips2, $wh))
                $ru += @($scan2 | Where-Object { ($_.Code -eq 404 -or $_.Code -eq 200) -and $_.Ru })
                $ok += @($scan2 | Where-Object { ($_.Code -eq 404 -or $_.Code -eq 200) -and -not $_.Ru })
            }
        }

        if ($ru.Count -gt 0) { Write-Host "skipped $($ru.Count) RU/BY PoPs ($(($ru | Select-Object -ExpandProperty Colo -Unique) -join ', '))" -ForegroundColor DarkGray }
        $countries = @($ok | ForEach-Object { Get-CountryCode $_.Colo } | Where-Object { $_ -ne 'UNK' } | Select-Object -Unique)
        $top = @(Select-DiverseIps $ok 20)
    }

    if ($top.Count -eq 0) {
        if ($customIps.Count -eq 0) {
            Write-Host 'no working non-RU IP found (try adding worker host to list-general-user.txt or list-exclude-user.txt, or rerun)' -ForegroundColor Red
        }
        if ($srv.cloudflare.ip) {
            $ans0 = (Read-Host 'Enter 0 to clear saved ip, or Press Enter to close').Trim()
            if ($ans0 -eq '0') { Save-CloudflareIp '' '' }
        }
        else {
            Read-Host 'Press Enter to close'
        }
        exit 1
    }

    if ($customIps.Count -gt 0) {
        Write-Host "testing $($top.Count) reachable IP(s) (10 connects + 2 MB)...`n"
    }
    else {
        $ccNote = if ($countries.Count -gt 0) { " across $($countries.Count) countries ($($countries -join ', '))" } else { '' }
        Write-Host "found $($ok.Count) non-RU IPs$ccNote, testing $($top.Count) (10 connects + 2 MB)...`n"
    }
    $res = @()
    $swAll = [System.Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $top.Count; $i++) {
        $lbl = Get-ColoLabel $top[$i].Colo
        Write-Host ("  [{0,2}/{1}] {2,-16} ({3}) " -f ($i + 1), $top.Count, $top[$i].Ip, $lbl) -NoNewline
        $r = [CfFind]::Stress($top[$i].Ip, $wh, 10, 2097152)
        $res += $r
        if ($r.Ok -eq 10 -and $r.DownOk) { Write-Host ("10/10  {0} ms  {1:N1} MB/s" -f $r.Ms, $r.Speed) -ForegroundColor Green }
        elseif (-not $r.DownOk) { Write-Host ("{0}/10  stall at {1} KB" -f $r.Ok, [int]($r.Down / 1024)) -ForegroundColor Red }
        else { Write-Host ("{0}/10  {1} ms  {2:N1} MB/s" -f $r.Ok, $r.Ms, $r.Speed) -ForegroundColor Yellow }
        if ($i -lt ($top.Count - 1)) { Start-Sleep -Milliseconds 350 }
    }
    $swAll.Stop()
    Write-Host ("`ntested {0} IP(s) in {1}s" -f $top.Count, [int][Math]::Round($swAll.Elapsed.TotalSeconds)) -ForegroundColor DarkGray

    $ranked = @($res | Where-Object { $_.Ok -gt 0 } | Sort-Object @{e = { $_.DownOk }; Descending = $true }, @{e = { $_.Ok }; Descending = $true }, @{e = { $_.Speed }; Descending = $true }, 'Ms')
    Write-Host ("`n{0,-3} {1,-16} {2,-10} {3,-8} {4,-7} {5,-12} {6}" -f '#', 'IP', 'COLO', 'PING', 'OK', '2MB', 'SPEED')
    for ($i = 0; $i -lt $ranked.Count; $i++) {
        $r = $ranked[$i]
        $dl = if ($r.DownOk) { 'ok' } else { "stall $([int]($r.Down / 1024))KB" }
        $sp = if ($r.Speed -gt 0) { "{0:N2} MB/s" -f $r.Speed } else { '-' }
        $col = if ($r.Ok -eq 10 -and $r.DownOk) { 'Green' } elseif ($r.DownOk) { 'Yellow' } else { 'Red' }
        Write-Host ("{0,-3} {1,-16} {2,-10} {3,-8} {4,-7} {5,-12} {6}" -f ($i + 1), $r.Ip, (Get-ColoLabel $r.Colo), "$($r.Ms) ms", "$($r.Ok)/$($r.Runs)", $dl, $sp) -ForegroundColor $col
    }

    if ($ranked.Count -gt 0) {
        $bestPool = @($ranked | Where-Object { $_.Ok -eq 10 -and $_.DownOk })
        if ($bestPool.Count -eq 0) { $bestPool = $ranked }
        $retestIps = @(Select-DiverseIps $bestPool 5 | ForEach-Object { $_.Ip })
        Write-Host "`nre-test top IPs later (paste at start or pass -CustomIp)" -ForegroundColor DarkGray
        Write-Host "  $($retestIps -join ', ')" -ForegroundColor Cyan
    }

    if ($ranked.Count -gt 0 -and (Test-Path -LiteralPath $ini -PathType Leaf)) {
        $clearHint = if ($srv.cloudflare.ip) { ', 0 = clear ip' } else { '' }
        while ($true) {
            $ans = (Read-Host "`nenter # (e.g. 1 or 1,3,5) to save to ws-proxy-settings.txt$clearHint, or Enter to exit").Trim()
            if ($ans -eq '') { exit 0 }
            if ($ans -eq '0' -and $srv.cloudflare.ip) {
                Save-CloudflareIp '' ''
            }
            $picks = New-Object System.Collections.Generic.List[int]
            $badPick = $false
            foreach ($tok in @($ans -split '[,\s]+' | Where-Object { $_ })) {
                $pick = 0
                if ([int]::TryParse($tok, [ref]$pick) -and $pick -ge 1 -and $pick -le $ranked.Count) {
                    if (-not $picks.Contains($pick)) { $picks.Add($pick) }
                }
                else { $badPick = $true; break }
            }
            if (-not $badPick -and $picks.Count -gt 0) {
                $saveIps = ($picks | ForEach-Object { $ranked[$_ - 1].Ip }) -join ', '
                $saveColos = ($picks | ForEach-Object { $ranked[$_ - 1].Colo }) -join ', '
                Save-CloudflareIp $saveIps $saveColos
            }
            Write-Host "Invalid choice, enter 1-$($ranked.Count) (e.g. 1 or 1,3,5)$clearHint or press Enter to exit" -ForegroundColor Yellow
        }
    }
    else { Read-Host 'Press Enter to close' }
    exit 0
}

$Servers = @(Get-ConfiguredServers)
if ($Check) {
    Write-Host "  WS Proxy check`n"
    $running = $false
    try { $running = Test-NamedMutex 'Local\zapret-ws-proxy' } catch { }
    if ($running) { Write-Host '  process... RUNNING' -ForegroundColor Green }
    else { Write-Host '  process... not running' -ForegroundColor Yellow }

    if ($Servers.Count -eq 0) {
        Write-Host '  no server is set up (run 2. Setup WS Proxy)' -ForegroundColor Yellow
        exit 1
    }
    $ok = Test-WsProxyServers ([string[]]$Servers) ([string[]]@($Servers | ForEach-Object { $srv[$_].url })) ([string[]]@($Servers | ForEach-Object { $srv[$_].key })) ([string[]]@($Servers | ForEach-Object { "$($srv[$_].ip)" }))

    if ($cfg.setpac -eq '1') {
        $pacWarns = @(Get-PacWarnings $running)
        if ($pacWarns.Count -eq 0) {
            if ($running) { Write-Host '  PAC... ok' -ForegroundColor Green }
            else { Write-Host '  PAC... ok (will apply on start)' -ForegroundColor Green }
        }
        else {
            foreach ($w in $pacWarns) { Write-Host "  PAC... WARN $w" -ForegroundColor Yellow }
        }
    }
    else {
        Write-Host '  PAC... disabled (setpac=0)' -ForegroundColor DarkGray
    }

    $rules = Get-ProxyRules
    $domains = @($rules.Keys)
    if (-not (Test-Path -LiteralPath $ListFile -PathType Leaf)) {
        Write-Host '  domains... WARN lists\list-proxy.txt not found' -ForegroundColor Yellow
        $ok = $false
    }
    elseif ($domains.Count -eq 0) {
        Write-Host '  domains... WARN lists\list-proxy.txt is empty' -ForegroundColor Yellow
        $ok = $false
    }
    else {
        $pinCounts = [ordered]@{}
        $badPins = New-Object System.Collections.Generic.List[string]
        foreach ($p in $rules.Values) {
            if (-not $p) { continue }
            if (-not $pinCounts.Contains($p)) { $pinCounts[$p] = 0 }
            $pinCounts[$p] = $pinCounts[$p] + 1
            if (($Servers -notcontains $p) -and (-not $badPins.Contains($p))) { $badPins.Add($p) }
        }
        $pinNote = if ($pinCounts.Count -gt 0) {
            ($pinCounts.Keys | ForEach-Object { "$_=$($pinCounts[$_])" }) -join ', '
        }
        else { 'no pins' }
        Write-Host "  domains... $($domains.Count) ($pinNote)" -ForegroundColor Green
        if ($badPins.Count -gt 0) {
            Write-Host "  domains... WARN pinned to unconfigured server ($($badPins -join ', ')) - using default" -ForegroundColor Yellow
        }
    }

    if ($running) {
        $probeHost = if ($domains.Count -gt 0) { $domains[0] } else { 'instagram.com' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $tcp = $null
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $ar = $tcp.BeginConnect('127.0.0.1', $Port, $null, $null)
            if (-not $ar.AsyncWaitHandle.WaitOne(3000)) { throw 'connect timeout' }
            $tcp.EndConnect($ar)
            $ns = $tcp.GetStream(); $ns.ReadTimeout = 10000; $ns.WriteTimeout = 5000
            $reqBytes = [System.Text.Encoding]::ASCII.GetBytes("CONNECT $probeHost`:443 HTTP/1.1`r`nHost: $probeHost`:443`r`n`r`n")
            $ns.Write($reqBytes, 0, $reqBytes.Length)
            $reader = New-Object System.IO.StreamReader($ns, [System.Text.Encoding]::ASCII)
            $line = $reader.ReadLine()
            $sw.Stop()
            if ("$line" -match '^HTTP/\S+\s+200') {
                Write-Host ("  local proxy 127.0.0.1:{0} -> {1}... ok ({2} ms)" -f $Port, $probeHost, $sw.ElapsedMilliseconds) -ForegroundColor Green
            }
            else {
                Write-Host ("  local proxy 127.0.0.1:{0} -> {1}... FAIL ({2})" -f $Port, $probeHost, $line) -ForegroundColor Yellow
                $ok = $false
            }
        }
        catch {
            Write-Host ("  local proxy 127.0.0.1:{0} -> {1}... FAIL ({2})" -f $Port, $probeHost, $_.Exception.GetBaseException().Message) -ForegroundColor Yellow
            $ok = $false
        }
        finally {
            if ($tcp) { try { $tcp.Close() } catch { } }
        }
    }
    if ($ok) { exit 0 } else { exit 1 }
}

if ($Servers.Count -eq 0) { Fail 'no server is set up: run service.bat -> 8. WS Proxy -> 2. Setup WS Proxy or edit utils\ws-proxy\ws-proxy-settings.txt' }

$script:mutex = New-Object System.Threading.Mutex($false, 'Local\zapret-ws-proxy')
$script:acquired = $false
try { $script:acquired = $script:mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $script:acquired = $true }
if (-not $script:acquired) { Write-Host 'ws-proxy is already running'; Start-Sleep 3; exit 0 }
if (Test-NamedMutex 'Local\zapret-ws-proxy-stop') { Write-Host 'ws-proxy is stopping'; exit 0 }

$script:unconfiguredPrefs = @()
function Load-List {
    $rules = Get-ProxyRules
    if ($rules.Count -eq 0) { return 0 }
    $d = [string[]]@($rules.Keys)
    $p = [string[]]@($rules.Values)
    $script:unconfiguredPrefs = @($p | Where-Object { $_ -and ($Servers -notcontains $_) } | Select-Object -Unique)
    [WsProxy]::SetDomains($d, $p)
    $js = ($d | ForEach-Object { "`"$_`":1" }) -join ','
    [WsProxy]::Pac = "var d={$js};`nfunction FindProxyForURL(url, host) {`n  host = host.toLowerCase().replace(/\.+$/, '');`n  while (true) {`n    if (d[host] === 1) return 'PROXY 127.0.0.1:$Port; DIRECT';`n    var i = host.indexOf('.');`n    if (i < 0) return 'DIRECT';`n    host = host.slice(i + 1);`n  }`n}`n"
    return $d.Count
}
function Write-PinnedWarnings {
    if ($script:unconfiguredPrefs.Count -gt 0) {
        [WsProxy]::Log("WARN pinned to unconfigured server: $($script:unconfiguredPrefs -join ', ') - using default")
    }
}

if (-not (Test-Path -LiteralPath $ListFile -PathType Leaf)) { Fail "$ListFile not found" }
$count = Load-List
if ($count -eq 0) { Fail 'list-proxy.txt is empty' }
$listTime = (Get-Item -LiteralPath $ListFile).LastWriteTimeUtc

[WsProxy]::Names = [string[]]$Servers
[WsProxy]::Urls = [string[]]@($Servers | ForEach-Object { $srv[$_].url })
[WsProxy]::Keys = [string[]]@($Servers | ForEach-Object { $srv[$_].key })
[WsProxy]::Ips = [string[]]@($Servers | ForEach-Object { "$($srv[$_].ip)" })
[WsProxy]::Port = $Port
[WsProxy]::Verbose = ($cfg.verbose -eq '1')

try { $task = [WsProxy]::Run() } catch { Fail "cannot listen on 127.0.0.1:$Port - $($_.Exception.GetBaseException().Message)" }
try { [WsProxy]::InitLog($LogFile, "ws-proxy running: proxy 127.0.0.1:$Port, PAC $PacUrl"); $logReady = $true } catch { Fail "cannot create log: $($_.Exception.Message)" }
try {
    if ($cfg.setpac -eq '1') { Set-Pac $true }

    $host.UI.RawUI.WindowTitle = 'zapret: ws-proxy'
    for ($i = 0; $i -lt $Servers.Count; $i++) { [WsProxy]::Log("$(if ($i -eq 0) { 'main' } else { 'fallback' }): $($Servers[$i])") }
    [WsProxy]::Log("domains via proxy: $count (lists\list-proxy.txt)")
    Write-PinnedWarnings
    [WsProxy]::Log('run "ws-proxy.ps1 -Stop" to stop')
    if ($cfg.setpac -eq '1') {
        foreach ($w in @(Get-PacWarnings $false)) { [WsProxy]::Log("WARN $w") }
    }
    [WsProxy]::Hold()
    try {
        $checks = @([WsProxy]::CheckAll())
        for ($i = 0; $i -lt $Servers.Count; $i++) { [WsProxy]::Log("checking $($Servers[$i])... $($checks[$i])") }
        Write-Host ''
    }
    finally { [WsProxy]::Release() }

    # reload domains and PAC whenever list-proxy.txt changes on disk
    while (-not $task.Wait(2000) -and -not (Test-NamedMutex 'Local\zapret-ws-proxy-stop')) {
        $t = (Get-Item -LiteralPath $ListFile -ErrorAction SilentlyContinue).LastWriteTimeUtc
        if ($t -and $t -ne $listTime) {
            try { $count = Load-List } catch { continue }
            $listTime = $t
            if ($count -gt 0) {
                if ($cfg.setpac -eq '1') { Set-Pac $true $true }
                [WsProxy]::Log("list-proxy.txt reloaded: $count domains")
                Write-PinnedWarnings
            }
            else { [WsProxy]::Log('list-proxy.txt is empty, keeping the previous list') }
        }
    }
    if ($task.IsFaulted) { Fail "crashed: $($task.Exception.GetBaseException().Message)" }
}
finally {
    if ($cfg.setpac -eq '1') { try { Set-Pac $false } catch { [WsProxy]::Log("ERR  cannot restore PAC: $($_.Exception.Message)") } }
}