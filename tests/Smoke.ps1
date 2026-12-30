$ErrorActionPreference='Stop'
$scriptFile = (Resolve-Path "$PSScriptRoot\..\Monthly-Windows-Clean.ps1").Path
$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($scriptFile,[ref]$null,[ref]$errors)
if ($errors) { throw ($errors | Out-String) }
# Load only functions. Never execute the system cleanup entry point.
foreach ($fn in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
$base=Join-Path $PSScriptRoot ([guid]::NewGuid().ToString())
$root=Join-Path $base 'Temp'
$nested=Join-Path $root 'inner'
$outside=Join-Path $base 'outside'
$junction=Join-Path $root 'link'
$old=Join-Path $nested '[old].tmp'
$new=Join-Path $root 'recent.tmp'
$guard=Join-Path $outside 'guard.tmp'
[IO.Directory]::CreateDirectory($nested) | Out-Null
[IO.Directory]::CreateDirectory($outside) | Out-Null
try {
    foreach ($path in @($old,$new,$guard)) { [IO.File]::WriteAllText($path,'test') }
    foreach ($path in @($old,$guard)) { [IO.File]::SetLastWriteTimeUtc($path,[datetime]::UtcNow.AddDays(-10)) }
    New-Item -ItemType Junction -Path $junction -Target $outside | Out-Null
    $date=[datetime]::UtcNow.AddDays(-7)
    $a=Invoke-TempSweep $root $date $false
    if ($a.Candidates -ne 1 -or $a.Bytes -ne 4 -or $a.Links -ne 1 -or ![IO.File]::Exists($old)) { throw 'Preview' }
    $b=Invoke-TempSweep $root $date $true
    if ($b.Deleted -ne 1 -or $b.Errors -or [IO.File]::Exists($old) -or ![IO.File]::Exists($new) -or ![IO.File]::Exists($guard)) { throw 'Apply' }
    if ((Invoke-TempSweep $root $date $true).Candidates) { throw 'Repeat' }
    'PASS preview, size, junction, age, literal path, deletion, repeat'
} finally {
    if ([IO.Directory]::Exists($junction)) { [IO.Directory]::Delete($junction) }
    foreach ($path in @($old,$new,$guard)) { [IO.File]::Delete($path) }
    foreach ($dir in @($nested,$root,$outside,$base)) { [IO.Directory]::Delete($dir) }
}

# Test internal helpers under Confirm=Low. Run this file in a noninteractive shell.
$windows=[Environment]::GetFolderPath('Windows')
$ConfirmPreference='Low'
$testLog=Join-Path $PSScriptRoot ('transcript-'+[guid]::NewGuid()+'.log')
try {
    Start-CleanupLog $testLog
    try { $null=Show-Status } finally { Stop-CleanupLog }
    if (![IO.File]::Exists($testLog)) { throw 'Transcript not created' }
} finally { [IO.File]::Delete($testLog) }
if ($ConfirmPreference -ne 'Low') { throw 'Confirmation preference leaked' }
Initialize-RecycleBinApi
# Mock only the native query/empty wrappers. Never empty the real recycle bin.
$script:queryCount=0
$script:clearCount=0
$script:scenario='empty'
function Get-RecycleBinInfo {
    $script:queryCount++
    if ($script:scenario -eq 'queryError') { throw 'query failed' }
    $items=if ($script:scenario -eq 'empty' -or ($script:scenario -eq 'ok' -and $script:clearCount)) {0} else {2}
    [pscustomobject]@{Items=$items;Bytes=($items*10)}
}
function Clear-RecycleBinContents {
    $script:clearCount++
    if ($script:scenario -eq 'clearError') { throw 'clear failed' }
}
if ((Invoke-RecycleBinCleanup).Status -ne 'Empty' -or $script:clearCount) { throw 'Empty bin' }
$script:scenario='ok'
if ((Invoke-RecycleBinCleanup).Status -ne 'Cleared' -or $script:clearCount -ne 1) { throw 'Nonempty bin' }
foreach ($script:scenario in 'queryError','clearError','partial') {
    $failed=$false
    try { $null=Invoke-RecycleBinCleanup } catch { $failed=$true }
    if (!$failed) { throw "Expected error: $script:scenario" }
}
'PASS internal confirmation, transcript, recycle bin empty/success/error/partial'
$ConfirmPreference='None'
# Test locked files and diagnostics.
$fixture=Join-Path $PSScriptRoot ([guid]::NewGuid().ToString())
[IO.Directory]::CreateDirectory($fixture) | Out-Null
$locked=Join-Path $fixture 'locked.tmp'
[IO.File]::WriteAllText($locked,'locked')
[IO.File]::SetLastWriteTimeUtc($locked,[datetime]::UtcNow.AddDays(-10))
$handle=[IO.File]::Open($locked,'Open','Read','None')
try {
    $result=Invoke-TempSweep $fixture ([datetime]::UtcNow.AddDays(-7)) $true
    if ($result.Errors -ne 1 -or $result.Deleted -or ![IO.File]::Exists($locked)) { throw 'Locked file' }
} finally {
    $handle.Dispose()
    [IO.File]::Delete($locked)
    [IO.Directory]::Delete($fixture)
}
'PASS locked file preserved'
# Run the real entry point under WhatIf; no cleanup or transcript should run.
& $scriptFile -Apply -Confirm -WhatIf -EmptyRecycleBin -Dism -Sfc -NoLog
if ($LASTEXITCODE -eq 1) { throw 'WhatIf entry point failed' }
'PASS WhatIf + Confirm'

# Test actual interactive confirmation in an isolated copy with a fixture-only root.
$fixture=Join-Path $PSScriptRoot ([guid]::NewGuid().ToString())
$testTemp=Join-Path $fixture 'Temp'
[IO.Directory]::CreateDirectory($testTemp) | Out-Null
$copy=Join-Path $fixture 'Confirm.ps1'
$guard=Join-Path $testTemp 'guard.tmp'
try {
    $source=[IO.File]::ReadAllText($scriptFile)
    $needle="[Environment]::GetFolderPath('LocalApplicationData')"
    if (!$source.Contains($needle)) { throw 'Fixture root substitution failed' }
    [IO.File]::WriteAllText($copy,$source.Replace($needle,'$PSScriptRoot'),[Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText($guard,'guard')
    [IO.File]::SetLastWriteTimeUtc($guard,[datetime]::UtcNow.AddDays(-10))
    foreach ($answer in 'N','Y') {
        $start=[Diagnostics.ProcessStartInfo]::new()
        $start.FileName=(Get-Process -Id $PID).Path
        $start.Arguments='-NoProfile -File "'+$copy+'" -Apply -Confirm'
        $start.UseShellExecute=$false
        $start.RedirectStandardInput=$true
        $start.RedirectStandardOutput=$true
        $start.RedirectStandardError=$true
        $process=[Diagnostics.Process]::Start($start)
        try {
            $stdout=$process.StandardOutput.ReadToEndAsync()
            $stderr=$process.StandardError.ReadToEndAsync()
            $process.StandardInput.WriteLine($answer)
            $process.StandardInput.Close()
            if (!$process.WaitForExit(30000)) { $process.Kill(); $process.WaitForExit(); throw 'Confirm timed out' }
            if ($process.ExitCode -ne 0) { throw ("Confirm child failed: "+$stdout.Result+$stderr.Result) }
            if ([IO.File]::Exists($guard) -ne ($answer -eq 'N')) { throw "Confirm answer $answer not respected" }
        } finally { $process.Dispose() }
    }
    'PASS real Confirm N/Y in isolated fixture'
} finally {
    [IO.File]::Delete($guard)
    foreach ($log in [IO.Directory]::EnumerateFiles($fixture,'MonthlyCleaner-*.log')) { [IO.File]::Delete($log) }
    [IO.File]::Delete($copy)
    [IO.Directory]::Delete($testTemp)
    [IO.Directory]::Delete($fixture)
}
