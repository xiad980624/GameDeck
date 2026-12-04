Set-StrictMode -Version 2.0

# TCast 6553 provides the verified control commands but no verified Q9L Pro
# panel/input observation. A real TV-side or hardware observer must implement:
# GET <endpoint>?requestId=<nonce>, Authorization: Bearer <local secret>
# { schemaVersion:1, requestId, deviceId, sampleAgeMs:0,
#   screen:"On"|"Speaker"|"Unknown", inputActive:true|false|null,
#   sourceId:15|null, screenEvidence:"<live sensor/API>",
#   inputEvidence:"<live source API>" }
# The sample MUST be acquired for this request. A stored command, TCP presence,
# last-used HDMI input, Android isInteractive alone, or screenshot blackness is
# not evidence of physical panel/input state. No observer server is bundled yet.

function ConvertFrom-RoomTvFeedback {
    param($Response, [string]$RequestId, [string]$DeviceId, [double]$ElapsedMs)
    try {
        if ($Response.schemaVersion -ne 1 -or $Response.requestId -cne $RequestId -or
            $Response.deviceId -cne $DeviceId) { throw '反馈版本、请求编号或电视身份不匹配。' }
        if ($Response.sampleAgeMs -isnot [ValueType] -or $Response.sampleAgeMs -is [bool] -or
            [double]$Response.sampleAgeMs -lt 0 -or
            [double]::IsNaN([double]$Response.sampleAgeMs) -or
            [double]$Response.sampleAgeMs + $ElapsedMs -gt 3000) { throw '反馈已过期或缺少有效采样时间。' }
        if ($Response.screen -cnotin @('On', 'Speaker', 'Unknown')) { throw '反馈包含不支持的屏幕状态。' }
        if ($Response.screen -eq 'Unknown') { throw '反馈源无法确认实际屏幕状态。' }
        if ([string]::IsNullOrWhiteSpace($Response.screenEvidence)) { throw '反馈没有提供屏幕状态的读取来源。' }
        if ($null -ne $Response.inputActive -and $Response.inputActive -isnot [bool]) { throw '信源活动状态不是布尔值。' }
        if ($null -ne $Response.sourceId -and ($Response.sourceId -isnot [int] -and $Response.sourceId -isnot [long])) {
            throw '信源编号不是整数。'
        }
        if ($null -ne $Response.sourceId -and ($Response.sourceId -lt 1 -or $Response.sourceId -gt 255)) { throw '信源编号无效。' }
        if ($null -ne $Response.inputActive -and [string]::IsNullOrWhiteSpace($Response.inputEvidence)) {
            throw '反馈没有提供当前信源的读取来源。'
        }
        return @{ screen = [string]$Response.screen; inputActive = $Response.inputActive; sourceId = $Response.sourceId; reason = '' }
    }
    catch { return New-UnknownTvObservation ('无效的电视反馈：' + $_.Exception.Message) }
}

function Get-RoomTvObservation {
    param($Config)
    $settings = $Config.tvFeedback
    if ($settings.kind -eq 'Unavailable') {
        return New-UnknownTvObservation '尚未接入电视屏幕和当前信源的实际反馈，已阻止电视控制。'
    }
    if ($settings.verified -ne $true) {
        return New-UnknownTvObservation '反馈源尚未完成这台电视的亮屏/音箱/切信源对照确认。'
    }
    $requestId = [Guid]::NewGuid().ToString('N')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $response = $null
    try {
        $request = [Net.HttpWebRequest]::Create($settings.endpoint + '?requestId=' + $requestId)
        $request.Method = 'GET'
        $request.Proxy = $null
        $request.AllowAutoRedirect = $false
        $request.Timeout = 2000
        $request.ReadWriteTimeout = 2000
        $request.Headers['Authorization'] = 'Bearer ' + $settings.bearerToken
        $request.Headers['Cache-Control'] = 'no-cache, no-store'
        $response = $request.GetResponse()
        if ([int]$response.StatusCode -ne 200) { throw '反馈服务没有返回成功结果。' }
        if ($response.ContentLength -gt 8192) { throw '反馈内容过大。' }
        $stream = $response.GetResponseStream()
        $memory = New-Object IO.MemoryStream
        try {
            $buffer = New-Object byte[] 1024
            while (($count = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                if ($memory.Length + $count -gt 8192 -or $timer.ElapsedMilliseconds -gt 3000) { throw '反馈过大或读取超时。' }
                $memory.Write($buffer, 0, $count)
            }
            $value = [Text.Encoding]::UTF8.GetString($memory.ToArray()) | ConvertFrom-Json
        }
        finally { $memory.Dispose(); $stream.Dispose() }
        return ConvertFrom-RoomTvFeedback $value $requestId $settings.deviceId $timer.Elapsed.TotalMilliseconds
    }
    catch { return New-UnknownTvObservation '电视反馈读取失败或超时。未把连接失败当作关屏。' }
    finally { if ($null -ne $response) { $response.Dispose() }; $timer.Stop() }
}
