# Job alert bot: finds new Quantity Surveyor / Technical Office / BIM jobs in Egypt, UAE, KSA and Jordan
# and sends each new one to Telegram once.
#   Sources: LinkedIn Jobs (public job search), Bayt, and Google search (Wuzzuf, Indeed, LinkedIn "hiring" posts).
#   Settings: config.json.  Already-sent jobs: seen.json.
#   Secrets (environment variables): TELEGRAM_TOKEN, TELEGRAM_CHAT_ID, and optionally GOOGLE_API_KEY + GOOGLE_CX.
#   Runs on GitHub Actions every 30 minutes (.github/workflows/jobbot.yml); also runs on Windows PowerShell 5.1.
#   -DryRun : only print what was found (no Telegram, seen.json not changed)
param([switch]$DryRun)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]3072
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg = Get-Content (Join-Path $here 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
$found = New-Object System.Collections.ArrayList
$log = New-Object System.Collections.ArrayList

function Get-Page([string]$url) {
    for ($try = 1; $try -le 3; $try++) {
        try {
            $r = Invoke-WebRequest -UseBasicParsing -Uri $url -UserAgent $UA -Headers @{ 'Accept-Language' = 'en-US,en;q=0.9' } -TimeoutSec 30
            return [string]$r.Content
        } catch {
            $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
            if ($code -eq 429 -or $code -ge 500) { Start-Sleep -Seconds (5 * $try); continue }
            [void]$log.Add("  ! $code $url"); return $null
        }
    }
    [void]$log.Add("  ! busy $url"); return $null
}

function Clean([string]$s) {
    if ($null -eq $s) { return '' }
    $s = $s -replace '<[^>]+>', ' '
    $s = [System.Net.WebUtility]::HtmlDecode($s)
    return ($s -replace '\s+', ' ').Trim()
}

function Get-Category([string]$text) {
    foreach ($c in $cfg.categories) {
        if ($text -match "(?i)$($c.pattern)") {
            if ($c.exclude -and $text -match "(?i)$($c.exclude)") { continue }   # e.g. mechanical / electrical technical office
            return $c
        }
    }
    return $null
}

function Add-Job($id, $title, $company, $location, $link, $source, $extra, $region = '') {
    $cat = Get-Category ("$title $extra")
    if ($null -eq $cat) { return }          # not one of the three job types
    if ($found | Where-Object { $_.Id -eq $id }) { return }
    [void]$found.Add([pscustomobject]@{ Id = $id; Title = $title; Company = $company; Location = $location; Link = $link; Source = $source; Category = $cat; Region = $region })
}

# ---------------------------------------------------------------- LinkedIn Jobs (public search, last 24 hours)
foreach ($kw in $cfg.linkedin_keywords) {
    foreach ($c in $cfg.countries) {
        $url = 'https://www.linkedin.com/jobs-guest/jobs/api/seeMoreJobPostings/search?keywords=' + [uri]::EscapeDataString($kw) + '&location=' + [uri]::EscapeDataString($c.linkedin) + '&f_TPR=r86400&sortBy=DD&start=0'
        $html = Get-Page $url
        Start-Sleep -Milliseconds 1500
        if (-not $html) { continue }
        foreach ($card in ($html -split '<li>')) {
            $m = [regex]::Match($card, 'jobPosting:(\d+)'); if (-not $m.Success) { continue }
            $title = Clean ([regex]::Match($card, '(?s)base-search-card__title">(.*?)</h3>').Groups[1].Value)
            $company = Clean ([regex]::Match($card, '(?s)base-search-card__subtitle">(.*?)</h4>').Groups[1].Value)
            $loc = Clean ([regex]::Match($card, '(?s)job-search-card__location">(.*?)</span>').Groups[1].Value)
            Add-Job ('li-' + $m.Groups[1].Value) $title $company $loc ('https://www.linkedin.com/jobs/view/' + $m.Groups[1].Value) 'LinkedIn' '' $c.name
        }
    }
}
[void]$log.Add("LinkedIn: $($found.Count)")

# ---------------------------------------------------------------- Bayt
$before = $found.Count
foreach ($slug in $cfg.bayt_searches) {
    foreach ($c in $cfg.countries) {
        if (-not $c.bayt) { continue }         # Bayt covers the Middle East only
        $html = Get-Page ("https://www.bayt.com/en/$($c.bayt)/jobs/$slug-jobs/")
        Start-Sleep -Milliseconds 1200
        if (-not $html) { continue }
        foreach ($card in ($html -split '<li data-js-job')) {
            $m = [regex]::Match($card, 'data-job-id="(\d+)"'); if (-not $m.Success) { continue }
            $a = [regex]::Match($card, '(?s)<h2[^>]*>\s*<a[^>]*href="([^"]+)"[^>]*>(.*?)</a>')
            $company = Clean ([regex]::Match($card, '(?s)job-company-location-wrapper">\s*<div>(.*?)</div>').Groups[1].Value)
            $loc = Clean ([regex]::Match($card, '(?s)jb-label-location[^>]*>(.*?)</dt>').Groups[1].Value)
            $loc = $loc -replace '\s+,', ','
            Add-Job ('bayt-' + $m.Groups[1].Value) (Clean $a.Groups[2].Value) $company $loc ('https://www.bayt.com' + $a.Groups[1].Value) 'Bayt' '' $c.name
        }
    }
}
[void]$log.Add("Bayt: $($found.Count - $before)")

# ---------------------------------------------------------------- Google search: Wuzzuf, Indeed, LinkedIn hiring posts
# (Google's free plan allows 100 searches a day, so this part runs every 3 hours)
$gKey = $env:GOOGLE_API_KEY; $gCx = $env:GOOGLE_CX
$hourOk = ((Get-Date).ToUniversalTime().Hour % 3 -eq 0 -and (Get-Date).ToUniversalTime().Minute -lt 30) -or $DryRun
if ($gKey -and $gCx -and $hourOk) {
    $before = $found.Count
    $allWords = ($cfg.countries | ForEach-Object { $_.words }) -join ' OR '
    foreach ($q in $cfg.google_queries) {
        $query = $q.Replace('{words}', $allWords)
        $url = "https://www.googleapis.com/customsearch/v1?key=$gKey&cx=$gCx&dateRestrict=d1&num=10&q=" + [uri]::EscapeDataString($query)
        try { $res = Invoke-RestMethod -Uri $url -TimeoutSec 30 } catch { [void]$log.Add("  ! google: $($_.Exception.Message)"); continue }
        foreach ($it in @($res.items)) {
            if (-not $it.link) { continue }
            $src = if ($it.link -match 'wuzzuf') { 'Wuzzuf' } elseif ($it.link -match 'indeed') { 'Indeed' } elseif ($it.link -match 'linkedin\.com/posts') { 'LinkedIn post' } else { 'Web' }
            $title = Clean $it.title
            $snippet = Clean $it.snippet
            # a post title is the author's name, so the post text decides the job type
            Add-Job ('g-' + ($it.link -replace '[?#].*$', '')) $title '' $snippet $it.link $src $snippet
        }
        Start-Sleep -Milliseconds 400
    }
    [void]$log.Add("Google: $($found.Count - $before)")
}

# ---------------------------------------------------------------- what's new
$seenPath = Join-Path $here 'seen.json'
$seen = @{}
if (Test-Path $seenPath) {
    $raw = Get-Content $seenPath -Raw -Encoding UTF8
    if ($raw -and $raw.Trim().Length -gt 2) { ($raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $seen[$_.Name] = $_.Value } }
}
$firstRun = $seen.Count -eq 0
$today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
# a region added to config.json starts quietly: the jobs already online there are remembered, not sent
$quiet = @{}
if (-not $firstRun) {
    foreach ($c in $cfg.countries) {
        if (-not $seen.ContainsKey('region:' + $c.name)) {
            $quiet[$c.name] = $true
            foreach ($j in ($found | Where-Object { $_.Region -eq $c.name })) { $seen[$j.Id] = $today }
            Write-Host "new region $($c.name): started quietly"
        }
    }
}
foreach ($c in $cfg.countries) { $seen['region:' + $c.name] = $today }
$new = @($found | Where-Object { -not $seen.ContainsKey($_.Id) })
$log | ForEach-Object { Write-Host $_ }
Write-Host "found $($found.Count), new $($new.Count)"

if ($DryRun) {
    $new | Select-Object -First 40 | ForEach-Object { Write-Host ("[{0}] {1} | {2} | {3} | {4}" -f $_.Source, $_.Title, $_.Company, $_.Location, $_.Link) }
    return
}

$token = $env:TELEGRAM_TOKEN; $chat = $env:TELEGRAM_CHAT_ID
if (-not $token -or -not $chat) { throw 'TELEGRAM_TOKEN / TELEGRAM_CHAT_ID are not set.' }

function Send-Telegram([string]$html, [string]$buttonText = '', [string]$buttonUrl = '') {
    $body = @{ chat_id = $chat; text = $html; parse_mode = 'HTML'; disable_web_page_preview = 'true' }
    # a big button under the message that opens the job page directly
    if ($buttonUrl) { $body.reply_markup = (@{ inline_keyboard = @(, @(@{ text = $buttonText; url = $buttonUrl })) } | ConvertTo-Json -Depth 5 -Compress) }
    for ($try = 1; $try -le 3; $try++) {
        try { Invoke-RestMethod -Method Post -Uri "https://api.telegram.org/bot$token/sendMessage" -Body $body -TimeoutSec 30 | Out-Null; return $true }
        catch { Start-Sleep -Seconds (3 * $try) }
    }
    return $false
}
function E([string]$s) { return [System.Net.WebUtility]::HtmlEncode($s) }

$now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
if ($firstRun) {
    # first run: remember everything that is already online and say hello, so the chat is not flooded
    foreach ($j in $found) { $seen[$j.Id] = $now }
    [void](Send-Telegram ("✅ <b>Job alerts are on</b>`nWatching LinkedIn, Bayt" + $(if ($gKey) { ', Wuzzuf, Indeed and LinkedIn hiring posts' } else { '' }) + " for QS, Technical Office and BIM jobs in " + (($cfg.countries | ForEach-Object { $_.name }) -join ', ') + ".`nAlready online now: $($found.Count) jobs. From now on you get each new one here."))
} else {
    $sent = 0
    foreach ($j in $new) {
        if ($sent -ge $cfg.max_messages_per_run) { break }    # the rest come on the next run
        # the job title itself is the link, and the button opens the same page
        $msg = "$($j.Category.icon) <b><a href=""$(E $j.Link)"">$(E $j.Title)</a></b>"
        if ($j.Company) { $msg += "`n🏢 $(E $j.Company)" }
        if ($j.Location) { $msg += "`n📍 $(E $j.Location)" }
        $msg += "`n🔎 $(E $j.Source)  •  $(E $j.Category.name)"
        $site = $j.Source -replace ' post$', ''
        if (Send-Telegram $msg "👉 Open on $site" $j.Link) { $seen[$j.Id] = $now; $sent++ }
        Start-Sleep -Milliseconds 1100
    }
    Write-Host "sent $sent"
}

# keep 90 days of history
$cut = (Get-Date).ToUniversalTime().AddDays(-90).ToString('yyyy-MM-dd')
$keep = [ordered]@{}
foreach ($k in ($seen.Keys | Sort-Object)) { if ([string]$seen[$k] -ge $cut) { $keep[$k] = $seen[$k] } }
[System.IO.File]::WriteAllText($seenPath, (ConvertTo-Json $keep -Compress), (New-Object System.Text.UTF8Encoding($false)))
