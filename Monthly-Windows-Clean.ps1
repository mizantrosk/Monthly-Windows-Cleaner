#requires -Version 5.1
<#
.SYNOPSIS
Monthly Windows Cleaner 1.0.1 — предварительная оценка и очистка Windows.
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
    $stats = [ordered]@{Path=$Root; Candidates=0; Bytes=0L; Deleted=0; DeletedBytes=0L; Links=0; Errors=0; Changed=0}
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Root)
    while ($pending.Count) {
        $dir = $pending.Pop()
        try {
            if (!(Test-PlainPath $dir)) { $stats.Links++; Write-Warning "Пропущен небезопасный или исчезнувший путь: $dir"; continue }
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
                                !(Test-PlainPath $dir)) { $stats.Changed++; Write-Warning "Файл изменился или исчез: $($item.FullName)"; continue }
                            $item.Delete()
                            $stats.Deleted++
                            $stats.DeletedBytes += $size
                        }
                    }
                } catch { $stats.Errors++; Write-Warning ("{0}: {1}" -f $item.FullName,$_.Exception.GetBaseException().Message) }
            }
        } catch { $stats.Errors++; Write-Warning ("{0}: {1}" -f $dir,$_.Exception.GetBaseException().Message) }
    }
    [pscustomobject]$stats
}

# Internal helpers run in their own scope; only the outer ShouldProcess may prompt.
function Start-CleanupLog([string]$Path) {
    $ConfirmPreference = 'None'
    Start-Transcript -LiteralPath $Path -NoClobber -Confirm:$false | Out-Null
}
function Stop-CleanupLog {
    $ConfirmPreference = 'None'
    Stop-Transcript | Out-Null
}

function Initialize-RecycleBinApi {
    $ConfirmPreference = 'None'
    if ('MonthlyCleaner.RecycleBin' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace MonthlyCleaner {
    public static class RecycleBin {
        [StructLayout(LayoutKind.Sequential, Pack = 8)]
        public struct Info {
            public uint Size;
            public long Bytes;
            public long Items;
        }
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int SHQueryRecycleBinW(string root, ref Info info);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int SHEmptyRecycleBinW(IntPtr hwnd, string root, uint flags);
        public static Info Query() {
            Info info = new Info();
            info.Size = (uint)Marshal.SizeOf(typeof(Info));
            int hr = SHQueryRecycleBinW(null, ref info);
            if (hr != 0) throw new COMException("SHQueryRecycleBin failed: 0x" + hr.ToString("X8"), hr);
            return info;
        }
        public static void Empty() {
            int hr = SHEmptyRecycleBinW(IntPtr.Zero, null, 7);
            if (hr != 0) throw new COMException("SHEmptyRecycleBin failed: 0x" + hr.ToString("X8"), hr);
        }
    }
}
'@
}
function Get-RecycleBinInfo {
    [MonthlyCleaner.RecycleBin]::Query()
}
function Clear-RecycleBinContents {
    [MonthlyCleaner.RecycleBin]::Empty()
}
function Invoke-RecycleBinCleanup {
    Initialize-RecycleBinApi
    $initial = Get-RecycleBinInfo
    if ($initial.Items -eq 0) {
        return [pscustomobject]@{Status='Empty'; BeforeItems=0L; BeforeBytes=0L; RemainingItems=0L}
    }
    $failure = $null
    try { Clear-RecycleBinContents } catch { $failure = $_ }
    $remaining = Get-RecycleBinInfo
    if ($null -ne $failure) { throw $failure }
    if ($remaining.Items -gt 0) { throw "Корзина не пуста после операции: $($remaining.Items) объектов" }
    [pscustomobject]@{Status='Cleared'; BeforeItems=$initial.Items; BeforeBytes=$initial.Bytes; RemainingItems=$remaining.Items}
}

function Show-Status {
    $ConfirmPreference = 'None'
    $WhatIfPreference = $false
    $disk = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($windows))
    Write-Host ('Свободно на {0} {1:N2} ГиБ из {2:N2}' -f $disk.Name,($disk.AvailableFreeSpace/1GB),($disk.TotalSize/1GB))
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        Write-Host ('ОЗУ свободно {0:N2} ГиБ из {1:N2}' -f ($os.FreePhysicalMemory/1MB),($os.TotalVisibleMemorySize/1MB))
    } catch { Write-Verbose ("Статистика ОЗУ недоступна: {0}" -f $_.Exception.GetBaseException().Message) }
    $disk.AvailableFreeSpace
}

$code = 0
$logging = $false
$timer = [Diagnostics.Stopwatch]::StartNew()
$totals = [ordered]@{Candidates=0; Bytes=0L; Deleted=0; DeletedBytes=0L; Links=0; Errors=0; Changed=0}
$operations = [ordered]@{}
$reboot = $false
try {
    if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw 'Требуется Windows' }
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    $windows = [Environment]::GetFolderPath('Windows')
    if (!$local -or !$windows) { throw 'Не удалось определить системные пути' }
    $roots = @(Join-Path $local 'Temp')
    if ($SystemTemp) { $roots += Join-Path $windows 'Temp' }
    $execute = $Apply -and !$WhatIfPreference
    Write-Host 'Monthly Windows Cleaner 1.0.1 | mizantrosk (Tom Vyzov) × ChatGPT | t.me/mizantrosk'
    if ($execute -and $EmptyRecycleBin -and ![Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) { throw 'Для Корзины запустите 64-разрядный PowerShell' }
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
        Start-CleanupLog $log
        $logging = $true
        Write-Host "Журнал $log"
    }
    if (!$execute) { Write-Host 'ПРЕДПРОСМОТР — изменения отключены' -ForegroundColor Cyan }
    $before = Show-Status
    $cutoff = [datetime]::UtcNow.AddDays(-$Days)
    foreach ($root in $roots) {
        Write-Host "$root | старше $Days сут."
        if (![IO.Directory]::Exists($root)) { Write-Warning "Папка отсутствует или недоступна: $root"; $operations[$root]='Unavailable'; $code=2; continue }
        $remove = $Apply -and $PSCmdlet.ShouldProcess($root,"Удалить файлы старше $Days сут.")
        if (!$remove) { $operations[$root]='Preview/Skipped' } else { $operations[$root]='OK' }
        $result = Invoke-TempSweep $root $cutoff $remove
        Write-Host ('Найдено {0} ({1:N2} МиБ) | удалено {2} ({3:N2} МиБ) | ссылки/пропуски {4} | ошибки {5}' -f
            $result.Candidates,($result.Bytes/1MB),$result.Deleted,($result.DeletedBytes/1MB),$result.Links,$result.Errors)
        foreach ($key in @($totals.Keys)) { $totals[$key] += $result.$key }
        if ($result.Errors) { $code=2; $operations[$root]='Partial' }
    }
    foreach ($task in @('EmptyRecycleBin','Dism','Sfc')) {
        if (!$PSBoundParameters[$task]) { continue }
        Write-Host "Выбрано $task"
        $action = switch ($task) { 'EmptyRecycleBin' { 'Безвозвратно очистить Корзину на всех дисках' } 'Dism' { 'Очистить хранилище компонентов DISM' } 'Sfc' { 'Проверить и восстановить системные файлы SFC' } }
        if (!$Apply -or !$PSCmdlet.ShouldProcess('Windows',$action)) { $operations[$task]='Preview/Skipped'; continue }
        $operations[$task]='OK'
        try {
            if ($task -eq 'EmptyRecycleBin') {
                $bin = Invoke-RecycleBinCleanup
                if ($bin.Status -eq 'Empty') {
                    Write-Host 'Корзина уже пуста.'
                    $operations[$task]='Empty'
                } else {
                    Write-Host ('Корзина очищена. До очистки: {0} объектов ({1:N2} МиБ)' -f $bin.BeforeItems,($bin.BeforeBytes/1MB))
                }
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
                    $reboot = $true
                    $operations[$task]='Reboot required'
                    if (!$code) { $code=3010 }
                } elseif ($rc) { $code=2; $operations[$task]="Exit $rc" }
            }
        } catch { Write-Warning ("{0}: {1}" -f $task,$_.Exception.GetBaseException().Message); $code=2; $operations[$task]='Failed' }
    }
    if ($execute) {
        $after = Show-Status
        Write-Host ('Изменение свободного места на системном диске {0:N2} МиБ' -f (($after-$before)/1MB))
    }
} catch { Write-Warning $_.Exception.Message; $code=1 }
finally {
    $timer.Stop()
    Write-Host '--- Итоги ---'
    Write-Host ('Temp: найдено {0} ({1:N2} МиБ); удалено {2} ({3:N2} МиБ); ссылки {4}; изменились {5}; ошибки {6}' -f
        $totals.Candidates,($totals.Bytes/1MB),$totals.Deleted,($totals.DeletedBytes/1MB),$totals.Links,$totals.Changed,$totals.Errors)
    foreach ($entry in $operations.GetEnumerator()) { Write-Host ('{0} | {1}' -f $entry.Key,$entry.Value) }
    if ($reboot) { Write-Warning 'Требуется перезагрузка.' }
    Write-Host ('Длительность {0:N1} сек. | Код операций {1}' -f $timer.Elapsed.TotalSeconds,$code)
    if ($logging) {
        try { Stop-CleanupLog } catch { Write-Warning $_.Exception.Message; if (!$code -or $code -eq 3010) { $code=2 } }
    }
}
exit $code
