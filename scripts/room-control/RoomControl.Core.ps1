Set-StrictMode -Version 2.0

# Protocol references (wire format, POWER=20, explicit Intent fields):
# https://github.com/DusKing1/ha-tcl-tv/blob/main/docs/protocol.md
# Q9L Pro HDMI 1 targetSourceId=15, verified in the user's hardware session:
# https://github.com/pengchujin/aerial-tv/issues/792
# No native screen-state readback is available in this implementation.

function New-TclFrame {
    param([Parameter(Mandatory = $true)][string]$Message)
    $body = [Text.Encoding]::UTF8.GetBytes($Message)
    $length = [Net.IPAddress]::HostToNetworkOrder([int]$body.Length)
    [byte[]]$frame = [BitConverter]::GetBytes($length) + $body
    return ,$frame
}

function New-TclHdmiCommand {
    param([ValidateRange(1, 255)][int]$SourceId)
    $intent = @{
        action = 'android.intent.action.MAIN'
        category = $null
        component = @{ pkg = 'com.tcl.tv'; cls = 'com.tcl.tv.TVActivity' }
        extraList = @(
            @{ type = 1; key = 'targetSourceId'; value = [string]$SourceId }
            @{ type = 0; key = 'referer'; value = 'com.tcl.settings.module_source' }
        )
        flagList = @(268435456)
        launchType = 1
    } | ConvertTo-Json -Depth 6 -Compress
    return '263>>1>>' + $intent
}

function Open-TclConnection {
    param(
        [Parameter(Mandatory = $true)][string]$Address,
        [ValidateRange(1, 65535)][int]$Port = 6553,
        [ValidateRange(100, 30000)][int]$TimeoutMs = 5000
    )
    $client = New-Object Net.Sockets.TcpClient
    try {
        $pending = $client.ConnectAsync($Address, $Port)
        if (-not $pending.Wait($TimeoutMs)) { throw '连接电视超时。请确认电视处于智能音箱模式或已经亮屏。' }
        $client.NoDelay = $true
        $stream = $client.GetStream()
        $stream.WriteTimeout = $TimeoutMs
        return @{ Client = $client; Stream = $stream }
    }
    catch {
        $client.Close()
        throw
    }
}

function Send-TclMessage {
    param([hashtable]$Connection, [string]$Message)
    $frame = New-TclFrame -Message $Message
    $Connection.Stream.Write($frame, 0, $frame.Length)
    # A successful write is NOT a TV power-state acknowledgement.
}

function Close-TclConnection {
    param($Connection)
    if ($null -ne $Connection) { $Connection.Client.Close() }
}

function Get-RoomConfigKey {
    param($Config)
    # A changed TV / physical monitor must not inherit another device's toggle state.
    $identity = @($Config.tvAddress, $Config.tvPort, $Config.tvSourceId, $Config.monitorId) -join '|'
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity))
        return ([BitConverter]::ToString($digest)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function New-RoomState {
    param([string]$ConfigKey)
    return @{
        schemaVersion = 1
        configKey = $ConfigKey
        tvExpectedState = 'Unknown'
        mode = 'Unknown'
    }
}

function Read-RoomState {
    param([string]$Path, [string]$ConfigKey)
    $fresh = New-RoomState -ConfigKey $ConfigKey
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $fresh }
    try {
        $saved = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.schemaVersion -ne 1 -or $saved.configKey -ne $ConfigKey) { return $fresh }
        if ($saved.tvExpectedState -notin @('Unknown', 'Speaker', 'On')) { return $fresh }
        if ($saved.mode -notin @('Unknown', 'LivingRoom', 'Desk')) { return $fresh }
        $fresh.tvExpectedState = $saved.tvExpectedState
        $fresh.mode = $saved.mode
        return $fresh
    }
    catch {
        # Corruption / an interrupted write must never guess whether to toggle power.
        return $fresh
    }
}

function Write-RoomState {
    param([string]$Path, [hashtable]$State)
    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $temporary = Join-Path $parent ([Guid]::NewGuid().ToString('N') + '.tmp')
    $backup = $temporary + '.bak'
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($State | ConvertTo-Json -Depth 4))
        $file = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $file.Write($bytes, 0, $bytes.Length); $file.Flush($true) }
        finally { $file.Dispose() }
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, $backup) }
        else { [IO.File]::Move($temporary, $Path) }
    }
    finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
        if ([IO.File]::Exists($backup)) { [IO.File]::Delete($backup) }
    }
}

function Set-RoomExpectedTvState {
    param([hashtable]$State, [ValidateSet('Speaker', 'On')][string]$TvState)
    $State.tvExpectedState = $TvState
    $State.mode = 'Unknown'
}

function Invoke-RoomMode {
    param(
        [ValidateSet('Enter', 'Leave', 'Recover')][string]$Action,
        [hashtable]$State,
        [hashtable]$Operations
    )
    # The operations are injected so failure/order tests never operate real hardware.
    if ($Action -eq 'Recover') {
        & $Operations.Monitor 1
        & $Operations.Log '已发送主屏恢复指令。电视和正在运行的游戏保持原样。'
        return
    }

    $connectionOpened = $false
    try {
        if ($Action -eq 'Leave') {
            # Restore the desk BEFORE attempting a network request or TV toggle.
            & $Operations.Monitor 1
        }
        if ($State.tvExpectedState -eq 'Unknown') {
            throw '电视当前状态未确认。请运行 Sync-TV-State.cmd，按实际画面同步后再试。'
        }

        if ($Action -eq 'Enter') {
            & $Operations.Launch
            & $Operations.Open
            $connectionOpened = $true
            if ($State.tvExpectedState -eq 'Speaker') {
                # Record uncertainty BEFORE writing the toggle. Never blindly retry it.
                $State.tvExpectedState = 'Unknown'
                $State.mode = 'Unknown'
                & $Operations.Save $State
                & $Operations.Power
                $State.tvExpectedState = 'On'
                & $Operations.Save $State
                & $Operations.Delay 2000
            }
            & $Operations.Hdmi
            & $Operations.Delay 1500
            & $Operations.Focus
            & $Operations.Monitor 4
            $State.mode = 'LivingRoom'
            & $Operations.Save $State
            & $Operations.Log '客厅模式指令已执行：GameDeck、HDMI 1、主屏关闭。电视实际画面请以实机为准。'
        }
        else {
            if ($State.tvExpectedState -eq 'On') {
                & $Operations.Open
                $connectionOpened = $true
                $State.tvExpectedState = 'Unknown'
                $State.mode = 'Unknown'
                & $Operations.Save $State
                & $Operations.Power
                & $Operations.Delay 1000
                $State.tvExpectedState = 'Speaker'
            }
            $State.mode = 'Desk'
            & $Operations.Save $State
            & $Operations.Log '书房模式指令已执行：主屏开启，电视按已配置的智能音箱模式处理。'
        }
    }
    catch {
        $failure = $_.Exception.Message
        if ($Action -eq 'Enter') {
            try { & $Operations.Monitor 1 }
            catch { $failure += '；主屏恢复也失败：' + $_.Exception.Message }
        }
        throw $failure
    }
    finally {
        if ($connectionOpened) { & $Operations.Close }
    }
}
