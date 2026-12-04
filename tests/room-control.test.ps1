#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'scripts/room-control/RoomControl.Core.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Operation)
    $thrown = $false
    try { & $Operation } catch { $thrown = $true }
    Assert-True $thrown 'Expected an operation to fail.'
}

function New-TestRig {
    param([string]$TvState = 'Speaker')
    $rig = @{
        State = (New-RoomState -ConfigKey 'test')
        Events = (New-Object 'Collections.Generic.List[string]')
        Fail = ''
        SaveCount = 0
        FailSave = 0
        SavedTv = $TvState
    }
    $rig.State.tvExpectedState = $TvState
    $rig.Operations = @{}
    foreach ($operation in @('Launch', 'Open', 'Power', 'Hdmi', 'Focus', 'Close')) {
        $label = $operation
        $rig.Operations[$operation] = {
            $rig.Events.Add($label)
            if ($rig.Fail -eq $label) { throw ('Injected ' + $label + ' failure') }
        }.GetNewClosure()
    }
    $rig.Operations.Monitor = {
        param($Value)
        $rig.Events.Add('Monitor:' + $Value)
        if ($rig.Fail -eq ('Monitor:' + $Value)) { throw 'Injected monitor failure' }
    }.GetNewClosure()
    $rig.Operations.Delay = { param($Milliseconds) }.GetNewClosure()
    $rig.Operations.Log = { param($Message) }.GetNewClosure()
    $rig.Operations.Save = {
        param($Current)
        $rig.SaveCount++
        if ($rig.FailSave -eq $rig.SaveCount) { throw 'Injected state write failure' }
        $rig.SavedTv = $Current.tvExpectedState
        $rig.Events.Add('Saved:' + $Current.tvExpectedState)
    }.GetNewClosure()
    return $rig
}

function Test-EventBefore {
    param($Events, [string]$First, [string]$Second)
    Assert-True ($Events.IndexOf($First) -ge 0 -and $Events.IndexOf($Second) -gt $Events.IndexOf($First)) "$First must precede $Second"
}

$cases = [ordered]@{}
$cases['enter orders launch, TV wake/input, then monitor off; repeated enter never re-toggles'] = {
    $rig = New-TestRig
    Invoke-RoomMode Enter $rig.State $rig.Operations
    Test-EventBefore $rig.Events 'Launch' 'Power'
    Test-EventBefore $rig.Events 'Saved:Unknown' 'Power'
    Test-EventBefore $rig.Events 'Power' 'Hdmi'
    Test-EventBefore $rig.Events 'Hdmi' 'Monitor:4'
    Invoke-RoomMode Enter $rig.State $rig.Operations
    Assert-True (@($rig.Events | Where-Object { $_ -eq 'Power' }).Count -eq 1) 'Duplicate enter toggled power twice.'
    Assert-True ($rig.State.mode -eq 'LivingRoom') 'Living room state not recorded.'
}
$cases['already-on TV is not toggled when entering'] = {
    $rig = New-TestRig On
    Invoke-RoomMode Enter $rig.State $rig.Operations
    Assert-True (-not $rig.Events.Contains('Power')) 'Already-on TV must not be powered off.'
    Assert-True ($rig.Events.Contains('Hdmi')) 'Already-on TV still needs the HDMI command.'
}
$cases['leave restores desk first; repeated leave never wakes TV'] = {
    $rig = New-TestRig On
    Invoke-RoomMode Leave $rig.State $rig.Operations
    Test-EventBefore $rig.Events 'Monitor:1' 'Open'
    Test-EventBefore $rig.Events 'Monitor:1' 'Power'
    Invoke-RoomMode Leave $rig.State $rig.Operations
    Assert-True (@($rig.Events | Where-Object { $_ -eq 'Power' }).Count -eq 1) 'Duplicate leave toggled power twice.'
    Assert-True ($rig.State.tvExpectedState -eq 'Speaker') 'Leave did not record speaker state.'
}
$cases['unavailable GameDeck/TV or rejected HDMI leaves main monitor on'] = {
    foreach ($failure in @('Launch', 'Open', 'Hdmi', 'Monitor:4')) {
        $rig = New-TestRig
        $rig.Fail = $failure
        Assert-Throws { Invoke-RoomMode Enter $rig.State $rig.Operations }
        Assert-True ($rig.Events.Contains('Monitor:1')) "Missing recovery after $failure"
        if ($failure -ne 'Monitor:4') { Assert-True (-not $rig.Events.Contains('Monitor:4')) 'Monitor switched off before prerequisites succeeded.' }
        if ($failure -in @('Launch', 'Open')) { Assert-True (-not $rig.Events.Contains('Power')) 'TV toggled before connection succeeded.' }
        if ($failure -in @('Hdmi', 'Monitor:4')) { Assert-True ($rig.Events.Contains('Close')) 'TV connection leaked.' }
    }
}
$cases['ambiguous power-write failure requires synchronization, never automatic retry'] = {
    $rig = New-TestRig
    $rig.Fail = 'Power'
    Assert-Throws { Invoke-RoomMode Enter $rig.State $rig.Operations }
    Assert-True ($rig.SavedTv -eq 'Unknown') 'Power uncertainty was not persisted before send.'
    $rig.Fail = ''
    Assert-Throws { Invoke-RoomMode Enter $rig.State $rig.Operations }
    Assert-True (@($rig.Events | Where-Object { $_ -eq 'Power' }).Count -eq 1) 'Uncertain power command was retried.'
}
$cases['state write failure before toggle prevents toggle; failure after send leaves disk unknown'] = {
    $rig = New-TestRig
    $rig.FailSave = 1
    Assert-Throws { Invoke-RoomMode Enter $rig.State $rig.Operations }
    Assert-True (-not $rig.Events.Contains('Power')) 'Power sent before durable uncertainty marker.'
    $rig = New-TestRig
    $rig.FailSave = 2
    Assert-Throws { Invoke-RoomMode Enter $rig.State $rig.Operations }
    Assert-True ($rig.SavedTv -eq 'Unknown') 'Failure after power write must retain unknown disk state.'
    Assert-True ($rig.Events.Contains('Monitor:1')) 'Missing recovery on state failure.'
}
$cases['leave monitor failure never powers TV off'] = {
    $rig = New-TestRig On
    $rig.Fail = 'Monitor:1'
    Assert-Throws { Invoke-RoomMode Leave $rig.State $rig.Operations }
    Assert-True (-not $rig.Events.Contains('Power')) 'TV changed before main monitor recovery.'
}
$cases['unknown-state leave still restores main; recovery works without TV or GameDeck'] = {
    $rig = New-TestRig Unknown
    Assert-Throws { Invoke-RoomMode Leave $rig.State $rig.Operations }
    Assert-True ($rig.Events.Contains('Monitor:1')) 'Unknown-state leave failed to restore main.'
    $rig = New-TestRig Unknown
    Invoke-RoomMode Recover $rig.State $rig.Operations
    Assert-True ($rig.Events.Count -eq 1 -and $rig.Events[0] -eq 'Monitor:1') 'Recovery touched TV or app.'
}
$cases['state persists, resets on corruption/config change, and can be synchronized'] = {
    $directory = Join-Path ([IO.Path]::GetTempPath()) ('gamedeck-room-test-' + [Guid]::NewGuid().ToString('N'))
    $path = Join-Path $directory 'state.json'
    try {
        $state = Read-RoomState $path 'one'
        Assert-True ($state.tvExpectedState -eq 'Unknown') 'Fresh state guessed TV power.'
        Set-RoomExpectedTvState $state Speaker
        Write-RoomState $path $state
        Assert-True ((Read-RoomState $path 'one').tvExpectedState -eq 'Speaker') 'State not persisted.'
        Set-RoomExpectedTvState $state On
        Write-RoomState $path $state
        Assert-True ((Read-RoomState $path 'one').tvExpectedState -eq 'On') 'Atomic replacement failed.'
        Assert-True ((Read-RoomState $path 'two').tvExpectedState -eq 'Unknown') 'Different device inherited power state.'
        [IO.File]::WriteAllText($path, '{truncated')
        Assert-True ((Read-RoomState $path 'one').tvExpectedState -eq 'Unknown') 'Corruption guessed TV power.'
    }
    finally { if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force } }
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
    foreach ($path in @((Join-Path $root 'scripts/room-control/RoomControl.ps1'), (Join-Path $root 'scripts/room-control/RoomControl.Core.ps1'))) {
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
