# AI·IT 뉴스 모음

- `feeds.json`  : 수집할 RSS 목록 (추가/삭제는 여기만 수정)
- `collect.ps1` : 피드를 읽어 `data/articles.js` 생성 (30일 보관, 링크 기준 중복 제거)
- `index.html`  : 검색·출처·언어·기간 필터가 있는 화면
- `run-local.ps1`: 수집 후 브라우저로 열기 (더블클릭/PowerShell 실행)
- `.github/workflows/collect.yml` : GitHub Actions 로 매시간 자동 수집

## GitHub Pages 로 무료 배포
1. 이 폴더를 GitHub 저장소에 push
2. Settings > Pages > Branch: main / (root) 선택
3. Actions 탭에서 collect-articles 를 한 번 수동 실행 → 이후 매시간 자동 갱신

## RSS 구독
- 주소: `https://suj8050-spec.github.io/ai-it-news/feed.xml` (최신 80건, 수집할 때마다 갱신). Feedly 등 피드 리더에 넣으면 됩니다.

## 관심 키워드 알림 (텔레그램 / 슬랙, 무료)
수집 때 새로 들어온 기사의 **제목**에 `alerts.json` 의 키워드가 있으면 알림을 보냅니다. 키워드는 `alerts.json` 에서 수정하세요.
토큰은 코드에 넣지 말고 저장소 **Settings > Secrets and variables > Actions > New repository secret** 에 등록합니다. 설정이 없으면 알림은 조용히 건너뜁니다.

- 텔레그램: BotFather 로 봇을 만들어 토큰을 받고, 봇에게 아무 말이나 보낸 뒤 `https://api.telegram.org/bot<토큰>/getUpdates` 에서 `chat.id` 확인 → Secrets 에 `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID`
- 슬랙: Incoming Webhook URL 을 만들어 Secrets 에 `SLACK_WEBHOOK_URL`
- 로컬 확인(전송 안 함): `./notify.ps1 -DryRun`
