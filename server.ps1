param(
    [int]$Port = 8080
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Listener = New-Object System.Net.HttpListener
$Prefix = "http://localhost:$Port/"
$Listener.Prefixes.Add($Prefix)
$Listener.Start()

Write-Host "==================================================" -ForegroundColor Cyan
Write-Host "  IHSG Tracker Server & Public API Proxy" -ForegroundColor Green
Write-Host "  URL : $Prefix" -ForegroundColor Yellow
Write-Host "  API : Yahoo Finance (query1/query2) via Proxy" -ForegroundColor Gray
Write-Host "  Stop: Tekan Ctrl+C untuk menutup server" -ForegroundColor Gray
Write-Host "==================================================" -ForegroundColor Cyan

$Cache = @{}
$CacheTtlSeconds = 30
$MaxCacheEntries = 100

$MimeTypes = @{
    ".html" = "text/html; charset=utf-8"
    ".css"  = "text/css; charset=utf-8"
    ".js"   = "application/javascript; charset=utf-8"
    ".json" = "application/json; charset=utf-8"
    ".svg"  = "image/svg+xml"
    ".png"  = "image/png"
    ".ico"  = "image/x-icon"
}

function Send-Response {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        [string]$ContentType,
        [byte[]]$Bytes
    )
    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.Headers.Add("Access-Control-Allow-Origin", "*")
    $Response.Headers.Add("Cache-Control", "no-cache")
    $Response.ContentLength64 = $Bytes.Length
    $Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
    $Response.OutputStream.Close()
}

function Fetch-YahooWithFallback {
    param([string]$PathAndQuery)

    $now = Get-Date
    if ($Cache.ContainsKey($PathAndQuery)) {
        $entry = $Cache[$PathAndQuery]
        if (($now - $entry.Time).TotalSeconds -lt $CacheTtlSeconds) {
            return $entry.Body
        }
    }

    $hosts = @("https://query1.finance.yahoo.com", "https://query2.finance.yahoo.com")
    $lastErr = $null

    foreach ($h in $hosts) {
        try {
            $uri = "$h$PathAndQuery"
            $req = [System.Net.HttpWebRequest]::Create($uri)
            $req.Method = "GET"
            $req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
            $req.Timeout = 10000
            $req.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate

            $resp = $req.GetResponse()
            $stream = $resp.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
            $body = $reader.ReadToEnd()
            $reader.Close()
            $resp.Close()

            if ($Cache.Count -ge $MaxCacheEntries) {
                $oldestKey = ($Cache.GetEnumerator() | Sort-Object { $_.Value.Time } | Select-Object -First 1).Key
                if ($oldestKey) { $Cache.Remove($oldestKey) }
            }
            $Cache[$PathAndQuery] = @{ Time = $now; Body = $body }
            return $body
        } catch {
            $lastErr = $_.Exception.Message
        }
    }
    throw "Yahoo Finance upstream error: $lastErr"
}

try {
    while ($Listener.IsListening) {
        $ctx = $Listener.GetContext()
        $req = $ctx.Request
        $res = $ctx.Response

        try {
            $path = $req.Url.AbsolutePath

            if ($req.HttpMethod -eq "OPTIONS") {
                $res.Headers.Add("Access-Control-Allow-Origin", "*")
                $res.Headers.Add("Access-Control-Allow-Methods", "GET, OPTIONS")
                $res.Headers.Add("Access-Control-Allow-Headers", "Content-Type")
                $res.StatusCode = 204
                $res.OutputStream.Close()
                continue
            }

            if ($path -eq "/api/health") {
                $json = '{"status":"ok","proxy":"powershell","upstream":"Yahoo Finance Public API"}'
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json; charset=utf-8" -Bytes ([System.Text.Encoding]::UTF8.GetBytes($json))
                continue
            }

            if ($path -eq "/api/chart") {
                $symbol = $req.QueryString["symbol"]
                $interval = if ($req.QueryString["interval"]) { $req.QueryString["interval"] } else { "1d" }
                $range = if ($req.QueryString["range"]) { $req.QueryString["range"] } else { "3mo" }
                if (-not $symbol) { throw "Parameter 'symbol' wajib diisi" }
                $encSym = [uri]::EscapeDataString($symbol)
                $body = Fetch-YahooWithFallback "/v8/finance/chart/${encSym}?interval=${interval}&range=${range}"
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json; charset=utf-8" -Bytes ([System.Text.Encoding]::UTF8.GetBytes($body))
                continue
            }

            if ($path -eq "/api/spark") {
                $symbols = $req.QueryString["symbols"]
                $interval = if ($req.QueryString["interval"]) { $req.QueryString["interval"] } else { "1d" }
                $range = if ($req.QueryString["range"]) { $req.QueryString["range"] } else { "1mo" }
                if (-not $symbols) { throw "Parameter 'symbols' wajib diisi" }
                $encSyms = [uri]::EscapeDataString($symbols)
                $body = Fetch-YahooWithFallback "/v8/finance/spark?symbols=${encSyms}&range=${range}&interval=${interval}"
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json; charset=utf-8" -Bytes ([System.Text.Encoding]::UTF8.GetBytes($body))
                continue
            }

            if ($path -eq "/api/search") {
                $q = $req.QueryString["q"]
                if (-not $q) { throw "Parameter 'q' wajib diisi" }
                $encQ = [uri]::EscapeDataString($q)
                $body = Fetch-YahooWithFallback "/v1/finance/search?q=${encQ}&quotesCount=10&newsCount=0"
                Send-Response -Response $res -StatusCode 200 -ContentType "application/json; charset=utf-8" -Bytes ([System.Text.Encoding]::UTF8.GetBytes($body))
                continue
            }

            # Static files
            if ($path -eq "/") { $path = "/index.html" }
            $relPath = $path.TrimStart("/").Replace("/", [System.IO.Path]::DirectorySeparatorChar)
            $fullPath = [System.IO.Path]::GetFullPath((Join-Path $RootDir $relPath))

            if (-not $fullPath.StartsWith($RootDir)) {
                Send-Response -Response $res -StatusCode 403 -ContentType "text/plain; charset=utf-8" -Bytes ([System.Text.Encoding]::UTF8.GetBytes("Forbidden"))
                continue
            }

            if (Test-Path $fullPath -PathType Leaf) {
                $ext = [System.IO.Path]::GetExtension($fullPath).ToLower()
                $mime = if ($MimeTypes.ContainsKey($ext)) { $MimeTypes[$ext] } else { "application/octet-stream" }
                $bytes = [System.IO.File]::ReadAllBytes($fullPath)
                Send-Response -Response $res -StatusCode 200 -ContentType $mime -Bytes $bytes
            } else {
                Send-Response -Response $res -StatusCode 404 -ContentType "text/plain; charset=utf-8" -Bytes ([System.Text.Encoding]::UTF8.GetBytes("Not Found"))
            }
        } catch {
            $errObj = @{ error = $_.Exception.Message } | ConvertTo-Json -Compress
            Send-Response -Response $res -StatusCode 502 -ContentType "application/json; charset=utf-8" -Bytes ([System.Text.Encoding]::UTF8.GetBytes($errObj))
        }
    }
} finally {
    $Listener.Stop()
    $Listener.Close()
}
