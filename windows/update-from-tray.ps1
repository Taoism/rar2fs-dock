# Carries out an update asked for with the status page's "Update now" button. The tray
# icon starts this, hidden, when it finds /state/update-requested in the container.
#
# It runs .\rar2fs.ps1 update as usual, with nobody to answer questions: if something is
# being read from the drive, update.ps1 would ask whether to go ahead, so here the
# answer is no and the update is left for later. Everything it prints goes to
# update.log next to rar2fs.ps1, and the outcome to the event log (and NOTIFY_URL).
$repo = Split-Path $PSScriptRoot -Parent
$log = Join-Path $repo "update.log"

function Send-Event($title, $text) {
    # After a successful update this is the new container; /state is kept across it.
    & docker exec rar2fs notify $title $text > $null 2>&1
}

$inUse = @(& (Join-Path $PSScriptRoot "in-use.ps1") -Quiet)
if ($inUse.Count -gt 0) {
    Send-Event "Update postponed" "Something is being read from the drive ($($inUse.Count) file(s)), so nothing was changed. Press Update now again later, or run: rar2fs.ps1 update"
    exit 1
}

"=== Update from the status page, $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Out-File $log -Encoding utf8
& powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "update.ps1") -Force *>&1 |
    ForEach-Object { "$_" } | Out-File $log -Append -Encoding utf8
$code = $LASTEXITCODE

$version = (Get-Content (Join-Path $repo "VERSION") -ErrorAction SilentlyContinue | Select-Object -First 1)
if ($code -eq 0) {
    Send-Event "Updated" "rar2fs-dock is now $version, started from the status page."
} else {
    $reason = (Select-String -Path $log -Pattern '^STOPPED: (.*)' | Select-Object -Last 1).Matches.Groups[1].Value
    if (-not $reason) { $reason = "see update.log next to rar2fs.ps1" }
    Send-Event "Update failed" "$reason"
}
exit $code
