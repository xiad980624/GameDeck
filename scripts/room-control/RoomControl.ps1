#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Enter', 'Leave', 'Recover', 'Sync', 'Status')][string]$Action = 'Enter',
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.local.json'),
    [switch]$Interactive
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'RoomControl.Core.ps1')

function Read-RoomConfig {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw '缺少 config.local.json。请先复制 config.example.json 并填写本机配置。'
    }
    $config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($config.schemaVersion -ne 1) { throw '配置版本不支持。' }
    $address = $null
    if (-not [Net.IPAddress]::TryParse([string]$config.tvAddress, [ref]$address) -or
        $address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'tvAddress 必须是电视的 IPv4 地址。'
    }
    if ($config.tvPort -ne 6553) { throw '此版本只使用已验证的 TCL 6553 端口。' }
    if ($config.tvSourceId -ne 15) { throw '此版本只支持已验证的 Q9L Pro HDMI 1（编号 15）。' }
    if ([string]$config.monitorId -notmatch '^\\\\\.\\DISPLAY[1-9][0-9]*\\Monitor[0-9]+$') {
        throw 'monitorId 必须是完整的物理显示器名称，例如 \\.\DISPLAY1\Monitor1。'
    }
    foreach ($name in @('gameDeckPath', 'controlMyMonitorPath')) {
        $value = [string]$config.$name
        if ([string]::IsNullOrWhiteSpace($value) -or -not [IO.Path]::IsPathRooted($value) -or $value -match '["\r\n]') {
            throw ($name + ' 必须是有效的完整程序路径。')
        }
    }
    return $config
}

function Assert-RoomExecutable {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf) -or [IO.Path]::GetExtension($Path) -ine '.exe') {
        throw ('找不到程序：' + $Path)
    }
}

function Invoke-MonitorPower {
    param($Config, [ValidateSet(1, 4)][int]$Value)
    Assert-RoomExecutable $Config.controlMyMonitorPath
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Config.controlMyMonitorPath
    $info.Arguments = '/SetValue "' + $Config.monitorId + '" D6 ' + $Value
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        if (-not $process.WaitForExit(10000)) {
            try { $process.Kill() } catch { }
            throw 'ControlMyMonitor 执行超时。'
        }
        if ($process.ExitCode -ne 0) { throw ('ControlMyMonitor 返回错误：' + $process.ExitCode) }
    }
    finally { $process.Dispose() }
}

function Start-RoomGameDeck {
    param([string]$Path)
    Assert-RoomExecutable $Path
    $wanted = [IO.Path]::GetFullPath($Path)
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    foreach ($candidate in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
        try { if ([IO.Path]::GetFullPath($candidate.Path) -ieq $wanted) { return $candidate.Id } }
        catch { }
    }
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $wanted
    $info.WorkingDirectory = Split-Path -Parent $wanted
    $info.UseShellExecute = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        if ($process.WaitForExit(1500)) { throw 'GameDeck 启动后立即退出，已停止电视和关屏操作。' }
        try { [void]$process.WaitForInputIdle(5000) } catch { }
        return $process.Id
    }
    finally { $process.Dispose() }
}

function Read-TvStateChoice {
    Write-Host ''
    Write-Host '请按电视现在的实际状态选择（此操作只记录状态）：'
    Write-Host '  1 = 智能音箱模式，屏幕是黑的'
    Write-Host '  2 = 电视已经亮屏'
    Write-Host '  其他 = 取消'
    Write-Host '普通关机/断电不属于选项 1，请先用遥控器开机。'
    $answer = Read-Host '输入 1 或 2'
    if ($answer -eq '1') { return 'Speaker' }
    if ($answer -eq '2') { return 'On' }
    throw '已取消，没有发送电视控制指令。'
}

$lockStream = $null
$resultCode = 0
$logPath = $null
try {
    if ($env:OS -ne 'Windows_NT') { throw '此入口需要 Windows 10/11。' }
    $config = Read-RoomConfig -Path $ConfigPath
    $key = Get-RoomConfigKey -Config $config
    $stateDirectory = Join-Path $env:LOCALAPPDATA ('GameDeck\RoomControl\' + $key)
    [IO.Directory]::CreateDirectory($stateDirectory) | Out-Null
    $statePath = Join-Path $stateDirectory 'state.json'
    $logPath = Join-Path $stateDirectory 'room-control.log'
    try {
        $lockStream = [IO.File]::Open((Join-Path $stateDirectory 'operation.lock'),
            [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    }
    catch { throw '另一个切换操作正在进行，请等它完成后再试。' }

    $state = Read-RoomState -Path $statePath -ConfigKey $key
    if ($Action -eq 'Status') {
        Write-Host ('上次记录的电视状态：' + $state.tvExpectedState + '；模式：' + $state.mode)
        Write-Host '这是上次操作记录，不是电视实时状态。'
    }
    elseif ($Action -eq 'Sync') {
        if (-not $Interactive) { throw '同步状态需要加 -Interactive，由操作者确认电视当前画面。' }
        Set-RoomExpectedTvState -State $state -TvState (Read-TvStateChoice)
        Write-RoomState -Path $statePath -State $state
        Write-Host '已同步。现在可以使用进入客厅或返回书房。'
    }
    else {
        Assert-RoomExecutable $config.controlMyMonitorPath
        if ($Action -eq 'Enter') { Assert-RoomExecutable $config.gameDeckPath }
        if ($Action -eq 'Enter' -and $state.tvExpectedState -eq 'Unknown' -and $Interactive) {
            Set-RoomExpectedTvState -State $state -TvState (Read-TvStateChoice)
            Write-RoomState -Path $statePath -State $state
        }

        $context = @{ Connection = $null; GameProcessId = $null }
        $operations = @{
            Launch = { $context.GameProcessId = Start-RoomGameDeck -Path $config.gameDeckPath }
            Open = {
                $context.Connection = Open-TclConnection -Address $config.tvAddress -Port $config.tvPort
                try {
                    Send-TclMessage -Connection $context.Connection -Message '159>>1>>0'
                    Start-Sleep -Milliseconds 800
                }
                catch { Close-TclConnection $context.Connection; $context.Connection = $null; throw }
            }
            Close = { Close-TclConnection $context.Connection; $context.Connection = $null }
            Power = { Send-TclMessage -Connection $context.Connection -Message '149>>20' }
            Hdmi = {
                Send-TclMessage -Connection $context.Connection -Message (New-TclHdmiCommand -SourceId $config.tvSourceId)
            }
            Delay = { param($Milliseconds) Start-Sleep -Milliseconds $Milliseconds }
            Focus = {
                # Windows may deny foreground focus; this is best effort, never a display-layout change.
                $shell = $null
                try {
                    $shell = New-Object -ComObject WScript.Shell
                    [void]$shell.AppActivate([int]$context.GameProcessId)
                }
                catch { Write-Host 'GameDeck 已运行；若窗口未到前台，可手动切换一次。' }
                finally { if ($null -ne $shell) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) } }
            }
            Monitor = { param($Value) Invoke-MonitorPower -Config $config -Value $Value }
            Save = { param($Current) Write-RoomState -Path $statePath -State $Current }
            Log = { param($Message) Write-Host $Message }
        }
        Invoke-RoomMode -Action $Action -State $state -Operations $operations
    }
    Add-Content -LiteralPath $logPath -Encoding UTF8 -Value ((Get-Date -Format o) + ' ' + $Action + ' completed')
}
catch {
    $resultCode = 1
    Write-Host ('操作未完成：' + $_.Exception.Message) -ForegroundColor Red
    Write-Host '需要恢复主屏时，可以运行 Recover-Monitor.cmd。'
    if ($null -ne $logPath) {
        try { Add-Content -LiteralPath $logPath -Encoding UTF8 -Value ((Get-Date -Format o) + ' ' + $Action + ' failed: ' + $_.Exception.Message) }
        catch { }
    }
}
finally { if ($null -ne $lockStream) { $lockStream.Dispose() } }
exit $resultCode
