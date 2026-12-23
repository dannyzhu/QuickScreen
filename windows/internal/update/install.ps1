# The caller passes only data via the environment. Never evaluate command text from a feed.
$ErrorActionPreference = 'Stop'
$package = $env:QS_PACKAGE
$target = $env:QS_TARGET
$failure = Join-Path (Split-Path -Parent $package) 'failed'
$stage = $null
$rollback = $false
try {
    $parent = Get-Process -Id ([int]$env:QS_PID) -ErrorAction SilentlyContinue
    if ($parent -and !$parent.WaitForExit(60000)) { throw 'QuickScreen is still running' }
    $lock = [IO.File]::Open($package, 'Open', 'Read', 'Read')
    try {
        if ((Get-FileHash -LiteralPath $package -Algorithm SHA256).Hash -ne $env:QS_SHA256) { throw 'Package verification failed' }
        if ($package.EndsWith('.exe')) {
            $setup = Start-Process -FilePath $package -ArgumentList "/S /QSUPDATE /D=$target" -Verb RunAs -PassThru -Wait
            if ($setup.ExitCode -ne 0) { throw 'Installation failed' }
        } else {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $stage = Join-Path $target ('.qs-update-' + [guid]::NewGuid().ToString('N'))
            $unpacked = Join-Path $stage 'new'
            $backup = Join-Path $stage 'original'
            [IO.Compression.ZipFile]::ExtractToDirectory($package, $unpacked)
            $roots = @(Get-ChildItem -LiteralPath $unpacked -Force)
            if ($roots.Count -ne 1 -or !$roots[0].PSIsContainer) { throw 'Unexpected archive layout' }
            $source = $roots[0].FullName
            foreach ($name in 'QuickScreen.exe','Qsengine.dll','libmpv-2.dll','vulkan-1.dll','quickscreen-airplay.exe') {
                if (![IO.File]::Exists((Join-Path $source $name))) { throw 'Incomplete archive' }
            }
            $saved = [Collections.Generic.Stack[string]]::new()
            $added = [Collections.Generic.Stack[string]]::new()
            try {
                foreach ($item in Get-ChildItem -LiteralPath $source -Recurse -File -Force) {
                    $rel = $item.FullName.Substring($source.Length+1)
                    $dest = Join-Path $target $rel
                    $old = Join-Path $backup $rel
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
                    if ([IO.File]::Exists($dest)) {
                        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($old))
                        [IO.File]::Move($dest, $old)
                        $saved.Push($rel)
                    }
                    [IO.File]::Move($item.FullName, $dest)
                    $added.Push($dest)
                }
            } catch {
                $rollback = $true
                while ($added.Count) { [IO.File]::Delete($added.Pop()) }
                while ($saved.Count) {
                    $rel = $saved.Pop()
                    [IO.File]::Move((Join-Path $backup $rel), (Join-Path $target $rel))
                }
                $rollback = $false
                throw
            }
        }
    } finally { $lock.Dispose() }
    [IO.File]::Delete($package)
    [IO.File]::Delete($failure)
} catch {
    [IO.File]::WriteAllText($failure,'failed')
    exit 1
} finally {
    if ($stage -and !$rollback -and [IO.Directory]::Exists($stage)) {
        [IO.Directory]::Delete($stage, $true)
    }
    if ($env:QS_RESTART -eq 'yes' -and !$rollback) { Start-Process -FilePath (Join-Path $target 'QuickScreen.exe') }
}
