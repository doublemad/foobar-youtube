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

  С любого компа/телефона в сети:
    http://<IP сервера>:8899   — вставить ссылку, нажать «Добавить»
    (там же закладка «▶ в foobar» — жмёшь её на странице YouTube)

  YouTube пишет "Sign in to confirm you're not a bot":
    на странице http://<IP сервера>:8899 раскрой «Cookies YouTube» и вставь cookies.txt
    (или положи файл как C:\fb-yt\cookies.txt)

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
    [Parameter(ParameterSetName = 'Add')] [int]$Max = 50,     # сколько треков брать из плейлиста/микса (0 = все)
    [Parameter(ParameterSetName = 'Setup')] [switch]$Setup,
    [Parameter(ParameterSetName = 'Serve')] [switch]$Serve,
    [Parameter(ParameterSetName = 'Update')] [switch]$Update,
    [Parameter(ParameterSetName = 'Auth')] [switch]$FoobarLogin,
    [string]$Foobar = 'http://127.0.0.1:8880',
    [int]$Port = 8899,
    [pscredential]$Credential
)

$ErrorActionPreference = 'Stop'
if ($Url -eq '@env')      { $Url = $env:FBYT_URL }       # вызов с веб-страницы
if ($Playlist -eq '@env') { $Playlist = $env:FBYT_PL }
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$ProgressPreference = 'SilentlyContinue'   # без этого Invoke-WebRequest в PS 5.1 качает в разы медленнее
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root     = $PSScriptRoot
$Bin      = Join-Path $Root 'bin'
$YtDlp    = Join-Path $Bin 'yt-dlp.exe'
$Deno     = Join-Path $Bin 'deno.exe'
$Ffmpeg   = Join-Path $Bin 'ffmpeg.exe'
$LogFile  = Join-Path $Root 'fb-yt.log'
$AuthFile = Join-Path $Root 'beefweb-auth.txt'
$Cookies  = Join-Path $Root 'cookies.txt'   # cookies YouTube — против "Sign in to confirm you are not a bot"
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
    , @($out -split "`r?`n" | Where-Object { $_ })
}

function Get-YtArgs {
    $a = '--no-warnings --encoding utf-8'
    if (Test-Path $Deno) { $a += " --js-runtimes `"deno:$Deno`"" }
    if (Test-Path $Cookies) { $a += " --cookies `"$Cookies`"" }
    $a
}

function Get-File([string]$From, [string]$To) {
    Write-Log "Скачиваю $From"
    Invoke-WebRequest -Uri $From -OutFile $To -UseBasicParsing
}

# ---------------------------------------------------------------- beefweb API
# Логин beefweb: -Credential или файл beefweb-auth.txt ("логин:пароль", доступ только админам и SYSTEM).
# Заголовок Basic шлём сразу: beefweb не присылает запрос авторизации, и -Credential не срабатывает.
function Get-FbHeaders {
    $pair = $null
    if ($Credential) { $pair = $Credential.UserName + ':' + $Credential.GetNetworkCredential().Password }
    elseif (Test-Path $AuthFile) { $pair = ([IO.File]::ReadAllText($AuthFile, [Text.Encoding]::UTF8)).Trim() }
    if ($pair) { @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair)) } }
}

function Test-FbAuth {
    try { Invoke-Fb GET '/playlists' | Out-Null; 'ok' }
    catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 401) { 'auth' }
        else { "error: $($_.Exception.Message)" }
    }
}

function Set-FbLogin {
    Write-Host ''
    Write-Host "Beefweb ($Foobar) просит логин и пароль — те же, что в foobar: Preferences > Tools > Beefweb Remote Control." -ForegroundColor Yellow
    $user = Read-Host 'Логин beefweb'
    $pass = Read-Host 'Пароль beefweb' -AsSecureString
    $plain = (New-Object Net.NetworkCredential('', $pass)).Password
    [IO.File]::WriteAllText($AuthFile, "${user}:$plain", (New-Object Text.UTF8Encoding $false))
    # доступ к файлу только администраторам и SYSTEM (SID — чтобы работало на русской Windows)
    icacls $AuthFile /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
    $r = Test-FbAuth
    if ($r -eq 'ok') { Write-Log 'Логин beefweb сохранён и работает.' }
    else { Write-Log "Логин beefweb сохранён, но foobar ответил: $r. Повтори: .\fb-yt.ps1 -FoobarLogin" }
}

function Invoke-Fb([string]$Method, [string]$Path, $Body = $null) {
    $p = @{ Method = $Method; Uri = "$Foobar/api$Path"; UseBasicParsing = $true; TimeoutSec = 60 }
    $h = Get-FbHeaders
    if ($h) { $p.Headers = $h }
    if ($null -ne $Body) {
        $p.ContentType = 'application/json; charset=utf-8'
        $p.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 5 -Compress))
    }
    # Invoke-RestMethod в PS 5.1 читает ответ без charset как Latin-1 и портит кириллицу — декодируем сами
    $r = Invoke-WebRequest @p
    $txt = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
    if ($txt.Trim()) { $txt | ConvertFrom-Json }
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

# ---------------------------------------------------------------- -FoobarLogin
if ($FoobarLogin) { Set-FbLogin; return }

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

    switch -Wildcard (Test-FbAuth) {
        'ok'   { Write-Log 'foobar (beefweb) отвечает.' }
        'auth' { Set-FbLogin }
        default { Write-Log "ВНИМАНИЕ: foobar (beefweb) на $Foobar не отвечает: $_" }
    }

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

    # доступ к веб-странице с других компов, только из локальной сети
    Get-NetFirewallRule -DisplayName $TaskName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName $TaskName -Direction Inbound -Protocol TCP -LocalPort $Port `
        -RemoteAddress LocalSubnet -Action Allow -Profile Any | Out-Null

    $ip = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1).IPAddress
    Write-Log "Готово. Прокси запущен (задача '$TaskName')."
    Write-Log "С любого компа/телефона в сети:  http://${ip}:$Port"
    Write-Log 'На сервере в любом окне:         yt "<ссылка YouTube>" -Play'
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
        param($ctx, $YtDlp, $Ffmpeg, $YtArgs, $Cache, $LogFile, $Self, $Foobar, $Cookies)
        $AuthFile = Join-Path (Split-Path $Cookies) 'beefweb-auth.txt'   # в runspace переменные скрипта не видны

        function Send-Html($res, [string]$html) {
            $b = [Text.Encoding]::UTF8.GetBytes($html)
            $res.ContentType = 'text/html; charset=utf-8'
            $res.ContentLength64 = $b.Length
            $res.OutputStream.Write($b, 0, $b.Length)
            $res.Close()
        }
        function Get-HtmlText([string]$s) { [Net.WebUtility]::HtmlEncode($s) }
        # параметры запроса в UTF-8 (HttpListener по умолчанию декодирует не в UTF-8 — ломает кириллицу)
        function Get-Q($req, [string]$name) {
            # RawUrl — сырая строка: старый .NET на Server 2016 частично раскодирует Url.Query (%26 -> &) и рвёт ссылку
            foreach ($kv in ($req.RawUrl -replace '^[^?]*\??', '').Split('&')) {
                $k, $v = $kv.Split('=', 2)
                if ($k -eq $name) { return [Net.WebUtility]::UrlDecode("$v") }
            }
            ''
        }

        function Get-Page([string]$hostName, [string]$msg, [string]$url, [string]$pl) {
            $fbh = @{}
            if (Test-Path $AuthFile) { $fbh.Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(([IO.File]::ReadAllText($AuthFile, [Text.Encoding]::UTF8)).Trim())) }
            $pls = try {
                $r = Invoke-WebRequest "$Foobar/api/playlists" -Headers $fbh -UseBasicParsing -TimeoutSec 5
                ([Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json).playlists
            } catch { @() }
            $opts = ($pls | ForEach-Object { "<option value=""$(Get-HtmlText $_.title)"">$(Get-HtmlText $_.id)</option>" }) -join ''
            if (-not $pl) { $pl = 'YouTube' }
            $bm = "javascript:location='http://$hostName/?url='+encodeURIComponent(location.href)"
            if (Test-Path $Cookies) {
                $ck = [IO.File]::ReadAllText($Cookies)
                if ($ck -match "\tLOGIN_INFO\t" -and $ck -match "\t(SAPISID|__Secure-3PAPISID)\t") {
                    $cookieState = '<b style="color:#4c4">загружены</b> (' + (Get-Item $Cookies).LastWriteTime.ToString('dd.MM HH:mm') + ')'
                    $cookieOpen = ''
                } else {
                    $cookieState = '<b style="color:#e55">без входа в аккаунт</b> &mdash; YouTube их не примет, загрузи заново'
                    $cookieOpen = ' open'
                }
            } else {
                $cookieState = '<b style="color:#e55">нет</b> &mdash; без них YouTube может требовать вход (&laquo;not a bot&raquo;)'
                $cookieOpen = ' open'
            }
            @"
<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>YouTube → foobar</title><style>
body{font:16px system-ui,Segoe UI,sans-serif;max-width:640px;margin:32px auto;padding:0 16px;background:#16181d;color:#e6e6e6}
h1{font-size:22px} input[type=text]{width:100%;box-sizing:border-box;padding:12px;font-size:16px;border-radius:8px;border:1px solid #444;background:#0f1115;color:#fff}
label{display:block;margin:14px 0 6px;color:#aaa} .row{display:flex;gap:18px;margin:14px 0;flex-wrap:wrap}
.row label{display:flex;gap:6px;margin:0;color:#e6e6e6;align-items:center}
button{padding:12px 22px;font-size:16px;border:0;border-radius:8px;background:#e33;color:#fff;cursor:pointer}
pre{background:#0f1115;padding:12px;border-radius:8px;white-space:pre-wrap;font-size:13px}
a.bm{display:inline-block;padding:6px 12px;border:1px dashed #888;border-radius:6px;color:#fff;text-decoration:none}
small{color:#888}</style></head><body>
<h1>YouTube → foobar2000</h1>
<form action="/add" method="get">
<label>Ссылка YouTube (видео, плейлист, эфир, YouTube Music)</label>
<input type="text" name="url" value="$(Get-HtmlText $url)" placeholder="https://www.youtube.com/..." autofocus required>
<label>Плейлист foobar</label>
<input type="text" name="pl" value="$(Get-HtmlText $pl)" list="pls"><datalist id="pls">$opts</datalist>
<div class="row"><label><input type="checkbox" name="replace" value="1"> очистить плейлист</label>
<label><input type="checkbox" name="play" value="1" checked> сразу играть</label>
<label>треков: <input type="number" name="max" value="50" min="0" max="1000" style="width:70px;padding:6px;border-radius:6px;border:1px solid #444;background:#0f1115;color:#fff"></label></div>
<small>Треков: сколько брать из плейлиста или микса (0 = все). Микс YouTube почти бесконечный, 50 хватает надолго.</small><br><br>
<button type="submit">Добавить</button></form>
$(if ($msg) { "<pre>$(Get-HtmlText $msg)</pre>" })
<details$cookieOpen><summary>Cookies YouTube: $cookieState</summary>
<form action="/cookies" method="post"><small>Вставь содержимое cookies.txt (формат Netscape) из браузера, где ты вошёл в YouTube:</small>
<textarea name="c" rows="6" style="width:100%;box-sizing:border-box;background:#0f1115;color:#ccc;border:1px solid #444;border-radius:8px;font:12px monospace" placeholder="# Netscape HTTP Cookie File"></textarea>
<button type="submit" style="background:#456">Сохранить cookies</button></form></details>
<p><small>Закладка: перетащи на панель закладок → на странице YouTube нажми её, ссылка подставится сама:</small><br>
<a class="bm" href="$bm">▶ в foobar</a></p>
</body></html>
"@
        }

        function Log([string]$m) {
            try { [IO.File]::AppendAllText($LogFile, ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $m) + "`r`n", [Text.Encoding]::UTF8) } catch {}
        }
        function Resolve-Yt([string]$id, [string]$fmt, [int]$ttlMin) {
            $key = "$fmt|$id"
            $c = $Cache[$key]
            if ($c -and $c.Until -gt (Get-Date)) {
                if ($c.Fail) { throw "пропуск $id (недавно не удалось: $($c.Fail))" }
                return $c.Url
            }
            # К YouTube — строго по одному запросу и не чаще раза в 3 с: когда foobar
            # проверяет сразу десятки треков, лавина запросов ведёт к «confirm you're not a bot».
            $lock = $Cache['__lock']
            [Threading.Monitor]::Enter($lock)
            try {
                $c = $Cache[$key]   # пока ждали очередь, этот трек мог уже получить другой запрос
                if ($c -and $c.Until -gt (Get-Date)) {
                    if ($c.Fail) { throw "пропуск $id (недавно не удалось: $($c.Fail))" }
                    return $c.Url
                }
                $wait = 3000 - ((Get-Date) - $Cache['__last']).TotalMilliseconds
                if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
                $ya = $YtArgs
                if ((Test-Path $Cookies) -and $ya -notmatch '--cookies') { $ya += " --cookies `"$Cookies`"" }
                $psi = New-Object Diagnostics.ProcessStartInfo $YtDlp, "$ya --no-playlist -g -f `"$fmt`" `"https://www.youtube.com/watch?v=$id`""
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
                $p = [Diagnostics.Process]::Start($psi)
                $errTask = $p.StandardError.ReadToEndAsync()
                $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
                $Cache['__last'] = Get-Date
                $u = ($out -split "`r?`n" | Where-Object { $_ -like 'http*' } | Select-Object -First 1)
                if (-not $u) {
                    $why = ($errTask.Result -split "`r?`n" | Where-Object { $_ -like 'ERROR*' } | Select-Object -Last 1)
                    if (-not $why) { $why = 'нет ссылки' }
                    $why = $why.Substring(0, [Math]::Min(160, $why.Length))
                    $Cache[$key] = @{ Fail = $why; Until = (Get-Date).AddMinutes(10) }   # 10 мин не долбим этот трек
                    throw "yt-dlp для ${id}: $why"
                }
                $Cache[$key] = @{ Url = $u; Until = (Get-Date).AddMinutes($ttlMin) }
                $u
            } finally { [Threading.Monitor]::Exit($lock) }
        }

        $req = $ctx.Request; $res = $ctx.Response
        $seg = $req.Url.AbsolutePath.Trim('/').Split('/')
        $id = if ($seg.Count -ge 2) { $seg[1] } else { '' }
        try {
            $hostName = $req.Headers['Host']
            if ($seg[0] -eq '') {
                # главная страница: форма добавления
                Send-Html $res (Get-Page $hostName '' (Get-Q $req 'url') '')
                return
            }
            if ($seg[0] -eq 'cookies' -and $req.HttpMethod -eq 'POST') {
                $body = (New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)).ReadToEnd()
                $c = ''
                foreach ($kv in $body.Split('&')) { $k, $v = $kv.Split('=', 2); if ($k -eq 'c') { $c = [Net.WebUtility]::UrlDecode("$v") } }
                $ok = @($c -split "`r?`n" | Where-Object { $_ -match '^(#HttpOnly_)?\.?(www\.)?(youtube|google)\.com\t' }).Count
                $names = @($c -split "`r?`n" | Where-Object { $_ -match "\t" } | ForEach-Object { ($_ -split "`t")[5] })
                # новый Chrome вместо SAPISID отдаёт __Secure-3PAPISID — yt-dlp понимает оба
                $missing = @()
                if ($names -notcontains 'LOGIN_INFO') { $missing += 'LOGIN_INFO' }
                if ($names -notcontains 'SAPISID' -and $names -notcontains '__Secure-3PAPISID') { $missing += 'SAPISID / __Secure-3PAPISID' }
                if ($ok -lt 3) {
                    $m = 'Не похоже на cookies.txt с YouTube (нужен формат Netscape, строки с .youtube.com).'
                } elseif ($missing.Count) {
                    $m = "В этих cookies нет входа в аккаунт (не хватает: $($missing -join ', ')). YouTube их не примет.`n" +
                         "Выгрузи заново: приватное окно → войти в YouTube → открыть youtube.com/robots.txt → Export → закрыть окно, НЕ выходя из аккаунта."
                } else {
                    [IO.File]::WriteAllText($Cookies, ($c -replace "`r?`n", "`n"), (New-Object Text.UTF8Encoding $false))
                    foreach ($k in @($Cache.Keys)) { if ($k -notlike '__*') { $Cache.Remove($k) } }   # новые cookies — пробуем треки заново
                    Log "web  $($req.RemoteEndPoint.Address)  cookies обновлены ($ok строк)"
                    $m = "Cookies сохранены ($ok строк YouTube/Google). Можно добавлять ссылки."
                }
                Send-Html $res (Get-Page $hostName $m '' '')
                return
            }
            if ($seg[0] -eq 'add') {
                $url  = "$((Get-Q $req 'url'))".Trim()
                $pl   = "$((Get-Q $req 'pl'))".Trim()
                if (-not $pl) { $pl = 'YouTube' }
                # ссылку часто копируют без https:// (youtube.com/watch?..., www.youtu.be/...) — дописываем
                if ($url -notmatch '^[a-z]+://') { $url = 'https://' + $url }
                # строгая проверка: в командную строку попадает только чистая ссылка YouTube и простое имя плейлиста
                if ($url -notmatch '^https?://((www|m|music)\.)?(youtube\.com|youtu\.be)/[^\s"\\]*$') {
                    Send-Html $res (Get-Page $hostName 'Это не похоже на ссылку YouTube.' $url $pl); return
                }
                if ($pl -notmatch '^[\w \-\.]{1,60}$') {
                    Send-Html $res (Get-Page $hostName 'Имя плейлиста: только буквы, цифры, пробел, - _ .' $url $pl); return
                }
                # ссылку и плейлист передаём через переменные окружения — без кавычек в командной строке
                $a = "-NoProfile -ExecutionPolicy Bypass -File `"$Self`" @env -Playlist @env -Port $($req.LocalEndPoint.Port) -Foobar `"$Foobar`""
                if ((Get-Q $req 'replace') -eq '1') { $a += ' -Replace' }
                if ((Get-Q $req 'play') -eq '1')    { $a += ' -Play' }
                $mx = 0; if ([int]::TryParse((Get-Q $req 'max'), [ref]$mx) -and $mx -ge 0 -and $mx -le 1000) { $a += " -Max $mx" }
                Log "web  $($req.RemoteEndPoint.Address)  $url -> $pl"
                $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', $a
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $psi.EnvironmentVariables['FBYT_URL'] = $url; $psi.EnvironmentVariables['FBYT_PL'] = $pl
                $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
                $p = [Diagnostics.Process]::Start($psi)
                $errTask = $p.StandardError.ReadToEndAsync()
                $out = $p.StandardOutput.ReadToEnd()
                [void]$p.WaitForExit(600000)
                $msg = ($out + "`n" + $errTask.Result).Trim()
                if (-not $msg) { $msg = 'Готово.' }
                Send-Html $res (Get-Page $hostName $msg '' $pl)
                return
            }

            if ($id -notmatch '^[\w-]{11}$') { $res.StatusCode = 404; $res.Close(); return }

            if ($seg[0] -eq 'yt') {
                # Обычное видео: сами качаем m4a с YouTube кусками по 4 МБ и отдаём foobar.
                # Редирект не годится: большой файл одним запросом YouTube тормозит/рвёт, и foobar зависает.
                # Поддерживаем Range — в foobar работают перемотка и длительность.
                $fmt = 'bestaudio[ext=m4a]/140/18'
                $ua  = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36'
                function Open-Range([string]$u, [long]$a, [long]$b) {
                    $w = [Net.HttpWebRequest]::Create($u)
                    $w.UserAgent = $ua; $w.Timeout = 30000; $w.ReadWriteTimeout = 30000
                    $w.AddRange($a, $b)
                    $w.GetResponse()
                }
                function Renew { $Cache.Remove("$fmt|$id"); Resolve-Yt $id $fmt 240 }   # ссылка протухла — берём новую

                $src = Resolve-Yt $id $fmt 240
                $total = 0L
                if ($src -match '[?&]clen=(\d+)') { $total = [long]$matches[1] }
                if (-not $total) {
                    try { $r0 = Open-Range $src 0 0 } catch { $src = Renew; $r0 = Open-Range $src 0 0 }
                    if ("$($r0.Headers['Content-Range'])" -match '/(\d+)$') { $total = [long]$matches[1] }
                    $r0.Close()
                }
                if (-not $total) { throw "не удалось узнать размер файла $id" }

                $from = 0L; $to = $total - 1; $partial = $false
                if ("$($req.Headers['Range'])" -match '^bytes=(\d*)-(\d*)') {
                    if ($matches[1]) { $from = [long]$matches[1]; if ($matches[2]) { $to = [Math]::Min([long]$matches[2], $total - 1) } }
                    elseif ($matches[2]) { $from = [Math]::Max(0L, $total - [long]$matches[2]) }
                    $partial = $true
                }
                if ($from -ge $total) { $res.StatusCode = 416; $res.AddHeader('Content-Range', "bytes */$total"); $res.Close(); return }

                $res.ContentType = 'audio/mp4'
                $res.AddHeader('Accept-Ranges', 'bytes')
                if ($partial) { $res.StatusCode = 206; $res.AddHeader('Content-Range', "bytes $from-$to/$total") }
                $res.ContentLength64 = $to - $from + 1
                if ($req.HttpMethod -eq 'HEAD') { $res.Close(); return }
                Log ("yt   $id  {0}-{1} из {2:N1} МБ" -f $from, $to, ($total / 1MB))

                $out = $res.OutputStream; $buf = New-Object byte[] 65536
                $pos = $from; $renewed = $false
                try {
                    while ($pos -le $to) {
                        $end = [Math]::Min($pos + 4MB - 1, $to)
                        try { $up = Open-Range $src $pos $end }
                        catch { if ($renewed) { throw }; $renewed = $true; $src = Renew; continue }
                        $before = $pos
                        $s = $up.GetResponseStream()
                        try { while (($n = $s.Read($buf, 0, $buf.Length)) -gt 0) { $out.Write($buf, 0, $n); $pos += $n } }
                        finally { $s.Close(); $up.Close() }
                        if ($pos -eq $before) { throw "YouTube вернул пустой ответ на $pos" }
                    }
                    $res.Close()
                } catch {
                    # foobar закрыл соединение (перемотка, следующий трек) — это нормально, не ошибка
                    $ex = $_.Exception; while ($ex.InnerException) { $ex = $ex.InnerException }
                    if ($ex -is [Net.HttpListenerException] -or $ex -is [ObjectDisposedException]) { try { $res.Abort() } catch {}; return }
                    throw
                }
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
    $listener.Prefixes.Add("http://+:$Port/")   # все интерфейсы (нужны права админа/SYSTEM)
    $listener.Start()
    $pool = [runspacefactory]::CreateRunspacePool(1, 24); $pool.Open()
    $cache = [hashtable]::Synchronized(@{})
    $cache['__lock'] = New-Object Object
    $cache['__last'] = [datetime]::MinValue
    $jobs = New-Object Collections.ArrayList
    $ytArgs = Get-YtArgs
    Write-Log "Прокси слушает http://*:$Port/"

    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $ps = [powershell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript($handler).AddArgument($ctx).AddArgument($YtDlp).AddArgument($Ffmpeg).AddArgument($ytArgs).AddArgument($cache).AddArgument($LogFile).AddArgument($PSCommandPath).AddArgument($Foobar).AddArgument($Cookies)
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
$limit = if ($Max -gt 0) { " --playlist-end $Max" } else { '' }
$lines = Invoke-Exe $YtDlp ((Get-YtArgs) + "$limit --flat-playlist --print `"%(id)s`t%(live_status)s`t%(title)s`" `"$Url`"")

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

$fbState = Test-FbAuth
if ($fbState -eq 'auth') {
    throw "foobar (beefweb) требует логин и пароль. На сервере в PowerShell от администратора выполни:  powershell -ep Bypass -f $PSCommandPath -FoobarLogin"
}
if ($fbState -ne 'ok') { throw "foobar (beefweb) на $Foobar не отвечает: $fbState" }
$pl = Get-FbPlaylist $Playlist
if ($Replace) { Invoke-Fb POST "/playlists/$($pl.id)/clear" | Out-Null; $start = 0 }
else { $start = [int]$pl.itemCount }

# foobar при добавлении открывает каждый трек (через прокси это ~3-5 с на трек).
# Поэтому первый трек добавляем с ожиданием и сразу включаем, остальные — в фоне (async).
Invoke-Fb POST "/playlists/$($pl.id)/items/add" @{ items = @($items[0]); async = $false } | Out-Null
if ($Play) {
    Invoke-Fb POST "/player/play/$($pl.id)/$start" | Out-Null
    Write-Log 'Играет первый трек.'
}
if ($items.Count -gt 1) {
    $rest = $items[1..($items.Count - 1)]
    for ($i = 0; $i -lt $rest.Count; $i += 100) {
        $chunk = $rest[$i..([Math]::Min($i + 99, $rest.Count - 1))]
        Invoke-Fb POST "/playlists/$($pl.id)/items/add" @{ items = @($chunk); async = $true } | Out-Null
    }
    Write-Log "Остальные $($rest.Count) foobar добавит в фоне (несколько секунд на трек) — окно «Processing Files» можно не ждать."
}
Write-Log "Плейлист: '$($pl.title)' ($($pl.id))"
