#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Enter', 'Leave', 'Recover', 'Status', 'ValidateConfig')][string]$Action = 'Status',
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.local.json')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'RoomControl.Core.ps1')
. (Join-Path $PSScriptRoot 'RoomControl.Feedback.ps1')
. (Join-Path $PSScriptRoot 'RoomControl.Windows.ps1')

$lockStream = $null
$resultCode = 0
$logPath = $null
$context = @{ Connection = $null }
try {
    $config = Read-RoomConfig $ConfigPath
    if ($Action -eq 'ValidateConfig') {
        Write-Host '配置格式有效；未读取设备，未发送任何控制指令。'
        exit 0
    }
    if ($env:OS -ne 'Windows_NT') { throw '设备操作入口需要 Windows 10/11。' }
    $key = Get-RoomConfigKey $config
    $rootDirectory = Join-Path $env:LOCALAPPDATA 'GameDeck\RoomControl'
    $stateDirectory = Join-Path $rootDirectory $key
    [IO.Directory]::CreateDirectory($stateDirectory) | Out-Null
    $journalPath = Join-Path $stateDirectory 'commands.json'
    $logPath = Join-Path $stateDirectory 'room-control.log'
    try {
        # One PC-wide user lock, even if callers pass different configuration files.
        $lockStream = [IO.File]::Open((Join-Path $rootDirectory 'operation.lock'),
            [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    }
    catch { throw '另一个操作正在进行；本次没有排队，也没有发送控制指令。' }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $operations = @{
        ReadMonitor = { Get-RoomMonitorObservation $config }
        ReadGame = { Get-RoomGameObservation $config.gameDeckPath }
        ReadTv = { Get-RoomTvObservation $config }
        SetMonitor = { param($Value) Set-RoomMonitorPower $config $Value }
        Launch = { Start-RoomGameDeck $config.gameDeckPath }
        Focus = { Set-RoomGameForeground $config.gameDeckPath }
        PrepareTv = {
            if ($null -ne $context.Connection) { return }
            $context.Connection = Open-TclConnection $config.tvAddress $config.tvPort 2000
            try {
                Send-TclMessage $context.Connection '159>>1>>0'
                Start-Sleep -Milliseconds 800
            }
            catch { Close-TclConnection $context.Connection; $context.Connection = $null; throw }
        }
        CloseTv = { Close-TclConnection $context.Connection; $context.Connection = $null }
        Power = { Send-TclMessage $context.Connection '149>>20' }
        Hdmi = { Send-TclMessage $context.Connection (New-TclHdmiCommand $config.tvSourceId) }
        SaveJournal = { param($Journal) Write-RoomCommandJournal $journalPath $Journal }
        Clock = { $timer.ElapsedMilliseconds }
        Delay = { param($Milliseconds) Start-Sleep -Milliseconds $Milliseconds }
        Log = { param($Message) Write-Host $Message }
    }
    if ($Action -eq 'Status') {
        # Status really observes now. ValidateConfig is the explicitly offline action.
        $observed = Get-RoomObservation LivingRoom $operations
        $plan = Get-RoomNextStep LivingRoom $observed $config.tvSourceId
        @{ observation = $observed; nextForLivingRoom = $plan } | ConvertTo-Json -Depth 6 | Write-Host
        if ($observed.tv.screen -eq 'Unknown' -or $observed.monitor.power -eq 'Unknown') { $resultCode = 2 }
    }
    else {
        $goal = @{ Enter = 'LivingRoom'; Leave = 'Desk'; Recover = 'Recover' }[$Action]
        # Restore the desk even if the pending-command file is corrupt/unreadable.
        if ($Action -in @('Leave', 'Recover')) {
            $recovery = Invoke-RoomGoal Recover $operations @{} $config.tvSourceId
            if ($recovery.status -ne 'Converged') { throw $recovery.reason }
        }
        if ($Action -eq 'Recover') { $result = $recovery }
        else {
            try { $journal = Read-RoomCommandJournal $journalPath $key }
            catch {
                $journalError = $_.Exception.Message
                $recovery = Invoke-RoomGoal Recover $operations @{} $config.tvSourceId
                if ($recovery.status -ne 'Converged') { $journalError += '；主屏恢复失败：' + $recovery.reason }
                throw $journalError
            }
            $result = Invoke-RoomGoal $goal $operations $journal $config.tvSourceId
        }
        Write-Host ($result.status + '：' + $result.reason)
        if ($result.status -eq 'Blocked') { $resultCode = 2 }
        elseif ($result.status -ne 'Converged') { $resultCode = 1 }
        # This receipt is for diagnosis only. No control path reads it as device state.
        $receipt = @{ at = (Get-Date -Format o); action = $Action; result = $result }
        Add-Content -LiteralPath $logPath -Encoding UTF8 -Value ($receipt | ConvertTo-Json -Depth 8 -Compress)
    }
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
finally {
    Close-TclConnection $context.Connection
    if ($null -ne $lockStream) { $lockStream.Dispose() }
}
exit $resultCode
