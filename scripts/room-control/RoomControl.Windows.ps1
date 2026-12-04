Set-StrictMode -Version 2.0

function Read-RoomConfig {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw '缺少 config.local.json，请按版本 2 示例准备本机配置。' }
    $config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($config.schemaVersion -ne 2) { throw '配置需升级为版本 2；旧版预期状态和手动同步已停用。' }
    $address = $null
    if (-not [Net.IPAddress]::TryParse([string]$config.tvAddress, [ref]$address) -or
        $address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw 'tvAddress 必须是电视的 IPv4 地址。' }
    if ($config.tvPort -ne 6553 -or $config.tvSourceId -ne 15) { throw '当前仅支持 TCL 6553 和 Q9L Pro HDMI 1（15）。' }
    if ([string]$config.monitorId -notmatch '^\\\\\.\\DISPLAY[1-9][0-9]*\\Monitor[0-9]+$') {
        throw 'monitorId 必须指定物理显示器，例如 \\.\DISPLAY1\Monitor1。'
    }
    foreach ($name in @('gameDeckPath', 'controlMyMonitorPath')) {
        $value = [string]$config.$name
        if ($value -notmatch '^[A-Za-z]:\\' -or $value -match '["\r\n]' -or [IO.Path]::GetExtension($value) -ine '.exe') {
            throw ($name + ' 必须是本机 EXE 的完整路径。')
        }
    }
    $feedback = $config.tvFeedback
    if ($feedback.kind -cnotin @('Unavailable', 'Http') -or $feedback.verified -isnot [bool]) { throw '电视反馈配置无效。' }
    if ($feedback.kind -eq 'Http') {
        $uri = $null
        $feedbackAddress = $null
        if (-not [Uri]::TryCreate([string]$feedback.endpoint, [UriKind]::Absolute, [ref]$uri) -or
            $uri.Scheme -notin @('http', 'https') -or $uri.Query -ne '' -or $uri.Fragment -ne '' -or $uri.UserInfo -ne '' -or
            -not [Net.IPAddress]::TryParse($uri.Host, [ref]$feedbackAddress)) { throw '反馈地址必须是无查询参数的完整 IP HTTP(S) 地址。' }
        # Keep the paired observer local; no redirects or machine proxy are used.
        $bytes = $feedbackAddress.GetAddressBytes()
        if ($bytes.Length -ne 4 -or -not ($bytes[0] -eq 127 -or $bytes[0] -eq 10 -or
            ($bytes[0] -eq 192 -and $bytes[1] -eq 168) -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31))) {
            throw '反馈服务必须使用本机或内网 IPv4 地址。'
        }
        if ([string]::IsNullOrWhiteSpace($feedback.deviceId) -or $feedback.bearerToken -notmatch '^[A-Za-z0-9_-]{32,128}$') {
            throw '反馈服务需要电视身份和至少 32 位的本机配对密钥。'
        }
    }
    return $config
}

function Assert-RoomExecutable {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf) -or [IO.Path]::GetExtension($Path) -ine '.exe') { throw ('找不到程序：' + $Path) }
}

function Invoke-RoomMonitorCommand {
    param($Config, [ValidateSet('Get', 'Set')][string]$Mode, [ValidateSet(1, 4)][int]$Value = 1)
    Assert-RoomExecutable $Config.controlMyMonitorPath
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Config.controlMyMonitorPath
    $info.Arguments = '/' + $Mode + 'Value "' + $Config.monitorId + '" D6'
    if ($Mode -eq 'Set') { $info.Arguments += ' ' + $Value }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        if (-not $process.WaitForExit(3000)) {
            try { $process.Kill() } catch { }
            throw 'ControlMyMonitor 超时。'
        }
        # /GetValue returns the VCP value as its EXIT CODE, not stdout or success=0.
        # https://www.nirsoft.net/utils/control_my_monitor.html
        return $process.ExitCode
    }
    finally { $process.Dispose() }
}

function Get-RoomMonitorObservation {
    param($Config)
    try {
        $value = Invoke-RoomMonitorCommand $Config Get
        if ($value -eq 1) { return @{ power = 'On'; reason = '' } }
        if ($value -eq 4) { return @{ power = 'Off'; reason = '' } }
        return @{ power = 'Unknown'; reason = 'D6 返回未确认的值或错误：' + $value }
    }
    catch { return @{ power = 'Unknown'; reason = $_.Exception.Message } }
}

function Set-RoomMonitorPower {
    param($Config, [ValidateSet(1, 4)][int]$Value)
    $code = Invoke-RoomMonitorCommand $Config Set $Value
    if ($code -ne 0) { throw ('ControlMyMonitor 写入失败：' + $code) }
    # Caller must re-read D6; a successful write is not the observed result.
}

function Initialize-RoomWindowApi {
    if ($null -ne ('GameDeck.RoomWindow' -as [type])) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace GameDeck {
    public static class RoomWindow {
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h, int mode);
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    }
}
'@
}

function Get-RoomGameObservation {
    param([string]$Path)
    Initialize-RoomWindowApi
    $wanted = [IO.Path]::GetFullPath($Path)
    $found = @{ running = $false; windowReady = $false; foreground = $false; processId = 0; window = [IntPtr]::Zero; reason = '' }
    $foreground = [GameDeck.RoomWindow]::GetForegroundWindow()
    [uint32]$foregroundOwner = 0
    [void][GameDeck.RoomWindow]::GetWindowThreadProcessId($foreground, [ref]$foregroundOwner)
    foreach ($candidate in @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($Path)) -ErrorAction SilentlyContinue)) {
        try {
            if ([IO.Path]::GetFullPath($candidate.Path) -ine $wanted) { continue }
            $candidate.Refresh()
            $window = $candidate.MainWindowHandle
            $ready = $window -ne [IntPtr]::Zero -and [GameDeck.RoomWindow]::IsWindowVisible($window)
            $isForeground = $ready -and -not [GameDeck.RoomWindow]::IsIconic($window) -and $foregroundOwner -eq $candidate.Id
            $current = @{ running = $true; windowReady = $ready; foreground = $isForeground;
                processId = $candidate.Id; window = $window; reason = '' }
            if (-not $found.running -or $ready) { $found = $current }
            if ($isForeground) { break }
        }
        catch { $found.reason = '无法完整读取 GameDeck 进程或窗口。' }
        finally { $candidate.Dispose() }
    }
    return $found
}

function Start-RoomGameDeck {
    param([string]$Path)
    Assert-RoomExecutable $Path
    if ((Get-RoomGameObservation $Path).running) { return }
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Path
    $info.WorkingDirectory = Split-Path -Parent $Path
    $info.UseShellExecute = $true
    $process = [Diagnostics.Process]::Start($info)
    $process.Dispose()
}

function Set-RoomGameForeground {
    param([string]$Path)
    $game = Get-RoomGameObservation $Path
    if (-not $game.windowReady) { throw 'GameDeck 尚无可见窗口。' }
    if ($game.foreground) { return }
    if ([GameDeck.RoomWindow]::IsIconic($game.window)) { [void][GameDeck.RoomWindow]::ShowWindowAsync($game.window, 9) }
    [void][GameDeck.RoomWindow]::SetForegroundWindow($game.window)
    # Windows may deny this request. The goal checks actual foreground ownership.
}
