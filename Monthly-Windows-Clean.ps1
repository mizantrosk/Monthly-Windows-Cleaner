#requires -Version 5.1
<#
.SYNOPSIS
Monthly Windows Cleaner 1.0.0 — предварительная оценка и очистка Windows.
.DESCRIPTION
Без -Apply ничего не меняет. По умолчанию проверяет только Temp пользователя.
.EXAMPLE
.\Monthly-Windows-Clean.ps1 -Days 14 -Verbose
.EXAMPLE
.\Monthly-Windows-Clean.ps1 -Apply -SystemTemp -Dism -Sfc
.NOTES
© 2026 mizantrosk (Tom Vyzov) | https://t.me/mizantrosk
Скрипт написан с помощью ChatGPT.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1,3650)][int]$Days = 7,
    [switch]$Apply,
    [switch]$SystemTemp,
    [switch]$EmptyRecycleBin,
    [switch]$Dism,
    [switch]$Sfc,
    [switch]$NoLog
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-PlainPath([string]$Path) {
    $node = [IO.DirectoryInfo]::new($Path)
    while ($null -ne $node) {
        if (!$node.Exists -or ($node.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return $false
        }
        $node = $node.Parent
    }
    return $true
}

function Invoke-TempSweep([string]$Root, [datetime]$Cutoff, [bool]$Delete) {
    $stats = [ordered]@{Path=$Root; Candidates=0; Bytes=0L; Deleted=0; DeletedBytes=0L; Links=0; Errors=0}
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Root)
    while ($pending.Count) {
        $dir = $pending.Pop()
        try {
            if (!(Test-PlainPath $dir)) { $stats.Links++; continue }
            foreach ($item in ([IO.DirectoryInfo]::new($dir)).EnumerateFileSystemInfos()) {
                try {
                    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                        $stats.Links++
                    } elseif ($item -is [IO.DirectoryInfo]) {
                        $pending.Push($item.FullName)
                    } elseif ($item.LastWriteTimeUtc -lt $Cutoff) {
                        $size = $item.Length
                        $stats.Candidates++
                        $stats.Bytes += $size
                        Write-Verbose $item.FullName
                        if ($Delete) {
                            $item.Refresh()
                            if (!$item.Exists -or $item.LastWriteTimeUtc -ge $Cutoff -or
                                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                                !(Test-PlainPath $dir)) { $stats.Errors++; continue }
                            $item.Delete()
                            $stats.Deleted++
                            $stats.DeletedBytes += $size
                        }
                    }
                } catch { $stats.Errors++; Write-Verbose $_.Exception.Message }
            }
        } catch { $stats.Errors++; Write-Verbose $_.Exception.Message }
    }
    [pscustomobject]$stats
}

function Show-Status {
    $disk = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($windows))
    Write-Host ('Свободно на {0} {1:N2} ГиБ из {2:N2}' -f $disk.Name,($disk.AvailableFreeSpace/1GB),($disk.TotalSize/1GB))
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        Write-Host ('ОЗУ свободно {0:N2} ГиБ из {1:N2}' -f ($os.FreePhysicalMemory/1MB),($os.TotalVisibleMemorySize/1MB))
    } catch { Write-Verbose 'Статистика ОЗУ недоступна' }
    $disk.AvailableFreeSpace
}

$code = 0
$logging = $false
try {
    if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw 'Требуется Windows' }
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    $windows = [Environment]::GetFolderPath('Windows')
    if (!$local -or !$windows) { throw 'Не удалось определить системные пути' }
    $roots = @(Join-Path $local 'Temp')
    if ($SystemTemp) { $roots += Join-Path $windows 'Temp' }
    $execute = $Apply -and !$WhatIfPreference
    Write-Host 'Monthly Windows Cleaner 1.0.0 | mizantrosk (Tom Vyzov) × ChatGPT | t.me/mizantrosk'
    if ($execute -and ($SystemTemp -or $Dism -or $Sfc)) {
        $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
        if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Для выбранных операций требуется запуск от имени администратора'
        }
        if ([Environment]::Is64BitOperatingSystem -and ![Environment]::Is64BitProcess) {
            throw 'Запустите 64-разрядный PowerShell'
        }
    }
    if ($execute -and !$NoLog) {
        $log = Join-Path $local ('MonthlyCleaner-{0:yyyyMMdd-HHmmss}-{1}.log' -f (Get-Date),$PID)
        Start-Transcript -LiteralPath $log -NoClobber | Out-Null
        $logging = $true
        Write-Host "Журнал $log"
    }
    if (!$execute) { Write-Host 'ПРЕДПРОСМОТР — изменения отключены' -ForegroundColor Cyan }
    $before = Show-Status
    $cutoff = [datetime]::UtcNow.AddDays(-$Days)
    foreach ($root in $roots) {
        Write-Host "$root | старше $Days сут."
        if (![IO.Directory]::Exists($root)) { Write-Warning 'Папка отсутствует или недоступна'; $code=2; continue }
        $remove = $Apply -and $PSCmdlet.ShouldProcess($root,"Удалить файлы старше $Days сут.")
        $result = Invoke-TempSweep $root $cutoff $remove
        Write-Host ('Найдено {0} ({1:N2} МиБ) | удалено {2} ({3:N2} МиБ) | ссылки/пропуски {4} | ошибки {5}' -f
            $result.Candidates,($result.Bytes/1MB),$result.Deleted,($result.DeletedBytes/1MB),$result.Links,$result.Errors)
        if ($result.Errors) { $code=2 }
    }
    foreach ($task in @('EmptyRecycleBin','Dism','Sfc')) {
        if (!$PSBoundParameters[$task]) { continue }
        Write-Host "Выбрано $task"
        if (!$Apply -or !$PSCmdlet.ShouldProcess('Windows',$task)) { continue }
        try {
            if ($task -eq 'EmptyRecycleBin') {
                Clear-RecycleBin -Force -ErrorAction Stop
            } else {
                if ($task -eq 'Dism') {
                    & (Join-Path ([Environment]::SystemDirectory) 'Dism.exe') /Online /Cleanup-Image /StartComponentCleanup
                } else {
                    & (Join-Path ([Environment]::SystemDirectory) 'sfc.exe') /scannow
                }
                $rc = $LASTEXITCODE
                Write-Host "$task | код $rc"
                if ($rc -eq 3010) {
                    Write-Warning 'Требуется перезагрузка'
                    if (!$code) { $code=3010 }
                } elseif ($rc) { $code=2 }
            }
        } catch { Write-Warning $_.Exception.Message; $code=2 }
    }
    if ($execute) {
        $after = Show-Status
        Write-Host ('Изменение свободного места на системном диске {0:N2} МиБ' -f (($after-$before)/1MB))
    }
} catch { Write-Warning $_.Exception.Message; $code=1 }
finally { if ($logging) { Stop-Transcript | Out-Null } }
exit $code
