# Gets the container going again after a drive dropped out (unplugged, or its power
# failed) and came back.
#
#     .\rar2fs.ps1 recover            fix it now
#     .\windows\recover.ps1 -Check    only say whether anything needs fixing (for the tray)
#
# Why it is needed: Docker Desktop reaches each Windows drive through a link inside its
# own Linux VM (/mnt/host/<letter>). When a drive disappears, that link dies, and Docker
# does not make a new one when the drive comes back. The container then cannot start
# ("error while creating mount source path ... file exists"), and a running one keeps
# getting read errors from that drive. Removing the dead link makes Docker connect the
# drive afresh the next time the container starts.
#
# Only drives the container uses, that Windows can see again, and whose link is dead are
# touched. A drive that is still missing is left alone, and the container is not started
# while one is missing (it could not start anyway).
param(
    [switch]$Check,     # report only: prints what is wrong, exit code 1 if something is
    [switch]$Quiet
)

function Say($text) { if (-not $Quiet) { Write-Host $text } }

$state = (& docker inspect rar2fs --format '{{.State.Status}}' 2>$null)
if (-not $state) { Say "There is no rar2fs container yet - run: .\rar2fs.ps1 setup"; exit 2 }

# The drive letters the container's folders come from
$letters = @(& docker inspect rar2fs --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' 2>$null |
    Where-Object { $_ -match '^/run/desktop/mnt/host/([a-z])/' } | ForEach-Object { $Matches[1] } | Sort-Object -Unique)

$missing = @(); $stale = @()
foreach ($l in $letters) {
    if (-not (Test-Path "$($l.ToUpper()):\")) { $missing += $l; continue }
    & wsl -d docker-desktop -u root timeout 10 ls /mnt/host/$l > $null 2>&1
    if ($LASTEXITCODE -ne 0) { $stale += $l }
}
$broken = ($state -ne "running") -or $stale.Count -gt 0

if ($Check) {
    foreach ($l in $missing) { Say "$($l.ToUpper()): is not connected to this PC" }
    foreach ($l in $stale) { Say "$($l.ToUpper()): came back, but Docker's link to it is dead" }
    if ($state -ne "running") { Say "The container is $state" }
    if ($broken -and $missing.Count -eq 0) { exit 1 } else { exit 0 }
}

if ($missing.Count -gt 0) {
    Say "Waiting for $(($missing | ForEach-Object { $_.ToUpper() + ':' }) -join ', ') to be connected again - the container can't start without it."
    exit 1
}
foreach ($l in $stale) {
    Say "Reconnecting $($l.ToUpper()): inside Docker..."
    foreach ($p in "/tmp/docker-desktop-root/run/desktop/mnt/host/$l", "/tmp/docker-desktop-root/mnt/host/$l", "/mnt/host/$l", "/mnt/host/$l") {
        & wsl -d docker-desktop -u root umount -l $p > $null 2>&1
    }
}
if ($state -eq "running" -and $stale.Count -eq 0) { Say "Nothing to fix: the container is running and every drive is connected."; exit 0 }

if ($state -eq "running") { Say "Restarting the container..."; & docker restart rar2fs > $null 2>&1 }
else { Say "Starting the container..."; & docker start rar2fs > $null 2>&1 }
if ($LASTEXITCODE -ne 0) { Say "It still would not start: $(& docker start rar2fs 2>&1 | Out-String)"; exit 1 }
Say "Done - the container is running again."
exit 0
