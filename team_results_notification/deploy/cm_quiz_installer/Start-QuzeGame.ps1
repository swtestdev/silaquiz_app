$Root = $PSScriptRoot
. (Join-Path $Root 'scripts\Get-LanIPv4.ps1')

$api = Join-Path $Root 'server_runner.exe'
$webCached = Join-Path $Root 'serve_with_cache.exe'
$webNoCache = Join-Path $Root 'serve_no_cache.exe'

if (-not (Test-Path $api)) {
    Write-Error "Missing: $api"
    exit 1
}

$web = $null
$webLabel = $null
if (Test-Path $webCached) {
    $web = $webCached
    $webLabel = 'serve_with_cache (cached static, port 8080)'
} elseif (Test-Path $webNoCache) {
    $web = $webNoCache
    $webLabel = 'serve_no_cache (no-cache static, port 8080)'
} else {
    Write-Error "Missing web server EXE: serve_with_cache.exe or serve_no_cache.exe"
    exit 1
}

$lan = Get-LanIPv4
if ($lan) {
    Write-Host "LAN IP: $lan"
    Write-Host "Players open: http://${lan}:8080/"
} else {
    Write-Host 'Could not detect LAN IP — use ipconfig and open http://<your-ip>:8080/'
}

Write-Host 'Starting server_runner (port 8000)...'
Start-Process -FilePath $api -WorkingDirectory $Root -WindowStyle Normal

Start-Sleep -Seconds 2

Write-Host "Starting $webLabel..."
Start-Process -FilePath $web -WorkingDirectory $Root -WindowStyle Normal

Write-Host ''
Write-Host 'Leave both console windows open during the game.'
Write-Host 'Stop with Stop-QuzeGame.ps1 or close both windows.'