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
