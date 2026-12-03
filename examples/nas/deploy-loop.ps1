# Slim-image pull-and-deploy retry loop (weak-network NAS example)
#
# Why this exists: GHCR transfers on flaky international links die after tens
# of minutes, and progress INSIDE a layer is lost. Completed layers stay in
# the daemon cache, so firing repeated pull attempts converges - eventually
# every layer lands and the image assembles. This loop automates that:
#   - no download running  -> fire a pull for the digest-pinned image
#   - pull FAILED          -> count it, wait for the next refire
#   - image COMPLETED      -> docker compose up + verify, then exit 0
#
# Usage (adapts UGreen NAS unc CLI; port the two unc calls to your platform):
#   powershell -NoProfile -ExecutionPolicy Bypass -File deploy-loop.ps1 `
#     -Digest sha256:<your image digest> `
#     -YamlPath .\docker-compose-nas.yaml
#
# Docs: docs/slim-image.md

param(
  [Parameter(Mandatory = $true)][string]$Digest,          # e.g. sha256:190f99...
  [Parameter(Mandatory = $true)][string]$YamlPath,        # digest-pinned compose file
  [string]$ComposeName = 'we-mp-rss',
  [string]$ComposePath = '/volume1/dockerData/we-mp-rss', # NAS-side project dir
  [int]$WindowHours = 6,
  [int]$MaxAttempts = 10,
  [int]$PollSeconds = 120
)
$ErrorActionPreference = 'Continue'
$unc = if (Get-Command unc -ErrorAction SilentlyContinue) { 'unc' } else { "$env:USERPROFILE\.local\bin\unc.exe" }
$deadline = (Get-Date).AddHours($WindowHours)
$attempts = 0
$awaitingResult = $false

function Get-WeImages {
  (& $unc docker images --name $ComposeName --format json | ConvertFrom-Json).data.result
}

while ((Get-Date) -lt $deadline) {
  $imgs = Get-WeImages
  $done = $imgs | Where-Object { $_.image_id -eq $Digest -and $_.status -match 'COMPLETED|PULLED|EXIST|SUCCESS' }
  if ($done) {
    "IMAGE LANDED: $($done.image_id) $([math]::Round($done.image_size/1MB))MB"
    '=== compose up ==='
    & $unc docker compose up --name $ComposeName --path $ComposePath --from-file $YamlPath --run --yes --format json 2>&1 | Select-Object -First 20
    Start-Sleep -Seconds 150
    '=== verify ==='
    (& $unc docker ps --format json | ConvertFrom-Json).data.result |
      Where-Object { $_.name -eq $ComposeName } |
      ForEach-Object { "container=$($_.name) image=$($_.image) status=$($_.status)" }
    & $unc docker port-check 8001 --format json
    exit 0
  }
  $active = $imgs | Where-Object { $_.status -match 'DOWNLOADING' }
  if (-not $active) {
    if ($attempts -ge $MaxAttempts) { "GIVEUP: $MaxAttempts attempts failed"; exit 1 }
    $attempts++
    $awaitingResult = $true
    "refire pull #$attempts at $(Get-Date -Format 'MM-dd HH:mm:ss')"
    & $unc docker pull "ghcr.io/freedombin/we-mp-rss@$Digest" --format json | Out-Null
  } else {
    $failed = $imgs | Where-Object { $_.image_id -eq $Digest -and $_.status -match 'FAILED' }
    if ($failed -and $awaitingResult) { $awaitingResult = $false; "pull attempt failed (total=$attempts)" }
    $cur = $active | Select-Object -First 1
    ("t={0:HH:mm:ss} downloading -> {1}MB remaining" -f (Get-Date), [math]::Round($cur.image_size/1MB))
  }
  Start-Sleep -Seconds $PollSeconds
}
"GIVEUP: ${WindowHours}h window exhausted"
