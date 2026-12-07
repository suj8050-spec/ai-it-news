# 수집 후 브라우저로 열기
powershell -ExecutionPolicy Bypass -File "$PSScriptRoot\collect.ps1"
Start-Process "$PSScriptRoot\index.html"
