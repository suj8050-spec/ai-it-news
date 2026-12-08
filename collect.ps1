# AI/IT 기사 수집기: feeds.json 의 RSS/Atom 피드를 읽어 data/articles.js 로 저장한다.
# 실행: powershell -ExecutionPolicy Bypass -File collect.ps1
# 처음 한꺼번에 채울 때: collect.ps1 -MaxExtract 400 -MaxTranslate 400
param(
    [int]$MaxExtract   = 60,    # 실행당 본문 핵심 문장을 뽑을 최대 기사 수
    [int]$MaxTranslate = 200    # 실행당 번역할 최대 기사 수
)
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
$okNames = @{}; $failMsg = @{}   # 수집 상태 기록용 (매체 이름 기준: 같은 이름의 피드 중 하나라도 성공하면 정상)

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
        $lim = $perFeed; if ($f.limit) { $lim = [int]$f.limit }   # feeds.json 의 "limit": 피드별 최신 N건
        $items = $items | Select-Object -First $lim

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
        $okNames[$f.name] = $true
    }
    catch {
        $report += "FAIL  {0,-16} {1}" -f $f.name, $_.Exception.Message.Split("`n")[0]
        $failMsg[$f.name] = $_.Exception.Message.Split("`n")[0]
    }
}

# 기존 데이터와 병합 (링크 기준 중복 제거)
$existing = @(); $prevHealth = @{}
if (Test-Path $outFile) {
    try {
        $raw = [IO.File]::ReadAllText($outFile, $utf8)
        $json = $raw -replace '^\s*window\.ARTICLES\s*=\s*', '' -replace ';\s*$', ''
        $prevObj = $json | ConvertFrom-Json
        $existing = @($prevObj.articles)
        foreach ($h in @($prevObj.health)) { if ($h.name) { $prevHealth[$h.name] = $h } }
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
$shortKeep = @{}; foreach ($f in $feeds) { if ($f.keepDays) { $shortKeep[$f.name] = $now.AddDays(-[int]$f.keepDays) } }   # 논문처럼 빨리 쌓이는 피드는 더 짧게 보관
$merged = $merged | Where-Object { $c = $cutoff; if ($shortKeep.ContainsKey($_.source)) { $c = $shortKeep[$_.source] }; [datetime]::Parse($_.date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) -gt $c } |
    Sort-Object { $_.date } -Descending | Select-Object -First $maxItems

# 범용 소스(filter: true)는 AI/IT 키워드(data/keywords.js)가 하나도 없는 글을 저장하지 않는다 (이미 저장된 글도 함께 제거)
$kwText = [IO.File]::ReadAllText((Join-Path $root 'data/keywords.js'), $utf8)
$kwJson = $kwText -replace '(?m)^\s*//.*$', '' -replace '^\s*window\.KEYWORDS\s*=\s*', '' -replace ';\s*$', ''
$kwRegex = @(); $aiRegex = $null; $itRegex = $null
foreach ($p in ($kwJson | ConvertFrom-Json).PSObject.Properties) {
    $rx = [regex]::new([string]$p.Value, 'IgnoreCase, ECMAScript')   # ECMAScript: \b 를 JS 와 같게(영문 단어 기준) 동작시킴
    $kwRegex += $rx
    if ($p.Name -eq 'AI') { $aiRegex = $rx }
    if ($p.Name -eq 'IT') { $itRegex = $rx }
}
# filter: true  -> AI/IT 키워드 중 하나라도 있어야 저장 / filter: "ai" -> 'AI' 키워드가 있어야 저장
function Test-Relevant([string]$text, [string]$mode) {
    if ($mode -eq 'ai' -and $aiRegex) { return $aiRegex.IsMatch($text) }
    if ($itRegex) { return $itRegex.IsMatch($text) }   # filter:true → AI·IT 전반 (분야 칩 키워드는 너무 넓어 쓰지 않는다)
    foreach ($r in $kwRegex) { if ($r.IsMatch($text)) { return $true } }
    return $false
}
$filterMode = @{}
foreach ($f in $feeds) { if ($f.filter) { $filterMode[$f.name] = ([string]$f.filter).ToLower() } }
$before = @($merged).Count
$merged = @($merged | Where-Object {
    -not $filterMode.ContainsKey($_.source) -or (Test-Relevant (($_.title, $_.summary, $_.title_ko, $_.summary_ko) -join ' ') $filterMode[$_.source])
})
"관련 없는 글 제외: {0} 건" -f ($before - @($merged).Count)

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

# ---- 본문 핵심 문장 추출 요약 (AI·유료 API 없이 단어 빈도로 문장 점수 계산) ----
$UA = 'Mozilla/5.0 (compatible; ArticleCollector/1.0)'
$stop = @{}
'the','and','that','this','with','for','from','have','has','had','was','were','are','will','would','their','they','them','you','your','not','but','can','could','its','also','into','than','then','when','what','which','who','how','why','about','more','most','been','being','over','just','like','some','such','only','other','there','these','those','our','out','all','any','one','new' | ForEach-Object { $stop[$_] = $true }

function Get-PageHtml([string]$url) {
    $r = $null
    try { $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 20 -UserAgent $UA }
    catch {
        # PowerShell 5.1 은 307/308 리다이렉트를 따라가지 못하므로 직접 따라간다
        $resp = $_.Exception.Response
        $loc = $null
        if ($resp -and (([int]$resp.StatusCode) -in 307, 308)) { try { $loc = $resp.Headers['Location'] } catch {} }
        if (-not $loc) { throw }
        $r = Invoke-WebRequest -Uri ([uri]::new([uri]$url, [string]$loc)).AbsoluteUri -UseBasicParsing -TimeoutSec 20 -UserAgent $UA
    }
    $bytes = $r.RawContentStream.ToArray()
    $enc = $utf8
    $m = [regex]::Match([string]$r.Headers['Content-Type'], 'charset=([\w\-]+)', 'IgnoreCase')
    if (-not $m.Success) {
        $head = [Text.Encoding]::ASCII.GetString($bytes, 0, [Math]::Min(3000, $bytes.Length))
        $m = [regex]::Match($head, '<meta[^>]+charset=["'']?([\w\-]+)', 'IgnoreCase')
    }
    if ($m.Success) { try { $enc = [Text.Encoding]::GetEncoding($m.Groups[1].Value) } catch {} }
    return $enc.GetString($bytes)
}

function Get-BodyText([string]$html) {
    $h = [regex]::Replace($html, '<!--[\s\S]*?-->', ' ')
    foreach ($t in 'script', 'style', 'noscript', 'svg', 'nav', 'header', 'footer', 'aside', 'form', 'iframe', 'figure', 'button') {
        $h = [regex]::Replace($h, "<$t\b[\s\S]*?</$t>", ' ', 'IgnoreCase')
    }
    $best = $h
    $arts = [regex]::Matches($h, '<article\b[\s\S]*?</article>', 'IgnoreCase')
    if ($arts.Count -gt 0) {
        $best = ($arts | Sort-Object { $_.Length } -Descending | Select-Object -First 1).Value
    } else {
        $mm = [regex]::Match($h, '<main\b[\s\S]*?</main>', 'IgnoreCase')
        if ($mm.Success) { $best = $mm.Value }
    }
    $paras = @()
    foreach ($scope in @($best, $h)) {       # article/main 안에 본문이 없으면 페이지 전체에서 다시 찾는다
        $paras = @()
        foreach ($p in [regex]::Matches($scope, '<p\b[^>]*>([\s\S]*?)</p>', 'IgnoreCase')) {
            $x = [System.Net.WebUtility]::HtmlDecode([regex]::Replace($p.Groups[1].Value, '<[^>]+>', ' '))
            $x = [regex]::Replace($x, '\s+', ' ').Trim()
            if ($x.Length -ge 40) { $paras += $x }
        }
        if (($paras -join ' ').Length -ge 300) { break }
    }
    if (($paras -join ' ').Length -lt 300) {   # <p> 를 안 쓰는 사이트는 줄 단위로 대체
        $paras = @()
        $txt = [regex]::Replace($best, '<(br|/div|/li|/h\d)\b[^>]*>', "`n", 'IgnoreCase')
        $txt = [System.Net.WebUtility]::HtmlDecode([regex]::Replace($txt, '<[^>]+>', ' '))
        foreach ($line in ($txt -split "`n")) {
            $x = [regex]::Replace($line, '\s+', ' ').Trim()
            if ($x.Length -ge 60) { $paras += $x }
        }
    }
    return ($paras -join ' ')
}

function Get-Tokens([string]$s) {
    $out = @()
    foreach ($m in [regex]::Matches($s.ToLower(), '[a-z]{3,}|[가-힣]{2,}')) {
        $w = $m.Value
        if ($w -match '^[a-z]') { if ($stop.ContainsKey($w)) { continue } }
        elseif ($w.Length -gt 2) { $w = $w.Substring(0, 2) }   # 한국어는 앞 2글자로 어근 근사
        $out += $w
    }
    return $out
}

function Get-KeySentences([string]$title, [string]$text, [int]$maxChars) {
    $text = [regex]::Replace($text, '\s+', ' ')
    $text = [regex]::Replace($text, '(\S+\s+)?입력\s*:\s*[\d/\.\- :]+(수정\s*:\s*[\d/\.\- :]+)?', ' ')   # "입력 :2026/12/08 09:18 수정: ..." 제거
    $sents = [regex]::Split($text, '(?<=[\.\!\?。…”"])\s+(?=[A-Z0-9가-힣“"''\(\[])')
    $bad = '(subscribe|newsletter|cookie|copyright|all rights reserved|sign up|privacy policy|click here|follow us|무단\s?전재|재배포|구독|저작권|기자\s?=|@[a-z0-9\-]+\.)'
    $cand = @()
    foreach ($s in $sents) {
        $s = $s.Trim()
        if ($s.Length -ge 35 -and $s.Length -le 320 -and $s -notmatch $bad) { $cand += $s }
    }
    if ($cand.Count -eq 0) { return '' }
    $freq = @{}
    foreach ($s in $cand) { foreach ($w in (Get-Tokens $s)) { $freq[$w] = 1 + [int]$freq[$w] } }
    $tt = @{}
    foreach ($w in (Get-Tokens $title)) { $tt[$w] = $true }
    $scored = @()
    for ($i = 0; $i -lt $cand.Count; $i++) {
        $toks = @(Get-Tokens $cand[$i])
        if ($toks.Count -eq 0) { continue }
        $sum = 0.0
        foreach ($w in $toks) { $f = [double]$freq[$w]; if ($tt.ContainsKey($w)) { $f *= 2 }; $sum += $f }
        $score = $sum / [Math]::Sqrt($toks.Count)
        if ($i -lt 3) { $score *= 1.25 }     # 글 앞부분 문장 가산
        $scored += [pscustomobject]@{ i = $i; score = $score }
    }
    $pick = @(); $len = 0
    foreach ($c in ($scored | Sort-Object score -Descending)) {
        $s = $cand[$c.i]
        if ($pick.Count -ge 4 -or ($len + $s.Length) -gt $maxChars) { continue }
        $pick += $c.i; $len += $s.Length + 1
    }
    if ($pick.Count -eq 0) { $pick = @(0) }
    return (($pick | Sort-Object | ForEach-Object { $cand[$_] }) -join ' ')
}

function Get-OgImage([string]$html, [string]$base) {
    $head = $html
    if ($head.Length -gt 200000) { $head = $head.Substring(0, 200000) }
    $pats = @(
        '<meta[^>]+(?:property|name)=["'']og:image(?::secure_url)?["''][^>]*?content=["'']([^"'']+)["'']',
        '<meta[^>]+content=["'']([^"'']+)["''][^>]*?(?:property|name)=["'']og:image["'']',
        '<meta[^>]+(?:property|name)=["'']twitter:image(?::src)?["''][^>]*?content=["'']([^"'']+)["'']'
    )
    foreach ($p in $pats) {
        $m = [regex]::Match($head, $p, 'IgnoreCase')
        if (-not $m.Success) { continue }
        $u = [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value).Trim()
        try { $abs = [uri]::new([uri]$base, $u).AbsoluteUri } catch { continue }
        if ($abs -match '^https?://') { return $abs }
    }
    return ''
}

$noExtract = @($feeds | Where-Object { $_.noExtract } | ForEach-Object { $_.name })   # 본문 수집을 막는 소스
$srcFail = @{}
$ex = 0; $exFail = 0
foreach ($a in $merged) {
    if ($noExtract -contains $a.source -or [int]$srcFail[$a.source] -ge 3) { continue }   # 한 소스가 3번 실패하면 이번 실행에서는 그 소스만 건너뜀
    if ([int]$a.extTry -ge 2) { continue }
    $needSum = -not ($a.lsum -or $a.ext)
    $needImg = -not $a.imgTried          # 대표 이미지(og:image)도 같은 페이지에서 한 번에 읽는다
    if (-not $needSum -and -not $needImg) { continue }
    if ($ex -ge $MaxExtract -or $exFail -ge 60) { break }
    try {
        $html = Get-PageHtml $a.link
        if ($html.Length -gt 1500000) { $html = $html.Substring(0, 1500000) }
        if ($needSum) {
            $body = Get-BodyText $html
            $ls = ''
            if ($body.Length -ge 300) { $ls = Get-KeySentences $a.title $body 520 }
            $a | Add-Member -NotePropertyName ext -NotePropertyValue 1 -Force
            if ($ls -and $ls.Length -gt 80) { $a | Add-Member -NotePropertyName lsum -NotePropertyValue $ls -Force }
        }
        if ($needImg) {
            $img = Get-OgImage $html $a.link
            if ($img) { $a | Add-Member -NotePropertyName img -NotePropertyValue $img -Force }
            $a | Add-Member -NotePropertyName imgTried -NotePropertyValue 1 -Force
        }
        $ex++
        Start-Sleep -Milliseconds 300
    } catch {
        $a | Add-Member -NotePropertyName extTry -NotePropertyValue ([int]$a.extTry + 1) -Force
        $srcFail[$a.source] = 1 + [int]$srcFail[$a.source]
        $exFail++
    }
}
"본문 요약: {0} 건 처리, {1} 건 실패" -f $ex, $exFail

# 영문 기사 한국어 번역 (이미 번역된 기사는 건너뜀, 실행당 최대 $MaxTranslate 건)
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
    $needLsum = [bool]$a.lsum -and -not $a.lsum_ko
    if (-not $needTitle -and -not $needSum -and -not $needLsum) { continue }
    if ($done -ge $MaxTranslate -or $failed -ge 5) { break }
    try {
        if ($needTitle) { $a | Add-Member -NotePropertyName title_ko -NotePropertyValue (Translate-Ko $a.title) -Force }
        if ($needSum) { $a | Add-Member -NotePropertyName summary_ko -NotePropertyValue (Translate-Ko $a.summary) -Force }
        if ($needLsum) { $a | Add-Member -NotePropertyName lsum_ko -NotePropertyValue (Translate-Ko $a.lsum) -Force }
        $done++
        Start-Sleep -Milliseconds 200
    } catch { $failed++ }
}
"번역: {0} 건 완료, {1} 건 실패" -f $done, $failed

# ---- 수집 상태: 매체별 마지막 성공 시각 / 연속 실패 횟수 / 마지막 기사 시각 (화면 하단 '수집 상태'에 표시) ----
$health = @()
foreach ($n in @($feeds | ForEach-Object { $_.name } | Select-Object -Unique)) {
    $p = $prevHealth[$n]
    $lastOk = if ($p) { [string]$p.lastOk } else { '' }
    $fails = if ($p) { [int]$p.fails } else { 0 }
    $err = ''
    if ($okNames.ContainsKey($n)) { $lastOk = $now.ToString('yyyy-MM-ddTHH:mm:ssZ'); $fails = 0 }
    else { $fails++; $err = [string]$failMsg[$n]; $report += "WARN  {0,-16} 연속 {1}회 수집 실패" -f $n, $fails }
    $lastArt = @($merged | Where-Object { $_.source -eq $n } | ForEach-Object { $_.date } | Sort-Object -Descending | Select-Object -First 1)[0]
    if (-not $lastArt -and $p) { $lastArt = [string]$p.lastArticle }
    $health += [ordered]@{ name = $n; lastOk = $lastOk; fails = $fails; lastArticle = [string]$lastArt; error = $err }
}
$payload = [ordered]@{ updated = $now.ToString('yyyy-MM-ddTHH:mm:ssZ'); articles = @($merged); health = @($health) }
$js = 'window.ARTICLES = ' + ($payload | ConvertTo-Json -Depth 5 -Compress) + ';'
[IO.File]::WriteAllText($outFile, $js, $utf8)

# ---- 화면용 분리 파일: list.js(가벼운 목록) + detail.js(상세 요약, 기사를 열 때만 불러옴) ----
# articles.js 는 수집기·알림이 쓰는 전체 원본이고, 화면(index.html)은 list.js 만 먼저 읽어 첫 로딩이 빠르다.
try {
    $cut = { param($s, $n) $s = [string]$s; if ($s.Length -gt $n) { $s.Substring(0, $n - 1) + '…' } else { $s } }
    $slim = @(); $det = [ordered]@{}
    foreach ($a in @($merged)) {
        $o = [ordered]@{ title = $a.title; link = $a.link; source = $a.source; lang = $a.lang; date = $a.date }
        if ($a.title_ko) { $o.title_ko = $a.title_ko }
        if ($a.summary) { $o.summary = & $cut $a.summary 180 }
        if ($a.summary_ko) { $o.summary_ko = & $cut $a.summary_ko 180 }
        if ($a.img) { $o.img = $a.img }
        $slim += $o
        $d = [ordered]@{}
        if ($a.lsum) { $d.lsum = $a.lsum }
        if ($a.lsum_ko) { $d.lsum_ko = $a.lsum_ko }
        if ($a.summary -and ([string]$a.summary).Length -gt 180) { $d.summary = $a.summary }
        if ($a.summary_ko -and ([string]$a.summary_ko).Length -gt 180) { $d.summary_ko = $a.summary_ko }
        if ($d.Count) { $det[[string]$a.link] = $d }
    }
    $stamp = $now.ToString('yyyy-MM-ddTHH:mm:ssZ')
    [IO.File]::WriteAllText((Join-Path $root 'data/list.js'), ('window.ARTICLES = ' + ([ordered]@{ updated = $stamp; articles = $slim; health = @($health) } | ConvertTo-Json -Depth 6 -Compress) + ';'), $utf8)
    [IO.File]::WriteAllText((Join-Path $root 'data/detail.js'), ('window.DETAILS = ' + ([ordered]@{ updated = $stamp; d = $det } | ConvertTo-Json -Depth 6 -Compress) + ';'), $utf8)
    '화면용 데이터: list.js {0} KB, detail.js {1} KB' -f [math]::Round((Get-Item (Join-Path $root 'data/list.js')).Length / 1KB), [math]::Round((Get-Item (Join-Path $root 'data/detail.js')).Length / 1KB)
} catch { '화면용 데이터 생성 실패: ' + $_.Exception.Message }

# ---- RSS 내보내기: feed.xml (피드 리더에서 이 사이트를 구독할 수 있게 한다) ----
try {
    $siteUrl = 'https://suj8050-spec.github.io/ai-it-news/'
    $esc = { param($s) [Security.SecurityElement]::Escape([string]$s) }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
    [void]$sb.AppendLine('<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel>')
    [void]$sb.AppendLine('<title>AI·IT 뉴스 모음</title><link>' + $siteUrl + '</link>')
    [void]$sb.AppendLine('<description>AI 신기술·IT 기사를 자동 수집한 모음 (영문은 자동 번역)</description><language>ko</language>')
    [void]$sb.AppendLine('<atom:link href="' + $siteUrl + 'feed.xml" rel="self" type="application/rss+xml"/>')
    [void]$sb.AppendLine('<lastBuildDate>' + $now.ToString('r') + '</lastBuildDate>')
    foreach ($a in @($merged | Select-Object -First 80)) {
        $ko = $a.title_ko -and $a.title_ko -ne $a.title
        $t = if ($ko) { $a.title_ko } else { $a.title }
        $body = if ($ko) { if ($a.lsum_ko) { $a.lsum_ko } else { $a.summary_ko } } else { if ($a.lsum) { $a.lsum } else { $a.summary } }
        if (-not $body) { $body = $a.summary }
        $desc = [string]$body
        if ($ko) { $desc += "`n[원문 제목] " + $a.title }
        $pd = [datetime]::Parse($a.date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        [void]$sb.AppendLine('<item><title>' + (& $esc $t) + '</title><link>' + (& $esc $a.link) + '</link><guid isPermaLink="true">' + (& $esc $a.link) + '</guid>' +
            '<pubDate>' + $pd.ToString('r') + '</pubDate><category>' + (& $esc $a.source) + '</category>' +
            '<description>' + (& $esc $desc) + '</description></item>')
    }
    [void]$sb.AppendLine('</channel></rss>')
    [IO.File]::WriteAllText((Join-Path $root 'feed.xml'), $sb.ToString(), $utf8)
    'RSS: feed.xml 생성'
} catch { 'RSS 생성 실패: ' + $_.Exception.Message }

$report
"합계: {0} 건 저장 -> {1}" -f @($merged).Count, $outFile
