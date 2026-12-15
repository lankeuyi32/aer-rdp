Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "sync-to-builder.ps1")

$temp = [IO.Path]::GetTempPath()
$root = Join-Path $temp "aer-rdp-test-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $root | Out-Null
try {
    & git -C $root init -q
    if ($LASTEXITCODE -ne 0) { throw "Could not create fixture repository" }
    $expected = @("Cargo.toml", "pubspec.yaml", "source file.dart")
    $excluded = @(".env.local", "sign.jks.base64", "sign.keystore.base64", "key.properties", "auth.p8", "sign.jks")
    foreach ($file in $expected + $excluded) {
        Set-Content -LiteralPath (Join-Path $root $file) -Value "fixture"
    }
    & git -C $root add -f .
    if ($LASTEXITCODE -ne 0) { throw "Could not stage fixture" }
    Set-Content -LiteralPath (Join-Path $root "untracked.txt") -Value "untracked"
    Set-Content -LiteralPath (Join-Path $root "source file.dart") -Value "working copy"
    $archive = Join-Path $root "sync.tgz"
    New-AerRdpSyncArchive -RepoRoot $root -Archive $archive
    $actual = & tar.exe -tzf $archive
    if ($LASTEXITCODE -ne 0 -or (Compare-Object $expected $actual)) { throw "Unexpected sync archive contents" }
    if ((& tar.exe -xOzf $archive "source file.dart") -ne "working copy") { throw "Missing working tree changes" }
    Write-Host "Archive checks passed."
}
finally {
    $resolved = (Resolve-Path -LiteralPath $root).Path
    if ($resolved -eq $root -and (Split-Path $resolved -Leaf) -match '^aer-rdp-test-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
