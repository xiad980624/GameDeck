#requires -Version 5.1
# Offline fixtures / localhost only. Deliberately not run during the 2026-12-04 development session.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'scripts/room-control/RoomControl.Core.ps1')
. (Join-Path $root 'scripts/room-control/RoomControl.Feedback.ps1')
. (Join-Path $root 'scripts/room-control/RoomControl.Windows.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Assert-Throws {
    param([scriptblock]$Operation)
    $thrown = $false
    try { & $Operation } catch { $thrown = $true }
    Assert-True $thrown 'Expected failure'
}
function New-TestRig {
    $rig = @{
        Monitor = 'On'; Screen = 'Speaker'; InputActive = $false; SourceId = $null
        Running = $false; WindowReady = $false; Foreground = $false
        Time = 0; Events = (New-Object 'Collections.Generic.List[string]')
        Ignore = ''; Fail = ''; AfterPrepare = $null; AfterMonitorOff = $null
        Journal = @{ schemaVersion = 2; configKey = 'test'; pendingToggle = $null }
        SavedPending = $null
    }
    $rig.Operations = @{
        ReadMonitor = {
            $rig.Events.Add('ReadMonitor')
            return @{ power = $rig.Monitor; reason = 'fixture' }
        }.GetNewClosure()
        ReadGame = {
            $rig.Events.Add('ReadGame')
            return @{ running = $rig.Running; windowReady = $rig.WindowReady; foreground = $rig.Foreground; reason = '' }
        }.GetNewClosure()
        ReadTv = {
            $rig.Events.Add('ReadTv')
            return @{ screen = $rig.Screen; inputActive = $rig.InputActive; sourceId = $rig.SourceId; reason = 'fixture' }
        }.GetNewClosure()
        SetMonitor = {
            param($Value)
            $rig.Events.Add('Monitor:' + $Value)
            if ($rig.Fail -eq ('Monitor:' + $Value)) { throw 'Monitor command failed' }
            if ($rig.Ignore -ne ('Monitor:' + $Value)) { $rig.Monitor = if ($Value -eq 1) { 'On' } else { 'Off' } }
            if ($Value -eq 4 -and $null -ne $rig.AfterMonitorOff) { & $rig.AfterMonitorOff }
        }.GetNewClosure()
        Launch = {
            $rig.Events.Add('Launch')
            if ($rig.Fail -eq 'Launch') { throw 'Launch failed' }
            if ($rig.Ignore -ne 'Launch') { $rig.Running = $true; $rig.WindowReady = $true }
        }.GetNewClosure()
        Focus = { $rig.Events.Add('Focus'); if ($rig.Ignore -ne 'Focus') { $rig.Foreground = $true } }.GetNewClosure()
        PrepareTv = {
            $rig.Events.Add('PrepareTv')
            if ($rig.Fail -eq 'PrepareTv') { throw 'Connection failed' }
            if ($null -ne $rig.AfterPrepare) { & $rig.AfterPrepare }
        }.GetNewClosure()
        CloseTv = { $rig.Events.Add('CloseTv') }.GetNewClosure()
        Power = {
            $rig.Events.Add('Power')
            if ($rig.Fail -eq 'Power') { throw 'Ambiguous write failure' }
            if ($rig.Ignore -ne 'Power') { $rig.Screen = if ($rig.Screen -eq 'On') { 'Speaker' } else { 'On' } }
        }.GetNewClosure()
        Hdmi = {
            $rig.Events.Add('Hdmi')
            if ($rig.Ignore -ne 'Hdmi') { $rig.InputActive = $true; $rig.SourceId = 15 }
        }.GetNewClosure()
        SaveJournal = {
            param($Journal)
            $rig.Events.Add('SaveJournal')
            if ($rig.Fail -eq 'SaveJournal') { throw 'Disk failure' }
            $rig.SavedPending = $Journal.pendingToggle
        }.GetNewClosure()
        Clock = { $rig.Time }.GetNewClosure()
        Delay = { param($Ms) $rig.Time += $Ms }.GetNewClosure()
        Log = { param($Message) }
    }
    return $rig
}
function Invoke-TestGoal {
    param($Rig, [string]$Goal = 'LivingRoom')
    return Invoke-RoomGoal $Goal $Rig.Operations $Rig.Journal 15
}
function Set-AlreadyLiving {
    param($Rig)
    $Rig.Screen = 'On'; $Rig.InputActive = $true; $Rig.SourceId = 15
    $Rig.Monitor = 'Off'; $Rig.Running = $true; $Rig.WindowReady = $true; $Rig.Foreground = $true
}
function Assert-Converged {
    param($Result)
    Assert-True ($Result.status -eq 'Converged') $Result.reason
}
function Assert-NoControlWrites {
    param($Rig)
    $writes = @($Rig.Events | Where-Object { $_ -match '^(Power|Hdmi|Launch|Focus|Monitor:)' })
    Assert-True ($writes.Count -eq 0) ('Unexpected writes: ' + ($writes -join ','))
}

$cases = [ordered]@{}
$cases['already at target only reads; repeats do not toggle or refocus'] = {
    $rig = New-TestRig
    Set-AlreadyLiving $rig
    Assert-Converged (Invoke-TestGoal $rig)
    Assert-Converged (Invoke-TestGoal $rig)
    Assert-NoControlWrites $rig
}
$cases['enter converges in verified steps and only then switches monitor off'] = {
    $rig = New-TestRig
    Assert-Converged (Invoke-TestGoal $rig)
    $writes = @($rig.Events | Where-Object { $_ -match '^(Power|Hdmi|Launch|Focus|Monitor:)' })
    Assert-True (($writes -join ',') -eq 'Launch,Power,Hdmi,Focus,Monitor:4') 'Wrong command order'
    Assert-True ($rig.Events.IndexOf('SaveJournal') -lt $rig.Events.IndexOf('Power')) 'Toggle was not fenced before send'
    Assert-True ($null -eq $rig.Journal.pendingToggle) 'Observed toggle target did not clear fence'
    $rig.Events.Clear()
    Assert-Converged (Invoke-TestGoal $rig)
    Assert-NoControlWrites $rig
}
$cases['manual changes between runs are read and repaired without a sync step'] = {
    $rig = New-TestRig
    Assert-Converged (Invoke-TestGoal $rig)
    $rig.Screen = 'Speaker'; $rig.Monitor = 'On'; $rig.Foreground = $false
    $rig.Events.Clear()
    Assert-Converged (Invoke-TestGoal $rig)
    Assert-True ($rig.Events.Contains('Power')) 'External TV change was ignored'
    Assert-True (-not $rig.Events.Contains('Launch')) 'Existing process was relaunched'
    Assert-True (-not $rig.Events.Contains('Hdmi')) 'Unchanged input was switched again'
}
$cases['leave restores and reads back monitor before any TV observation or toggle'] = {
    $rig = New-TestRig
    Set-AlreadyLiving $rig
    Assert-Converged (Invoke-TestGoal $rig Desk)
    Assert-True ($rig.Events.IndexOf('Monitor:1') -lt $rig.Events.IndexOf('ReadTv')) 'TV was queried before desk recovery'
    Assert-True ($rig.Screen -eq 'Speaker' -and $rig.Monitor -eq 'On') 'Wrong desk target'
    $rig.Events.Clear()
    Assert-Converged (Invoke-TestGoal $rig Desk)
    Assert-NoControlWrites $rig
}
$cases['recover needs neither TV nor app nor pending command state'] = {
    $rig = New-TestRig
    $rig.Screen = 'Unknown'; $rig.Monitor = 'Unknown'
    Assert-Converged (Invoke-TestGoal $rig Recover)
    Assert-True (-not $rig.Events.Contains('ReadTv') -and -not $rig.Events.Contains('ReadGame')) 'Recovery depended on TV/app'
    Assert-True (-not $rig.Events.Contains('Power')) 'Recovery toggled TV'
}
$cases['unknown TV feedback blocks power and monitor-off, and restores dark desk'] = {
    $rig = New-TestRig
    $rig.Screen = 'Unknown'; $rig.Monitor = 'Off'
    $result = Invoke-TestGoal $rig
    Assert-True ($result.status -eq 'Blocked') 'Unknown feedback must block'
    Assert-True ($rig.Monitor -eq 'On') 'Desk was not recovered'
    Assert-True (-not $rig.Events.Contains('Power') -and -not $rig.Events.Contains('Monitor:4')) 'Unknown TV authorized a destructive transition'
}
$cases['input must be active, not just the last selected HDMI port'] = {
    $rig = New-TestRig
    Set-AlreadyLiving $rig
    $rig.InputActive = $false; $rig.Monitor = 'On'
    Assert-Converged (Invoke-TestGoal $rig)
    Assert-True ($rig.Events.Contains('Hdmi')) 'Home screen with remembered HDMI was treated as active HDMI'
    $rig = New-TestRig
    Set-AlreadyLiving $rig
    $rig.InputActive = $null; $rig.Monitor = 'On'
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Blocked') 'Unknown active input was accepted'
    Assert-True (-not $rig.Events.Contains('Monitor:4')) 'Monitor was closed with unknown input'
}
$cases['network write success without observed power change never succeeds or retries'] = {
    $rig = New-TestRig
    $rig.Ignore = 'Power'
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Failed') 'Unobserved power write succeeded'
    Assert-True ($null -ne $rig.SavedPending) 'Pending toggle was lost'
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Blocked') 'Ambiguous old toggle was retried'
    Assert-True (@($rig.Events | Where-Object { $_ -eq 'Power' }).Count -eq 1) 'Power was repeated'
    $rig.Screen = 'On'; $rig.Ignore = ''
    Assert-Converged (Invoke-TestGoal $rig)
    Assert-True (@($rig.Events | Where-Object { $_ -eq 'Power' }).Count -eq 1) 'Observed completion still resent power'
}
$cases['failed durable command fence prevents sending the power toggle'] = {
    $rig = New-TestRig
    $rig.Fail = 'SaveJournal'
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Failed') 'Journal failure succeeded'
    Assert-True (-not $rig.Events.Contains('Power')) 'Power sent without durable fence'
}
$cases['ambiguous TCP write failure retains pending toggle'] = {
    $rig = New-TestRig
    $rig.Fail = 'Power'
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Failed') 'Write failure succeeded'
    Assert-True ($rig.SavedPending.target -eq 'On') 'Ambiguous write was not fenced'
}
$cases['remote changes during handshake cause re-planning instead of blind toggle'] = {
    $rig = New-TestRig
    $rig.AfterPrepare = { $rig.Screen = 'On' }.GetNewClosure()
    Assert-Converged (Invoke-TestGoal $rig)
    Assert-True (-not $rig.Events.Contains('Power')) 'Stale pre-handshake state toggled an on TV'
}
$cases['HDMI or focus acknowledgement alone cannot authorize monitor-off'] = {
    foreach ($ignored in @('Hdmi', 'Focus')) {
        $rig = New-TestRig
        $rig.Ignore = $ignored
        Assert-True ((Invoke-TestGoal $rig).status -eq 'Failed') 'Unobserved input/focus change succeeded'
        Assert-True (-not $rig.Events.Contains('Monitor:4')) 'Unverified readiness turned monitor off'
    }
}
$cases['window-less running app times out without waking TV'] = {
    $rig = New-TestRig
    $rig.Running = $true
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Failed') 'No window was accepted'
    Assert-True (-not $rig.Events.Contains('Power') -and -not $rig.Events.Contains('Launch')) 'Window wait toggled TV or duplicated app'
}
$cases['monitor readback failure after switch-off triggers recovery'] = {
    $rig = New-TestRig
    $rig.AfterMonitorOff = { $rig.Monitor = 'Unknown' }.GetNewClosure()
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Failed') 'Missing D6 readback was accepted'
    Assert-True ($rig.Monitor -eq 'On') 'Monitor was not recovered'
}
$cases['failed desk recovery never powers down the TV'] = {
    $rig = New-TestRig
    Set-AlreadyLiving $rig
    $rig.Ignore = 'Monitor:1'
    Assert-True ((Invoke-TestGoal $rig Desk).status -eq 'Failed') 'Failed monitor recovery succeeded'
    Assert-True (-not $rig.Events.Contains('Power')) 'TV powered down before confirmed recovery'
}
$cases['external state interference does not create an endless toggle loop'] = {
    $rig = New-TestRig
    $rig.AfterMonitorOff = { $rig.Screen = 'Speaker' }.GetNewClosure()
    Assert-True ((Invoke-TestGoal $rig).status -eq 'Failed') 'External interference was hidden'
    Assert-True (@($rig.Events | Where-Object { $_ -eq 'Power' }).Count -eq 1) 'Controller fought remote by toggling again'
    Assert-True ($rig.Monitor -eq 'On') 'Interference left desk black'
}
$cases['command fence survives restart and corruption never invents state'] = {
    $directory = Join-Path ([IO.Path]::GetTempPath()) ('gamedeck-room-test-' + [Guid]::NewGuid().ToString('N'))
    $path = Join-Path $directory 'commands.json'
    try {
        $journal = Read-RoomCommandJournal $path 'one'
        Assert-True ($null -eq $journal.pendingToggle) 'New journal invented a pending command'
        $journal.pendingToggle = @{ target = 'On'; commandId = 'example' }
        Write-RoomCommandJournal $path $journal
        Assert-True ((Read-RoomCommandJournal $path 'one').pendingToggle.target -eq 'On') 'Fence was lost'
        $journal.pendingToggle = $null
        Write-RoomCommandJournal $path $journal
        Assert-True ($null -eq (Read-RoomCommandJournal $path 'one').pendingToggle) 'Atomic replacement failed'
        Assert-Throws { Read-RoomCommandJournal $path 'two' }
        [IO.File]::WriteAllText($path, '{truncated')
        Assert-Throws { Read-RoomCommandJournal $path 'one' }
    }
    finally { if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force } }
}
$cases['stale, replayed, wrong-device or malformed feedback stays Unknown'] = {
    $valid = '{"schemaVersion":1,"requestId":"nonce","deviceId":"tv-one","sampleAgeMs":0,"screen":"On","inputActive":true,"sourceId":15,"screenEvidence":"live panel sensor","inputEvidence":"live active source"}'
    $value = $valid | ConvertFrom-Json
    Assert-True ((ConvertFrom-RoomTvFeedback $value nonce tv-one 100).screen -eq 'On') 'Fresh feedback rejected'
    foreach ($field in @('requestId', 'deviceId', 'sampleAgeMs', 'inputActive', 'screenEvidence', 'sourceId')) {
        $value = $valid | ConvertFrom-Json
        switch ($field) {
            'sampleAgeMs' { $value.$field = 4000 }
            'inputActive' { $value.$field = 'true' }
            'screenEvidence' { $value.$field = '' }
            'sourceId' { $value.$field = '15' }
            default { $value.$field = 'wrong' }
        }
        Assert-True ((ConvertFrom-RoomTvFeedback $value nonce tv-one 100).screen -eq 'Unknown') ('Invalid ' + $field + ' accepted')
    }
    Assert-True ((ConvertFrom-RoomTvFeedback ($valid | ConvertFrom-Json) nonce tv-one 4000).screen -eq 'Unknown') 'Slow reply accepted'
}
$cases['unavailable or unverified feedback never makes a network request'] = {
    $config = @{ tvFeedback = @{ kind = 'Unavailable'; verified = $false } }
    Assert-True ((Get-RoomTvObservation $config).screen -eq 'Unknown') 'Missing adapter fabricated TV power'
    $config.tvFeedback.kind = 'Http'
    Assert-True ((Get-RoomTvObservation $config).screen -eq 'Unknown') 'Unverified adapter was called'
}

$cases['actual TCP frames contain big-endian UTF-8 lengths and verified TCL commands'] = {
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $connection = $null
    $peer = $null
    try {
        $listener.Start()
        $connection = Open-TclConnection '127.0.0.1' $listener.LocalEndpoint.Port
        $peer = $listener.AcceptTcpClient()
        $stream = $peer.GetStream()
        $stream.ReadTimeout = 2000
        $messages = @('159>>1>>0', '149>>20', (New-TclHdmiCommand 15), '155>>电视')
        foreach ($message in $messages) { Send-TclMessage $connection $message }
        foreach ($message in $messages) {
            $header = New-Object byte[] 4
            $offset = 0
            while ($offset -lt 4) {
                $count = $stream.Read($header, $offset, 4 - $offset)
                if ($count -eq 0) { throw 'Unexpected EOF in header' }
                $offset += $count
            }
            $length = [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($header, 0))
            Assert-True ($length -eq [Text.Encoding]::UTF8.GetByteCount($message)) 'Frame length is not UTF-8 byte length.'
            $body = New-Object byte[] $length
            $offset = 0
            while ($offset -lt $length) {
                $count = $stream.Read($body, $offset, $length - $offset)
                if ($count -eq 0) { throw 'Unexpected EOF in body' }
                $offset += $count
            }
            Assert-True ([Text.Encoding]::UTF8.GetString($body) -ceq $message) 'Wire body differs from requested command.'
        }
        $intent = (New-TclHdmiCommand 15).Substring(8) | ConvertFrom-Json
        Assert-True ($intent.component.cls -eq 'com.tcl.tv.TVActivity') 'Wrong TV activity.'
        $source = @($intent.extraList | Where-Object { $_.key -eq 'targetSourceId' })[0]
        Assert-True ($source.type -eq 1 -and $source.value -eq '15') 'Wrong Q9L Pro HDMI 1 identifier/type.'
    }
    finally {
        Close-TclConnection $connection
        if ($null -ne $peer) { $peer.Close() }
        $listener.Stop()
    }
}
$cases['PowerShell source parses and has UTF-8 BOM for Windows PowerShell 5.1 Chinese text'] = {
    foreach ($path in @(Get-ChildItem (Join-Path $root 'scripts/room-control') -Filter '*.ps1' | Select-Object -ExpandProperty FullName)) {
        $tokens = $null
        $errors = $null
        [void][Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        Assert-True ($errors.Count -eq 0) ($errors | Out-String)
        $bytes = [IO.File]::ReadAllBytes($path)
        Assert-True ($bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) 'Missing UTF-8 BOM.'
    }
}


$failures = 0
foreach ($case in $cases.GetEnumerator()) {
    try { & $case.Value; Write-Host ('PASS ' + $case.Key) }
    catch { $failures++; Write-Host ('FAIL ' + $case.Key + ': ' + $_.Exception.Message) -ForegroundColor Red }
}
Write-Host ($cases.Count.ToString() + ' cases, ' + $failures + ' failures')
if ($failures -gt 0) { exit 1 }
