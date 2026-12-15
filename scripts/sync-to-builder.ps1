param([switch]$AdoptExisting)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "_env.ps1")

function New-AerRdpSyncArchive {
    param([string]$RepoRoot, [string]$Archive)

    $tracked = & git -C $RepoRoot ls-files --cached --deduplicate -z
    if ($LASTEXITCODE -ne 0 -or !$tracked -or $tracked -is [array]) {
        throw "Cannot enumerate tracked files or unsupported newline in file name."
    }
    $files = foreach ($path in $tracked.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($path -match '(^|/)(\.env($|\.)|\.git/|\.aer-rdp-sync|local\.properties$|key\.properties$|id_(rsa|ecdsa))|ed25519|\.(pem|key|p8|p12|pfx|jks|keystore|mobileprovision|apk|aab|ipa)(\.base64)?$') {
            continue
        }
        if ($path -match '[\x00-\x1f\\]|(^|/)\.\.?(/|$)|^[-/]') {
            throw "Unsupported tracked path: $path"
        }
        $entry = $RepoRoot
        foreach ($part in $path.Split('/')) {
            $entry = Join-Path $entry $part
            if (!(Test-Path -LiteralPath $entry)) { break }
            if ((Get-Item -Force -LiteralPath $entry).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing to sync a link: $path"
            }
        }
        if (Test-Path -LiteralPath $entry -PathType Leaf) { $path }
    }
    if ($files -notcontains "pubspec.yaml" -or $files -notcontains "Cargo.toml") {
        throw "Expected aer-rdp project files are missing."
    }
    $list = "$Archive.files"
    try {
        [IO.File]::WriteAllText($list, ($files -join "`0") + "`0", [Text.UTF8Encoding]::new($false))
        & tar.exe -czf $Archive -C $RepoRoot --no-recursion --null -T $list
        if ($LASTEXITCODE -ne 0) { throw "Failed to create sync archive (exit $LASTEXITCODE)" }
    }
    finally {
        Remove-Item -LiteralPath $list -Force -ErrorAction SilentlyContinue
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }

$cfg = Import-AerRdpEnv
if ($cfg.RemoteDir -notmatch '^(~/|/)[^/]' -or $cfg.RemoteDir -match '(^|/)\.\.?(/|$)|[\r\n]') {
    throw "Use a dedicated absolute path or ~/subdirectory for the remote builder."
}
$sshOpts = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=20",
    "-o", "ServerAliveInterval=15",
    "-o", "ServerAliveCountMax=4"
)
$stamp = [guid]::NewGuid().ToString("N")
$localArchive = Join-Path ([IO.Path]::GetTempPath()) "aer-rdp-sync-$stamp.tgz"
$remoteArchive = "/tmp/aer-rdp-sync-$stamp.tgz"
$remoteDir = $cfg.RemoteDir.Replace("'", "'\''")
$mode = if ($AdoptExisting) { "adopt" } else { "sync" }
$script = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot "apply-builder-sync.sh")
$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script.Replace("`r`n", "`n")))

try {
    New-AerRdpSyncArchive -RepoRoot $cfg.RepoRoot -Archive $localArchive
    $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $localArchive).Hash.ToLowerInvariant()
    & scp @sshOpts -P $cfg.Port -i $cfg.KeyPath $localArchive "$($cfg.Target):$remoteArchive"
    if ($LASTEXITCODE -ne 0) { throw "Failed to upload sync archive (exit $LASTEXITCODE)" }
    & ssh @sshOpts -p $cfg.Port -i $cfg.KeyPath $cfg.Target "echo '$encoded' | base64 -d | bash -s -- '$remoteDir' '$remoteArchive' '$digest' '$mode'"
    if ($LASTEXITCODE -ne 0) { throw "Remote unpack failed (exit $LASTEXITCODE)" }
}
finally {
    Remove-Item -LiteralPath $localArchive -Force -ErrorAction SilentlyContinue
}
Write-Host "Sync completed."
