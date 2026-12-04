Set-StrictMode -Version 2.0

# Protocol references (wire format, POWER=20, explicit Intent fields):
# https://github.com/DusKing1/ha-tcl-tv/blob/main/docs/protocol.md
# Q9L Pro HDMI 1 targetSourceId=15, verified in the user's hardware session:
# https://github.com/pengchujin/aerial-tv/issues/792
# TCast is an actuator only. Observation comes from a separate, verified feedback provider.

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
    # Scope the command journal to the controlled devices, not a remembered mode.
    $identity = @($Config.tvAddress, $Config.tvPort, $Config.monitorId, $Config.tvFeedback.deviceId) -join '|'
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity))
        return ([BitConverter]::ToString($digest)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function New-UnknownTvObservation {
    param([string]$Reason)
    return @{ screen = 'Unknown'; inputActive = $null; sourceId = $null; reason = $Reason }
}

function Read-RoomCommandJournal {
    param([string]$Path, [string]$ConfigKey)
    # This is an in-flight command fence, NEVER an observation of TV power.
    if (-not [IO.File]::Exists($Path)) { return @{ schemaVersion = 2; configKey = $ConfigKey; pendingToggle = $null } }
    try {
        $value = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        if ($value.schemaVersion -ne 2 -or $value.configKey -cne $ConfigKey) { throw 'Journal identity mismatch' }
        $pending = $null
        if ($null -ne $value.pendingToggle) {
            if ($value.pendingToggle.target -notin @('On', 'Speaker') -or
                [string]::IsNullOrWhiteSpace($value.pendingToggle.commandId)) { throw 'Invalid pending command' }
            $pending = @{ target = [string]$value.pendingToggle.target; commandId = [string]$value.pendingToggle.commandId }
        }
        return @{ schemaVersion = 2; configKey = $ConfigKey; pendingToggle = $pending }
    }
    catch { throw '电视指令记录损坏，无法排除上次电源键仍在执行。请保留记录排查；Recover 仍可恢复主屏。' }
}

function Write-RoomCommandJournal {
    param([string]$Path, [hashtable]$Journal)
    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $temporary = Join-Path $parent ([Guid]::NewGuid().ToString('N') + '.tmp')
    $backup = $temporary + '.bak'
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Journal | ConvertTo-Json -Depth 5))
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

function Get-RoomObservation {
    param([string]$Goal, [hashtable]$Operations)
    $monitor = & $Operations.ReadMonitor
    $game = @{ running = $false; windowReady = $false; foreground = $false; reason = '' }
    $tv = New-UnknownTvObservation '本步骤不需要读取电视。'
    # Recovery never contacts the TV. Leaving restores the desk before any TV I/O.
    if ($Goal -eq 'LivingRoom') {
        $game = & $Operations.ReadGame
        $tv = & $Operations.ReadTv
    }
    elseif ($Goal -eq 'Desk' -and $monitor.power -eq 'On') { $tv = & $Operations.ReadTv }
    return @{ monitor = $monitor; game = $game; tv = $tv }
}

function Get-RoomNextStep {
    param([string]$Goal, [hashtable]$Observed, [int]$SourceId = 15)
    if ($Goal -in @('Desk', 'Recover') -and $Observed.monitor.power -ne 'On') {
        # D6=1 is a discrete command: it is safe to restore even if readback failed.
        return @{ action = 'MonitorOn'; reason = '恢复书房主屏' }
    }
    if ($Goal -eq 'Recover') { return @{ action = 'Done'; reason = '主屏已读回开启' } }
    if ($Observed.tv.screen -eq 'Unknown') {
        return @{ action = 'Blocked'; reason = '电视实际屏幕状态未知：' + $Observed.tv.reason }
    }
    if ($Goal -eq 'Desk') {
        if ($Observed.tv.screen -eq 'On') { return @{ action = 'TvSpeaker'; reason = '电视进入音箱黑屏' } }
        return @{ action = 'Done'; reason = '主屏开启，电视为音箱黑屏' }
    }
    if ($Observed.monitor.power -eq 'Unknown') {
        return @{ action = 'Blocked'; reason = '主屏电源状态无法读回：' + $Observed.monitor.reason }
    }
    if (-not $Observed.game.running -and -not [string]::IsNullOrWhiteSpace($Observed.game.reason)) {
        return @{ action = 'Blocked'; reason = $Observed.game.reason }
    }
    if (-not $Observed.game.running) { return @{ action = 'Launch'; reason = '启动 GameDeck' } }
    if (-not $Observed.game.windowReady) { return @{ action = 'WaitWindow'; reason = '等待 GameDeck 窗口' } }
    if ($Observed.tv.screen -eq 'Speaker') { return @{ action = 'TvOn'; reason = '打开电视屏幕' } }
    if ($null -eq $Observed.tv.inputActive -or ($Observed.tv.inputActive -and $null -eq $Observed.tv.sourceId)) {
        return @{ action = 'Blocked'; reason = '尚未读到电视当前实际信源，不能确认 HDMI 1。' }
    }
    if (-not $Observed.tv.inputActive -or $Observed.tv.sourceId -ne $SourceId) {
        return @{ action = 'Hdmi'; reason = '切换到电脑的 HDMI 1' }
    }
    if (-not $Observed.game.foreground) { return @{ action = 'Focus'; reason = '将 GameDeck 窗口放到前台' } }
    if ($Observed.monitor.power -ne 'Off') { return @{ action = 'MonitorOff'; reason = '关闭书房主屏' } }
    return @{ action = 'Done'; reason = '电视亮屏并显示 HDMI 1，GameDeck 在前台，主屏关闭' }
}

function Test-RoomStepObserved {
    param([string]$Step, [hashtable]$Observed, [int]$SourceId)
    switch ($Step) {
        'MonitorOn' { return $Observed.monitor.power -eq 'On' }
        'MonitorOff' { return $Observed.monitor.power -eq 'Off' }
        'Launch' { return $Observed.game.running }
        'Focus' { return $Observed.game.running -and $Observed.game.windowReady -and $Observed.game.foreground }
        'TvOn' { return $Observed.tv.screen -eq 'On' }
        'TvSpeaker' { return $Observed.tv.screen -eq 'Speaker' }
        'Hdmi' { return $Observed.tv.screen -eq 'On' -and $Observed.tv.inputActive -eq $true -and $Observed.tv.sourceId -eq $SourceId }
    }
    return $false
}

function Invoke-RoomGoal {
    param(
        [ValidateSet('LivingRoom', 'Desk', 'Recover')][string]$Goal,
        [hashtable]$Operations,
        [hashtable]$Journal,
        [int]$SourceId = 15,
        [ValidateRange(1000, 120000)][int]$TimeoutMs = 45000,
        [ValidateRange(100, 2000)][int]$PollMs = 500
    )
    $deadline = (& $Operations.Clock) + $TimeoutMs
    $attempted = @{}
    $waitingFor = $null
    $stepDeadline = 0
    $stable = 0
    $doneSamples = 0
    $candidateAction = ''
    $pendingSamples = 0
    $pendingDeadline = 0
    $hasPendingDeadline = $false
    $last = $null
    $phase = 'Observing'
    try {
        while ((& $Operations.Clock) -lt $deadline) {
            $last = Get-RoomObservation $Goal $Operations
            # Reads can take time; never issue a write after the overall deadline.
            if ((& $Operations.Clock) -ge $deadline) { break }
            if ($null -ne $waitingFor) {
                $phase = 'Verifying'
                if (Test-RoomStepObserved $waitingFor $last $SourceId) { $stable++ } else { $stable = 0 }
                if ($stable -ge 2) {
                    if ($waitingFor -in @('TvOn', 'TvSpeaker')) {
                        $Journal.pendingToggle = $null
                        & $Operations.SaveJournal $Journal
                    }
                    $waitingFor = $null
                    $stable = 0
                }
                elseif ((& $Operations.Clock) -ge $stepDeadline) {
                    throw ('动作 ' + $waitingFor + ' 已发出，但实际状态没有确认到位；不会重复发送。')
                }
                else { & $Operations.Delay $PollMs; continue }
            }

            $next = Get-RoomNextStep $Goal $last $SourceId
            # After a crash/timeout, a previous toggle may still arrive. This fence is
            # cleared ONLY by two fresh readings of its target, not by elapsed time.
            # Desk recovery always precedes resolving the fence.
            if ($Goal -ne 'Recover' -and $null -ne $Journal.pendingToggle -and $next.action -ne 'MonitorOn') {
                if (-not $hasPendingDeadline) { $pendingDeadline = (& $Operations.Clock) + 12000; $hasPendingDeadline = $true }
                if ($last.tv.screen -eq $Journal.pendingToggle.target) { $pendingSamples++ } else { $pendingSamples = 0 }
                if ($pendingSamples -ge 2) {
                    $Journal.pendingToggle = $null
                    & $Operations.SaveJournal $Journal
                }
                elseif ((& $Operations.Clock) -ge $pendingDeadline) {
                    $phase = 'Blocked'
                    throw '上次电视电源键的结果仍未确认；保留待确认记录，不再发送电源键。'
                }
                else { & $Operations.Delay $PollMs; continue }
            }
            $phase = 'Observing'
            if ($next.action -eq 'Blocked') { $phase = 'Blocked'; throw $next.reason }
            if ($next.action -eq 'Done') {
                $doneSamples++
                if ($doneSamples -ge 2) {
                    return @{ status = 'Converged'; goal = $Goal; observed = $last; reason = $next.reason }
                }
                & $Operations.Delay $PollMs
                continue
            }
            $doneSamples = 0
            if ($next.action -eq 'WaitWindow') { $candidateAction = ''; & $Operations.Delay $PollMs; continue }
            # A changing observation must not immediately authorize a power toggle
            # or shut down the last usable screen. Read twice before either action.
            if ($next.action -in @('TvOn', 'TvSpeaker', 'MonitorOff')) {
                if ($candidateAction -ne $next.action) {
                    $candidateAction = $next.action
                    & $Operations.Delay $PollMs
                    continue
                }
            }
            else { $candidateAction = '' }
            if ($attempted.ContainsKey($next.action)) {
                throw ('状态再次发生变化：' + $next.reason + '；停止本次操作，避免反复切换。')
            }
            if ($next.action -in @('TvOn', 'TvSpeaker', 'Hdmi')) {
                & $Operations.PrepareTv
                # Handshake or another controller could have changed the state since
                # the plan. Re-read after preparing the connection, then re-plan.
                $last = Get-RoomObservation $Goal $Operations
                $fresh = Get-RoomNextStep $Goal $last $SourceId
                if ($fresh.action -ne $next.action) { $candidateAction = ''; continue }
            }
            if ((& $Operations.Clock) -ge $deadline) { break }
            $phase = 'Applying'
            & $Operations.Log $next.reason
            $attempted[$next.action] = $true
            switch ($next.action) {
                'MonitorOn' { & $Operations.SetMonitor 1 }
                'MonitorOff' { & $Operations.SetMonitor 4 }
                'Launch' { & $Operations.Launch }
                'Focus' { & $Operations.Focus }
                { $_ -in @('TvOn', 'TvSpeaker') } {
                    if ($attempted.ContainsKey('PowerToggle')) { throw '本次操作已经发过一次电源键，拒绝再次切换。' }
                    $attempted.PowerToggle = $true
                    $target = if ($next.action -eq 'TvOn') { 'On' } else { 'Speaker' }
                    $Journal.pendingToggle = @{ target = $target; commandId = [Guid]::NewGuid().ToString('N') }
                    & $Operations.SaveJournal $Journal
                    if ((& $Operations.Clock) -ge $deadline) { throw '写入待确认指令后已超时，没有发送电源键。' }
                    & $Operations.Power
                }
                'Hdmi' { & $Operations.Hdmi }
            }
            $waitingFor = $next.action
            $stepDeadline = [Math]::Min($deadline, ((& $Operations.Clock) + 12000))
            & $Operations.Delay $PollMs
        }
        throw '等待实际状态到位超时，本次操作未完成。'
    }
    catch {
        $failure = $_.Exception.Message
        $status = if ($phase -eq 'Blocked') { 'Blocked' } else { 'Failed' }
        if ($Goal -eq 'LivingRoom') {
            # Failure recovery is a discrete monitor-on command, never a TV toggle.
            try {
                $monitor = & $Operations.ReadMonitor
                if ($monitor.power -ne 'On') { & $Operations.SetMonitor 1 }
                $recovered = $false
                for ($i = 0; $i -lt 4; $i++) {
                    if ((& $Operations.ReadMonitor).power -eq 'On') { $recovered = $true; break }
                    & $Operations.Delay $PollMs
                }
                if (-not $recovered) { $failure += '；已尝试恢复主屏，但无法确认恢复结果。' }
            }
            catch { $failure += '；恢复主屏失败：' + $_.Exception.Message }
        }
        return @{ status = $status; goal = $Goal; observed = $last; reason = $failure }
    }
    finally { & $Operations.CloseTv }
}
