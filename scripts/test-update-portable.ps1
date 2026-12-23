# Cross-platform simulation. Only writes to a unique temporary directory.
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ("QuickScreen update $ " + [guid]::NewGuid().ToString('N'))
try {
    $env:QS_PID = "99999999"
    $env:QS_RESTART = "no"
    $env:QS_TARGET = Join-Path $root "QuickScreen"
    $env:QS_PACKAGE = Join-Path $root "release.zip"
    $tree = Join-Path $root "archive"
    $package = Join-Path $tree "QuickScreen-Windows-1.1.90-x64"
    foreach ($folder in $package,$env:QS_TARGET) { [void][IO.Directory]::CreateDirectory($folder) }
    foreach ($name in 'QuickScreen.exe','Qsengine.dll','libmpv-2.dll','vulkan-1.dll','quickscreen-airplay.exe') {
        [IO.File]::WriteAllText((Join-Path $package $name),'new')
        [IO.File]::WriteAllText((Join-Path $env:QS_TARGET $name),'old')
    }
    $app = Join-Path $env:QS_TARGET "QuickScreen.exe"
    $extra = Join-Path $env:QS_TARGET "custom.txt"
    [IO.File]::WriteAllText($extra,'keep')
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($tree,$env:QS_PACKAGE)
    $script = Join-Path $PSScriptRoot '../windows/internal/update/install.ps1'
    $env:QS_SHA256 = 'wrong'
    & $script
    if ($LASTEXITCODE -ne 1 -or [IO.File]::ReadAllText($app) -ne 'old') { throw "Bad digest accepted" }
    $env:QS_SHA256 = (Get-FileHash -LiteralPath $env:QS_PACKAGE -Algorithm SHA256).Hash
    $blocker = Join-Path $env:QS_TARGET "vulkan-1.dll"
    [IO.File]::Delete($blocker)
    [void][IO.Directory]::CreateDirectory($blocker)
    & $script
    if ($LASTEXITCODE -ne 1 -or [IO.File]::ReadAllText($app) -ne 'old') { throw "Rollback failed" }
    [IO.Directory]::Delete($blocker)
    # A normal script return preserves the exit code from the intentional failure above.
    $global:LASTEXITCODE = 0
    & $script
    if ($LASTEXITCODE -ne 0) { throw "Successful update returned a failure code" }
    if ([IO.File]::ReadAllText($app) -ne 'new' -or [IO.File]::ReadAllText($extra) -ne 'keep') { throw "Bad portable update" }
    if ([IO.File]::Exists($env:QS_PACKAGE) -or [IO.File]::Exists((Join-Path $root 'failed'))) { throw "Cleanup failed" }
    Write-Output "Portable update checksum, rollback, preservation and success passed"
} finally {
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root,$true) }
}
