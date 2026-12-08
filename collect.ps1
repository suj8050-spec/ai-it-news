# AI/IT 기사 수집기: feeds.json 의 RSS/Atom 피드를 읽어 data/articles.js 로 저장한다.
# 실행: powershell -ExecutionPolicy Bypass -File collect.ps1
$ErrorActionPreference = 'Continue'
$root     = $PSScriptRoot
$feedFile = Join-Path $root 'feeds.json'
$outFile  = Join-Path $root 'data/articles.js'
$keepDays = 30     # 이 기간이 지난 기사는 삭제
$maxItems = 1500   # 보관 최대 개수
$perFeed  = 40     # 피드당 최신 N건만 사용

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$utf8 = New-Object System.Text.UTF8Encoding($false)
New-Item -ItemType Directory -Force -Path (Split-Path $outFile) | Out-Null

function Clean-Text([string]$s, [int]$max) {
    if (-not $s) { return '' }
    $s = [regex]::Replace($s, '<[^>]+>', ' ')
    $s = [System.Net.WebUtility]::HtmlDecode($s)
    $s = [regex]::Replace($s, '\s+', ' ').Trim()
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max).TrimEnd() + '…' }
    return $s
}
function Node-Text($n) {
    if ($null -eq $n) { return '' }
    if ($n -is [string]) { return $n }
    if ($n.InnerText) { return [string]$n.InnerText }
    if ($n.'#text') { return [string]$n.'#text' }
    return [string]$n
}
function Parse-Date([string]$s) {
    if (-not $s) { return $null }
    $d = [DateTimeOffset]::MinValue
    $ci = [Globalization.CultureInfo]::InvariantCulture
    if ([DateTimeOffset]::TryParse($s.Trim(), $ci, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) {
        return $d.UtcDateTime
    }
    return $null
}

$feeds = Get-Content $feedFile -Raw -Encoding UTF8 | ConvertFrom-Json
$now = (Get-Date).ToUniversalTime()
$collected = @()
$report = @()

foreach ($f in $feeds) {
    try {
        $resp = Invoke-WebRequest -Uri $f.url -UseBasicParsing -TimeoutSec 25 `
            -UserAgent 'Mozilla/5.0 (compatible; ArticleCollector/1.0)' -Headers @{ 'Accept' = 'application/rss+xml, application/atom+xml, application/xml, text/xml, */*' }
        # 인코딩 오판을 피하려고 원본 바이트를 그대로 XML 로더에 넘긴다 (XML 선언의 인코딩을 따름)
        $xml = New-Object System.Xml.XmlDocument
        $xml.XmlResolver = $null
        $ms = New-Object System.IO.MemoryStream(, $resp.RawContentStream.ToArray())
        $xml.Load($ms)

        $items = @()
        if ($xml.rss) { $items = @($xml.rss.channel.item) }
        elseif ($xml.feed) { $items = @($xml.feed.entry) }
        elseif ($xml.RDF) { $items = @($xml.RDF.item) }
        $items = $items | Select-Object -First $perFeed

        $n = 0
        foreach ($it in $items) {
            $title = Clean-Text (Node-Text $it.title) 300
            $link = ''
            if ($it.link -is [string]) { $link = $it.link }
            elseif ($it.link) {
                $l = @($it.link)
                $alt = $l | Where-Object { $_.rel -eq 'alternate' -or -not $_.rel } | Select-Object -First 1
                if (-not $alt) { $alt = $l[0] }
                if ($alt.href) { $link = $alt.href } else { $link = Node-Text $alt }
            }
            $link = ([string]$link).Trim()
            if (-not $title -or -not $link) { continue }

            $dateStr = ''
            foreach ($k in 'pubDate', 'published', 'updated', 'date') {
                if ($it.$k) { $dateStr = Node-Text $it.$k; if ($dateStr) { break } }
            }
            $dt = Parse-Date $dateStr
            if (-not $dt) { $dt = $now }
            if ($dt -gt $now.AddHours(1)) { $dt = $now }

            $sumRaw = ''
            foreach ($k in 'description', 'summary', 'encoded', 'content') {
                if ($it.$k) { $sumRaw = Node-Text $it.$k; if ($sumRaw) { break } }
            }
            $collected += [pscustomobject]@{
                title   = $title
                link    = $link
                source  = $f.name
                lang    = $f.lang
                date    = $dt.ToString('yyyy-MM-ddTHH:mm:ssZ')
                summary = Clean-Text $sumRaw 600
            }
            $n++
        }
        $report += "OK    {0,-16} {1} 건" -f $f.name, $n
    }
    catch {
        $report += "FAIL  {0,-16} {1}" -f $f.name, $_.Exception.Message.Split("`n")[0]
    }
}

# 기존 데이터와 병합 (링크 기준 중복 제거)
$existing = @()
if (Test-Path $outFile) {
    try {
        $raw = [IO.File]::ReadAllText($outFile, $utf8)
        $json = $raw -replace '^\s*window\.ARTICLES\s*=\s*', '' -replace ';\s*$', ''
        $existing = @(($json | ConvertFrom-Json).articles)
    } catch { $existing = @() }
}
$seen = @{}
$merged = @()
# 기존 기사를 먼저 넣어, 날짜 없는 피드도 '처음 수집한 시각'이 유지되게 한다
$freshSum = @{}
foreach ($c in $collected) { $freshSum[$c.link.TrimEnd('/')] = $c.summary }
foreach ($a in @($existing) + @($collected)) {
    if (-not $a -or -not $a.link) { continue }
    $key = $a.link.TrimEnd('/')
    if ($seen.ContainsKey($key)) { continue }
    $seen[$key] = $true
    # 예전에 짧게(220자) 저장된 요약은 이번에 더 길게 받은 요약으로 교체 (번역본은 다시 만들도록 삭제)
    $fs = $freshSum[$key]
    if ($fs -and $fs.Length -gt ([string]$a.summary).Length + 30) {
        $a.summary = $fs
        if ($a.PSObject.Properties['summary_ko']) { $a.PSObject.Properties.Remove('summary_ko') }
    }
    $merged += $a
}
$cutoff = $now.AddDays(-$keepDays)
$merged = $merged | Where-Object { [datetime]::Parse($_.date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) -gt $cutoff } |
    Sort-Object { $_.date } -Descending | Select-Object -First $maxItems

# 피드에 기사별 날짜가 없는 소스(dateFromPage)는 상세 페이지의 발행일(JSON-LD datePublished)을 읽어 보정
$pageSources = @($feeds | Where-Object { $_.dateFromPage } | ForEach-Object { $_.name })
$maxPageDates = 60
$pd = 0; $pdFail = 0
foreach ($a in $merged) {
    if ($pageSources -notcontains $a.source -or $a.pagedate) { continue }
    if ($pd -ge $maxPageDates -or $pdFail -ge 5) { break }
    try {
        # 슬래시 없는 주소는 308 리다이렉트되는데 PowerShell 5.1 은 따라가지 못하므로 슬래시를 붙여 요청
        $pageUrl = $a.link.TrimEnd('/') + '/'
        $pr = Invoke-WebRequest -Uri $pageUrl -UseBasicParsing -TimeoutSec 25 -UserAgent 'Mozilla/5.0 (compatible; ArticleCollector/1.0)'
        $html = $utf8.GetString($pr.RawContentStream.ToArray())
        $m = [regex]::Match($html, '"datePublished"\s*:\s*"([^"]+)"')
        $d = $null
        if ($m.Success) { $d = Parse-Date $m.Groups[1].Value }
        if ($d) {
            $a.date = $d.ToString('yyyy-MM-ddTHH:mm:ssZ')
            $a | Add-Member -NotePropertyName pagedate -NotePropertyValue $true -Force
            $pd++
        } else { $pdFail++ }
        Start-Sleep -Milliseconds 300
    } catch { $pdFail++ }
}
if ($pd -gt 0) { $merged = @($merged | Sort-Object { $_.date } -Descending) }
"발행일 보정: {0} 건 완료, {1} 건 실패" -f $pd, $pdFail

# 영문 기사 한국어 번역 (이미 번역된 기사는 건너뜀, 실행당 최대 $maxTranslate 건)
$maxTranslate = 200
function Translate-Ko([string]$text) {
    if (-not $text) { return '' }
    $q = [uri]::EscapeDataString($text)
    $r = Invoke-WebRequest "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=ko&dt=t&q=$q" -UseBasicParsing -TimeoutSec 20
    $t = $utf8.GetString($r.RawContentStream.ToArray())
    $j = $t | ConvertFrom-Json
    return (($j[0] | ForEach-Object { $_[0] }) -join '')
}
$done = 0; $failed = 0
foreach ($a in $merged) {
    if ($a.lang -ne 'en') { continue }
    $needTitle = -not $a.title_ko
    $needSum = [bool]$a.summary -and -not $a.summary_ko
    if (-not $needTitle -and -not $needSum) { continue }
    if ($done -ge $maxTranslate -or $failed -ge 5) { break }
    try {
        if ($needTitle) { $a | Add-Member -NotePropertyName title_ko -NotePropertyValue (Translate-Ko $a.title) -Force }
        if ($needSum) { $a | Add-Member -NotePropertyName summary_ko -NotePropertyValue (Translate-Ko $a.summary) -Force }
        $done++
        Start-Sleep -Milliseconds 200
    } catch { $failed++ }
}
"번역: {0} 건 완료, {1} 건 실패" -f $done, $failed

$payload = [ordered]@{ updated = $now.ToString('yyyy-MM-ddTHH:mm:ssZ'); articles = @($merged) }
$js = 'window.ARTICLES = ' + ($payload | ConvertTo-Json -Depth 5 -Compress) + ';'
[IO.File]::WriteAllText($outFile, $js, $utf8)

$report
"합계: {0} 건 저장 -> {1}" -f @($merged).Count, $outFile
