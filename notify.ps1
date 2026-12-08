# 새로 들어온 기사 중 alerts.json 의 키워드가 들어 있는 글을 텔레그램/슬랙으로 알려준다 (무료).
# 비밀값(토큰)은 코드에 넣지 않고 GitHub 저장소 Secrets 에서 환경변수로 받는다:
#   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID  (텔레그램)   /   SLACK_WEBHOOK_URL  (슬랙)
# 둘 다 없으면 아무것도 보내지 않고 조용히 끝난다.
# 사용: ./notify.ps1                      (새 글 = git HEAD 의 data/articles.js 에 없던 글)
#       ./notify.ps1 -DryRun              (보내지 않고 메시지만 출력)
#       ./notify.ps1 -OldFile 이전파일.js  (비교 대상 직접 지정, 테스트용)
param([switch]$DryRun, [string]$OldFile = '')

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Read-Articles([string]$raw) {
    $m = [regex]::Match($raw, '\{.*\}', 'Singleline')
    if (-not $m.Success) { return @() }
    return @(($m.Value | ConvertFrom-Json).articles)
}

$cfg = [IO.File]::ReadAllText((Join-Path $root 'alerts.json'), $utf8) | ConvertFrom-Json
$kws = @($cfg.keywords | Where-Object { $_ })
if (-not $kws.Count) { '알림 키워드가 없습니다 (alerts.json)'; return }
$max = 10; if ($cfg.maxPerMessage) { $max = [int]$cfg.maxPerMessage }

# 이전 목록: 지정 파일 또는 git HEAD
$oldRaw = ''
if ($OldFile) { $oldRaw = [IO.File]::ReadAllText($OldFile, $utf8) }
else { Push-Location $root; try { $oldRaw = (git show 'HEAD:data/articles.js' 2>$null) -join "`n" } catch {} finally { Pop-Location } }
$old = Read-Articles $oldRaw
if (-not $old.Count) { '이전 목록이 없어 알림을 건너뜁니다 (첫 실행 방지)'; return }
$seen = @{}; foreach ($a in $old) { $seen[$a.link] = 1 }

$new = @(Read-Articles ([IO.File]::ReadAllText((Join-Path $root 'data/articles.js'), $utf8)) | Where-Object { -not $seen.ContainsKey($_.link) })
"새 기사: {0} 건" -f $new.Count

# 영문 키워드는 단어 경계를 붙여 'Agent' 가 'Reagent' 에 걸리지 않게 한다
$rxs = foreach ($k in $kws) {
    $e = [regex]::Escape($k)
    if ($k -match '^[\x00-\x7F]+$') { $e = '(?<![A-Za-z0-9])' + $e }
    [pscustomobject]@{ kw = $k; rx = [regex]::new($e, 'IgnoreCase') }
}
$hits = @()
foreach ($a in $new) {
    $text = (@($a.title, $a.title_ko) -join ' ')   # 정확도를 위해 제목만 본다 (본문 속 지나가는 언급은 제외)
    $matched = @($rxs | Where-Object { $_.rx.IsMatch($text) } | ForEach-Object { $_.kw })
    if ($matched.Count) { $hits += [pscustomobject]@{ a = $a; kws = $matched } }
}
"키워드 일치: {0} 건" -f $hits.Count
if (-not $hits.Count) { return }

$lines = @('🔔 AI·IT 뉴스 모음 · 관심 키워드 새 글 ' + $hits.Count + '건')
foreach ($h in ($hits | Select-Object -First $max)) {
    $t = if ($h.a.title_ko) { $h.a.title_ko } else { $h.a.title }
    $lines += ''
    $lines += ('[' + ($h.kws -join ', ') + '] ' + $t + ' (' + $h.a.source + ')')
    $lines += $h.a.link
}
if ($hits.Count -gt $max) { $lines += ''; $lines += ('… 외 ' + ($hits.Count - $max) + '건은 사이트에서 확인하세요: https://suj8050-spec.github.io/ai-it-news/') }
$msg = $lines -join "`n"
if ($msg.Length -gt 3900) { $msg = $msg.Substring(0, 3900) + '…' }

if ($DryRun) { '--- DryRun: 아래 내용이 전송됩니다 ---'; $msg; return }

function Post-Json([string]$url, $obj) {
    $bytes = $utf8.GetBytes(($obj | ConvertTo-Json -Compress))
    Invoke-RestMethod -Uri $url -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' | Out-Null
}
$sent = $false
if ($env:TELEGRAM_BOT_TOKEN -and $env:TELEGRAM_CHAT_ID) {
    try {
        Post-Json ('https://api.telegram.org/bot' + $env:TELEGRAM_BOT_TOKEN + '/sendMessage') @{ chat_id = $env:TELEGRAM_CHAT_ID; text = $msg; disable_web_page_preview = $true }
        '텔레그램 전송 완료'; $sent = $true
    } catch { '텔레그램 전송 실패: ' + $_.Exception.Message.Split("`n")[0] }   # 토큰이 로그에 찍히지 않도록 메시지만 출력
}
if ($env:SLACK_WEBHOOK_URL) {
    try { Post-Json $env:SLACK_WEBHOOK_URL @{ text = $msg }; '슬랙 전송 완료'; $sent = $true }
    catch { '슬랙 전송 실패: ' + $_.Exception.Message.Split("`n")[0] }
}
if (-not $sent) { '전송 대상이 설정되지 않았습니다 (TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID 또는 SLACK_WEBHOOK_URL)' }
