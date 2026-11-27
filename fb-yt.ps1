<#
  fb-yt.ps1 — YouTube-плейлисты и YouTube-радио (live) в foobar2000 через beefweb.
  Для Windows Server 2016 / PowerShell 5.1. Запускать НА СЕРВЕРЕ, где стоит foobar.

  Как это работает:
    Ссылки googlevideo живут ~6 часов, а live-эфиры YouTube отдаются как HLS,
    который foobar сам не играет. Поэтому скрипт поднимает маленький локальный
    прокси http://127.0.0.1:8899 :
      /yt/<id>/<название>.m4a    -> при каждом запуске трека отдаёт свежую ссылку (302)
      /live/<id>/<название>.mp3  -> ffmpeg перекодирует эфир в MP3-поток (как интернет-радио)
    В плейлист foobar кладутся ссылки на этот прокси, поэтому они не протухают,
    а в foobar видно название трека.

  Установка одной командой (PowerShell от администратора):
    [Net.ServicePointManager]::SecurityProtocol='Tls12'; md C:\fb-yt -f >$null; iwr https://raw.githubusercontent.com/doublemad/foobar-youtube/main/fb-yt.ps1 -OutFile C:\fb-yt\fb-yt.ps1 -UseB; powershell -ep Bypass -f C:\fb-yt\fb-yt.ps1 -Setup

  Первый запуск вручную (от администратора):
    .\fb-yt.ps1 -Setup
      скачивает yt-dlp, deno (нужен yt-dlp для YouTube), ffmpeg в .\bin
      и регистрирует задачу «foobar-youtube-proxy» (прокси стартует с Windows)

  Добавить в foobar:
    .\fb-yt.ps1 "https://www.youtube.com/playlist?list=PL..."            # в плейлист "YouTube"
    .\fb-yt.ps1 "https://www.youtube.com/watch?v=jfKfPfyJRdk" -Play      # live-радио, сразу играть
    .\fb-yt.ps1 "<url>" -Playlist p1 -Replace -Play                      # в плейлист p1, очистив его

  Прочее:
    .\fb-yt.ps1 -Update     # обновить yt-dlp (делать, когда YouTube перестаёт играть)
    .\fb-yt.ps1 -Serve      # запустить прокси вручную в этом окне (для отладки)
    Лог: .\fb-yt.log
#>
[CmdletBinding(DefaultParameterSetName = 'Add')]
param(
    [Parameter(ParameterSetName = 'Add', Position = 0, Mandatory = $true)] [string]$Url,
    [Parameter(ParameterSetName = 'Add')] [string]$Playlist = 'YouTube',
    [Parameter(ParameterSetName = 'Add')] [switch]$Replace,
    [Parameter(ParameterSetName = 'Add')] [switch]$Play,
    [Parameter(ParameterSetName = 'Setup')] [switch]$Setup,
    [Parameter(ParameterSetName = 'Serve')] [switch]$Serve,
    [Parameter(ParameterSetName = 'Update')] [switch]$Update,
    [string]$Foobar = 'http://127.0.0.1:8880',
    [int]$Port = 8899,
    [pscredential]$Credential
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # без этого Invoke-WebRequest в PS 5.1 качает в разы медленнее
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root     = $PSScriptRoot
$Bin      = Join-Path $Root 'bin'
$YtDlp    = Join-Path $Bin 'yt-dlp.exe'
$Deno     = Join-Path $Bin 'deno.exe'
$Ffmpeg   = Join-Path $Bin 'ffmpeg.exe'
$LogFile  = Join-Path $Root 'fb-yt.log'
$TaskName = 'foobar-youtube-proxy'

function Write-Log([string]$m) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $m
    Write-Host $line
    try { [IO.File]::AppendAllText($LogFile, $line + "`r`n", [Text.Encoding]::UTF8) } catch {}
}

# Запуск exe с захватом stdout в UTF-8 (названия на кириллице не ломаются)
function Invoke-Exe([string]$Exe, [string]$ArgLine) {
    $psi = New-Object Diagnostics.ProcessStartInfo $Exe, $ArgLine
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    , ($out -split "`r?`n" | Where-Object { $_ })
}

function Get-YtArgs {
    $a = '--no-warnings --encoding utf-8'
    if (Test-Path $Deno) { $a += " --js-runtimes `"deno:$Deno`"" }
    $a
}

function Get-File([string]$From, [string]$To) {
    Write-Log "Скачиваю $From"
    Invoke-WebRequest -Uri $From -OutFile $To -UseBasicParsing
}

# ---------------------------------------------------------------- beefweb API
function Invoke-Fb([string]$Method, [string]$Path, $Body = $null) {
    $p = @{ Method = $Method; Uri = "$Foobar/api$Path"; UseBasicParsing = $true; TimeoutSec = 60 }
    if ($Credential) { $p.Credential = $Credential }
    if ($null -ne $Body) {
        $p.ContentType = 'application/json; charset=utf-8'
        $p.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 5 -Compress))
    }
    Invoke-RestMethod @p
}

function Get-FbPlaylist([string]$Name) {
    $find = { (Invoke-Fb GET '/playlists').playlists | Where-Object { $_.id -eq $Name -or $_.title -eq $Name } | Select-Object -First 1 }
    $pl = & $find
    if (-not $pl) {
        Write-Log "Создаю плейлист '$Name'"
        Invoke-Fb POST '/playlists/add' @{ title = $Name } | Out-Null
        $pl = & $find
    }
    if (-not $pl) { throw "Не удалось найти/создать плейлист '$Name'" }
    $pl
}

# ---------------------------------------------------------------- -Setup
if ($Setup) {
    New-Item -ItemType Directory -Force $Bin | Out-Null

    Get-File 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' $YtDlp

    try {
        $zip = Join-Path $env:TEMP 'deno.zip'
        Get-File 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip' $zip
        Expand-Archive $zip -DestinationPath $Bin -Force
        Remove-Item $zip
        $v = & $Deno --version 2>$null
        if (-not $v) { throw 'deno не запускается' }
        Write-Log "deno: $($v[0])"
    } catch {
        Write-Log "ВНИМАНИЕ: deno не установился ($($_.Exception.Message)). yt-dlp будет работать с урезанным набором форматов."
        Remove-Item $Deno -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path $Ffmpeg)) {
        $sys = Get-Command ffmpeg -ErrorAction SilentlyContinue
        if ($sys) { Copy-Item $sys.Source $Ffmpeg }
        else {
            $zip = Join-Path $env:TEMP 'ffmpeg.zip'
            $tmp = Join-Path $env:TEMP 'ffmpeg-x'
            Get-File 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip' $zip
            Expand-Archive $zip -DestinationPath $tmp -Force
            Copy-Item (Get-ChildItem $tmp -Recurse -Filter ffmpeg.exe | Select-Object -First 1).FullName $Ffmpeg
            Remove-Item $zip, $tmp -Recurse -Force
        }
    }

    Write-Log ("yt-dlp: " + (Invoke-Exe $YtDlp '--version')[0])

    $act = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Serve -Port $Port"
    $trg = New-ScheduledTaskTrigger -AtStartup
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 `
        -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $trg -Settings $set `
        -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
    Stop-ScheduledTask $TaskName -ErrorAction SilentlyContinue
    Start-ScheduledTask $TaskName
    # короткая команда: yt "<url>" -Play
    $cmd = "@powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" %*"
    [IO.File]::WriteAllText((Join-Path $env:windir 'yt.cmd'), $cmd, [Text.Encoding]::ASCII)

    Write-Log "Готово. Прокси запущен на http://127.0.0.1:$Port (задача '$TaskName')."
    Write-Log 'Теперь в любом окне:  yt "<ссылка YouTube>" -Play'
    return
}

# ---------------------------------------------------------------- -Update
if ($Update) {
    & $YtDlp -U
    Stop-ScheduledTask $TaskName -ErrorAction SilentlyContinue
    Start-ScheduledTask $TaskName -ErrorAction SilentlyContinue
    return
}

# ---------------------------------------------------------------- -Serve (прокси)
if ($Serve) {
    $handler = {
        param($ctx, $YtDlp, $Ffmpeg, $YtArgs, $Cache, $LogFile)

        function Log([string]$m) {
            try { [IO.File]::AppendAllText($LogFile, ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $m) + "`r`n", [Text.Encoding]::UTF8) } catch {}
        }
        function Resolve-Yt([string]$id, [string]$fmt, [int]$ttlMin) {
            $key = "$fmt|$id"
            $c = $Cache[$key]
            if ($c -and $c.Until -gt (Get-Date)) { return $c.Url }
            $psi = New-Object Diagnostics.ProcessStartInfo $YtDlp, "$YtArgs --no-playlist -g -f `"$fmt`" `"https://www.youtube.com/watch?v=$id`""
            $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
            $p = [Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
            $u = ($out -split "`r?`n" | Where-Object { $_ -like 'http*' } | Select-Object -First 1)
            if (-not $u) { throw "yt-dlp не вернул ссылку для $id" }
            $Cache[$key] = @{ Url = $u; Until = (Get-Date).AddMinutes($ttlMin) }
            $u
        }

        $req = $ctx.Request; $res = $ctx.Response
        $seg = $req.Url.AbsolutePath.Trim('/').Split('/')
        $id = if ($seg.Count -ge 2) { $seg[1] } else { '' }
        try {
            if ($id -notmatch '^[\w-]{11}$') { $res.StatusCode = 404; $res.Close(); return }

            if ($seg[0] -eq 'yt') {
                # обычное видео: отдаём свежую прямую ссылку на m4a-аудио
                $res.Redirect((Resolve-Yt $id 'bestaudio[ext=m4a]/140/18' 240))
                $res.Close()
                Log "yt   $id"
            }
            elseif ($seg[0] -eq 'live') {
                # эфир: HLS -> ffmpeg -> MP3-поток
                $m3u8 = Resolve-Yt $id 'bestaudio/93/best' 60
                Log "live $id  start"
                $psi = New-Object Diagnostics.ProcessStartInfo $Ffmpeg, ("-hide_banner -loglevel error -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 " +
                    "-i `"$m3u8`" -vn -c:a libmp3lame -b:a 192k -ar 44100 -f mp3 pipe:1")
                $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
                $p = [Diagnostics.Process]::Start($psi)
                try {
                    $res.ContentType = 'audio/mpeg'
                    $res.SendChunked = $true
                    try { $res.AddHeader('icy-name', [Uri]::UnescapeDataString($seg[2]) -replace '\.mp3$', '') } catch {}
                    if ($req.HttpMethod -ne 'HEAD') { $p.StandardOutput.BaseStream.CopyTo($res.OutputStream) }
                } finally {
                    if (-not $p.HasExited) { $p.Kill() }
                    try { $res.Close() } catch {}
                    Log "live $id  stop"
                }
            }
            else { $res.StatusCode = 404; $res.Close() }
        } catch {
            Log "ERR  $($req.Url.AbsolutePath): $($_.Exception.Message)"
            try { $res.StatusCode = 502; $res.Close() } catch {}
        }
    }.ToString()

    $listener = New-Object Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $listener.Start()
    $pool = [runspacefactory]::CreateRunspacePool(1, 24); $pool.Open()
    $cache = [hashtable]::Synchronized(@{})
    $jobs = New-Object Collections.ArrayList
    $ytArgs = Get-YtArgs
    Write-Log "Прокси слушает http://127.0.0.1:$Port/"

    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $ps = [powershell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript($handler).AddArgument($ctx).AddArgument($YtDlp).AddArgument($Ffmpeg).AddArgument($ytArgs).AddArgument($cache).AddArgument($LogFile)
        [void]$jobs.Add(@{ PS = $ps; H = $ps.BeginInvoke() })
        foreach ($j in @($jobs | Where-Object { $_.H.IsCompleted })) {
            try { $j.PS.EndInvoke($j.H) | Out-Null } catch {}
            $j.PS.Dispose(); $jobs.Remove($j)
        }
    }
    return
}

# ---------------------------------------------------------------- добавление в foobar
if (-not (Test-Path $YtDlp)) { throw "Нет $YtDlp — сначала запусти .\fb-yt.ps1 -Setup" }
try { Invoke-WebRequest "http://127.0.0.1:$Port/" -UseBasicParsing -TimeoutSec 3 | Out-Null } catch {
    if (-not $_.Exception.Response) { Write-Warning "Прокси на порту $Port не отвечает. Запусти: Start-ScheduledTask $TaskName" }
}

Write-Log "Разбираю $Url"
$lines = Invoke-Exe $YtDlp ((Get-YtArgs) + " --flat-playlist --print `"%(id)s`t%(live_status)s`t%(title)s`" `"$Url`"")

$items = foreach ($l in $lines) {
    $id, $live, $title = $l -split "`t", 3
    if ($id -notmatch '^[\w-]{11}$') { continue }
    if ($title -in '[Private video]', '[Deleted video]') { continue }
    $name = ($title -replace '[\\/:*?"<>|#%]', ' ' -replace '\s+', ' ').Trim()
    if ($name.Length -gt 120) { $name = $name.Substring(0, 120) }
    if (-not $name) { $name = $id }
    $name = [Uri]::EscapeDataString($name)
    if ($live -eq 'is_live') { "http://127.0.0.1:$Port/live/$id/$name.mp3" }
    else                     { "http://127.0.0.1:$Port/yt/$id/$name.m4a" }
}
$items = @($items)
if (-not $items.Count) { throw 'yt-dlp ничего не нашёл по этой ссылке (обнови: .\fb-yt.ps1 -Update)' }
Write-Log ("Найдено: {0} (live: {1})" -f $items.Count, @($items | Where-Object { $_ -like '*/live/*' }).Count)

$pl = Get-FbPlaylist $Playlist
if ($Replace) { Invoke-Fb POST "/playlists/$($pl.id)/clear" | Out-Null; $start = 0 }
else { $start = [int]$pl.itemCount }

for ($i = 0; $i -lt $items.Count; $i += 100) {
    $chunk = $items[$i..([Math]::Min($i + 99, $items.Count - 1))]
    Invoke-Fb POST "/playlists/$($pl.id)/items/add" @{ items = @($chunk); async = $false } | Out-Null
}
Write-Log "Добавлено в '$($pl.title)' ($($pl.id))"

if ($Play) {
    Invoke-Fb POST "/player/play/$($pl.id)/$start" | Out-Null
    Write-Log 'Играет.'
}
