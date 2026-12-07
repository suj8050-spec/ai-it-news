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
