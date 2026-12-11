# Video Dehydrator engine.
# Dot-source this file from the window. Running it directly is for tests.
#
# The PhilipMedia library signed off 1920x1080 at 3000 kbps video, with a
# file treated as too big at 2 GiB per hour (3 GiB per hour when it is
# already HEVC or AV1). This engine scales those three numbers by picture
# area, so 4K is allowed four times the bits per second of 1080p and 720p
# is allowed less. Encode settings otherwise match the library job:
# software x265, 2-pass turbo, medium, no crop, audio copy, subtitle copy,
# never burn subtitles.

$script:AudioCopyMask = 'aac,ac3,eac3,truehd,dts,dtshd,mp2,mp3,flac,opus'
# AC-3 frame size in 16-bit words, from the ATSC table ffmpeg uses.
# Row is frmsizecod 0..37. Column is 48 kHz, 44.1 kHz, 32 kHz.
$script:Ac3FrameWords = @(
    ,@(64, 69, 96)
    ,@(64, 70, 96)
    ,@(80, 87, 120)
    ,@(80, 88, 120)
    ,@(96, 104, 144)
    ,@(96, 105, 144)
    ,@(112, 121, 168)
    ,@(112, 122, 168)
    ,@(128, 139, 192)
    ,@(128, 140, 192)
    ,@(160, 174, 240)
    ,@(160, 175, 240)
    ,@(192, 208, 288)
    ,@(192, 209, 288)
    ,@(224, 243, 336)
    ,@(224, 244, 336)
    ,@(256, 278, 384)
    ,@(256, 279, 384)
    ,@(320, 348, 480)
    ,@(320, 349, 480)
    ,@(384, 417, 576)
    ,@(384, 418, 576)
    ,@(448, 487, 672)
    ,@(448, 488, 672)
    ,@(512, 557, 768)
    ,@(512, 558, 768)
    ,@(640, 696, 960)
    ,@(640, 697, 960)
    ,@(768, 835, 1152)
    ,@(768, 836, 1152)
    ,@(896, 975, 1344)
    ,@(896, 976, 1344)
    ,@(1024, 1114, 1536)
    ,@(1024, 1115, 1536)
    ,@(1152, 1253, 1728)
    ,@(1152, 1254, 1728)
    ,@(1280, 1393, 1920)
    ,@(1280, 1394, 1920)
)
$script:ReferencePixels = [double](1920 * 1080)
$script:ReferenceKbps = 3000
$script:ReferenceBudgetGiBph = 2.0
$script:ReferenceHevcGiBph = 3.0
$script:MinimumKbps = 200
# Listed picture sizes. A file uses the nearest one, then the user's budget
# multiple for that size. Recommended is 1, so these reference numbers stay put.
$script:BudgetPicks = @{}
$script:CompareHalfWidth = 960
$script:CompareHalfHeight = 540
# Preview rate. The window shows one of these frames per wall-clock interval,
# so the picture stays with the sound instead of running at decode speed.
$script:CompareFps = 12
$script:VideoExtensions = @{
    '.avi' = $true; '.mpg' = $true; '.mpeg' = $true; '.mp4' = $true
    '.mkv' = $true; '.m4v' = $true; '.wmv' = $true; '.mov' = $true
    '.ts' = $true; '.vob' = $true; '.m2ts' = $true; '.webm' = $true
    '.flv' = $true; '.divx' = $true
}

function Get-BundledTools {
    $app = $PSScriptRoot
    if (-not $app) { $app = Split-Path -Parent $MyInvocation.MyCommand.Path }
    $root = Split-Path -Parent $app
    $tools = Join-Path $root 'tools'
    return [pscustomobject]@{
        Root      = $root
        Tools     = $tools
        Ffmpeg    = (Join-Path $tools 'ffmpeg.exe')
        Ffprobe   = (Join-Path $tools 'ffprobe.exe')
        Ffplay    = (Join-Path $tools 'ffplay.exe')
        HandBrake = (Join-Path $tools 'HandBrakeCLI.exe')
    }
}

function ConvertTo-QuotedArgument {
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    if ($Value -match '[\s"&<>|^()]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }
    return $Value
}

function ConvertTo-ArgumentLine {
    param([string[]]$Arguments)
    return (($Arguments | ForEach-Object { ConvertTo-QuotedArgument $_ }) -join ' ')
}

function Get-NoteProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Invoke-CapturedProcess {
    param(
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = ConvertTo-ArgumentLine $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()
    $outText = $outTask.Result
    $errText = $errTask.Result
    if (-not $outText) { $outText = '' }
    if (-not $errText) { $errText = '' }
    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $outText
        StdErr   = $errText
    }
}

function Get-PictureScale {
    param([int]$Width, [int]$Height)
    if ($Width -le 0 -or $Height -le 0) { return $null }
    return ($Width * [double]$Height) / $script:ReferencePixels
}

function Get-BudgetAnchors {
    return @(
        @{ Id = '2160'; Name = '2160p'; Width = 3840; Height = 2160 }
        @{ Id = '1080'; Name = '1080p'; Width = 1920; Height = 1080 }
        @{ Id = '720'; Name = '720p'; Width = 1280; Height = 720 }
        @{ Id = '480'; Name = '480p'; Width = 720; Height = 480 }
    )
}

function Get-BudgetFactorTable {
    return @(
        @{ Id = 'half'; Label = 'Half'; Factor = 0.5 }
        @{ Id = 'recommended'; Label = 'Recommended'; Factor = 1.0 }
        @{ Id = 'plus'; Label = '1.5 times'; Factor = 1.5 }
        @{ Id = 'double'; Label = 'Double'; Factor = 2.0 }
    )
}

function Get-NearestBudgetAnchor {
    param([int]$Width, [int]$Height)
    $pixels = [double]$Width * [double]$Height
    $best = $null
    $bestDistance = [double]::MaxValue
    foreach ($anchor in (Get-BudgetAnchors)) {
        $anchorPixels = [double]$anchor.Width * [double]$anchor.Height
        $distance = [math]::Abs($pixels - $anchorPixels)
        if ($distance -lt $bestDistance) {
            $bestDistance = $distance
            $best = $anchor
        }
    }
    return $best
}

function Get-BudgetPickFactor {
    param([int]$Width, [int]$Height)
    $anchor = Get-NearestBudgetAnchor -Width $Width -Height $Height
    $pick = 'recommended'
    if ($anchor -and $script:BudgetPicks -and $script:BudgetPicks.ContainsKey([string]$anchor.Id)) {
        $pick = [string]$script:BudgetPicks[[string]$anchor.Id]
    }
    foreach ($row in (Get-BudgetFactorTable)) {
        if ($row.Id -eq $pick) { return [double]$row.Factor }
    }
    return 1.0
}

function Set-BudgetPicks {
    param([string]$Packed)
    $script:BudgetPicks = @{}
    foreach ($anchor in (Get-BudgetAnchors)) {
        $script:BudgetPicks[[string]$anchor.Id] = 'recommended'
    }
    if (-not $Packed) { return }
    foreach ($part in ($Packed -split ';')) {
        if ($part -notmatch '^(\d+)=([A-Za-z0-9.]+)$') { continue }
        $id = $Matches[1]
        $choice = $Matches[2]
        if (-not $script:BudgetPicks.ContainsKey($id)) { continue }
        $known = $false
        foreach ($row in (Get-BudgetFactorTable)) {
            if ($row.Id -eq $choice) { $known = $true }
        }
        if ($known) { $script:BudgetPicks[$id] = $choice }
    }
}

function Get-BudgetPickPack {
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($anchor in (Get-BudgetAnchors)) {
        $pick = 'recommended'
        $id = [string]$anchor.Id
        if ($script:BudgetPicks -and $script:BudgetPicks.ContainsKey($id)) { $pick = [string]$script:BudgetPicks[$id] }
        $parts.Add($id + '=' + $pick)
    }
    return ($parts -join ';')
}

function Get-AnchorBudget {
    param($Anchor, [string]$PickId, [bool]$Efficient)
    $scale = Get-PictureScale -Width ([int]$Anchor.Width) -Height ([int]$Anchor.Height)
    $factor = 1.0
    foreach ($row in (Get-BudgetFactorTable)) {
        if ($row.Id -eq $PickId) { $factor = [double]$row.Factor }
    }
    $base = $script:ReferenceBudgetGiBph
    if ($Efficient) { $base = $script:ReferenceHevcGiBph }
    $kbps = [int][math]::Round($script:ReferenceKbps * $scale * $factor)
    if ($kbps -lt $script:MinimumKbps) { $kbps = $script:MinimumKbps }
    return [pscustomobject]@{
        GiBph     = ($base * $scale * $factor)
        HevcGiBph = ($script:ReferenceHevcGiBph * $scale * $factor)
        Kbps      = $kbps
    }
}

function Format-BudgetGiB {
    param([double]$GiBPerHour)
    $text = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.##}', $GiBPerHour)
    return ($text + ' GiB/h')
}

function Get-BudgetChoiceLabel {
    param($Anchor, [string]$PickId)
    $label = $PickId
    foreach ($row in (Get-BudgetFactorTable)) {
        if ($row.Id -eq $PickId) { $label = [string]$row.Label }
    }
    $gib = (Get-AnchorBudget -Anchor $Anchor -PickId $PickId).GiBph
    return ($label + ', ' + (Format-BudgetGiB $gib))
}

Set-BudgetPicks ''

function Get-TargetKbps {
    param([int]$Width, [int]$Height)
    $scale = Get-PictureScale -Width $Width -Height $Height
    if ($null -eq $scale) { return $null }
    $factor = Get-BudgetPickFactor -Width $Width -Height $Height
    $kbps = [int][math]::Round($script:ReferenceKbps * $scale * $factor)
    if ($kbps -lt $script:MinimumKbps) { $kbps = $script:MinimumKbps }
    return $kbps
}

function Get-BudgetGiBPerHour {
    param([int]$Width, [int]$Height, [bool]$Efficient)
    $scale = Get-PictureScale -Width $Width -Height $Height
    if ($null -eq $scale) { return $null }
    $factor = Get-BudgetPickFactor -Width $Width -Height $Height
    $base = $script:ReferenceBudgetGiBph
    if ($Efficient) { $base = $script:ReferenceHevcGiBph }
    return $base * $scale * $factor
}

function Get-GiBPerHour {
    param([int64]$Bytes, [double]$Seconds)
    if ($Seconds -le 0) { return $null }
    return ($Bytes / 1GB) / ($Seconds / 3600.0)
}

function Format-ByteSize {
    param([int64]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:0.00} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:0.0} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:0} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Format-Clock {
    param([double]$Seconds)
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds)) { $Seconds = 0 }
    $span = [TimeSpan]::FromSeconds([int][math]::Round($Seconds))
    if ($span.TotalHours -ge 1) {
        return '{0}:{1:00}:{2:00}' -f [int]$span.TotalHours, $span.Minutes, $span.Seconds
    }
    return '{0}:{1:00}' -f $span.Minutes, $span.Seconds
}

function Format-Rate {
    param($GiBPerHour)
    if ($null -eq $GiBPerHour) { return '' }
    return ('{0:0.00}' -f [double]$GiBPerHour)
}

function Get-OverRatio($GiBph, $BudgetGiBph) {
    if ($null -eq $GiBph -or $null -eq $BudgetGiBph) { return $null }
    if ([string]$GiBph -eq '' -or [string]$BudgetGiBph -eq '') { return $null }
    $used = [double]$GiBph
    $budget = [double]$BudgetGiBph
    if ($budget -le 0) { return $null }
    return ($used / $budget)
}

function Get-OverBandId($Ratio) {
    if ($null -eq $Ratio -or [string]$Ratio -eq '') { return '' }
    $value = [double]$Ratio
    if ($value -lt 1) { return '' }
    if ($value -lt 1.5) { return 'slight' }
    if ($value -lt 3) { return 'heavy' }
    return 'extreme'
}

function Format-OverRatio($Ratio) {
    if ($null -eq $Ratio -or [string]$Ratio -eq '') { return '' }
    $value = [double]$Ratio
    $places = 2
    if ($value -gt 1) {
        while ($places -lt 4 -and ([math]::Round($value, $places) -le 1)) { $places++ }
    }
    $text = [math]::Round($value, $places).ToString(('0.' + ('0' * $places)), [Globalization.CultureInfo]::InvariantCulture)
    return ($text + 'x')
}

function Get-HandBrakeProgress {
    param([string]$Line)
    if ($Line -notmatch 'Encoding:\s*task\s+(\d+)\s+of\s+(\d+),\s*([\d.]+)\s*%') { return $null }
    $task = [int]$Matches[1]
    $tasks = [int]$Matches[2]
    $part = 0.0
    [void][double]::TryParse($Matches[3], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$part)
    if ($tasks -lt 1) { $tasks = 1 }
    if ($task -lt 1) { $task = 1 }
    if ($task -gt $tasks) { $task = $tasks }
    $overall = (($task - 1) + ($part / 100.0)) / $tasks * 100.0
    if ($overall -lt 0) { $overall = 0 }
    if ($overall -gt 100) { $overall = 100 }
    $avg = 0.0
    $eta = -1.0
    if ($Line -match 'avg\s+([\d.]+)\s+fps') {
        [void][double]::TryParse($Matches[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$avg)
    }
    if ($Line -match 'ETA\s+(\d+)h(\d+)m(\d+)s') {
        $eta = ([int]$Matches[1] * 3600) + ([int]$Matches[2] * 60) + [int]$Matches[3]
    }
    return [pscustomobject]@{
        Task       = $task
        Tasks      = $tasks
        Part       = $part
        Overall    = $overall
        AvgFps     = $avg
        EtaSeconds = $eta
    }
}

function Get-HandBrakeFraction {
    param([string]$Line)
    $progress = Get-HandBrakeProgress $Line
    if ($null -eq $progress) { return $null }
    return [double]$progress.Overall
}

function Get-PixelSeconds {
    param([int]$Width, [int]$Height, [double]$DurationSec)
    if ($Width -le 0 -or $Height -le 0 -or $DurationSec -le 0) { return 0 }
    if ([double]::IsNaN($DurationSec) -or [double]::IsInfinity($DurationSec)) { return 0 }
    return ([double]$Width * [double]$Height * $DurationSec)
}

function Get-EncodeCushionSeconds { return 30 }

function Format-RemainingTime {
    param([double]$Seconds)
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { return '' }
    $rounded = [int][math]::Round($Seconds, [MidpointRounding]::AwayFromZero)
    if ($rounded -lt 60) {
        if ($rounded -lt 1) { $rounded = 1 }
        return "about $rounded sec"
    }
    $minutes = [int][math]::Round($Seconds / 60.0, [MidpointRounding]::AwayFromZero)
    if ($minutes -lt 90) {
        if ($minutes -lt 1) { $minutes = 1 }
        return "about $minutes min"
    }
    $hours = [int][math]::Floor($minutes / 60)
    $mins = $minutes % 60
    if ($mins -eq 0) { return "about $hours hr" }
    return "about $hours hr $mins min"
}

function Get-MeanSample {
    param([double[]]$Values)
    if ($null -eq $Values -or $Values.Count -eq 0) { return 0 }
    $sum = 0.0
    $count = 0
    foreach ($value in $Values) {
        if ($value -le 0 -or [double]::IsNaN($value) -or [double]::IsInfinity($value)) { continue }
        $sum += [double]$value
        $count++
    }
    if ($count -eq 0) { return 0 }
    return ($sum / $count)
}

function Get-MedianSample {
    param([double[]]$Values)
    $kept = New-Object System.Collections.Generic.List[double]
    foreach ($value in @($Values)) {
        if ($null -eq $value) { continue }
        $number = 0.0
        if (-not [double]::TryParse([string]$value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) { continue }
        if ($number -le 0 -or [double]::IsNaN($number) -or [double]::IsInfinity($number)) { continue }
        [void]$kept.Add($number)
    }
    if ($kept.Count -eq 0) { return 0 }
    $sorted = @($kept | Sort-Object)
    $mid = [int][math]::Floor($sorted.Count / 2)
    if (($sorted.Count % 2) -eq 1) { return [double]$sorted[$mid] }
    return (([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0)
}

# A live rate is one noisy pass. Finished files are the steadier speed.
# Early in the pass they count for more. With only one of the two, that one is the answer.
function Get-EncodeRate {
    param(
        [double]$LiveRate,
        [double[]]$FinishedRates,
        [double]$PassFraction = 1
    )
    $finished = Get-MeanSample $FinishedRates
    $live = 0.0
    if ($LiveRate -gt 0 -and -not [double]::IsNaN($LiveRate) -and -not [double]::IsInfinity($LiveRate)) {
        $live = [double]$LiveRate
    }
    if ($live -le 0) { return $finished }
    if ($finished -le 0) { return $live }
    if ($PassFraction -lt 0 -or [double]::IsNaN($PassFraction)) { $PassFraction = 0 }
    if ($PassFraction -gt 1) { $PassFraction = 1 }
    $liveWeight = 0.5
    if ($PassFraction -lt 0.15) { $liveWeight = 0.25 }
    return ($live * $liveWeight) + ($finished * (1.0 - $liveWeight))
}

# Seconds of encode time per pixel-second. Pass 1 has to be finished, and
# the second pass has to be far enough along that a short sample is not the whole answer.
function Get-LiveEncodeRate {
    param(
        [double]$Pass1Sec,
        [double]$PassElapsedSec,
        [double]$PassFraction,
        [double]$PixelSeconds
    )
    if ($Pass1Sec -le 0 -or $PixelSeconds -le 0) { return 0 }
    if ($PassElapsedSec -lt 8 -or $PassFraction -lt 0.05) { return 0 }
    if ($PassFraction -gt 1) { $PassFraction = 1 }
    $pass2 = $PassElapsedSec / $PassFraction
    $encode = $Pass1Sec + $pass2
    if ($encode -le 0 -or [double]::IsNaN($encode) -or [double]::IsInfinity($encode)) { return 0 }
    return ($encode / $PixelSeconds)
}

# The first pass is the fast turbo pass, so its own ETA is not the file.
# A learned pass ratio (second pass / first pass) fills that in. Until then
# the batch stays on estimating. 8-bit and 10-bit rates are separate.
function Get-RemainingEstimate {
    param(
        $Progress,
        [double]$PassElapsedSec = 0,
        [double]$Pass1Sec = 0,
        [double]$PassRatio = 0,
        [double]$Rate8 = 0,
        [double]$Rate10 = 0,
        $Waiting,
        [ValidateSet('encode', 'check')]
        [string]$Phase = 'encode'
    )
    $cushion = [double](Get-EncodeCushionSeconds)
    $fileKind = 'none'
    $fileSeconds = 0.0
    if ($Phase -eq 'check') {
        $fileKind = 'check'
        $fileSeconds = $cushion
    }
    elseif ($null -ne $Progress -and [double]$Progress.EtaSeconds -ge 0) {
        $lastPass = ([int]$Progress.Task -ge [int]$Progress.Tasks)
        if ($lastPass) {
            $fileKind = 'full'
            $fileSeconds = [double]$Progress.EtaSeconds + $cushion
        }
        elseif ($PassRatio -gt 0) {
            $soFar = $PassElapsedSec
            if ($soFar -lt 0) { $soFar = 0 }
            $totalPass1 = $soFar + [double]$Progress.EtaSeconds
            $fileKind = 'full'
            $fileSeconds = [double]$Progress.EtaSeconds + ($totalPass1 * $PassRatio) + $cushion
        }
        else {
            $fileKind = 'pass'
            $fileSeconds = [double]$Progress.EtaSeconds
        }
    }

    $haveBatch = $false
    $batchSeconds = 0.0
    if ($fileKind -eq 'full' -or $fileKind -eq 'check') {
        $haveBatch = $true
        $batchSeconds = $fileSeconds
        $pending = @()
        if ($null -ne $Waiting) { $pending = @($Waiting) }
        foreach ($item in $pending) {
            if ($null -eq $item) { continue }
            $known = $true
            if ($item.PSObject.Properties.Name -contains 'Known') { $known = [bool]$item.Known }
            $pixels = 0.0
            if ($item.PSObject.Properties.Name -contains 'PixelSeconds') { $pixels = [double]$item.PixelSeconds }
            if (-not $known -or $pixels -le 0) { $haveBatch = $false; break }
            $rate = $Rate8
            if ([bool]$item.TenBit) { $rate = $Rate10 }
            if ($rate -le 0 -or [double]::IsNaN($rate) -or [double]::IsInfinity($rate)) { $haveBatch = $false; break }
            $batchSeconds += ($pixels * $rate) + $cushion
        }
    }

    $text = Format-EtaText -Progress $Progress -FileKind $fileKind -FileSeconds $fileSeconds -BatchSeconds $batchSeconds -HaveBatch $haveBatch
    return [pscustomobject]@{
        FileKind     = $fileKind
        FileSeconds  = $fileSeconds
        BatchSeconds = $(if ($haveBatch) { $batchSeconds } else { 0 })
        HaveBatch    = [bool]$haveBatch
        Text         = $text
    }
}

function Format-EtaText {
    param(
        $Progress,
        [string]$FileKind,
        [double]$FileSeconds,
        [double]$BatchSeconds,
        [bool]$HaveBatch
    )
    $fileText = 'estimating'
    if ($FileKind -eq 'pass') {
        $passNo = 1
        if ($null -ne $Progress) { $passNo = [int]$Progress.Task }
        $passName = 'first pass'
        if ($passNo -ge 2) { $passName = "pass $passNo" }
        $fileText = "$passName, $(Format-RemainingTime $FileSeconds) left"
    }
    elseif ($FileKind -eq 'full' -or $FileKind -eq 'check') {
        $fileText = "$((Format-RemainingTime $FileSeconds)) left"
    }
    $batchText = 'estimating'
    if ($HaveBatch) { $batchText = Format-RemainingTime $BatchSeconds }
    return "This file: $fileText. Estimated time remaining: $batchText"
}

function Get-MediaProbe {
    param(
        [Parameter(Mandatory)][string]$Ffprobe,
        [Parameter(Mandatory)][string]$File
    )
    $run = Invoke-CapturedProcess -File $Ffprobe -Arguments @(
        '-v', 'error', '-show_format', '-show_streams', '-print_format', 'json', '--', $File
    )
    if (-not $run.StdOut) { throw "ffprobe returned nothing for $File" }
    $json = $run.StdOut | ConvertFrom-Json
    $streams = @(Get-NoteProperty $json 'streams')
    $video = $null
    foreach ($stream in $streams) {
        if ((Get-NoteProperty $stream 'codec_type') -ne 'video') { continue }
        $disposition = Get-NoteProperty $stream 'disposition'
        $attached = Get-NoteProperty $disposition 'attached_pic'
        if ([string]$attached -eq '1') { continue }
        $width = 0
        [void][int]::TryParse([string](Get-NoteProperty $stream 'width'), [ref]$width)
        if ($width -le 0) { continue }
        $video = $stream
        break
    }
    if (-not $video) { throw "No video picture in $File" }

    $audio = @($streams | Where-Object { (Get-NoteProperty $_ 'codec_type') -eq 'audio' })
    $subs = @($streams | Where-Object { (Get-NoteProperty $_ 'codec_type') -eq 'subtitle' })
    $format = Get-NoteProperty $json 'format'
    $duration = 0.0
    $durationRaw = Get-NoteProperty $format 'duration'
    if ($durationRaw) { [void][double]::TryParse([string]$durationRaw, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$duration) }
    $size = [int64]0
    $sizeRaw = Get-NoteProperty $format 'size'
    if ($sizeRaw) { [void][int64]::TryParse([string]$sizeRaw, [ref]$size) }
    if ($size -le 0 -and (Test-Path -LiteralPath $File)) {
        $size = (Get-Item -LiteralPath $File).Length
    }

    $sideTypes = New-Object System.Collections.Generic.List[string]
    foreach ($side in @($(Get-NoteProperty $video 'side_data_list'))) {
        $sideType = Get-NoteProperty $side 'side_data_type'
        if ($sideType) { [void]$sideTypes.Add([string]$sideType) }
    }
    $sideBlob = ($sideTypes -join ' | ')
    $tag = [string](Get-NoteProperty $video 'codec_tag_string')
    $isDovi = $false
    if ($tag -match '^(dvhe|dvh1|dva1|dvav)$') { $isDovi = $true }
    if ($sideBlob -match 'DOVI|Dolby Vision|dovi') { $isDovi = $true }
    if ($null -ne (Get-NoteProperty $video 'dovi_configuration')) { $isDovi = $true }

    $transfer = [string](Get-NoteProperty $video 'color_transfer')
    $isHdr10Plus = ($sideBlob -match 'HDR10\+|SMPTE2094-40|SMPTE 2094')
    $isHdr10 = ($transfer -eq 'smpte2084') -or ($sideBlob -match 'Mastering display|Content light level')
    $isHlg = ($transfer -eq 'arib-std-b67')
    $pix = [string](Get-NoteProperty $video 'pix_fmt')
    $field = [string](Get-NoteProperty $video 'field_order')
    $isInterlaced = ($field -and $field -notin @('progressive', 'unknown', ''))
    $codec = [string](Get-NoteProperty $video 'codec_name')
    $height = 0
    [void][int]::TryParse([string](Get-NoteProperty $video 'height'), [ref]$height)
    $width = 0
    [void][int]::TryParse([string](Get-NoteProperty $video 'width'), [ref]$width)
    $videoBitrate = Get-StreamBitrate $video $duration

    return [pscustomobject]@{
        Path             = $File
        DurationSec      = $duration
        SizeBytes        = $size
        VideoCodec       = $codec
        Width            = $width
        Height           = $height
        PixFmt           = $pix
        FieldOrder       = $field
        ColorTransfer    = $transfer
        CodecTag         = $tag
        Is10Bit          = ($pix -match 'p10|10le|10be')
        IsInterlaced     = [bool]$isInterlaced
        IsDolbyVision    = [bool]$isDovi
        IsHdr10Plus      = [bool]$isHdr10Plus
        IsHdr10          = [bool]$isHdr10
        IsHlg            = [bool]$isHlg
        AudioCodecs      = @($audio | ForEach-Object { [string](Get-NoteProperty $_ 'codec_name') })
        AudioCount       = @($audio).Count
        SubCodecs        = @($subs | ForEach-Object { [string](Get-NoteProperty $_ 'codec_name') })
        SubCount         = @($subs).Count
        SideData         = $sideBlob
        AlreadyEfficient = ($codec -in @('hevc', 'h265', 'av1'))
        VideoBitrate     = $videoBitrate
    }
}

function ConvertTo-PositiveInt64([string]$Text) {
    $value = [int64]0
    if ([string]::IsNullOrWhiteSpace($Text)) { return [int64]0 }
    if (-not [int64]::TryParse($Text.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
        return [int64]0
    }
    if ($value -le 0) { return [int64]0 }
    return $value
}

function Get-TaggedText($tags, [string]$Name) {
    if ($null -eq $tags -or -not $Name) { return '' }
    $direct = Get-NoteProperty $tags $Name
    if ($null -ne $direct -and [string]$direct -ne '') { return [string]$direct }
    $prefix = $Name + '-'
    foreach ($property in @($tags.PSObject.Properties)) {
        $propertyName = [string]$property.Name
        if (-not $propertyName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($null -ne $property.Value -and [string]$property.Value -ne '') { return [string]$property.Value }
    }
    return ''
}

function Get-StreamBitrate($stream, [double]$DurationSec) {
    if ($null -eq $stream) { return [int64]0 }
    $bits = ConvertTo-PositiveInt64 ([string](Get-NoteProperty $stream 'bit_rate'))
    if ($bits -gt 0) { return $bits }
    $tags = Get-NoteProperty $stream 'tags'
    $tagged = ConvertTo-PositiveInt64 (Get-TaggedText $tags 'BPS')
    if ($tagged -gt 0) { return $tagged }
    if ($DurationSec -gt 0) {
        $bytes = ConvertTo-PositiveInt64 (Get-TaggedText $tags 'NUMBER_OF_BYTES')
        if ($bytes -gt 0) { return [int64][math]::Round(($bytes * 8.0) / $DurationSec) }
    }
    return [int64]0
}

function Get-EstimatedBytes {
    param($Probe, [int]$TargetKbps)
    if ($null -eq $Probe) { return $null }
    if ($Probe.DurationSec -le 0) { return $null }
    if ($TargetKbps -le 0) { return $null }
    $other = 0.0
    if ($Probe.VideoBitrate -gt 0 -and $Probe.SizeBytes -gt 0) {
        $fileBps = ($Probe.SizeBytes * 8.0) / $Probe.DurationSec
        $other = $fileBps - $Probe.VideoBitrate
        if ($other -lt 0) { $other = 0 }
    }
    $estimate = (($TargetKbps * 1000.0) + $other) * $Probe.DurationSec / 8.0
    if ($estimate -lt 0) { return $null }
    return [int64][math]::Round($estimate)
}

function Test-ShrinkablePicture($Probe, [int]$TargetKbps, $Estimate) {
    if ($null -eq $Probe -or $TargetKbps -le 0) { return $false }
    if ($Probe.VideoBitrate -le 0 -or $Probe.SizeBytes -le 0 -or $Probe.DurationSec -le 0) { return $false }
    if ($null -eq $Estimate -or [int64]$Estimate -le 0 -or [int64]$Estimate -ge [int64]$Probe.SizeBytes) { return $false }
    $fileBps = ($Probe.SizeBytes * 8.0) / $Probe.DurationSec
    if ($fileBps -le 0 -or $Probe.VideoBitrate -lt ($fileBps * 0.4)) { return $false }
    return ($Probe.VideoBitrate -gt ($TargetKbps * 1000.0 * 1.05))
}

function Get-BloatDecision {
    param($Probe)
    $scale = Get-PictureScale -Width $Probe.Width -Height $Probe.Height
    $target = Get-TargetKbps -Width $Probe.Width -Height $Probe.Height
    $budget = $null
    if ($null -ne $scale) {
        $budget = Get-BudgetGiBPerHour -Width $Probe.Width -Height $Probe.Height -Efficient ([bool]$Probe.AlreadyEfficient)
    }
    $gibph = Get-GiBPerHour -Bytes $Probe.SizeBytes -Seconds $Probe.DurationSec
    $estimate = $null
    if ($null -ne $target) { $estimate = Get-EstimatedBytes -Probe $Probe -TargetKbps $target }

    $decision = 'lean'
    $reason = 'Under the budget for this picture size.'
    if ($Probe.IsDolbyVision) {
        $decision = 'dv'
        $reason = 'Dolby Vision is left alone.'
    }
    elseif ($Probe.DurationSec -le 0) {
        $decision = 'nodur'
        $reason = 'The duration could not be read.'
    }
    elseif ($Probe.Width -le 0 -or $Probe.Height -le 0) {
        $decision = 'nopicture'
        $reason = 'The picture size could not be read.'
    }
    elseif ($null -eq $gibph -or $null -eq $budget) {
        $decision = 'nodur'
        $reason = 'The size per hour could not be read.'
    }
    elseif ($gibph -lt $budget) {
        if (Test-ShrinkablePicture $Probe $target $estimate) {
            $decision = 'shrink'
            $reason = 'The file is under the budget line. The picture is still above the target rate, so a new file should be smaller.'
        }
        else {
            $decision = 'lean'
            $reason = 'Under the budget for this picture size.'
        }
    }
    else {
        $fileBps = ($Probe.SizeBytes * 8.0) / $Probe.DurationSec
        $targetBps = $target * 1000.0
        $videoKnown = ($Probe.VideoBitrate -gt 0 -and $fileBps -gt 0 -and $Probe.VideoBitrate -ge ($fileBps * 0.4))
        if ($videoKnown -and $Probe.VideoBitrate -le ($targetBps * 1.05)) {
            $decision = 'within'
            $reason = 'The picture is already within the target bits per second. Extra size is audio or other tracks, which stay as they are.'
        }
        else {
            $decision = 'bloated'
            $reason = 'Over the budget for this picture size.'
        }
    }

    return [pscustomobject]@{
        Decision      = $decision
        Reason        = $reason
        Scale         = $scale
        BudgetGiBph   = $budget
        TargetKbps    = $target
        GiBph         = $gibph
        EstimateBytes = $estimate
        EstimateRough = [bool]($null -ne $estimate -and $estimate -gt 0 -and $Probe.VideoBitrate -le 0)
    }
}

function Test-ForceConvertible {
    param($Decision)
    if ($null -eq $Decision) { return $false }
    $id = [string]$Decision.Decision
    if ($id -eq 'dv' -or $id -eq 'nodur' -or $id -eq 'nopicture') { return $false }
    if ($null -eq $Decision.TargetKbps) { return $false }
    $kbps = 0
    [void][int]::TryParse([string]$Decision.TargetKbps, [ref]$kbps)
    return ($kbps -gt 0)
}

function Add-ForceDirectory {
    param(
        [string]$Directory,
        [bool]$Recurse,
        $List
    )
    $leaf = [IO.Path]::GetFileName($Directory.TrimEnd('\', '/'))
    if ($leaf -eq '.vd-originals') { return }
    $files = $null
    try { $files = @([IO.Directory]::EnumerateFiles($Directory)) } catch { return }
    foreach ($file in $files) {
        if (-not (Test-VideoFileName $file)) { continue }
        [void]$List.Add($file)
    }
    if (-not $Recurse) { return }
    $dirs = $null
    try { $dirs = @([IO.Directory]::EnumerateDirectories($Directory)) } catch { return }
    foreach ($sub in $dirs) { Add-ForceDirectory -Directory $sub -Recurse $true -List $List }
}

function Get-ForceVideoPaths {
    param(
        [string]$Path,
        [bool]$Recurse
    )
    $list = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        if (Test-VideoFileName $Path) {
            try { [void]$list.Add((Get-Item -LiteralPath $Path).FullName) } catch { }
        }
        return $list.ToArray()
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    Add-ForceDirectory -Directory $Path -Recurse $Recurse -List $list
    return $list.ToArray()
}

function Format-ForceReport {
    param($Files)
    $ready = 0
    $blocked = 0
    $knownNow = [int64]0
    $knownNext = [int64]0
    $rough = $false
    $unknown = 0
    $grows = 0
    $lines = New-Object System.Collections.Generic.List[string]
    $shown = 0
    # @() around a generic list of JSON objects throws "Argument types do not match" in Windows PowerShell 5.1.
    $pending = New-Object System.Collections.ArrayList
    if ($null -eq $Files) { }
    elseif (($Files -is [System.Collections.IEnumerable]) -and -not ($Files -is [string])) {
        foreach ($row in $Files) { if ($null -ne $row) { [void]$pending.Add($row) } }
    }
    else { [void]$pending.Add($Files) }
    foreach ($file in $pending) {
        if ($null -eq $file) { continue }
        $name = [string]$file.Name
        if (-not $name) { $name = [IO.Path]::GetFileName([string]$file.Path) }
        if (-not [bool]$file.CanConvert) {
            $blocked++
            if ($shown -lt 8) {
                [void]$lines.Add($name + ' is left alone. ' + [string]$file.Reason)
                $shown++
            }
            continue
        }
        $ready++
        $size = [int64]0
        if ($null -ne $file.SizeBytes -and [string]$file.SizeBytes -ne '') { $size = [int64]$file.SizeBytes }
        $estimate = [int64]0
        $hasEstimate = $false
        if ($null -ne $file.EstimateBytes -and [string]$file.EstimateBytes -ne '') {
            $estimate = [int64]$file.EstimateBytes
            if ($estimate -gt 0) { $hasEstimate = $true }
        }
        if ([bool]$file.EstimateRough) { $rough = $true }
        $note = $name
        if (-not $hasEstimate -or $size -le 0) {
            $unknown++
            $note += ' has no size estimate.'
        }
        else {
            $knownNow += $size
            $knownNext += $estimate
            if ($estimate -ge $size) {
                $grows++
                $note += ' may not get smaller.'
            }
            else {
                $note += ' could save about ' + (Format-ByteSize ($size - $estimate)) + '.'
                if ([bool]$file.EstimateRough) { $note += ' That guess can run high.' }
            }
        }
        if ($shown -lt 8) {
            [void]$lines.Add($note)
            $shown++
        }
    }
    $total = $ready + $blocked
    if ($total -eq 0) { return 'No video files were found.' }
    $word = if ($ready -eq 1) { 'file' } else { 'files' }
    $text = "$ready $word can be converted."
    if ($knownNow -gt 0 -and $knownNext -gt 0) {
        $text += ' They are ' + (Format-ByteSize $knownNow) + ' now. The estimate is ' + (Format-ByteSize $knownNext) + '.'
        if ($knownNext -lt $knownNow) { $text += ' About ' + (Format-ByteSize ($knownNow - $knownNext)) + ' smaller.' }
        else { $text += ' The estimate is not smaller.' }
    }
    if ($unknown -eq 1) { $text += ' 1 file has no size estimate.' }
    elseif ($unknown -gt 1) { $text += " $unknown files have no size estimate." }
    if ($grows -eq 1) { $text += ' 1 file may not get smaller. A larger result is thrown away.' }
    elseif ($grows -gt 1) { $text += " $grows files may not get smaller. A larger result is thrown away." }
    if ($rough) { $text += ' A guess with no picture rate can run high.' }
    if ($blocked -eq 1) { $text += ' 1 file will be left alone.' }
    elseif ($blocked -gt 1) { $text += " $blocked files will be left alone." }
    $text += ' This test reads the files. It does not encode.'
    $hidden = $total - $shown
    if ($lines.Count -gt 0) { $text += "`r`n`r`n" + ($lines -join "`r`n") }
    if ($hidden -gt 0) { $text += "`r`n" + "and $hidden more." }
    return $text
}

function Send-ForceFile {
    param($Queue, $Probe, $Decision, [string]$Path)
    $can = Test-ForceConvertible $Decision
    $estimate = $null
    $rough = $false
    $grows = $false
    if ($null -ne $Decision) {
        if ($null -ne $Decision.EstimateBytes -and [string]$Decision.EstimateBytes -ne '') { $estimate = [int64]$Decision.EstimateBytes }
        $rough = [bool]$Decision.EstimateRough
    }
    if ($can -and $null -ne $estimate -and $estimate -gt 0 -and $null -ne $Probe -and [int64]$Probe.SizeBytes -gt 0 -and $estimate -ge [int64]$Probe.SizeBytes) {
        $grows = $true
    }
    $ten = $false
    if ($null -ne $Probe) { $ten = ([string](Get-EncoderName -Probe $Probe) -eq 'x265_10bit') }
    Send-ScanMessage $Queue @{
        Kind           = 'file'
        Path           = $Path
        Name           = [IO.Path]::GetFileName($Path)
        CanConvert     = [bool]$can
        Decision       = $(if ($Decision) { [string]$Decision.Decision } else { '' })
        Reason         = $(if ($Decision) { [string]$Decision.Reason } else { '' })
        Width          = $(if ($Probe) { [int]$Probe.Width } else { 0 })
        Height         = $(if ($Probe) { [int]$Probe.Height } else { 0 })
        DurationSec    = $(if ($Probe) { [double]$Probe.DurationSec } else { 0 })
        SizeBytes      = $(if ($Probe) { [int64]$Probe.SizeBytes } else { [int64]0 })
        GiBph          = $(if ($Decision) { $Decision.GiBph } else { $null })
        BudgetGiBph    = $(if ($Decision) { $Decision.BudgetGiBph } else { $null })
        TargetKbps     = $(if ($Decision) { [int]$Decision.TargetKbps } else { 0 })
        EstimateBytes  = $estimate
        EstimateRough  = [bool]$rough
        Grows          = [bool]$grows
        VideoBitrate   = $(if ($Probe) { [int64]$Probe.VideoBitrate } else { [int64]0 })
        Codec          = $(if ($Probe) { [string]$Probe.VideoCodec } else { '' })
        TenBit         = [bool]$ten
    }
}

function Add-ForceWalkDirectory {
    param(
        [string]$Directory,
        [bool]$Recurse,
        [bool]$ProbeFiles,
        [string]$Ffprobe,
        $Queue,
        $Cancel,
        $State
    )
    if ($Cancel.Stop) { $State.Cancelled = $true; return }
    $leaf = [IO.Path]::GetFileName($Directory.TrimEnd('\', '/'))
    if ($leaf -eq '.vd-originals') { return }
    $files = $null
    try { $files = @([IO.Directory]::EnumerateFiles($Directory)) }
    catch {
        $State.Errors++
        if ($State.Samples.Count -lt 8) { [void]$State.Samples.Add($_.Exception.Message) }
        return
    }
    foreach ($file in $files) {
        if ($Cancel.Stop) { $State.Cancelled = $true; return }
        if (-not (Test-VideoFileName $file)) { continue }
        $State.Seen++
        $name = [IO.Path]::GetFileName($file)
        Send-ScanMessage $Queue @{ Kind = 'progress'; Seen = $State.Seen; Name = $name }
        if (-not $ProbeFiles) {
            $length = [int64]0
            try { $length = [int64](Get-Item -LiteralPath $file).Length } catch { }
            Send-ScanMessage $Queue @{
                Kind = 'file'; Path = $file; Name = $name; CanConvert = $true
                Decision = ''; Reason = ''; Width = 0; Height = 0; DurationSec = 0
                SizeBytes = $length; TargetKbps = 0; EstimateBytes = $null
                EstimateRough = $false; Grows = $false; VideoBitrate = 0; Codec = ''; TenBit = $false
            }
            $State.Ready++
            continue
        }
        try {
            $probed = Get-MediaProbe -Ffprobe $Ffprobe -File $file
            $decision = Get-BloatDecision -Probe $probed
            if (Test-ForceConvertible $decision) { $State.Ready++ } else { $State.Blocked++ }
            Send-ForceFile -Queue $Queue -Probe $probed -Decision $decision -Path $file
        }
        catch {
            $State.Errors++
            $State.Blocked++
            if ($State.Samples.Count -lt 8) { [void]$State.Samples.Add("$name`: $($_.Exception.Message)") }
            Send-ScanMessage $Queue @{
                Kind = 'file'; Path = $file; Name = $name; CanConvert = $false
                Decision = 'error'; Reason = $_.Exception.Message
                Width = 0; Height = 0; DurationSec = 0; SizeBytes = 0; TargetKbps = 0
                EstimateBytes = $null; EstimateRough = $false; Grows = $false
                VideoBitrate = 0; Codec = ''; TenBit = $false
            }
        }
    }
    if (-not $Recurse) { return }
    $dirs = $null
    try { $dirs = @([IO.Directory]::EnumerateDirectories($Directory)) }
    catch {
        $State.Errors++
        if ($State.Samples.Count -lt 8) { [void]$State.Samples.Add($_.Exception.Message) }
        return
    }
    foreach ($sub in $dirs) {
        if ($Cancel.Stop) { $State.Cancelled = $true; return }
        Add-ForceWalkDirectory -Directory $sub -Recurse $true -ProbeFiles $ProbeFiles -Ffprobe $Ffprobe -Queue $Queue -Cancel $Cancel -State $State
    }
}

function Invoke-ForceWalk {
    param(
        [Parameter(Mandatory)][string]$Path,
        [bool]$Recurse,
        [bool]$ProbeFiles,
        [string]$Ffprobe,
        $Queue,
        $Cancel
    )
    $samples = New-Object System.Collections.Generic.List[string]
    $state = @{ Seen = 0; Ready = 0; Blocked = 0; Errors = 0; Cancelled = $false; Samples = $samples }
    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            if (-not (Test-VideoFileName $Path)) { throw 'That file is not a video this program can convert.' }
            $full = (Get-Item -LiteralPath $Path).FullName
            $state.Seen = 1
            Send-ScanMessage $Queue @{ Kind = 'progress'; Seen = 1; Name = [IO.Path]::GetFileName($full) }
            if (-not $ProbeFiles) {
                $length = [int64](Get-Item -LiteralPath $full).Length
                Send-ScanMessage $Queue @{
                    Kind = 'file'; Path = $full; Name = [IO.Path]::GetFileName($full); CanConvert = $true
                    Decision = ''; Reason = ''; Width = 0; Height = 0; DurationSec = 0
                    SizeBytes = $length; TargetKbps = 0; EstimateBytes = $null
                    EstimateRough = $false; Grows = $false; VideoBitrate = 0; Codec = ''; TenBit = $false
                }
                $state.Ready = 1
            }
            else {
                $probed = Get-MediaProbe -Ffprobe $Ffprobe -File $full
                $decision = Get-BloatDecision -Probe $probed
                if (Test-ForceConvertible $decision) { $state.Ready = 1 } else { $state.Blocked = 1 }
                Send-ForceFile -Queue $Queue -Probe $probed -Decision $decision -Path $full
            }
        }
        elseif (Test-Path -LiteralPath $Path -PathType Container) {
            Add-ForceWalkDirectory -Directory $Path -Recurse $Recurse -ProbeFiles $ProbeFiles -Ffprobe $Ffprobe -Queue $Queue -Cancel $Cancel -State $state
        }
        else { throw "That path was not found: $Path" }
    }
    catch {
        $state.Errors++
        if ($state.Samples.Count -lt 8) { [void]$state.Samples.Add($_.Exception.Message) }
    }
    finally {
        Send-ScanMessage $Queue @{
            Kind      = 'done'
            Seen      = $state.Seen
            Ready     = $state.Ready
            Blocked   = $state.Blocked
            Errors    = $state.Errors
            Samples   = ($state.Samples -join ' | ')
            Cancelled = [bool]$state.Cancelled
        }
    }
}

function Get-EncoderName {
    param($Probe)
    if ($Probe.Is10Bit -or $Probe.IsHdr10 -or $Probe.IsHdr10Plus -or $Probe.IsHlg) { return 'x265_10bit' }
    return 'x265'
}

function ConvertTo-CpuTargetPercent {
    param($Value)
    $number = 0
    if (-not [int]::TryParse([string]$Value, [ref]$number)) { return 100 }
    if (@(25, 50, 75, 95, 100) -contains $number) { return $number }
    return 100
}

function Get-EncoderThreadCount {
    param($Width, $Height, [int]$NodeCap)
    $pixels = [int64]0
    $wide = 0
    $high = 0
    [void][int]::TryParse([string]$Width, [ref]$wide)
    [void][int]::TryParse([string]$Height, [ref]$high)
    if ($wide -gt 0 -and $high -gt 0) { $pixels = [int64]$wide * [int64]$high }
    $want = 8
    if ($pixels -gt 0 -and $pixels -lt 600000) { $want = 3 }
    elseif ($pixels -gt 0 -and $pixels -lt 1500000) { $want = 4 }
    if ($NodeCap -lt 1) { $NodeCap = 1 }
    if ($want -gt $NodeCap) { $want = $NodeCap }
    if ($want -lt 1) { $want = 1 }
    return $want
}

function Get-SystemReserve {
    param([int]$Cores)
    if ($Cores -le 1) { return 0 }
    if ($Cores -lt 8) { return 1 }
    return 2
}

function Get-SafeCoreBudget {
    param([int]$Cores)
    if ($Cores -lt 1) { $Cores = 1 }
    $safe = $Cores - (Get-SystemReserve $Cores)
    if ($safe -lt 1) { $safe = 1 }
    return $safe
}

function Get-TargetCoreBudget {
    param([int]$Cores, $Percent)
    $safe = Get-SafeCoreBudget $Cores
    $pct = ConvertTo-CpuTargetPercent $Percent
    if ($pct -ge 100) { $budget = $safe }
    else { $budget = [int][Math]::Floor(($safe * $pct) / 100) }
    if ($budget -lt 1) { $budget = 1 }
    if ($budget -gt $safe) { $budget = $safe }
    return $budget
}

function Get-SplitCoreBudget {
    param([int[]]$NodeCores, [int]$Budget)
    $caps = New-Object System.Collections.Generic.List[int]
    foreach ($item in @($NodeCores)) {
        $number = [int]$item
        if ($number -lt 1) { $number = 1 }
        [void]$caps.Add($number)
    }
    if ($caps.Count -eq 0) { [void]$caps.Add(1) }
    $left = $Budget
    if ($left -lt 1) { $left = 1 }
    $out = New-Object int[] $caps.Count
    while ($left -gt 0) {
        $progressed = $false
        for ($index = 0; $index -lt $caps.Count; $index++) {
            if ($left -le 0) { break }
            if ($out[$index] -lt $caps[$index]) {
                $out[$index] = $out[$index] + 1
                $left = $left - 1
                $progressed = $true
            }
        }
        if (-not $progressed) { break }
    }
    if (($out | Measure-Object -Sum).Sum -lt 1) { $out[0] = 1 }
    return @($out)
}

function Get-DynamicLaneCount {
    param([int]$Files, [int]$Budget)
    if ($Files -le 1) { return 1 }
    $cores = $Budget
    if ($cores -lt 1) { $cores = 1 }
    $lanes = [int][Math]::Floor($cores / 3)
    if ($lanes -lt 1) { $lanes = 1 }
    if ($lanes -gt $Files) { $lanes = $Files }
    return $lanes
}

function New-EncodeAdmission {
    param([int[]]$NodeCores)
    $capacity = New-Object System.Collections.Generic.List[int]
    foreach ($item in @($NodeCores)) {
        $number = [int]$item
        if ($number -lt 1) { $number = 1 }
        [void]$capacity.Add($number)
    }
    if ($capacity.Count -eq 0) { [void]$capacity.Add(1) }
    $free = New-Object int[] $capacity.Count
    for ($index = 0; $index -lt $capacity.Count; $index++) { $free[$index] = $capacity[$index] }
    return [pscustomobject]@{
        Capacity = @($capacity)
        Free = $free
        Running = @{}
    }
}

function Invoke-AdmitHead {
    param($Admission, [string]$Key, [int]$Threads)
    if ($Admission.Running.ContainsKey($Key)) { return [int]$Admission.Running[$Key].Node }
    $need = $Threads
    if ($need -lt 1) { $need = 1 }
    $largest = 1
    foreach ($cap in @($Admission.Capacity)) { if ([int]$cap -gt $largest) { $largest = [int]$cap } }
    if ($need -gt $largest) { $need = $largest }
    for ($index = 0; $index -lt $Admission.Free.Count; $index++) {
        if ($Admission.Free[$index] -ge $need -and $need -le [int]$Admission.Capacity[$index]) {
            $Admission.Free[$index] = $Admission.Free[$index] - $need
            $Admission.Running[$Key] = @{ Node = $index; Threads = $need }
            return $index
        }
    }
    return -1
}

function Undo-Admit {
    param($Admission, [string]$Key)
    if (-not $Admission -or -not $Key) { return }
    if (-not $Admission.Running.ContainsKey($Key)) { return }
    $held = $Admission.Running[$Key]
    $Admission.Free[[int]$held.Node] = $Admission.Free[[int]$held.Node] + [int]$held.Threads
    [void]$Admission.Running.Remove($Key)
}

function Resize-Admit {
    param($Admission, [string]$Key, [int]$Threads)
    if (-not $Admission.Running.ContainsKey($Key)) { return (Invoke-AdmitHead -Admission $Admission -Key $Key -Threads $Threads) }
    $node = [int]$Admission.Running[$Key].Node
    Undo-Admit -Admission $Admission -Key $Key
    $need = $Threads
    if ($need -lt 1) { $need = 1 }
    $largest = 1
    foreach ($cap in @($Admission.Capacity)) { if ([int]$cap -gt $largest) { $largest = [int]$cap } }
    if ($need -gt $largest) { $need = $largest }
    $order = New-Object System.Collections.Generic.List[int]
    [void]$order.Add($node)
    for ($index = 0; $index -lt $Admission.Free.Count; $index++) {
        if ($index -ne $node) { [void]$order.Add($index) }
    }
    foreach ($index in $order) {
        if ($Admission.Free[$index] -ge $need -and $need -le [int]$Admission.Capacity[$index]) {
            $Admission.Free[$index] = $Admission.Free[$index] - $need
            $Admission.Running[$Key] = @{ Node = $index; Threads = $need }
            return $index
        }
    }
    return -1
}

function Get-HandBrakeArguments {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Temp,
        $Probe,
        [Parameter(Mandatory)][int]$VideoKbps,
        [Parameter(Mandatory)][string]$Encoder,
        [switch]$ReencodeAudio,
        [int]$ThreadPool = 0,
        [switch]$SinglePass
    )
    $fallback = 'none'
    if ($ReencodeAudio) { $fallback = 'av_aac' }
    $arguments = @(
        '-i', $Source,
        '-o', $Temp,
        '--format', 'av_mkv',
        '--encoder', $Encoder,
        '--encoder-preset', 'medium',
        '--vb', "$VideoKbps",
        '--vfr',
        '--crop-mode', 'none',
        '--crop', '0:0:0:0',
        '--markers',
        '--all-audio',
        '--aencoder', 'copy',
        '--audio-copy-mask', $script:AudioCopyMask,
        '--audio-fallback', $fallback
    )
    if ($SinglePass) {
        $arguments += @('--no-multi-pass', '--no-turbo')
    }
    else {
        $arguments += @('--multi-pass', '--turbo')
    }
    $subCount = 0
    if ($Probe -and $null -ne $Probe.SubCount) { $subCount = [int]$Probe.SubCount }
    if ($subCount -gt 0) {
        $arguments += @(
            '--all-subtitles',
            '--subtitle-burned=none',
            '--subtitle-default=none',
            '--keep-subname'
        )
    }
    else {
        $arguments += @('--subtitle', 'none')
    }
    if ($Probe.IsHdr10Plus) {
        $arguments += @('--hdr-dynamic-metadata', 'hdr10plus')
    }
    if ($Probe.IsInterlaced) {
        $arguments += @('--comb-detect', 'default', '--decomb')
    }
    else {
        $arguments += @('--no-comb-detect', '--no-deinterlace', '--no-decomb', '--no-bwdif')
    }
    if ($ThreadPool -gt 0) {
        $arguments += @('--encopts', ('pools=' + $ThreadPool))
    }
    return $arguments
}

function Test-EqualTimestampLine([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $trimmed = $Text.Trim()
    if ($trimmed -notmatch '^(?:\[[^\]]+\]\s*)?Application provided invalid, non monotonically increasing dts to muxer in stream \d+:\s*(\d+)\s*>=\s*(\d+)\s*$') {
        return $false
    }
    return ($Matches[1] -eq $Matches[2])
}

function Test-AacSbrFactorLine([string]$Text) {
    # FFmpeg logs this when a seek lands in copied HE-AAC, then keeps decoding.
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text.Trim() -match '^(?:\[[^\]]+\]\s*)*(?:noise_facs_q|env_facs_q) \d+ is invalid\s*$')
}

function Test-RepeatedMessageLine([string]$Text) {
    # FFmpeg folds a run of the same note into this line.
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text.Trim() -match '^Last message repeated \d+ times?\s*$')
}

function Test-HarmlessDecodeNote([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $true }
    $lines = @($Text -split '\s+\|\s+|\r?\n' | Where-Object { $_ -and $_.Trim() })
    if ($lines.Count -eq 0) { return $true }
    foreach ($line in $lines) {
        $body = $line.Trim()
        if ((Test-EqualTimestampLine $body) -or (Test-AacSbrFactorLine $body) -or (Test-RepeatedMessageLine $body)) { continue }
        return $false
    }
    return $true
}

function Get-Ac3FrameSize([byte[]]$Data, [int]$Offset) {
    if ($null -eq $Data -or $Offset -lt 0 -or ($Offset + 5) -gt $Data.Length) { return 0 }
    if ($Data[$Offset] -ne 0x0B -or $Data[$Offset + 1] -ne 0x77) { return 0 }
    $fscod = [int]($Data[$Offset + 4] -shr 6)
    $code = [int]($Data[$Offset + 4] -band 0x3F)
    if ($fscod -gt 2 -or $code -gt 37) { return 0 }
    $words = [int]$script:Ac3FrameWords[$code][$fscod]
    if ($words -le 0) { return 0 }
    return ($words * 2)
}

function Test-Ac3ShortTailBytes([byte[]]$Data) {
    if ($null -eq $Data -or $Data.Length -lt 16) { return $false }
    $start = -1
    $limit = $Data.Length - 5
    for ($i = 0; $i -lt $limit; $i++) {
        $size = Get-Ac3FrameSize $Data $i
        if ($size -lt 64) { continue }
        $next = $i + $size
        if ($next -ge $Data.Length) { continue }
        if ((Get-Ac3FrameSize $Data $next) -gt 0) {
            $start = $i
            break
        }
    }
    if ($start -lt 0) { return $false }
    $pos = $start
    $frames = 0
    while ($pos -lt $Data.Length) {
        $size = Get-Ac3FrameSize $Data $pos
        if ($size -lt 64) { return $false }
        if (($pos + $size) -gt $Data.Length) {
            return ($frames -ge 2)
        }
        if (($pos + $size) -eq $Data.Length) { return $false }
        $frames++
        $pos += $size
    }
    return $false
}

function Test-TrailingAc3Note([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $lines = @($Text -split '\s+\|\s+|\r?\n' | Where-Object { $_ -and $_.Trim() })
    if ($lines.Count -eq 0) { return $false }
    $incomplete = 0
    foreach ($line in $lines) {
        $body = $line.Trim()
        if ($body -match '^decode Last exit=(-?\d+)\s+(.*)$') {
            $exitCode = [int64]$Matches[1]
            if ($exitCode -eq 0) { return $false }
            $body = [string]$Matches[2]
        }
        # Equal timestamps are already harmless. A VirtualDub AC3 tail can
        # show up in the same last-15-second check, and both are allowed.
        if (Test-EqualTimestampLine $body) { continue }
        $known = $false
        if ($body -match '^\[ac3 @ [0-9A-Fa-fx]+\] incomplete frame$') {
            $incomplete++
            $known = $true
        }
        elseif ($body -match '^\[aist#\d+:\d+/ac3 @ [^\]]+\] \[dec:ac3 @ [^\]]+\] corrupt decoded frame$') {
            $known = $true
        }
        elseif ($body -match '^\[aist#\d+:\d+/ac3 @ [^\]]+\] \[dec:ac3 @ [^\]]+\] Error processing packet in decoder: Invalid data found when processing input$') {
            $known = $true
        }
        elseif ($body -match '^\[aist#\d+:\d+/ac3 @ [^\]]+\] \[dec:ac3 @ [^\]]+\] Error submitting packet to decoder: Invalid data found when processing input$') {
            $known = $true
        }
        elseif ($body -match '^\[aist#\d+:\d+/ac3 @ [^\]]+\] \[dec:ac3 @ [^\]]+\] Task finished with error code: -1094995529 \(Invalid data found when processing input\)$') {
            $known = $true
        }
        elseif ($body -match '^\[aist#\d+:\d+/ac3 @ [^\]]+\] \[dec:ac3 @ [^\]]+\] Terminating thread with return code -1094995529 \(Invalid data found when processing input\)$') {
            $known = $true
        }
        if (-not $known) { return $false }
    }
    return ($incomplete -eq 1)
}

function Test-CopiedAc3([string[]]$SourceCodecs, [string[]]$OutputCodecs) {
    $source = @()
    $output = @()
    if ($null -ne $SourceCodecs) { $source = @($SourceCodecs) }
    if ($null -ne $OutputCodecs) { $output = @($OutputCodecs) }
    $found = $false
    for ($i = 0; $i -lt $source.Count; $i++) {
        $left = [string]$source[$i]
        if ($left.Trim().ToLowerInvariant() -ne 'ac3') { continue }
        $right = ''
        if ($i -lt $output.Count) { $right = [string]$output[$i] }
        if ($right.Trim().ToLowerInvariant() -ne 'ac3') { return $false }
        $found = $true
    }
    return $found
}

function Test-OneAc3ShortTail {
    param(
        [Parameter(Mandatory)][string]$Ffmpeg,
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][int]$AudioIndex
    )
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('vd-ac3-' + [guid]::NewGuid().ToString('n') + '.ac3')
    try {
        $run = Invoke-CapturedProcess -File $Ffmpeg -Arguments @(
            '-y', '-hide_banner', '-nostdin', '-v', 'error',
            '-sseof', '-3', '-i', $File,
            '-map', "0:a:$AudioIndex",
            '-c', 'copy', '-f', 'ac3', $temp
        )
        if ($run.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $temp)) { return $false }
        $bytes = [IO.File]::ReadAllBytes($temp)
        return (Test-Ac3ShortTailBytes $bytes)
    }
    catch {
        return $false
    }
    finally {
        if (Test-Path -LiteralPath $temp) {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-SourceAc3ShortTail {
    param(
        [Parameter(Mandatory)][string]$Ffmpeg,
        [Parameter(Mandatory)][string]$File,
        [string[]]$Codecs
    )
    if ([string]::IsNullOrWhiteSpace($File) -or -not (Test-Path -LiteralPath $File)) { return $false }
    $names = @()
    if ($null -ne $Codecs) { $names = @($Codecs) }
    $indexes = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $names.Count; $i++) {
        if ([string]$names[$i] -and [string]$names[$i].Trim().ToLowerInvariant() -eq 'ac3') {
            $indexes.Add($i)
        }
    }
    if ($indexes.Count -eq 0) { return $false }
    foreach ($index in $indexes) {
        if (-not (Test-OneAc3ShortTail -Ffmpeg $Ffmpeg -File $File -AudioIndex $index)) { return $false }
    }
    return $true
}

function Test-DecodeWindow {
    param(
        [Parameter(Mandatory)][string]$Ffmpeg,
        [Parameter(Mandatory)][string]$File,
        [double]$DurationSec,
        [ValidateSet('First', 'Last')][string]$Window
    )
    $seconds = 15
    if ($DurationSec -gt 0 -and $DurationSec -lt $seconds) {
        $seconds = [math]::Max(1, [int][math]::Floor($DurationSec))
    }
    $ffArgs = @('-hide_banner', '-nostdin', '-v', 'error', '-xerror')
    if ($Window -eq 'Last' -and $DurationSec -gt $seconds) {
        $ffArgs += @('-sseof', ('-{0}' -f $seconds))
    }
    elseif ($Window -eq 'First') {
        $ffArgs += @('-ss', '0')
    }
    $ffArgs += @('-t', "$seconds", '-i', $File, '-f', 'null', '-')
    $run = Invoke-CapturedProcess -File $Ffmpeg -Arguments $ffArgs
    $err = (($run.StdOut + "`n" + $run.StdErr) -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^\s*$' }) -join ' | '
    # -xerror turns a recovered decoder note into a non-zero exit. Equal
    # timestamps and an HE-AAC factor warning from a seek are recovered notes.
    # A blank failure is still a failure.
    if ((Test-HarmlessDecodeNote $err) -and -not [string]::IsNullOrWhiteSpace($err)) {
        return [pscustomobject]@{ Ok = $true; Detail = '' }
    }
    if ($run.ExitCode -ne 0 -or -not (Test-HarmlessDecodeNote $err)) {
        return [pscustomobject]@{ Ok = $false; Detail = "decode $Window exit=$($run.ExitCode) $err" }
    }
    return [pscustomobject]@{ Ok = $true; Detail = '' }
}

function Test-CopyableAudioCodec([string]$Codec) {
    if ([string]::IsNullOrWhiteSpace($Codec)) { return $false }
    $name = $Codec.Trim().ToLowerInvariant()
    foreach ($allowed in ($script:AudioCopyMask -split ',')) {
        if ($name -eq $allowed.Trim().ToLowerInvariant()) { return $true }
    }
    return $false
}

function Test-AudioFallbackLog([string]$Log) {
    if ([string]::IsNullOrEmpty($Log)) { return $false }
    return [bool]($Log -match 'passthru not possible|Auto Passthru: no codecs allowed|using fallback encoder')
}

function Get-AudioFallbackReason {
    param(
        [string]$Log,
        [switch]$AllowReencode
    )
    if ($AllowReencode) { return '' }
    if (Test-AudioFallbackLog $Log) { return 'audio could not be copied' }
    return ''
}

function Get-AudioChangeReasons {
    param(
        [string[]]$SourceCodecs,
        [string[]]$OutputCodecs,
        [switch]$AllowReencode
    )
    $reasons = New-Object System.Collections.Generic.List[string]
    $source = @()
    $output = @()
    if ($null -ne $SourceCodecs) { $source = @($SourceCodecs) }
    if ($null -ne $OutputCodecs) { $output = @($OutputCodecs) }
    if ($source.Count -ne $output.Count) {
        $reasons.Add("audio tracks changed from $($source.Count) to $($output.Count)")
    }
    $slots = [math]::Max($source.Count, $output.Count)
    for ($i = 0; $i -lt $slots; $i++) {
        $left = if ($i -lt $source.Count) { [string]$source[$i] } else { 'missing' }
        $right = if ($i -lt $output.Count) { [string]$output[$i] } else { 'missing' }
        if ($left -eq $right) { continue }
        $reencoded = $AllowReencode -and -not (Test-CopyableAudioCodec $left) -and ($right.ToLowerInvariant() -eq 'aac')
        if ($reencoded) { continue }
        $reasons.Add("audio $i changed from $left to $right")
    }
    return @($reasons.ToArray())
}

function Test-SizeSkipReason([string]$Reason) {
    $parts = @(([string]$Reason) -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($parts.Count -eq 0) { return $false }
    foreach ($part in $parts) {
        if ($part -ne 'the new file is not smaller' -and $part -ne 'the new file is not smaller per hour') {
            return $false
        }
    }
    return $true
}

function Get-LargerFileNote {
    param(
        [string]$Reason,
        [int64]$SourceBytes = 0,
        [int64]$NewBytes = 0,
        [int]$TargetKbps = 0,
        [string[]]$SourceCodecs,
        [string[]]$OutputCodecs
    )
    if ([string]$Reason -notmatch 'the new file is not smaller') { return '' }
    $source = @()
    $output = @()
    if ($null -ne $SourceCodecs) { $source = @($SourceCodecs) }
    if ($null -ne $OutputCodecs) { $output = @($OutputCodecs) }
    $reencoded = $false
    $copied = $true
    $slots = [math]::Min($source.Count, $output.Count)
    for ($i = 0; $i -lt $slots; $i++) {
        $left = [string]$source[$i]
        $right = [string]$output[$i]
        if ($left -eq $right) { continue }
        $copied = $false
        if ($right.ToLowerInvariant() -eq 'aac' -and -not (Test-CopyableAudioCodec $left)) { $reencoded = $true }
    }
    if ($output.Count -lt $source.Count) { $copied = $false }
    $sentences = New-Object System.Collections.Generic.List[string]
    $sentences.Add('The original was left in place.')
    $rate = 'the target rate'
    if ($TargetKbps -gt 0) { $rate = "$TargetKbps kbps" }
    if ($reencoded) {
        $sentences.Add("The picture was encoded at $rate. Audio that could not be copied was re-encoded to AAC, and the rest was copied.")
    }
    elseif ($copied) {
        $sentences.Add("The picture was encoded at $rate, and the audio was copied as it was.")
    }
    else {
        $sentences.Add("The picture was encoded at $rate.")
    }
    if ($SourceBytes -gt 0 -and $NewBytes -ge $SourceBytes) {
        $sentences.Add("Together that made $(Format-ByteSize $NewBytes), which is not smaller than the original $(Format-ByteSize $SourceBytes).")
    }
    elseif ($SourceBytes -gt 0 -and $NewBytes -gt 0) {
        $sentences.Add("The new file is $(Format-ByteSize $NewBytes) and the original is $(Format-ByteSize $SourceBytes). It is not smaller for the length of the video.")
    }
    else {
        $sentences.Add('Together that is not smaller than the original.')
    }
    $sentences.Add('That happens when the target rate plus the audio is more than this file already used.')
    return ($sentences -join ' ')
}

function Get-PacketSpanSec {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $start = [double]::MaxValue
    $end = [double]::MinValue
    $seen = $false
    $stamp = 0.0
    $duration = 0.0
    foreach ($line in ($Text -split '\r?\n')) {
        if (-not $line) { continue }
        $part = $line.Split(',')
        if ($part.Count -lt 3) { continue }
        $hasDts = [double]::TryParse($part[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$stamp)
        if (-not $hasDts) {
            $hasPts = [double]::TryParse($part[0], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$stamp)
            if (-not $hasPts) { continue }
        }
        if ($stamp -lt 0 -or [double]::IsNaN($stamp) -or [double]::IsInfinity($stamp)) { continue }
        $duration = 0.0
        [void][double]::TryParse($part[2], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$duration)
        if ($duration -lt 0 -or $duration -gt 5 -or [double]::IsNaN($duration) -or [double]::IsInfinity($duration)) { $duration = 0 }
        $packetEnd = $stamp + $duration
        if ($stamp -lt $start) { $start = $stamp }
        if ($packetEnd -gt $end) { $end = $packetEnd }
        $seen = $true
    }
    if (-not $seen) { return $null }
    $span = $end - $start
    if ($span -le 0) { return $null }
    return $span
}

function Get-FrameSeconds {
    param([string]$Rate)
    if ([string]::IsNullOrWhiteSpace($Rate) -or $Rate -eq '0/0') { return 0.0 }
    $fps = 0.0
    if ($Rate -match '^(\d+(?:\.\d+)?)/(\d+(?:\.\d+)?)$') {
        $num = 0.0
        $den = 0.0
        [void][double]::TryParse($Matches[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$num)
        [void][double]::TryParse($Matches[2], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$den)
        if ($num -le 0 -or $den -le 0) { return 0.0 }
        $fps = $num / $den
    }
    else {
        [void][double]::TryParse($Rate, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$fps)
    }
    if ($fps -lt 5 -or $fps -gt 120) { return 0.0 }
    return (1.0 / $fps)
}

function Get-AudioSamplesPerPacket {
    param([string]$Codec, [string]$Profile)
    $name = ''
    if ($Codec) { $name = $Codec.ToLowerInvariant() }
    $prof = ''
    if ($Profile) { $prof = $Profile.ToLowerInvariant() }
    if ($name -eq 'mp3' -or $name -eq 'mp2') { return 1152 }
    if ($name -eq 'ac3') { return 1536 }
    if ($name -eq 'aac' -or $name -eq 'aac_latm') {
        if ($prof -match 'he-aac|^he|sbr') { return 2048 }
        return 1024
    }
    return 0
}

function Get-PresentationCount {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 0 }
    $count = 0
    $stamp = 0.0
    foreach ($line in ($Text -split '\r?\n')) {
        if (-not $line) { continue }
        $token = $line.Split(',')[0].Trim()
        if (-not $token -or $token -eq 'N/A') { continue }
        $ok = [double]::TryParse($token, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$stamp)
        if ($ok -and $stamp -ge 0 -and -not [double]::IsNaN($stamp) -and -not [double]::IsInfinity($stamp)) { $count++ }
    }
    return $count
}

function Get-PacketCsv {
    param([string]$Ffprobe, [string]$File, [string]$Selector)
    $run = Invoke-CapturedProcess -File $Ffprobe -Arguments @(
        '-v', 'error',
        '-select_streams', $Selector,
        '-show_entries', 'packet=pts_time,dts_time,duration_time',
        '-of', 'csv=p=0',
        '--', $File
    )
    return [string]$run.StdOut
}

function Get-DurationEvidence {
    param([string]$Ffprobe, [string]$File)
    $empty = [pscustomobject]@{ IndexedSec = 0.0; PictureSec = 0.0; AudioSec = 0.0 }
    if (-not $Ffprobe -or -not $File -or -not (Test-Path -LiteralPath $Ffprobe) -or -not (Test-Path -LiteralPath $File)) { return $empty }
    $run = Invoke-CapturedProcess -File $Ffprobe -Arguments @(
        '-v', 'error', '-show_streams', '-print_format', 'json', '--', $File
    )
    if (-not $run.StdOut) { return $empty }
    try { $json = $run.StdOut | ConvertFrom-Json } catch { return $empty }
    $streams = @($(Get-NoteProperty $json 'streams'))
    $video = $null
    $audios = @()
    foreach ($stream in $streams) {
        $kind = [string](Get-NoteProperty $stream 'codec_type')
        if ($kind -eq 'audio') { $audios += $stream; continue }
        if ($kind -ne 'video' -or $null -ne $video) { continue }
        $disposition = Get-NoteProperty $stream 'disposition'
        if ([string](Get-NoteProperty $disposition 'attached_pic') -eq '1') { continue }
        $width = 0
        [void][int]::TryParse([string](Get-NoteProperty $stream 'width'), [ref]$width)
        if ($width -le 0) { continue }
        $video = $stream
    }
    $rate = ''
    if ($video) {
        $rate = [string](Get-NoteProperty $video 'avg_frame_rate')
        if (-not $rate -or $rate -eq '0/0') { $rate = [string](Get-NoteProperty $video 'r_frame_rate') }
    }
    $frame = Get-FrameSeconds $rate
    $chunks = New-Object System.Collections.Generic.List[string]
    $videoCsv = Get-PacketCsv -Ffprobe $Ffprobe -File $File -Selector 'v:0'
    $picture = 0.0
    if ($videoCsv) {
        [void]$chunks.Add($videoCsv)
        if ($frame -gt 0) { $picture = (Get-PresentationCount $videoCsv) * $frame }
    }
    $audioSec = -1.0
    if ($audios.Count -gt 0) {
        $audioSec = 0.0
        $clocks = @()
        $measurable = $true
        for ($i = 0; $i -lt $audios.Count; $i++) {
            $samples = Get-AudioSamplesPerPacket -Codec ([string](Get-NoteProperty $audios[$i] 'codec_name')) -Profile ([string](Get-NoteProperty $audios[$i] 'profile'))
            $sampleRate = 0
            [void][int]::TryParse([string](Get-NoteProperty $audios[$i] 'sample_rate'), [ref]$sampleRate)
            $csv = Get-PacketCsv -Ffprobe $Ffprobe -File $File -Selector "a:$i"
            if ($csv) { [void]$chunks.Add($csv) }
            if ($samples -le 0 -or $sampleRate -le 0 -or -not $csv) { $measurable = $false; continue }
            $clocks += ((Get-PresentationCount $csv) * $samples) / [double]$sampleRate
        }
        if ($measurable -and $clocks.Count -gt 0) {
            $first = [double]$clocks[0]
            $close = $true
            foreach ($clock in $clocks) {
                if ([math]::Abs([double]$clock - $first) -gt 2) { $close = $false }
            }
            if ($close) { $audioSec = $first }
        }
    }
    $span = Get-PacketSpanSec ($chunks -join "`n")
    $indexed = 0.0
    if ($null -ne $span) { $indexed = [double]$span }
    return [pscustomobject]@{
        IndexedSec = $indexed
        PictureSec = [double]$picture
        AudioSec   = [double]$audioSec
    }
}

function Get-IndexedDurationSec {
    param([string]$Ffprobe, [string]$File)
    if (-not $Ffprobe -or -not $File -or -not (Test-Path -LiteralPath $Ffprobe) -or -not (Test-Path -LiteralPath $File)) { return $null }
    $text = New-Object System.Text.StringBuilder
    foreach ($selector in @('v:0', 'a')) {
        $run = Invoke-CapturedProcess -File $Ffprobe -Arguments @(
            '-v', 'error',
            '-select_streams', $selector,
            '-show_entries', 'packet=pts_time,dts_time,duration_time',
            '-of', 'csv=p=0',
            '--', $File
        )
        if ($run.StdOut) { [void]$text.AppendLine([string]$run.StdOut) }
    }
    return Get-PacketSpanSec $text.ToString()
}

function Get-DurationBasis {
    param(
        [double]$HeaderSec,
        [double]$OutputSec,
        [double]$IndexedSec,
        [double]$PictureSec = 0,
        [double]$AudioSec = 0
    )
    $limit = 2.0
    $basis = $HeaderSec
    $headerGap = [math]::Abs($OutputSec - $HeaderSec)
    if ($headerGap -gt $limit -and $IndexedSec -gt 0) {
        $headerOverstates = ($HeaderSec - $IndexedSec) -gt $limit
        $outputMatchesIndex = [math]::Abs($OutputSec - $IndexedSec) -le $limit
        if ($headerOverstates -and $outputMatchesIndex) { $basis = $IndexedSec }
    }
    # A shared timestamp hole makes the header longer than the pictures.
    # Keep the encode when the new file still matches the picture clock and the audio clock.
    # AudioSec below 0 means the file has no audio. Zero means the clock was not read.
    $pictureMatches = ($PictureSec -gt 0) -and ([math]::Abs($OutputSec - $PictureSec) -le $limit)
    $audioMatches = ($AudioSec -lt 0) -or (($AudioSec -gt 0) -and ([math]::Abs($OutputSec - $AudioSec) -le $limit))
    if ($pictureMatches -and $audioMatches -and ([math]::Abs($OutputSec - $basis) -gt $limit)) {
        $basis = $PictureSec
    }
    $changed = [math]::Abs($OutputSec - $basis) -gt $limit
    return [pscustomobject]@{
        Changed  = [bool]$changed
        BasisSec = [double]$basis
    }
}

function Test-EncodedFile {
    param(
        [Parameter(Mandatory)][string]$Ffmpeg,
        [Parameter(Mandatory)][string]$Ffprobe,
        [Parameter(Mandatory)][string]$Temp,
        $SourceProbe,
        [string]$HandBrakeLog,
        [switch]$AllowAudioReencode
    )
    $reasons = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $Temp)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'The new file is missing.'; OutProbe = $null; NewGiBph = $null; OldGiBph = $null }
    }
    $tempItem = Get-Item -LiteralPath $Temp
    $floor = [int64]64KB
    if ($tempItem.Length -lt $floor) {
        $reasons.Add("new file is too small ($($tempItem.Length) bytes)")
    }
    $fallbackReason = Get-AudioFallbackReason -Log $HandBrakeLog -AllowReencode:$AllowAudioReencode
    if ($fallbackReason) { $reasons.Add($fallbackReason) }
    if ($HandBrakeLog -match 'Burned-in|Render/Burn-in') {
        $reasons.Add('a subtitle was burned into the picture')
    }

    $out = $null
    try {
        $out = Get-MediaProbe -Ffprobe $Ffprobe -File $Temp
    }
    catch {
        $reasons.Add("could not read the new file: $($_.Exception.Message)")
        return [pscustomobject]@{ Ok = $false; Reason = ($reasons -join '; '); OutProbe = $null; NewGiBph = $null; OldGiBph = $null }
    }

    $durationBasis = [double]$SourceProbe.DurationSec
    if ([math]::Abs($out.DurationSec - $durationBasis) -gt 2) {
        $indexed = 0.0
        $picture = 0.0
        $audio = 0.0
        $sourcePath = ''
        if ($SourceProbe -and $SourceProbe.Path) { $sourcePath = [string]$SourceProbe.Path }
        $evidence = $null
        try { $evidence = Get-DurationEvidence -Ffprobe $Ffprobe -File $sourcePath } catch { $evidence = $null }
        if ($null -ne $evidence) {
            $indexed = [double]$evidence.IndexedSec
            $picture = [double]$evidence.PictureSec
            $audio = [double]$evidence.AudioSec
        }
        $durationCheck = Get-DurationBasis -HeaderSec $durationBasis -OutputSec ([double]$out.DurationSec) -IndexedSec $indexed -PictureSec $picture -AudioSec $audio
        if ($durationCheck.Changed) {
            $reasons.Add("duration changed from $([math]::Round($SourceProbe.DurationSec, 1))s to $([math]::Round($out.DurationSec, 1))s")
        }
        else {
            $durationBasis = [double]$durationCheck.BasisSec
        }
    }
    if ($out.Width -ne $SourceProbe.Width -or $out.Height -ne $SourceProbe.Height) {
        $reasons.Add("picture size changed from $($SourceProbe.Width)x$($SourceProbe.Height) to $($out.Width)x$($out.Height)")
    }
    $first = Test-DecodeWindow -Ffmpeg $Ffmpeg -File $Temp -DurationSec $out.DurationSec -Window First
    if (-not $first.Ok) { $reasons.Add($first.Detail) }
    $last = Test-DecodeWindow -Ffmpeg $Ffmpeg -File $Temp -DurationSec $out.DurationSec -Window Last
    if (-not $last.Ok) {
        # A VirtualDub-style AVI can end in the middle of an AC3 frame.
        # Copying that track keeps the short tail. Accept one incomplete
        # frame at the end when every copied AC3 track already ended that way.
        $sourcePath = ''
        if ($SourceProbe -and $SourceProbe.Path) { $sourcePath = [string]$SourceProbe.Path }
        $trailing = (Test-TrailingAc3Note $last.Detail) -and (Test-CopiedAc3 @($SourceProbe.AudioCodecs) @($out.AudioCodecs)) -and (Test-SourceAc3ShortTail -Ffmpeg $Ffmpeg -File $sourcePath -Codecs @($SourceProbe.AudioCodecs))
        if (-not $trailing) { $reasons.Add($last.Detail) }
    }
    foreach ($audioReason in @(Get-AudioChangeReasons -SourceCodecs @($SourceProbe.AudioCodecs) -OutputCodecs @($out.AudioCodecs) -AllowReencode:$AllowAudioReencode)) {
        $reasons.Add($audioReason)
    }
    if ($out.SubCount -lt $SourceProbe.SubCount) {
        $reasons.Add("subtitles dropped from $($SourceProbe.SubCount) to $($out.SubCount)")
    }
    if ($tempItem.Length -ge $SourceProbe.SizeBytes) {
        $reasons.Add('the new file is not smaller')
    }
    $oldRate = Get-GiBPerHour -Bytes $SourceProbe.SizeBytes -Seconds $durationBasis
    $newRate = Get-GiBPerHour -Bytes $tempItem.Length -Seconds $out.DurationSec
    if ($null -eq $newRate -or $null -eq $oldRate -or $newRate -ge $oldRate) {
        $reasons.Add('the new file is not smaller per hour')
    }

    $ok = ($reasons.Count -eq 0)
    return [pscustomobject]@{
        Ok       = $ok
        Reason   = $(if ($ok) { 'ok' } else { $reasons -join '; ' })
        OutProbe = $out
        NewGiBph = $newRate
        OldGiBph = $oldRate
        NewBytes = $tempItem.Length
    }
}

function Get-PlexIgnoreLines {
    return @('.vd-originals', '.vd-originals/*')
}

function Add-PlexIgnore {
    param([Parameter(Mandatory)][string]$Directory)
    $path = Join-Path $Directory '.plexignore'
    $lines = @(Get-PlexIgnoreLines)
    if (Test-Path -LiteralPath $path) {
        $existing = [IO.File]::ReadAllText($path)
        $missing = @($lines | Where-Object { $existing -notmatch ('(?m)^\s*' + [regex]::Escape($_) + '\s*$') })
        if ($missing.Count -eq 0) { return }
        $suffix = "`r`n" + ($missing -join "`r`n") + "`r`n"
        [IO.File]::AppendAllText($path, $suffix)
        return
    }
    [IO.File]::WriteAllText($path, (($lines -join "`r`n") + "`r`n"))
}

function Remove-PlexIgnore {
    param([Parameter(Mandatory)][string]$Directory)
    $hold = Join-Path $Directory '.vd-originals'
    if (Test-Path -LiteralPath $hold) { return }
    $path = Join-Path $Directory '.plexignore'
    if (-not (Test-Path -LiteralPath $path)) { return }
    $owned = @(Get-PlexIgnoreLines)
    try {
        $lines = @([IO.File]::ReadAllLines($path))
        $kept = New-Object System.Collections.Generic.List[string]
        $removed = 0
        foreach ($line in $lines) {
            $drop = $false
            foreach ($name in $owned) {
                if ($line -match ('^\s*' + [regex]::Escape($name) + '\s*$')) { $drop = $true; break }
            }
            if ($drop) { $removed++; continue }
            [void]$kept.Add($line)
        }
        $meaningful = 0
        foreach ($line in $kept) {
            if ($line.Trim() -ne '') { $meaningful++ }
        }
        if ($meaningful -eq 0) {
            $length = [int64](Get-Item -LiteralPath $path -Force).Length
            Remove-Item -LiteralPath $path -Force
            if (-not (Test-Path -LiteralPath $path)) {
                try { [void](Remove-RecycledPlexIgnore -Path $path -Length $length) } catch { }
            }
            return
        }
        if ($removed -eq 0) { return }
        while ($kept.Count -gt 0 -and $kept[$kept.Count - 1].Trim() -eq '') {
            $kept.RemoveAt($kept.Count - 1)
        }
        [IO.File]::WriteAllText($path, (($kept.ToArray() -join "`r`n") + "`r`n"))
    }
    catch { }
}

# A shared drive can park a deleted file in a #recycle folder at the share
# root. The purge below removes one of those copies, and only when every
# gate passes: the path is \\server\share\#recycle\ plus the original path,
# the parent folder is named .vd-originals, the size matches the file just
# deleted, and the item is a normal file. Empty folders are removed on the
# way back up and the walk stops at #recycle. AllowLocal exists so the
# self-test can point at a temp folder. Production plans keep it false,
# which refuses a drive-letter share root.
$script:RecycleFolderName = '#recycle'
$script:RecycleResults = New-Object System.Collections.ArrayList

# The window stores the checkbox in RecyclePurgeEnabled. An unset value means
# the engine is running its own self-test, where the purge stays available.
function Test-RecyclePurgeEnabled {
    if ($null -eq $script:RecyclePurgeEnabled) { return $true }
    return [bool]$script:RecyclePurgeEnabled
}

function New-RecycleResult {
    param(
        [string]$Status,
        [string]$Path,
        [string]$RecycleFile,
        [string]$Message,
        [string]$Name
    )
    return [pscustomobject]@{
        Status      = $Status
        Path        = $Path
        RecycleFile = $RecycleFile
        Message     = $Message
        Name        = $Name
        Reported    = $false
        Shown       = $false
    }
}

function Add-RecycleResult($Result) {
    if (-not $script:RecycleResults) {
        $script:RecycleResults = New-Object System.Collections.ArrayList
    }
    [void]$script:RecycleResults.Add($Result)
    return $Result
}

function Clear-RecycleResults {
    if ($script:RecycleResults) { $script:RecycleResults.Clear() }
    $script:RecycleLogOnce = @{}
}

function Get-PlainPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $raw = $Path.Trim().Replace('/', '\')
    if ($raw.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
        return '\\' + $raw.Substring(8)
    }
    if ($raw.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase)) {
        return $raw.Substring(4)
    }
    return $raw
}

function Test-PlainSegments([string]$Path) {
    foreach ($part in @($Path.Split('\'))) {
        if ($part -eq '.' -or $part -eq '..') { return $false }
    }
    return $true
}

function ConvertTo-NormalPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try { return [IO.Path]::GetFullPath($Path) } catch { return '' }
}

function Get-MappedUncRoot {
    param(
        [Parameter(Mandatory)][string]$DriveLetter,
        $DriveMap
    )
    $letter = $DriveLetter.Substring(0, 1).ToUpperInvariant()
    if ($null -ne $DriveMap) {
        if ($DriveMap.Contains($letter)) {
            $mapped = [string]$DriveMap[$letter]
            if ([string]::IsNullOrWhiteSpace($mapped)) { return $null }
            return $mapped.TrimEnd('\')
        }
        return $null
    }
    try {
        $info = New-Object System.IO.DriveInfo ($letter + ':')
        if ($info.DriveType -ne [IO.DriveType]::Network) { return $null }
    }
    catch { return $null }
    $root = ''
    try {
        $drive = Get-PSDrive -Name $letter -PSProvider FileSystem -ErrorAction Stop
        $root = [string]$drive.DisplayRoot
    }
    catch { }
    if ([string]::IsNullOrWhiteSpace($root)) {
        try {
            $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='" + $letter + ":'") -ErrorAction Stop
            $root = [string]$disk.ProviderName
        }
        catch { }
    }
    if ([string]::IsNullOrWhiteSpace($root)) { return $null }
    if (-not $root.StartsWith('\\')) { return $null }
    return $root.TrimEnd('\')
}

function Split-UncLocation([string]$Unc) {
    if ([string]::IsNullOrWhiteSpace($Unc)) { return $null }
    $body = $Unc.TrimEnd('\')
    if ($body -notmatch '^\\\\([^\\]+)\\([^\\]+)\\(.+)$') { return $null }
    $server = $Matches[1]
    $share = $Matches[2]
    if ($server -eq '.' -or $server -eq '..' -or $share -eq '.' -or $share -eq '..') { return $null }
    $relativeParts = @($Matches[3].Split('\') | Where-Object { $_ -ne '' })
    if ($relativeParts.Count -lt 1) { return $null }
    foreach ($part in $relativeParts) {
        if ($part -eq '.' -or $part -eq '..') { return $null }
        if ($part.IndexOfAny([char[]]@('/', ':', '*', '?', '"', '<', '>', '|')) -ge 0) { return $null }
    }
    $relative = $relativeParts -join '\'
    $shareRoot = '\\' + $server + '\' + $share
    return [pscustomobject]@{
        UncFile   = ($shareRoot + '\' + $relative)
        ShareRoot = $shareRoot
        Relative  = $relative
        Parts     = $relativeParts
    }
}

function Get-ShareLocation {
    param([string]$Path, $DriveMap)
    $plain = Get-PlainPath $Path
    if (-not $plain) { return $null }
    if (-not (Test-PlainSegments $plain)) { return $null }
    if ($plain -match '^[A-Za-z]:\\') {
        $root = Get-MappedUncRoot -DriveLetter $plain.Substring(0, 1) -DriveMap $DriveMap
        if (-not $root) { return $null }
        if (-not (Test-PlainSegments $root)) { return $null }
        $rest = $plain.Substring(2).TrimStart('\')
        $plain = $root.TrimEnd('\') + '\' + $rest
        if (-not (Test-PlainSegments $plain)) { return $null }
    }
    elseif (-not $plain.StartsWith('\\')) {
        return $null
    }
    $loc = Split-UncLocation $plain
    if (-not $loc) { return $null }
    if ($null -ne $DriveMap) { return $loc }
    $normal = ConvertTo-NormalPath $loc.UncFile
    if (-not $normal) { return $loc }
    $again = Split-UncLocation $normal
    if (-not $again) { return $null }
    if (-not [string]::Equals($again.ShareRoot, $loc.ShareRoot, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $again
}

function Test-RecycleSegment([string]$Part) {
    if ($Part.Equals('#recycle', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Part.Equals('@Recycle', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function Get-RecyclePlan {
    param([string]$Path, $DriveMap)
    $loc = Get-ShareLocation -Path $Path -DriveMap $DriveMap
    if (-not $loc) { return $null }
    $parts = @($loc.Parts)
    if ($parts.Count -lt 2) { return $null }
    $leaf = [string]$parts[$parts.Count - 1]
    $parent = [string]$parts[$parts.Count - 2]
    if (-not $parent.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase)) { return $null }
    if ($leaf.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase)) { return $null }
    foreach ($part in $parts) {
        if (Test-RecycleSegment $part) { return $null }
    }
    $recycleRoot = $loc.ShareRoot + '\' + $script:RecycleFolderName
    return [pscustomobject]@{
        SourcePath  = $Path
        ShareRoot   = $loc.ShareRoot
        Relative    = $loc.Relative
        RecycleRoot = $recycleRoot
        RecycleFile = ($recycleRoot + '\' + $loc.Relative)
        Name        = $leaf
        AllowLocal  = $false
        DriveMap    = $DriveMap
    }
}

function Get-RecycleDirectoryPlan {
    param([string]$Directory, $DriveMap)
    $loc = Get-ShareLocation -Path $Directory -DriveMap $DriveMap
    if (-not $loc) { return $null }
    $parts = @($loc.Parts)
    if ($parts.Count -lt 1) { return $null }
    $leaf = [string]$parts[$parts.Count - 1]
    if (-not $leaf.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase)) { return $null }
    foreach ($part in $parts) {
        if (Test-RecycleSegment $part) { return $null }
    }
    $recycleRoot = $loc.ShareRoot + '\' + $script:RecycleFolderName
    return [pscustomobject]@{
        SourcePath  = $Directory
        ShareRoot   = $loc.ShareRoot
        Relative    = $loc.Relative
        RecycleRoot = $recycleRoot
        RecycleFile = ($recycleRoot + '\' + $loc.Relative)
        Name        = $leaf
        AllowLocal  = $false
        DriveMap    = $DriveMap
    }
}

function Test-SamePath([string]$Left, [string]$Right) {
    $a = ConvertTo-NormalPath $Left
    $b = ConvertTo-NormalPath $Right
    if (-not $a -or -not $b) { return $false }
    return [string]::Equals($a.TrimEnd('\'), $b.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)
}

function Test-PathUnderRoot([string]$Path, [string]$Root) {
    $pathFull = (ConvertTo-NormalPath $Path)
    $rootFull = (ConvertTo-NormalPath $Root)
    if (-not $pathFull -or -not $rootFull) { return $false }
    $pathFull = $pathFull.TrimEnd('\')
    $rootFull = $rootFull.TrimEnd('\')
    if ([string]::Equals($pathFull, $rootFull, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $pathFull.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-PathBelowRoot([string]$Path, [string]$Root) {
    $pathFull = ConvertTo-NormalPath $Path
    $rootFull = ConvertTo-NormalPath $Root
    if (-not $pathFull -or -not $rootFull) { return $null }
    $pathFull = $pathFull.TrimEnd('\')
    $rootFull = $rootFull.TrimEnd('\')
    if ([string]::Equals($pathFull, $rootFull, [StringComparison]::OrdinalIgnoreCase)) { return '' }
    $prefix = $rootFull + '\'
    if (-not $pathFull.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $pathFull.Substring($prefix.Length)
}

function Test-RecycleNotFound($ErrorRecord) {
    $ex = $null
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ex = $ErrorRecord.Exception }
    elseif ($ErrorRecord -is [Exception]) { $ex = $ErrorRecord }
    while ($ex) {
        if ($ex -is [System.Management.Automation.ItemNotFoundException]) { return $true }
        if ($ex -is [System.IO.DirectoryNotFoundException]) { return $true }
        if ($ex -is [System.IO.FileNotFoundException]) { return $true }
        $io = $ex -as [System.IO.IOException]
        if ($io) {
            $code = $io.HResult -band 0xFFFF
            if ($code -eq 2 -or $code -eq 3) { return $true }
        }
        $ex = $ex.InnerException
    }
    return $false
}

function Test-RecycleAccessDenied($ErrorRecord) {
    $ex = $null
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ex = $ErrorRecord.Exception }
    elseif ($ErrorRecord -is [Exception]) { $ex = $ErrorRecord }
    while ($ex) {
        if ($ex -is [UnauthorizedAccessException]) { return $true }
        if ($ex -is [System.Security.SecurityException]) { return $true }
        $io = $ex -as [System.IO.IOException]
        if ($io) {
            $code = $io.HResult -band 0xFFFF
            if ($code -eq 5 -or $code -eq 32 -or $code -eq 33) { return $true }
        }
        $ex = $ex.InnerException
    }
    return $false
}

function Test-ReparsePoint($Item) {
    if (-not $Item) { return $false }
    return (($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

function New-RecycleRefusal {
    param($Plan, [string]$Message)
    $name = ''
    $source = ''
    $recycleFile = ''
    if ($Plan) {
        $name = [string]$Plan.Name
        $source = [string]$Plan.SourcePath
        $recycleFile = [string]$Plan.RecycleFile
    }
    if (-not $Message) { $Message = 'The recycle path did not pass the safety check. Nothing was deleted.' }
    return (New-RecycleResult 'skipped' $source $recycleFile $Message $name)
}

function Test-RecycleFilePlan($Plan) {
    if (-not $Plan) { return (New-RecycleRefusal $null '') }
    $relative = [string]$Plan.Relative
    $parts = @($relative.Split('\') | Where-Object { $_ -ne '' })
    if ($parts.Count -lt 2) { return (New-RecycleRefusal $Plan '') }
    $leaf = [string]$parts[$parts.Count - 1]
    $parent = [string]$parts[$parts.Count - 2]
    if (-not $parent.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase)) { return (New-RecycleRefusal $Plan '') }
    if (-not $leaf.Equals([string]$Plan.Name, [StringComparison]::OrdinalIgnoreCase)) { return (New-RecycleRefusal $Plan '') }
    foreach ($part in $parts) {
        if ($part -eq '.' -or $part -eq '..') { return (New-RecycleRefusal $Plan '') }
        if (Test-RecycleSegment $part) { return (New-RecycleRefusal $Plan '') }
        if ($part.IndexOfAny([char[]]@('/', ':', '*', '?', '"', '<', '>', '|')) -ge 0) { return (New-RecycleRefusal $Plan '') }
    }
    $share = ConvertTo-NormalPath ([string]$Plan.ShareRoot)
    if (-not $share) { return (New-RecycleRefusal $Plan '') }
    $share = $share.TrimEnd('\')
    $isUnc = $share.StartsWith('\\')
    if (-not $isUnc -and -not [bool]$Plan.AllowLocal) { return (New-RecycleRefusal $Plan '') }
    if ($isUnc -and $share -notmatch '^\\\\[^\\]+\\[^\\]+$') { return (New-RecycleRefusal $Plan '') }
    $rootExpected = $share + '\' + $script:RecycleFolderName
    $fileExpected = $rootExpected + '\' + ($parts -join '\')
    if (-not (Test-SamePath ([string]$Plan.RecycleRoot) $rootExpected)) { return (New-RecycleRefusal $Plan '') }
    if (-not (Test-SamePath ([string]$Plan.RecycleFile) $fileExpected)) { return (New-RecycleRefusal $Plan '') }
    if (-not (Test-PathUnderRoot $fileExpected $rootExpected)) { return (New-RecycleRefusal $Plan '') }
    return $null
}

function Get-UnderRecycleRelative($Plan, [string]$Path) {
    if ([bool]$Plan.AllowLocal) { return (Get-PathBelowRoot $Path ([string]$Plan.RecycleRoot)) }
    $loc = Get-ShareLocation -Path $Path -DriveMap $Plan.DriveMap
    if (-not $loc) { return $null }
    if (-not [string]::Equals($loc.ShareRoot, [string]$Plan.ShareRoot, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    if ($loc.Relative.Equals($script:RecycleFolderName, [StringComparison]::OrdinalIgnoreCase)) { return '' }
    $prefix = $script:RecycleFolderName + '\'
    if (-not $loc.Relative.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $loc.Relative.Substring($prefix.Length)
}

function Test-RecycleFileItem($Item, $Plan, [int64]$Length) {
    $source = [string]$Plan.SourcePath
    $recycleFile = [string]$Plan.RecycleFile
    $name = [string]$Plan.Name
    if (Test-ReparsePoint $Item) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("A link is at $recycleFile. It was left in place.") $name)
    }
    if ($Item.PSIsContainer) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("A folder is at $recycleFile. It was left in place.") $name)
    }
    $itemName = [string]$Item.Name
    if (-not $itemName.Equals($name, [StringComparison]::OrdinalIgnoreCase)) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("The file at $recycleFile is named $itemName. It was left in place.") $name)
    }
    $parentName = [IO.Path]::GetFileName($Item.DirectoryName)
    if (-not $parentName.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase)) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("The file at $recycleFile is outside .vd-originals. It was left in place.") $name)
    }
    $relative = Get-UnderRecycleRelative $Plan ([string]$Item.FullName)
    if (-not $relative -or -not $relative.Equals([string]$Plan.Relative, [StringComparison]::OrdinalIgnoreCase)) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("The file at $recycleFile resolved to a different path. It was left in place.") $name)
    }
    $size = [int64]$Item.Length
    if ($size -ne $Length) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("A file at $recycleFile does not match the size of $name. It was left in place.") $name)
    }
    return $null
}

function Test-StaleRecycleChild($Children, [string]$RemovedName) {
    if ([string]::IsNullOrWhiteSpace($RemovedName)) { return $false }
    $list = @($Children)
    if ($list.Count -ne 1) { return $false }
    $only = ''
    try { $only = [string]$list[0].Name } catch { return $false }
    if ([string]::IsNullOrWhiteSpace($only)) { return $false }
    return $only.Equals($RemovedName, [StringComparison]::OrdinalIgnoreCase)
}

function Test-RecycleDirectoryEmpty {
    param(
        [string]$Directory,
        [string]$RemovedChild
    )
    try { $children = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop) } catch { return $null }
    if ($children.Count -eq 0) { return $true }
    if (-not (Test-StaleRecycleChild $children $RemovedChild)) { return $false }
    $stale = Join-Path $Directory $RemovedChild
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        Start-Sleep -Milliseconds 150
        try { $children = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop) } catch { return $null }
        if ($children.Count -eq 0) { return $true }
        if (-not (Test-StaleRecycleChild $children $RemovedChild)) { return $false }
    }
    if (Test-Path -LiteralPath $stale) { return $false }
    return $true
}

function Remove-VerifiedEmptyRecycleDirectory {
    param(
        [string]$Path,
        [string]$RemovedChild
    )
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        $empty = Test-RecycleDirectoryEmpty -Directory $Path -RemovedChild $RemovedChild
        if ($null -eq $empty -or -not $empty) { return $false }
        try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop } catch { }
        if (-not (Test-Path -LiteralPath $Path)) { return $true }
        if ($attempt -ge 3) { return $false }
        Start-Sleep -Milliseconds 150
    }
    return $false
}

function Remove-EmptyRecycleDirectories {
    param(
        $Plan,
        [string]$StartDirectory,
        [string]$ExpectedRelative
    )
    if (-not $Plan -or -not $StartDirectory -or -not $ExpectedRelative) { return }
    $expected = $ExpectedRelative.Trim('\')
    $holding = $expected.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase) -or $expected.EndsWith('\.vd-originals', [StringComparison]::OrdinalIgnoreCase)
    if (-not $holding) { return }
    $actual = Get-UnderRecycleRelative $Plan $StartDirectory
    if (-not $actual -or -not $actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) { return }
    $dir = $StartDirectory
    $requireHolding = $true
    $removedChild = ''
    while ($dir) {
        $relative = Get-UnderRecycleRelative $Plan $dir
        if (-not $relative) { return }
        $leaf = [IO.Path]::GetFileName($relative.TrimEnd('\'))
        if ($requireHolding -and -not $leaf.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase)) { return }
        $requireHolding = $false
        if ($relative.Split('\') | Where-Object { Test-RecycleSegment $_ }) { return }
        try { $item = Get-Item -LiteralPath $dir -Force -ErrorAction Stop } catch { return }
        if (Test-ReparsePoint $item) { return }
        if (-not $item.PSIsContainer) { return }
        $itemRelative = Get-UnderRecycleRelative $Plan ([string]$item.FullName)
        if (-not $itemRelative -or -not $itemRelative.Equals($relative, [StringComparison]::OrdinalIgnoreCase)) { return }
        $leafName = [IO.Path]::GetFileName(([string]$item.FullName).TrimEnd('\'))
        if (-not (Remove-VerifiedEmptyRecycleDirectory -Path ([string]$item.FullName) -RemovedChild $removedChild)) { return }
        $removedChild = $leafName
        $dir = Split-Path -Parent $item.FullName
    }
}

function Get-RecycleLookupWaits {
    # Tests set this to a short list. An unset value waits long enough for a
    # share to finish moving a deleted file into #recycle.
    if ($null -ne $script:RecycleLookupWaits) { return @($script:RecycleLookupWaits) }
    return @(1000, 2000, 4000, 8000)
}

function Get-RecycleArrivedItem([string]$Path) {
    $waits = @(Get-RecycleLookupWaits)
    $last = $null
    for ($try = 0; $try -le $waits.Count; $try++) {
        if ($try -gt 0) {
            $pause = [int]$waits[$try - 1]
            if ($pause -gt 0) { Start-Sleep -Milliseconds $pause }
        }
        try {
            return Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        }
        catch {
            $last = $_
            if (-not (Test-RecycleNotFound $_)) { throw }
        }
    }
    throw $last
}

function Invoke-RecyclePurge {
    param($Plan, [int64]$Length)
    $refusal = Test-RecycleFilePlan $Plan
    if ($refusal) { return $refusal }
    $source = [string]$Plan.SourcePath
    $name = [string]$Plan.Name
    $recycleFile = [string]$Plan.RecycleFile
    if ($Length -le 0) {
        return (New-RecycleResult 'skipped' $source $recycleFile 'The file length was not known.' $name)
    }
    try {
        $rootItem = Get-Item -LiteralPath ([string]$Plan.RecycleRoot) -Force -ErrorAction Stop
    }
    catch {
        if (Test-RecycleNotFound $_) {
            return (New-RecycleResult 'absent' $source $recycleFile ("No #recycle folder on " + $Plan.ShareRoot + ". Deleted files were not left in a drive recycle bin.") $name)
        }
        if (Test-RecycleAccessDenied $_) {
            return (New-RecycleResult 'denied' $source $recycleFile ("The drive recycle bin on " + $Plan.ShareRoot + " could not be opened. A copy of $name may still be there.") $name)
        }
        return (New-RecycleResult 'failed' $source $recycleFile ("Could not open the drive recycle bin. " + $_.Exception.Message) $name)
    }
    if (Test-ReparsePoint $rootItem) {
        return (New-RecycleResult 'failed' $source $recycleFile 'The #recycle path is a link. Nothing was deleted.' $name)
    }
    if (-not $rootItem.PSIsContainer) {
        return (New-RecycleResult 'failed' $source $recycleFile 'The #recycle path is not a folder. Nothing was deleted.' $name)
    }
    $rootRelative = Get-UnderRecycleRelative $Plan ([string]$rootItem.FullName)
    if ($null -eq $rootRelative -or $rootRelative -ne '') {
        return (New-RecycleResult 'failed' $source $recycleFile 'The #recycle folder resolved to a different path. Nothing was deleted.' $name)
    }
    try {
        $fileItem = Get-RecycleArrivedItem $recycleFile
    }
    catch {
        if (Test-RecycleNotFound $_) {
            return (New-RecycleResult 'missing' $source $recycleFile ("The drive recycle bin has no copy of $name at $recycleFile.") $name)
        }
        if (Test-RecycleAccessDenied $_) {
            return (New-RecycleResult 'denied' $source $recycleFile ("The drive recycle bin could not be changed for $name. $recycleFile may still hold a copy.") $name)
        }
        return (New-RecycleResult 'failed' $source $recycleFile ("Could not read the recycle copy of $name. " + $_.Exception.Message) $name)
    }
    $mismatch = Test-RecycleFileItem $fileItem $Plan $Length
    if ($mismatch) { return $mismatch }
    try {
        Remove-Item -LiteralPath $fileItem.FullName -Force -ErrorAction Stop
    }
    catch {
        if (Test-RecycleAccessDenied $_) {
            return (New-RecycleResult 'denied' $source $recycleFile ("The drive recycle bin could not be changed for $name. $recycleFile may still hold a copy.") $name)
        }
        return (New-RecycleResult 'failed' $source $recycleFile ("Could not remove the recycle copy of $name. " + $_.Exception.Message) $name)
    }
    if (Test-Path -LiteralPath $fileItem.FullName) {
        return (New-RecycleResult 'remained' $source $recycleFile ("The recycle copy of $name is still at $recycleFile.") $name)
    }
    $nested = ([string]$Plan.RecycleRoot).TrimEnd('\') + '\' + $script:RecycleFolderName + '\' + [string]$Plan.Relative
    if (Test-Path -LiteralPath $nested) {
        return (New-RecycleResult 'remained' $source $nested ("The drive put another copy of $name inside the recycle bin at $nested. It was left in place.") $name)
    }
    $parentRelative = ''
    $slash = $Plan.Relative.LastIndexOf('\')
    if ($slash -gt 0) { $parentRelative = $Plan.Relative.Substring(0, $slash) }
    Remove-EmptyRecycleDirectories -Plan $Plan -StartDirectory (Split-Path -Parent $fileItem.FullName) -ExpectedRelative $parentRelative
    return (New-RecycleResult 'purged' $source $recycleFile ("Removed the drive recycle copy of $name.") $name)
}

function Test-OwnedPlexIgnoreText([string]$Text) {
    if ($null -eq $Text) { return $false }
    $clean = $Text.TrimStart([char]0xFEFF)
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($clean -split '\r\n|\n|\r')) {
        $trimmed = $line.Trim()
        if ($trimmed -eq '') { continue }
        [void]$kept.Add($trimmed)
    }
    $owned = @(Get-PlexIgnoreLines)
    if ($kept.Count -ne $owned.Count) { return $false }
    for ($i = 0; $i -lt $owned.Count; $i++) {
        if (-not $kept[$i].Equals([string]$owned[$i], [StringComparison]::Ordinal)) { return $false }
    }
    return $true
}

function Get-RecycleNamedPlan {
    param(
        [string]$Path,
        [string]$LeafName,
        $DriveMap
    )
    if ($LeafName -ne '.plexignore') { return $null }
    $loc = Get-ShareLocation -Path $Path -DriveMap $DriveMap
    if (-not $loc) { return $null }
    $parts = @($loc.Parts)
    if ($parts.Count -lt 1) { return $null }
    $leaf = [string]$parts[$parts.Count - 1]
    if (-not $leaf.Equals($LeafName, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    foreach ($part in $parts) {
        if (Test-RecycleSegment $part) { return $null }
    }
    $recycleRoot = $loc.ShareRoot + '\' + $script:RecycleFolderName
    return [pscustomobject]@{
        SourcePath  = $Path
        ShareRoot   = $loc.ShareRoot
        Relative    = $loc.Relative
        RecycleRoot = $recycleRoot
        RecycleFile = ($recycleRoot + '\' + $loc.Relative)
        Name        = $leaf
        AllowLocal  = $false
        DriveMap    = $DriveMap
    }
}

function Remove-EmptyRecycleAncestors {
    param(
        $Plan,
        [string]$StartDirectory,
        [string]$ExpectedRelative
    )
    if (-not $Plan -or -not $StartDirectory -or -not $ExpectedRelative) { return }
    $expected = $ExpectedRelative.Trim('\')
    if (-not $expected) { return }
    foreach ($part in @($expected.Split('\'))) {
        if ($part -eq '.' -or $part -eq '..' -or (Test-RecycleSegment $part)) { return }
    }
    $actual = Get-UnderRecycleRelative $Plan $StartDirectory
    if (-not $actual -or -not $actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) { return }
    $dir = $StartDirectory
    $removedChild = ''
    while ($dir) {
        $relative = Get-UnderRecycleRelative $Plan $dir
        if (-not $relative) { return }
        if ($relative.Split('\') | Where-Object { Test-RecycleSegment $_ }) { return }
        try { $item = Get-Item -LiteralPath $dir -Force -ErrorAction Stop } catch { return }
        if (Test-ReparsePoint $item) { return }
        if (-not $item.PSIsContainer) { return }
        $itemRelative = Get-UnderRecycleRelative $Plan ([string]$item.FullName)
        if (-not $itemRelative -or -not $itemRelative.Equals($relative, [StringComparison]::OrdinalIgnoreCase)) { return }
        $leafName = [IO.Path]::GetFileName(([string]$item.FullName).TrimEnd('\'))
        if (-not (Remove-VerifiedEmptyRecycleDirectory -Path ([string]$item.FullName) -RemovedChild $removedChild)) { return }
        $removedChild = $leafName
        $dir = Split-Path -Parent $item.FullName
    }
}

function Invoke-RecyclePlexIgnorePurge {
    param($Plan, [int64]$Length)
    if (-not $Plan) { return (New-RecycleRefusal $null '') }
    $source = [string]$Plan.SourcePath
    $name = '.plexignore'
    $recycleFile = [string]$Plan.RecycleFile
    $relative = [string]$Plan.Relative
    $parts = @($relative.Split('\') | Where-Object { $_ -ne '' })
    if ($parts.Count -lt 1) { return (New-RecycleRefusal $Plan '') }
    $leaf = [string]$parts[$parts.Count - 1]
    if (-not $leaf.Equals('.plexignore', [StringComparison]::OrdinalIgnoreCase)) { return (New-RecycleRefusal $Plan '') }
    if (-not ([string]$Plan.Name).Equals('.plexignore', [StringComparison]::OrdinalIgnoreCase)) { return (New-RecycleRefusal $Plan '') }
    foreach ($part in $parts) {
        if ($part -eq '.' -or $part -eq '..' -or (Test-RecycleSegment $part)) { return (New-RecycleRefusal $Plan '') }
    }
    $share = ConvertTo-NormalPath ([string]$Plan.ShareRoot)
    if (-not $share) { return (New-RecycleRefusal $Plan '') }
    $share = $share.TrimEnd('\')
    if (-not $share.StartsWith('\\') -and -not [bool]$Plan.AllowLocal) { return (New-RecycleRefusal $Plan '') }
    $rootExpected = $share + '\' + $script:RecycleFolderName
    $fileExpected = $rootExpected + '\' + ($parts -join '\')
    if (-not (Test-SamePath ([string]$Plan.RecycleRoot) $rootExpected)) { return (New-RecycleRefusal $Plan '') }
    if (-not (Test-SamePath $recycleFile $fileExpected)) { return (New-RecycleRefusal $Plan '') }
    if ($Length -le 0 -or $Length -gt 4096) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("A .plexignore at $recycleFile is not the holding-folder file. It was left in place.") $name)
    }
    try {
        $rootItem = Get-Item -LiteralPath ([string]$Plan.RecycleRoot) -Force -ErrorAction Stop
    }
    catch {
        if (Test-RecycleNotFound $_) { return (New-RecycleResult 'absent' $source $recycleFile 'No #recycle folder was found.' $name) }
        if (Test-RecycleAccessDenied $_) {
            return (New-RecycleResult 'denied' $source $recycleFile ("The drive recycle bin on " + $Plan.ShareRoot + " could not be opened. A .plexignore copy may still be there.") $name)
        }
        return (New-RecycleResult 'failed' $source $recycleFile ("Could not open the drive recycle bin. " + $_.Exception.Message) $name)
    }
    if ((Test-ReparsePoint $rootItem) -or -not $rootItem.PSIsContainer) {
        return (New-RecycleResult 'failed' $source $recycleFile 'The #recycle path is not the recycle folder. Nothing was deleted.' $name)
    }
    try {
        $fileItem = Get-RecycleArrivedItem $recycleFile
    }
    catch {
        if (Test-RecycleNotFound $_) { return (New-RecycleResult 'missing' $source $recycleFile 'The recycled .plexignore was not found.' $name) }
        if (Test-RecycleAccessDenied $_) {
            return (New-RecycleResult 'denied' $source $recycleFile ("The drive recycle bin could not be changed for .plexignore. $recycleFile may still hold a copy.") $name)
        }
        return (New-RecycleResult 'failed' $source $recycleFile ("Could not read the recycled .plexignore. " + $_.Exception.Message) $name)
    }
    if ((Test-ReparsePoint $fileItem) -or $fileItem.PSIsContainer -or -not $fileItem.Name.Equals('.plexignore', [StringComparison]::OrdinalIgnoreCase)) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("The item at $recycleFile is not the holding-folder .plexignore. It was left in place.") $name)
    }
    $seen = Get-UnderRecycleRelative $Plan ([string]$fileItem.FullName)
    if (-not $seen -or -not $seen.Equals($relative, [StringComparison]::OrdinalIgnoreCase)) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("The .plexignore at $recycleFile resolved to a different path. It was left in place.") $name)
    }
    if ([int64]$fileItem.Length -ne $Length) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("A .plexignore at $recycleFile does not match the size of the file that was deleted. It was left in place.") $name)
    }
    $text = ''
    try { $text = [IO.File]::ReadAllText($fileItem.FullName) } catch {
        return (New-RecycleResult 'failed' $source $recycleFile ("Could not read the recycled .plexignore. " + $_.Exception.Message) $name)
    }
    if (-not (Test-OwnedPlexIgnoreText $text)) {
        return (New-RecycleResult 'mismatch' $source $recycleFile ("A .plexignore at $recycleFile lists more than the holding folder. It was left in place.") $name)
    }
    try { Remove-Item -LiteralPath $fileItem.FullName -Force -ErrorAction Stop }
    catch {
        if (Test-RecycleAccessDenied $_) {
            return (New-RecycleResult 'denied' $source $recycleFile ("The drive recycle bin could not be changed for .plexignore. $recycleFile may still hold a copy.") $name)
        }
        return (New-RecycleResult 'failed' $source $recycleFile ("Could not remove the recycled .plexignore. " + $_.Exception.Message) $name)
    }
    if (Test-Path -LiteralPath $fileItem.FullName) {
        return (New-RecycleResult 'remained' $source $recycleFile ("The recycled .plexignore is still at $recycleFile.") $name)
    }
    $parentRelative = ''
    $slash = $relative.LastIndexOf('\')
    if ($slash -gt 0) { $parentRelative = $relative.Substring(0, $slash) }
    if ($parentRelative) {
        Remove-EmptyRecycleAncestors -Plan $Plan -StartDirectory (Split-Path -Parent $fileItem.FullName) -ExpectedRelative $parentRelative
    }
    return (New-RecycleResult 'purged' $source $recycleFile 'Removed the drive recycle copy of .plexignore.' $name)
}

function Remove-RecycledPlexIgnore {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int64]$Length,
        $DriveMap
    )
    if (-not (Test-RecyclePurgeEnabled)) { return }
    if ($Length -le 0 -or $Length -gt 4096) { return }
    $plan = Get-RecycleNamedPlan -Path $Path -LeafName '.plexignore' -DriveMap $DriveMap
    if (-not $plan) { return }
    try { $result = Invoke-RecyclePlexIgnorePurge -Plan $plan -Length $Length }
    catch {
        $result = New-RecycleResult 'failed' $Path ([string]$plan.RecycleFile) ("Could not remove the recycled .plexignore. " + $_.Exception.Message) '.plexignore'
    }
    if (-not $result) { return }
    if ($result.Status -eq 'missing' -or $result.Status -eq 'absent' -or $result.Status -eq 'skipped') { return }
    return (Add-RecycleResult $result)
}

function Remove-RecycleCopy {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int64]$Length,
        $DriveMap
    )
    if (-not (Test-RecyclePurgeEnabled)) { return }
    $name = ''
    try { $name = [IO.Path]::GetFileName($Path) } catch { $name = '' }
    if ($Length -le 0) {
        return (Add-RecycleResult (New-RecycleResult 'skipped' $Path '' 'The file length was not known.' $name))
    }
    $plan = Get-RecyclePlan -Path $Path -DriveMap $DriveMap
    if (-not $plan) {
        return (Add-RecycleResult (New-RecycleResult 'skipped' $Path '' 'This path is not a held original on a shared drive.' $name))
    }
    try { $result = Invoke-RecyclePurge -Plan $plan -Length $Length }
    catch {
        $result = New-RecycleResult 'failed' $Path ([string]$plan.RecycleFile) ("Could not remove the recycle copy of $name. " + $_.Exception.Message) $name
    }
    return (Add-RecycleResult $result)
}

function Invoke-RecycleDirectoryCleanup {
    param($Plan)
    if (-not $Plan) { return }
    $relative = [string]$Plan.Relative
    $parts = @($relative.Split('\') | Where-Object { $_ -ne '' })
    if ($parts.Count -lt 1) { return }
    $leaf = [string]$parts[$parts.Count - 1]
    if (-not $leaf.Equals('.vd-originals', [StringComparison]::OrdinalIgnoreCase)) { return }
    foreach ($part in $parts) {
        if ($part -eq '.' -or $part -eq '..' -or (Test-RecycleSegment $part)) { return }
    }
    $share = ConvertTo-NormalPath ([string]$Plan.ShareRoot)
    if (-not $share) { return }
    $share = $share.TrimEnd('\')
    if (-not $share.StartsWith('\\') -and -not [bool]$Plan.AllowLocal) { return }
    $rootExpected = $share + '\' + $script:RecycleFolderName
    $dirExpected = $rootExpected + '\' + ($parts -join '\')
    if (-not (Test-SamePath ([string]$Plan.RecycleRoot) $rootExpected)) { return }
    if (-not (Test-SamePath ([string]$Plan.RecycleFile) $dirExpected)) { return }
    Remove-EmptyRecycleDirectories -Plan $Plan -StartDirectory $dirExpected -ExpectedRelative ($parts -join '\')
}

function Remove-RecycledHoldingFolder {
    param([string]$Directory, $DriveMap)
    if (-not (Test-RecyclePurgeEnabled)) { return }
    if (-not $Directory) { return }
    $plan = Get-RecycleDirectoryPlan -Directory $Directory -DriveMap $DriveMap
    if (-not $plan) { return }
    try { Invoke-RecycleDirectoryCleanup -Plan $plan } catch { }
}

function Get-HoldBusyPath {
    param($Plan)
    if (-not $Plan -or -not [string]$Plan.HoldDir) { return '' }
    $leaf = ''
    if ($Plan.Temp) { $leaf = [IO.Path]::GetFileName([string]$Plan.Temp) }
    if (-not $leaf -and $Plan.Source) { $leaf = [IO.Path]::GetFileName([string]$Plan.Source) }
    if (-not $leaf) { return '' }
    $base = [IO.Path]::GetFileNameWithoutExtension($leaf)
    if ($base.EndsWith('.vd.tmp')) { $base = $base.Substring(0, $base.Length - 7) }
    if (-not $base) { return '' }
    return (Join-Path ([string]$Plan.HoldDir) ($base + '.vd.busy'))
}

function Add-HoldBusyMarker {
    param($Plan)
    if (-not $Plan -or -not [string]$Plan.HoldDir) { return '' }
    New-Item -ItemType Directory -Force -Path ([string]$Plan.HoldDir) | Out-Null
    if ($Plan.Source) {
        $parent = Split-Path -Parent ([string]$Plan.Source)
        if ($parent) { Add-PlexIgnore -Directory $parent }
    }
    $path = Get-HoldBusyPath -Plan $Plan
    if (-not $path) { return '' }
    [IO.File]::WriteAllText($path, ([string]$PID + "`r`n"))
    return $path
}

function Remove-HoldBusyMarker {
    param($Plan)
    $path = Get-HoldBusyPath -Plan $Plan
    if ($path -and (Test-Path -LiteralPath $path)) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
}

function Remove-StaleBusyMarkers {
    param([string]$Directory)
    if (-not $Directory -or -not (Test-Path -LiteralPath $Directory)) { return }
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Force -Filter '*.vd.busy' -ErrorAction SilentlyContinue)) {
        $raw = ''
        try { $raw = [IO.File]::ReadAllText($file.FullName).Trim() } catch { $raw = '' }
        $owner = 0
        if ($raw -match '^\d+$') {
            try { $owner = [int]$raw } catch { $owner = 0 }
        }
        $alive = $false
        if ($owner -gt 0) {
            try { $alive = $null -ne (Get-Process -Id $owner -ErrorAction SilentlyContinue) } catch { $alive = $false }
        }
        if (-not $alive) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

function Remove-EmptyDirectory {
    param([string]$Directory)
    if (-not $Directory) { return }
    if (-not (Test-Path -LiteralPath $Directory)) { return }
    Remove-StaleBusyMarkers -Directory $Directory
    $left = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction SilentlyContinue)
    if ($left.Count -eq 0) {
        Remove-Item -LiteralPath $Directory -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $Directory) { return }
    $leaf = [IO.Path]::GetFileName($Directory.TrimEnd('\', '/'))
    if ($leaf -ne '.vd-originals') { return }
    $parent = Split-Path -Parent $Directory
    if ($parent) { Remove-PlexIgnore -Directory $parent }
    Remove-RecycledHoldingFolder -Directory $Directory
}

function Get-ReplacePlan {
    param([Parameter(Mandatory)][string]$Source)
    $item = Get-Item -LiteralPath $Source
    $holdDir = Join-Path $item.DirectoryName '.vd-originals'
    $final = Join-Path $item.DirectoryName ($item.BaseName + '.mkv')
    $temp = Join-Path $holdDir ($item.BaseName + '.vd.tmp.mkv')
    $hold = Join-Path $holdDir $item.Name
    if (Test-Path -LiteralPath $hold) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $hold = Join-Path $holdDir ($item.BaseName + '.' + $stamp + $item.Extension)
    }
    $sameFinal = [string]::Equals(
        [IO.Path]::GetFullPath($final),
        [IO.Path]::GetFullPath($item.FullName),
        [StringComparison]::OrdinalIgnoreCase)
    return [pscustomobject]@{
        Source    = $item.FullName
        HoldDir   = $holdDir
        Temp      = $temp
        Final     = $final
        Hold      = $hold
        SameFinal = $sameFinal
        Blocked   = ((-not $sameFinal) -and (Test-Path -LiteralPath $final))
    }
}

function Invoke-ReplaceWithEncode {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$TempFile,
        [bool]$DeleteOriginal
    )
    if (-not (Test-Path -LiteralPath $Source)) { throw "The original is missing: $Source" }
    if (-not (Test-Path -LiteralPath $TempFile)) { throw "The new file is missing: $TempFile" }
    $sourceItem = Get-Item -LiteralPath $Source
    $tempItem = Get-Item -LiteralPath $TempFile
    if ($tempItem.Length -ge $sourceItem.Length) { throw 'The new file is not smaller than the original.' }
    if ($tempItem.Length -lt 64KB) { throw 'The new file is too small to keep.' }

    $plan = Get-ReplacePlan -Source $Source
    if ($plan.Blocked) { throw "A file already has the new name: $($plan.Final)" }
    New-Item -ItemType Directory -Force -Path $plan.HoldDir | Out-Null
    Add-PlexIgnore -Directory $sourceItem.DirectoryName
    if (Test-Path -LiteralPath $plan.Hold) { throw "A held original already exists: $($plan.Hold)" }

    Move-Item -LiteralPath $sourceItem.FullName -Destination $plan.Hold
    try {
        Move-Item -LiteralPath $tempItem.FullName -Destination $plan.Final
    }
    catch {
        if ((Test-Path -LiteralPath $plan.Hold) -and -not (Test-Path -LiteralPath $sourceItem.FullName)) {
            Move-Item -LiteralPath $plan.Hold -Destination $sourceItem.FullName
        }
        throw
    }

    $finalItem = Get-Item -LiteralPath $plan.Final
    if ($finalItem.Length -lt 64KB) {
        if (Test-Path -LiteralPath $plan.Final) { Remove-Item -LiteralPath $plan.Final -Force -ErrorAction SilentlyContinue }
        if (-not (Test-Path -LiteralPath $sourceItem.FullName) -and (Test-Path -LiteralPath $plan.Hold)) {
            Move-Item -LiteralPath $plan.Hold -Destination $sourceItem.FullName
        }
        throw 'The new file was too small after it was moved into place.'
    }

    $kept = $plan.Hold
    $deleted = $false
    if ($DeleteOriginal) {
        $holdLength = [int64](Get-Item -LiteralPath $plan.Hold -Force).Length
        Remove-Item -LiteralPath $plan.Hold -Force
        $kept = $null
        $deleted = $true
        if (-not (Test-Path -LiteralPath $plan.Hold)) {
            try { [void](Remove-RecycleCopy -Path $plan.Hold -Length $holdLength) } catch { }
        }
        Remove-EmptyDirectory -Directory $plan.HoldDir
    }

    return [pscustomobject]@{
        NewPath  = $plan.Final
        KeptPath = $kept
        Deleted  = $deleted
        NewBytes = $finalItem.Length
        OldBytes = $sourceItem.Length
    }
}

function Undo-ReplacedFile {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$KeptPath,
        [Parameter(Mandatory)][string]$NewPath
    )
    $kept = [IO.Path]::GetFullPath($KeptPath)
    $new = [IO.Path]::GetFullPath($NewPath)
    $source = [IO.Path]::GetFullPath($Source)
    if ($kept -notmatch '\\.vd-originals\\') {
        throw "Refusing to restore a file outside .vd-originals: $kept"
    }
    if (-not (Test-Path -LiteralPath $kept)) {
        throw "The held original is missing: $kept"
    }
    $sourceDir = Split-Path -Parent $source
    if (-not (Test-Path -LiteralPath $sourceDir)) {
        New-Item -ItemType Directory -Force -Path $sourceDir | Out-Null
    }
    $newExists = Test-Path -LiteralPath $new
    if ((Test-Path -LiteralPath $source) -and -not [string]::Equals($source, $new, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Something else is already at the original place: $source"
    }
    if (-not $newExists) {
        if (Test-Path -LiteralPath $source) {
            throw "The new file is missing and the original place is occupied: $source"
        }
        Move-Item -LiteralPath $kept -Destination $source
        Remove-EmptyDirectory -Directory (Split-Path -Parent $kept)
        return $true
    }
    $holdDir = Split-Path -Parent $kept
    $aside = Join-Path $holdDir ('.vd-undo-' + [guid]::NewGuid().ToString('n') + '.mkv')
    Move-Item -LiteralPath $new -Destination $aside
    try {
        if (Test-Path -LiteralPath $source) {
            throw "The original place is still occupied: $source"
        }
        Move-Item -LiteralPath $kept -Destination $source
    }
    catch {
        if ((Test-Path -LiteralPath $aside) -and -not (Test-Path -LiteralPath $new)) {
            Move-Item -LiteralPath $aside -Destination $new -ErrorAction SilentlyContinue
        }
        throw
    }
    $asideLength = [int64](Get-Item -LiteralPath $aside -Force).Length
    Remove-Item -LiteralPath $aside -Force
    if (-not (Test-Path -LiteralPath $aside)) {
        try { [void](Remove-RecycleCopy -Path $aside -Length $asideLength) } catch { }
    }
    Remove-EmptyDirectory -Directory $holdDir
    return $true
}

function Remove-KeptOriginal {
    param(
        [Parameter(Mandatory)][string]$KeptPath,
        [string]$NewPath
    )
    $full = [IO.Path]::GetFullPath($KeptPath)
    if ($full -notmatch '\\.vd-originals\\') {
        throw "Refusing to delete a file outside .vd-originals: $full"
    }
    if ($NewPath -and -not (Test-Path -LiteralPath $NewPath)) {
        throw "The new file is missing, so the original stays: $NewPath"
    }
    if (-not (Test-Path -LiteralPath $full)) { return $false }
    $length = [int64](Get-Item -LiteralPath $full -Force).Length
    Remove-Item -LiteralPath $full -Force
    if (-not (Test-Path -LiteralPath $full)) {
        try { [void](Remove-RecycleCopy -Path $full -Length $length) } catch { }
    }
    Remove-EmptyDirectory -Directory (Split-Path -Parent $full)
    return $true
}

function Get-CompareArguments {
    param(
        [Parameter(Mandatory)][string]$Left,
        [Parameter(Mandatory)][string]$Right,
        [double]$StartSec = 0,
        [int]$FrameCount = 0,
        [string]$Output = 'pipe:1'
    )
    $width = $script:CompareHalfWidth
    $height = $script:CompareHalfHeight
    $filter = "[0:v]scale=${width}:${height}:force_original_aspect_ratio=decrease,pad=${width}:${height}:(ow-iw)/2:(oh-ih)/2:black,setsar=1[a];[1:v]scale=${width}:${height}:force_original_aspect_ratio=decrease,pad=${width}:${height}:(ow-iw)/2:(oh-ih)/2:black,setsar=1[b];[a][b]hstack=inputs=2[v]"
    $start = '{0:0.###}' -f $StartSec
    if ([double]$StartSec -le 0) { $start = '0' }
    $arguments = @(
        '-hide_banner', '-loglevel', 'error', '-nostdin',
        '-ss', $start, '-i', $Left,
        '-ss', $start, '-i', $Right,
        '-filter_complex', $filter,
        '-map', '[v]',
        '-an', '-r', "$($script:CompareFps)"
    )
    if ($FrameCount -gt 0) { $arguments += @('-frames:v', "$FrameCount") }
    $arguments += @('-f', 'rawvideo', '-pix_fmt', 'bgr24', $Output)
    return $arguments
}

function Get-CompareFrameInfo {
    $width = $script:CompareHalfWidth * 2
    $height = $script:CompareHalfHeight
    return [pscustomobject]@{
        Width  = $width
        Height = $height
        Fps    = $script:CompareFps
        Bytes  = ($width * $height * 3)
    }
}

function Test-VideoFileName {
    param([string]$Path)
    $extension = [IO.Path]::GetExtension($Path).ToLowerInvariant()
    if (-not $script:VideoExtensions.ContainsKey($extension)) { return $false }
    $leaf = [IO.Path]::GetFileName($Path)
    if ($leaf -like '*.vd.tmp.mkv') { return $false }
    if ($leaf -like '*.hb.tmp.mkv') { return $false }
    if ($leaf -like '*.hb.src.bak*') { return $false }
    return $true
}

function Test-RememberedSkip {
    param(
        $Rows,
        [string]$Path,
        [int64]$SizeBytes,
        [int]$TargetKbps
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or $SizeBytes -le 0 -or $TargetKbps -le 0) { return $false }
    if ($null -eq $Rows) { return $false }
    foreach ($row in @($Rows)) {
        if ($null -eq $row -or -not $row.path) { continue }
        if (-not [string]::Equals([string]$row.path, $Path, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $savedSize = [int64]0
        [void][int64]::TryParse([string]$row.size, [ref]$savedSize)
        if ($savedSize -ne $SizeBytes) { continue }
        $savedTarget = 0
        [void][int]::TryParse([string]$row.targetKbps, [ref]$savedTarget)
        if ($savedTarget -gt 0 -and $TargetKbps -ge $savedTarget) { return $true }
    }
    return $false
}

function Merge-SkipRow {
    param(
        $Rows,
        [Parameter(Mandatory)][string]$Path,
        [int64]$SizeBytes,
        [int]$TargetKbps
    )
    $kept = New-Object System.Collections.Generic.List[object]
    $found = $false
    if ($null -ne $Rows) {
        foreach ($row in @($Rows)) {
            if ($null -eq $row -or -not $row.path) { continue }
            if (-not [string]::Equals([string]$row.path, $Path, [StringComparison]::OrdinalIgnoreCase)) {
                [void]$kept.Add($row)
                continue
            }
            $found = $true
            $savedSize = [int64]0
            [void][int64]::TryParse([string]$row.size, [ref]$savedSize)
            $savedTarget = 0
            [void][int]::TryParse([string]$row.targetKbps, [ref]$savedTarget)
            $target = $TargetKbps
            if ($savedSize -eq $SizeBytes -and $savedTarget -gt 0 -and $savedTarget -lt $target) { $target = $savedTarget }
            [void]$kept.Add([pscustomobject]@{ path = $Path; size = $SizeBytes; targetKbps = $target })
        }
    }
    if (-not $found -and $SizeBytes -gt 0 -and $TargetKbps -gt 0) {
        [void]$kept.Add([pscustomobject]@{ path = $Path; size = $SizeBytes; targetKbps = $TargetKbps })
    }
    foreach ($row in $kept) { Write-Output $row }
}

function Remove-SkipRow {
    param(
        $Rows,
        [string]$Path
    )
    if ($null -eq $Rows -or [string]::IsNullOrWhiteSpace($Path)) {
        if ($null -ne $Rows) {
            foreach ($row in @($Rows)) { if ($null -ne $row -and $row.path) { Write-Output $row } }
        }
        return
    }
    foreach ($row in @($Rows)) {
        if ($null -eq $row -or -not $row.path) { continue }
        if ([string]::Equals([string]$row.path, $Path, [StringComparison]::OrdinalIgnoreCase)) { continue }
        Write-Output $row
    }
}

function Format-SkipJson {
    param($Rows)
    $parts = New-Object System.Collections.Generic.List[string]
    if ($null -ne $Rows) {
        foreach ($row in @($Rows)) {
            if ($null -eq $row -or -not $row.path) { continue }
            $size = [int64]0
            [void][int64]::TryParse([string]$row.size, [ref]$size)
            $target = 0
            [void][int]::TryParse([string]$row.targetKbps, [ref]$target)
            if ($size -le 0 -or $target -le 0) { continue }
            $obj = [ordered]@{ path = [string]$row.path; size = $size; targetKbps = $target }
            [void]$parts.Add(($obj | ConvertTo-Json -Compress))
        }
    }
    if ($parts.Count -eq 0) { return '' }
    return '[' + ($parts -join ',') + ']'
}

function Convert-SkipRows([string]$Json) {
    if ([string]::IsNullOrWhiteSpace($Json)) { return }
    $parsed = $null
    try { $parsed = $Json | ConvertFrom-Json } catch { return }
    if ($null -eq $parsed) { return }
    foreach ($item in @($parsed)) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Array]) {
            foreach ($inner in @($item)) {
                if ($null -ne $inner -and $inner.path) { Write-Output $inner }
            }
            continue
        }
        if ($item.path) { Write-Output $item }
    }
}

function Send-ScanMessage {
    param($Queue, $Object)
    $json = $Object | ConvertTo-Json -Compress -Depth 4
    $Queue.Enqueue([string]$json)
}

function Get-IssueKey([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try { return [IO.Path]::GetFullPath($Path).TrimEnd('\') }
    catch { return $Path.Trim() }
}

function Get-ContinuousIntervalSeconds([string]$Key) {
    switch ($Key) {
        '6h' { return 6 * 3600 }
        '12h' { return 12 * 3600 }
        '24h' { return 24 * 3600 }
        '7d' { return 7 * 24 * 3600 }
        '30d' { return 30 * 24 * 3600 }
        default { return 24 * 3600 }
    }
}

function Format-WaitRemaining([int]$Seconds) {
    $left = $Seconds
    if ($left -lt 0) { $left = 0 }
    $days = [int][math]::Floor($left / 86400)
    $rem = $left % 86400
    $hours = [int][math]::Floor($rem / 3600)
    $minutes = [int][math]::Floor(($rem % 3600) / 60)
    if ($left -gt 0 -and $days -eq 0 -and $hours -eq 0 -and $minutes -eq 0) { $minutes = 1 }
    $parts = New-Object System.Collections.Generic.List[string]
    if ($days -gt 0) { [void]$parts.Add(('{0}d' -f $days)) }
    if ($hours -gt 0) { [void]$parts.Add(('{0}h' -f $hours)) }
    if ($minutes -gt 0 -or $parts.Count -eq 0) { [void]$parts.Add(('{0}m' -f $minutes)) }
    return ($parts -join ' ')
}

function Copy-ScanStrings {
    param($Items)
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($Items)) {
        $text = [string]$item
        if ($text) { [void]$list.Add($text) }
    }
    return ,$list.ToArray()
}

function Get-ScanTail {
    param($Items, [int]$Start)
    $all = @($Items)
    if ($Start -ge $all.Count) { return ,@() }
    return ,(Copy-ScanStrings $all[$Start..($all.Count - 1)])
}

function Add-ScanDirectory {
    param(
        [string]$Directory,
        [bool]$Recurse,
        [string]$Ffprobe,
        $Queue,
        $Cancel,
        $State
    )
    if ($Cancel.Stop) { $State.Cancelled = $true; return }
    if ($State.Limited) { return }
    $leaf = [IO.Path]::GetFileName($Directory.TrimEnd('\'))
    if ($leaf -eq '.vd-originals') { return }
    $files = $null
    try {
        $files = @([IO.Directory]::EnumerateFiles($Directory))
    }
    catch {
        $State.Errors++
        if ($State.Samples.Count -lt 8) { [void]$State.Samples.Add($_.Exception.Message) }
        return
    }
    $fileList = @($files)
    for ($i = 0; $i -lt $fileList.Count; $i++) {
        $file = [string]$fileList[$i]
        Invoke-ScanOneFile -File $file -Ffprobe $Ffprobe -Queue $Queue -Cancel $Cancel -State $State
        if ($State.Cancelled) { return }
        if ($State.Limited) {
            $laterDirs = @()
            if ($Recurse) {
                try { $laterDirs = @([IO.Directory]::EnumerateDirectories($Directory)) } catch { $laterDirs = @() }
            }
            $State.ResumeFiles = Get-ScanTail $fileList ($i + 1)
            $State.ResumeDirs = Copy-ScanStrings $laterDirs
            return
        }
    }
    if (-not $Recurse) { return }
    $dirs = $null
    try {
        $dirs = @([IO.Directory]::EnumerateDirectories($Directory))
    }
    catch {
        $State.Errors++
        if ($State.Samples.Count -lt 8) { [void]$State.Samples.Add($_.Exception.Message) }
        return
    }
    $dirList = @($dirs)
    for ($d = 0; $d -lt $dirList.Count; $d++) {
        if ($Cancel.Stop) { $State.Cancelled = $true; return }
        Add-ScanDirectory -Directory ([string]$dirList[$d]) -Recurse $true -Ffprobe $Ffprobe -Queue $Queue -Cancel $Cancel -State $State
        if ($State.Cancelled) { return }
        if ($State.Limited) {
            $later = Get-ScanTail $dirList ($d + 1)
            $kept = Copy-ScanStrings $State.ResumeDirs
            $State.ResumeDirs = Copy-ScanStrings (@($kept) + @($later))
            return
        }
    }
}

function Invoke-ScanOneFile {
    param(
        [string]$File,
        [string]$Ffprobe,
        $Queue,
        $Cancel,
        $State
    )
    if ($Cancel.Stop) { $State.Cancelled = $true; return }
    if (-not (Test-VideoFileName $File)) { return }
    $key = Get-IssueKey $File
    if ($State.Blocked -and $key -and $State.Blocked.ContainsKey($key)) {
        $State.Issues++
        return
    }
    $State.Seen++
    $name = [IO.Path]::GetFileName($File)
    Send-ScanMessage $Queue @{ Kind = 'progress'; Seen = $State.Seen; Hits = $State.Hits; Shrink = $State.Shrink; Name = $name }
    try {
        if ($script:ScanProbeOverride -and $script:ScanDecisionOverride) {
            $probe = & $script:ScanProbeOverride $File
            $decision = & $script:ScanDecisionOverride $probe
        }
        else {
            $probe = Get-MediaProbe -Ffprobe $Ffprobe -File $File
            $decision = Get-BloatDecision -Probe $probe
        }
        if ($decision.Decision -eq 'bloated' -or $decision.Decision -eq 'shrink') {
            if (Test-RememberedSkip -Rows $State.Skips -Path $File -SizeBytes ([int64]$probe.SizeBytes) -TargetKbps ([int]$decision.TargetKbps)) {
                $State.Ignored++
                return
            }
            if ($decision.Decision -eq 'shrink') { $State.Shrink++ } else { $State.Hits++ }
            if (Test-ScanLimitReached $State) { $State.Limited = $true }
            Send-ScanMessage $Queue @{
                Kind          = 'hit'
                Decision      = $decision.Decision
                Path          = $File
                Codec         = $probe.VideoCodec
                Width         = $probe.Width
                Height        = $probe.Height
                DurationSec   = $probe.DurationSec
                SizeBytes     = $probe.SizeBytes
                GiBph         = $decision.GiBph
                BudgetGiBph   = $decision.BudgetGiBph
                TargetKbps    = $decision.TargetKbps
                EstimateBytes = $decision.EstimateBytes
                EstimateRough = [bool]$decision.EstimateRough
                VideoBitrate  = $probe.VideoBitrate
                Reason        = $decision.Reason
                TenBit        = ([string](Get-EncoderName -Probe $probe) -eq 'x265_10bit')
            }
            return
        }
        elseif ($decision.Decision -eq 'dv') { $State.Dv++ }
        elseif ($decision.Decision -eq 'nodur' -or $decision.Decision -eq 'nopicture') { $State.NoDur++ }
        elseif ($decision.Decision -eq 'within') { $State.Within++ }
        else { $State.Lean++ }
    }
    catch {
        $State.Errors++
        if ($State.Samples.Count -lt 8) { [void]$State.Samples.Add("$name`: $($_.Exception.Message)") }
    }
}

function Test-ScanLimitReached($State) {
    if ($null -eq $State) { return $false }
    $limit = 0
    if ($State.ContainsKey('Limit') -and $null -ne $State.Limit) { $limit = [int]$State.Limit }
    if ($limit -le 0) { return $false }
    $found = 0
    if ($null -ne $State.Hits) { $found += [int]$State.Hits }
    if ($null -ne $State.Shrink) { $found += [int]$State.Shrink }
    return ($found -ge $limit)
}

function Invoke-ScanFolder {
    param(
        [string]$Root,
        [string[]]$Roots,
        [string[]]$ResumeFiles,
        [string[]]$ResumeDirs,
        [string[]]$Blocked,
        [bool]$Recurse,
        [Parameter(Mandatory)][string]$Ffprobe,
        $Queue,
        $Cancel,
        $Skips,
        [int]$Limit = 0
    )
    $samples = New-Object System.Collections.Generic.List[string]
    $blockedMap = New-Object 'System.Collections.Generic.Dictionary[string,bool]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($Blocked)) {
        $key = Get-IssueKey $path
        if ($key -and -not $blockedMap.ContainsKey($key)) { $blockedMap[$key] = $true }
    }
    $state = @{
        Seen        = 0
        Hits        = 0
        Shrink      = 0
        Lean        = 0
        Dv          = 0
        NoDur       = 0
        Within      = 0
        Errors      = 0
        Ignored     = 0
        Issues      = 0
        Samples     = $samples
        Cancelled   = $false
        Limited     = $false
        Limit       = $Limit
        Skips       = @()
        Blocked     = $blockedMap
        ResumeFiles = @()
        ResumeDirs  = @()
    }
    if ($null -ne $Skips) {
        $skipList = New-Object System.Collections.Generic.List[object]
        foreach ($row in @($Skips)) {
            if ($null -ne $row -and $row.path) { [void]$skipList.Add($row) }
        }
        $state.Skips = $skipList.ToArray()
    }
    try {
        $pendingFiles = Copy-ScanStrings $ResumeFiles
        $pendingDirs = Copy-ScanStrings $ResumeDirs
        $fresh = @()
        if ($Roots) { $fresh = Copy-ScanStrings $Roots }
        elseif ($Root) { $fresh = Copy-ScanStrings @($Root) }
        $resuming = ($pendingFiles.Count -gt 0 -or $pendingDirs.Count -gt 0)
        if ($resuming) {
            $fileList = @($pendingFiles)
            for ($i = 0; $i -lt $fileList.Count; $i++) {
                Invoke-ScanOneFile -File ([string]$fileList[$i]) -Ffprobe $Ffprobe -Queue $Queue -Cancel $Cancel -State $state
                if ($state.Cancelled) { break }
                if ($state.Limited) {
                    $state.ResumeFiles = Get-ScanTail $fileList ($i + 1)
                    $state.ResumeDirs = Copy-ScanStrings $pendingDirs
                    break
                }
            }
            if (-not $state.Limited -and -not $state.Cancelled) {
                $dirList = @($pendingDirs)
                for ($d = 0; $d -lt $dirList.Count; $d++) {
                    Add-ScanDirectory -Directory ([string]$dirList[$d]) -Recurse $Recurse -Ffprobe $Ffprobe -Queue $Queue -Cancel $Cancel -State $state
                    if ($state.Cancelled) { break }
                    if ($state.Limited) {
                        $later = Get-ScanTail $dirList ($d + 1)
                        $kept = Copy-ScanStrings $state.ResumeDirs
                        $state.ResumeDirs = Copy-ScanStrings (@($kept) + @($later))
                        break
                    }
                }
            }
        }
        else {
            $rootList = @($fresh)
            for ($r = 0; $r -lt $rootList.Count; $r++) {
                $one = [string]$rootList[$r]
                if (-not (Test-Path -LiteralPath $one -PathType Container)) {
                    $state.Errors++
                    if ($state.Samples.Count -lt 8) { [void]$state.Samples.Add("That folder was not found: $one") }
                    continue
                }
                Add-ScanDirectory -Directory $one -Recurse $Recurse -Ffprobe $Ffprobe -Queue $Queue -Cancel $Cancel -State $state
                if ($state.Cancelled) { break }
                if ($state.Limited) {
                    $later = Get-ScanTail $rootList ($r + 1)
                    $kept = Copy-ScanStrings $state.ResumeDirs
                    $state.ResumeDirs = Copy-ScanStrings (@($kept) + @($later))
                    break
                }
            }
        }
    }
    catch {
        $state.Errors++
        if ($state.Samples.Count -lt 8) { [void]$state.Samples.Add($_.Exception.Message) }
    }
    finally {
        $resumeFiles = @()
        $resumeDirs = @()
        if ($state.Limited -and -not $state.Cancelled) {
            $resumeFiles = Copy-ScanStrings $state.ResumeFiles
            $resumeDirs = Copy-ScanStrings $state.ResumeDirs
        }
        Send-ScanMessage $Queue @{
            Kind        = 'done'
            Seen        = $state.Seen
            Hits        = $state.Hits
            Shrink      = $state.Shrink
            Lean        = $state.Lean
            Dv          = $state.Dv
            NoDur       = $state.NoDur
            Within      = $state.Within
            Errors      = $state.Errors
            Ignored     = $state.Ignored
            Issues      = $state.Issues
            Samples     = ($state.Samples -join ' | ')
            Cancelled   = [bool]$state.Cancelled
            Limited     = [bool]$state.Limited
            Limit       = [int]$state.Limit
            ResumeFiles = $resumeFiles
            ResumeDirs  = $resumeDirs
        }
    }
}

function Invoke-RecycleSelfTest {
    $lone = @([pscustomobject]@{ Name = 'Movies' })
    Assert-Engine (-not (Test-ScanLimitReached @{ Hits = 4; Shrink = 0; Limit = 5 })) 'four files did not fill a limit of five'
    Assert-Engine (Test-ScanLimitReached @{ Hits = 3; Shrink = 2; Limit = 5 }) 'bloated and can-shrink files fill the limit together'
    Assert-Engine (-not (Test-ScanLimitReached @{ Hits = 9; Shrink = 9; Limit = 0 })) 'a limit of all files stopped the scan'
    Assert-Engine (Test-StaleRecycleChild -Children $lone -RemovedName 'Movies') 'a lone removed folder was not stale'
    $pair = @([pscustomobject]@{ Name = 'Movies' }, [pscustomobject]@{ Name = 'other.txt' })
    Assert-Engine (-not (Test-StaleRecycleChild -Children $pair -RemovedName 'Movies')) 'another name was treated as a stale listing'
    $otherName = @([pscustomobject]@{ Name = 'keep.txt' })
    Assert-Engine (-not (Test-StaleRecycleChild -Children $otherName -RemovedName 'Movies')) 'a different file was treated as a stale listing'
    $none = @()
    Assert-Engine (-not (Test-StaleRecycleChild -Children $none -RemovedName 'Movies')) 'an empty folder was treated as a stale listing'
    $plain = Get-RecyclePlan -Path '\\nas\media\TV\Show\.vd-originals\Episode.avi'
    Assert-Engine ($null -ne $plain) 'share path did not produce a recycle plan'
    Assert-Engine ($plain.ShareRoot -eq '\\nas\media') 'share root'
    Assert-Engine ($plain.RecycleFile -eq '\\nas\media\#recycle\TV\Show\.vd-originals\Episode.avi') 'recycle file path'
    Assert-Engine (-not $plain.AllowLocal) 'production plan allowed a local root'
    $rootHeld = Get-RecyclePlan -Path '\\nas\media\.vd-originals\Episode.avi'
    Assert-Engine ($rootHeld.RecycleFile -eq '\\nas\media\#recycle\.vd-originals\Episode.avi') 'share-root holding folder'
    $map = @{ Z = '\\nas\media\TV Shows' }
    $mapped = Get-RecyclePlan -Path 'Z:\Season 1\.vd-originals\Pilot.avi' -DriveMap $map
    Assert-Engine ($null -ne $mapped) 'mapped drive did not produce a recycle plan'
    Assert-Engine ($mapped.ShareRoot -eq '\\nas\media') 'mapped drive share root'
    Assert-Engine ($mapped.RecycleFile -eq '\\nas\media\#recycle\TV Shows\Season 1\.vd-originals\Pilot.avi') 'mapped drive recycle path'
    Assert-Engine ($null -eq (Get-RecyclePlan -Path 'C:\Library\.vd-originals\Episode.avi')) 'local disk produced a recycle plan'
    Assert-Engine ($null -eq (Get-RecyclePlan -Path '\\nas\media\TV\Show\Episode.avi')) 'a library file produced a recycle plan'
    Assert-Engine ($null -eq (Get-RecyclePlan -Path '\\nas\media\TV\.vd-originals\extra\Episode.avi')) 'a nested holding file produced a recycle plan'
    Assert-Engine ($null -eq (Get-RecyclePlan -Path '\\nas\media\#recycle\TV\.vd-originals\Episode.avi')) 'a path already in #recycle produced a plan'
    Assert-Engine ($null -eq (Get-RecyclePlan -Path '\\nas\media\ShowA\.vd-originals\..\ShowB\.vd-originals\Episode.avi')) 'a parent segment produced a plan'
    $odd = Get-RecyclePlan -Path ('\\nas\media\TV\Show' + "'" + 's\.vd-originals\Episode.avi')
    Assert-Engine ($odd.RecycleFile -eq ('\\nas\media\#recycle\TV\Show' + "'" + 's\.vd-originals\Episode.avi')) 'apostrophe path'
    $keptPurge = $script:RecyclePurgeEnabled
    $script:RecyclePurgeEnabled = $false
    $gated = Remove-RecycleCopy -Path '\\nas\media\TV\.vd-originals\Episode.avi' -Length 100
    Assert-Engine ($null -eq $gated) 'a turned-off recycle purge still ran'
    $gatedIgnore = Remove-RecycledPlexIgnore -Path '\\nas\media\TV\.plexignore' -Length 40
    Assert-Engine ($null -eq $gatedIgnore) 'a turned-off recycle purge removed a plexignore'
    $script:RecyclePurgeEnabled = $keptPurge
    Assert-Engine (Test-RecyclePurgeEnabled) 'recycle purge was off with no choice stored'
    $zero = Remove-RecycleCopy -Path '\\nas\media\TV\.vd-originals\Episode.avi' -Length 0
    Assert-Engine ($zero.Status -eq 'skipped') 'unknown length was purged'
    $localSkip = Remove-RecycleCopy -Path 'C:\Library\.vd-originals\Episode.avi' -Length 100
    Assert-Engine ($localSkip.Status -eq 'skipped') 'a local file was treated as a share'

    $root = $null
    $absentRoot = $null
    $junction = $null
    try {
        $root = Join-Path $env:TEMP ('vdh-recycle-' + [guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Force -Path $root | Out-Null
        $relative = 'TV\Show\.vd-originals\Episode.avi'
        $recycleRoot = Join-Path $root '#recycle'
        $hold = Join-Path $recycleRoot 'TV\Show\.vd-originals'
        New-Item -ItemType Directory -Force -Path $hold | Out-Null
        $target = Join-Path $hold 'Episode.avi'
        $bytes = [Text.Encoding]::UTF8.GetBytes('original-bytes')
        [IO.File]::WriteAllBytes($target, $bytes)
        $decoy = Join-Path (Join-Path $recycleRoot 'TV\Show') 'Episode.avi'
        [IO.File]::WriteAllBytes($decoy, $bytes)
        $sibling = Join-Path $hold 'Other.avi'
        [IO.File]::WriteAllBytes($sibling, $bytes)
        $hidden = Join-Path $hold 'desktop.ini'
        [IO.File]::WriteAllText($hidden, 'keep')
        (Get-Item -LiteralPath $hidden -Force).Attributes = [IO.FileAttributes]::Hidden
        $tv = Join-Path $recycleRoot 'TV'
        $keep = Join-Path $tv 'keep.txt'
        [IO.File]::WriteAllText($keep, 'keep')
        $liveDir = Join-Path $root 'TV\Show'
        New-Item -ItemType Directory -Force -Path $liveDir | Out-Null
        $live = Join-Path $liveDir 'Episode.mkv'
        [IO.File]::WriteAllText($live, 'library')
        $plan = [pscustomobject]@{
            SourcePath  = '\\nas\media\TV\Show\.vd-originals\Episode.avi'
            ShareRoot   = $root
            Relative    = $relative
            RecycleRoot = $recycleRoot
            RecycleFile = $target
            Name        = 'Episode.avi'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $off = [pscustomobject]@{
            SourcePath  = $plan.SourcePath
            ShareRoot   = $root
            Relative    = $relative
            RecycleRoot = $recycleRoot
            RecycleFile = $target
            Name        = 'Episode.avi'
            AllowLocal  = $false
            DriveMap    = $null
        }
        $blocked = Invoke-RecyclePurge -Plan $off -Length ([int64]$bytes.Length)
        Assert-Engine ($blocked.Status -eq 'skipped') 'a local root was accepted'
        Assert-Engine (Test-Path -LiteralPath $target) 'a local root removed the file'
        $wrong = Invoke-RecyclePurge -Plan $plan -Length ([int64]($bytes.Length + 9))
        Assert-Engine ($wrong.Status -eq 'mismatch') 'a different size was deleted'
        Assert-Engine ((Get-Item -LiteralPath $target).Length -eq $bytes.Length) 'a different size changed the file'
        $bad = [pscustomobject]@{
            SourcePath  = $live
            ShareRoot   = $root
            Relative    = 'TV\Show\Episode.mkv'
            RecycleRoot = $recycleRoot
            RecycleFile = $live
            Name        = 'Episode.mkv'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $refused = Invoke-RecyclePurge -Plan $bad -Length ([int64](Get-Item -LiteralPath $live).Length)
        Assert-Engine ($refused.Status -eq 'skipped') 'a library path passed the recycle check'
        Assert-Engine ((Get-Content -LiteralPath $live -Raw) -eq 'library') 'the library file was changed'
        $purged = Invoke-RecyclePurge -Plan $plan -Length ([int64]$bytes.Length)
        Assert-Engine ($purged.Status -eq 'purged') 'the matching copy was not removed'
        Assert-Engine (-not (Test-Path -LiteralPath $target)) 'the matching copy remained'
        Assert-Engine (Test-Path -LiteralPath $decoy) 'a same-named file outside .vd-originals was deleted'
        Assert-Engine ((Get-Item -LiteralPath $decoy).Length -eq $bytes.Length) 'the decoy was changed'
        Assert-Engine (Test-Path -LiteralPath $sibling) 'a different held file was deleted'
        Assert-Engine (Test-Path -LiteralPath $hidden) 'a hidden file was deleted'
        Assert-Engine (Test-Path -LiteralPath $keep) 'keep.txt was deleted'
        Assert-Engine ((Get-Content -LiteralPath $live -Raw) -eq 'library') 'the library file was deleted'
        Assert-Engine (Test-Path -LiteralPath $hold) 'the holding folder was removed while files remained'
        Assert-Engine (Test-Path -LiteralPath $recycleRoot) 'the recycle root was removed'
        Remove-Item -LiteralPath $sibling -Force
        Remove-Item -LiteralPath $hidden -Force
        Remove-Item -LiteralPath $decoy -Force
        [IO.File]::WriteAllBytes($target, $bytes)
        $collapsed = Invoke-RecyclePurge -Plan $plan -Length ([int64]$bytes.Length)
        Assert-Engine ($collapsed.Status -eq 'purged') 'the empty-folder purge failed'
        Assert-Engine (-not (Test-Path -LiteralPath $hold)) 'the empty holding folder remained'
        $show = Join-Path $recycleRoot 'TV\Show'
        Assert-Engine (-not (Test-Path -LiteralPath $show)) 'the empty show folder remained'
        Assert-Engine (Test-Path -LiteralPath $tv) 'a folder that still had a file was removed'
        Assert-Engine (Test-Path -LiteralPath $keep) 'keep.txt was removed with its folder'
        Assert-Engine (Test-Path -LiteralPath $recycleRoot) 'the recycle root was removed after cleanup'
        Assert-Engine ((Get-Content -LiteralPath $live -Raw) -eq 'library') 'cleanup removed the library file'
        $soloHold = Join-Path $recycleRoot 'Solo\Nest\.vd-originals'
        New-Item -ItemType Directory -Force -Path $soloHold | Out-Null
        $clip = Join-Path $soloHold 'Clip.avi'
        [IO.File]::WriteAllBytes($clip, $bytes)
        $soloPlan = [pscustomobject]@{
            SourcePath  = '\\nas\media\Solo\Nest\.vd-originals\Clip.avi'
            ShareRoot   = $root
            Relative    = 'Solo\Nest\.vd-originals\Clip.avi'
            RecycleRoot = $recycleRoot
            RecycleFile = $clip
            Name        = 'Clip.avi'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $solo = Invoke-RecyclePurge -Plan $soloPlan -Length ([int64]$bytes.Length)
        Assert-Engine ($solo.Status -eq 'purged') 'an empty folder chain was not purged'
        Assert-Engine (-not (Test-Path -LiteralPath $soloHold)) 'the empty nest holding folder remained'
        Assert-Engine (-not (Test-Path -LiteralPath (Join-Path $recycleRoot 'Solo\Nest'))) 'the empty nest folder remained'
        Assert-Engine (-not (Test-Path -LiteralPath (Join-Path $recycleRoot 'Solo'))) 'the empty solo folder remained'
        Assert-Engine (Test-Path -LiteralPath $recycleRoot) 'the recycle root was removed with an empty chain'
        Assert-Engine (Test-Path -LiteralPath $keep) 'an empty chain removed keep.txt'
        $busyDir = Join-Path $recycleRoot 'Busy'
        New-Item -ItemType Directory -Force -Path $busyDir | Out-Null
        $busyFile = Join-Path $busyDir 'other.txt'
        [IO.File]::WriteAllText($busyFile, 'keep')
        $busyWatch = [Diagnostics.Stopwatch]::StartNew()
        $busyEmpty = Test-RecycleDirectoryEmpty -Directory $busyDir -RemovedChild 'Gone'
        $busyWatch.Stop()
        Assert-Engine ($busyEmpty -eq $false) 'a folder with another file was treated as empty'
        Assert-Engine ($busyWatch.ElapsedMilliseconds -lt 120) 'a folder with another file waited'
        $busyRemoved = Remove-VerifiedEmptyRecycleDirectory -Path $busyDir -RemovedChild 'Gone'
        Assert-Engine (-not $busyRemoved) 'a folder with a file was removed'
        Assert-Engine ((Get-Content -LiteralPath $busyFile -Raw) -eq 'keep') 'a folder with a file lost that file'
        $sameDir = Join-Path $recycleRoot 'SameParent\Child'
        New-Item -ItemType Directory -Force -Path $sameDir | Out-Null
        $sameEmpty = Test-RecycleDirectoryEmpty -Directory (Split-Path -Parent $sameDir) -RemovedChild 'Child'
        Assert-Engine ($sameEmpty -eq $false) 'a real folder with the removed name was treated as empty'
        Assert-Engine (Test-Path -LiteralPath $sameDir) 'the real same-named folder was removed'
        $emptyShow = Join-Path $recycleRoot 'EmptyShow'
        New-Item -ItemType Directory -Force -Path $emptyShow | Out-Null
        Remove-EmptyRecycleDirectories -Plan $plan -StartDirectory $emptyShow -ExpectedRelative 'EmptyShow'
        Assert-Engine (Test-Path -LiteralPath $emptyShow) 'a folder outside .vd-originals was removed'
        $nestedHold = Join-Path (Join-Path $recycleRoot '#recycle\TV\Show') '.vd-originals'
        New-Item -ItemType Directory -Force -Path $nestedHold | Out-Null
        New-Item -ItemType Directory -Force -Path $hold | Out-Null
        [IO.File]::WriteAllBytes($target, $bytes)
        $nested = Join-Path $nestedHold 'Episode.avi'
        [IO.File]::WriteAllBytes($nested, $bytes)
        $nestedResult = Invoke-RecyclePurge -Plan $plan -Length ([int64]$bytes.Length)
        Assert-Engine ($nestedResult.Status -eq 'remained') 'a nested recycle copy was ignored'
        Assert-Engine (-not (Test-Path -LiteralPath $target)) 'the exact copy remained after the nested check'
        Assert-Engine (Test-Path -LiteralPath $nested) 'the nested copy was deleted'
        Assert-Engine (Test-Path -LiteralPath $keep) 'the nested check removed keep.txt'
        $linkHold = Join-Path $recycleRoot 'TV\LinkShow\.vd-originals'
        New-Item -ItemType Directory -Force -Path $linkHold | Out-Null
        $realDir = Join-Path $root 'real-dir'
        New-Item -ItemType Directory -Force -Path $realDir | Out-Null
        $marker = Join-Path $realDir 'marker.txt'
        [IO.File]::WriteAllText($marker, 'marker')
        $junction = Join-Path $linkHold 'Episode.avi'
        & cmd.exe /c "mklink /J `"$junction`" `"$realDir`"" | Out-Null
        Assert-Engine ($LASTEXITCODE -eq 0) 'the junction could not be created'
        $linkPlan = [pscustomobject]@{
            SourcePath  = '\\nas\media\TV\LinkShow\.vd-originals\Episode.avi'
            ShareRoot   = $root
            Relative    = 'TV\LinkShow\.vd-originals\Episode.avi'
            RecycleRoot = $recycleRoot
            RecycleFile = $junction
            Name        = 'Episode.avi'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $linked = Invoke-RecyclePurge -Plan $linkPlan -Length 6
        Assert-Engine ($linked.Status -eq 'mismatch') 'a junction was deleted'
        Assert-Engine ((Get-Content -LiteralPath $marker -Raw) -eq 'marker') 'the junction target was deleted'
        Assert-Engine (Test-Path -LiteralPath $junction) 'the junction was removed'
        $absentRoot = Join-Path $env:TEMP ('vdh-recycle-absent-' + [guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Force -Path $absentRoot | Out-Null
        $bait = Join-Path $absentRoot 'Episode.avi'
        [IO.File]::WriteAllText($bait, 'bait')
        $absentPlan = [pscustomobject]@{
            SourcePath  = '\\nas\media\TV\.vd-originals\Episode.avi'
            ShareRoot   = $absentRoot
            Relative    = 'TV\.vd-originals\Episode.avi'
            RecycleRoot = (Join-Path $absentRoot '#recycle')
            RecycleFile = (Join-Path $absentRoot '#recycle\TV\.vd-originals\Episode.avi')
            Name        = 'Episode.avi'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $script:RecycleLookupWaits = @(80, 80, 80, 80, 80)
        $lateHold = Join-Path $recycleRoot 'Late\Show\.vd-originals'
        New-Item -ItemType Directory -Force -Path $lateHold | Out-Null
        $lateTarget = Join-Path $lateHold 'Late.avi'
        $lateBytes = [Text.Encoding]::UTF8.GetBytes('late-bytes')
        if (-not ('VideoDehydratorLateFile' -as [type])) {
            Add-Type -TypeDefinition @'
public static class VideoDehydratorLateFile {
    public static void WriteSoon(string path, byte[] bytes, int delayMs) {
        System.Threading.ThreadPool.QueueUserWorkItem(delegate {
            System.Threading.Thread.Sleep(delayMs);
            System.IO.File.WriteAllBytes(path, bytes);
        });
    }
}
'@
        }
        [VideoDehydratorLateFile]::WriteSoon($lateTarget, $lateBytes, 120)
        $latePlan = [pscustomobject]@{
            SourcePath  = '\\nas\media\Late\Show\.vd-originals\Late.avi'
            ShareRoot   = $root
            Relative    = 'Late\Show\.vd-originals\Late.avi'
            RecycleRoot = $recycleRoot
            RecycleFile = $lateTarget
            Name        = 'Late.avi'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $late = Invoke-RecyclePurge -Plan $latePlan -Length ([int64]$lateBytes.Length)
        Assert-Engine ($late.Status -eq 'purged') 'a recycle copy that arrived late was left behind'
        Assert-Engine (-not (Test-Path -LiteralPath $lateTarget)) 'the late recycle copy remained'
        $script:RecycleLookupWaits = @(1)
        $neverHold = Join-Path $recycleRoot 'Never\Show\.vd-originals'
        New-Item -ItemType Directory -Force -Path $neverHold | Out-Null
        $neverTarget = Join-Path $neverHold 'Never.avi'
        $neverPlan = [pscustomobject]@{
            SourcePath  = '\\nas\media\Never\Show\.vd-originals\Never.avi'
            ShareRoot   = $root
            Relative    = 'Never\Show\.vd-originals\Never.avi'
            RecycleRoot = $recycleRoot
            RecycleFile = $neverTarget
            Name        = 'Never.avi'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $never = Invoke-RecyclePurge -Plan $neverPlan -Length 4
        Assert-Engine ($never.Status -eq 'missing') 'a copy that never arrived was removed'
        Assert-Engine (-not (Test-Path -LiteralPath $neverTarget)) 'a missing copy created a file'
        $script:RecycleLookupWaits = $null
        $absent = Invoke-RecyclePurge -Plan $absentPlan -Length 4
        Assert-Engine ($absent.Status -eq 'absent') 'a missing bin was treated as a failure'
        Assert-Engine ((Get-Content -LiteralPath $bait -Raw) -eq 'bait') 'a missing bin deleted another file'
    }
    finally {
        if ($junction -and (Test-Path -LiteralPath $junction)) {
            & cmd.exe /c "rmdir `"$junction`"" | Out-Null
        }
        if ($root -and (Test-Path -LiteralPath $root)) {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($absentRoot -and (Test-Path -LiteralPath $absentRoot)) {
            Remove-Item -LiteralPath $absentRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        $script:RecycleLookupWaits = $null
    }
}

$script:FaultIssueUrl = 'https://github.com/philipvern-dot/video-dehydrator/issues/new'
$script:FaultUrlLimit = 7000

function Get-FaultField($Row, [string]$Name) {
    if ($null -eq $Row -or [string]::IsNullOrWhiteSpace($Name)) { return $null }
    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.Contains($Name)) { return $Row[$Name] }
        return $null
    }
    return Get-NoteProperty $Row $Name
}

function Set-FaultField($Row, [string]$Name, $Value) {
    if ($null -eq $Row) { return }
    if ($Row -is [System.Collections.IDictionary]) {
        $Row[$Name] = $Value
        return
    }
    $prop = $Row.PSObject.Properties[$Name]
    if ($null -eq $prop) {
        $Row | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
    else {
        $prop.Value = $Value
    }
}

function Copy-FaultRecord($Row) {
    $copy = @{}
    if ($null -eq $Row) { return $copy }
    if ($Row -is [System.Collections.IDictionary]) {
        foreach ($key in @($Row.Keys)) { $copy[[string]$key] = $Row[$key] }
        return $copy
    }
    foreach ($prop in @($Row.PSObject.Properties)) { $copy[$prop.Name] = $prop.Value }
    return $copy
}

function Test-FaultProgressLine([string]$Line) {
    $text = [string]$Line
    if ($text -match 'Encoding:\s*task\s+\d+\s+of\s+\d+.*%') { return $true }
    if ($text -match 'Muxing:\s*\d+') { return $true }
    return $false
}

function Get-UsefulHandBrakeLines {
    param([string]$Log, [int]$Limit = 80)
    $notes = New-Object System.Collections.Generic.List[string]
    $progress = New-Object System.Collections.Generic.List[string]
    foreach ($raw in ([string]$Log -split '\r?\n')) {
        $text = $raw.Trim()
        if (-not $text) { continue }
        if ($text.Length -gt 400) { $text = $text.Substring(0, 400) + '...' }
        if (Test-FaultProgressLine $text) {
            [void]$progress.Add($text)
            continue
        }
        [void]$notes.Add($text)
    }
    if ($notes.Count -eq 0) {
        $start = [Math]::Max(0, $progress.Count - 15)
        for ($i = $start; $i -lt $progress.Count; $i++) { [void]$notes.Add($progress[$i]) }
    }
    if ($notes.Count -gt $Limit) {
        $kept = New-Object System.Collections.Generic.List[string]
        for ($i = $notes.Count - $Limit; $i -lt $notes.Count; $i++) { [void]$kept.Add($notes[$i]) }
        return ,@($kept.ToArray())
    }
    return ,@($notes.ToArray())
}

function Get-ProbeFacts($Probe) {
    if ($null -eq $Probe) { return $null }
    $audio = @()
    $audioValue = Get-NoteProperty $Probe 'AudioCodecs'
    if ($null -eq $audioValue) { $audioValue = Get-FaultField $Probe 'audio' }
    if ($null -ne $audioValue) { $audio = @($audioValue) }
    $duration = Get-NoteProperty $Probe 'DurationSec'
    if ($null -eq $duration) { $duration = Get-FaultField $Probe 'duration_sec' }
    $size = Get-NoteProperty $Probe 'SizeBytes'
    if ($null -eq $size) { $size = Get-FaultField $Probe 'size_bytes' }
    $codec = Get-NoteProperty $Probe 'VideoCodec'
    if ($null -eq $codec) { $codec = Get-FaultField $Probe 'video_codec' }
    $width = Get-NoteProperty $Probe 'Width'
    if ($null -eq $width) { $width = Get-FaultField $Probe 'width' }
    $height = Get-NoteProperty $Probe 'Height'
    if ($null -eq $height) { $height = Get-FaultField $Probe 'height' }
    $pix = Get-NoteProperty $Probe 'PixFmt'
    if ($null -eq $pix) { $pix = Get-FaultField $Probe 'pix_fmt' }
    $ten = Get-NoteProperty $Probe 'Is10Bit'
    if ($null -eq $ten) { $ten = Get-FaultField $Probe 'ten_bit' }
    $interlaced = Get-NoteProperty $Probe 'IsInterlaced'
    if ($null -eq $interlaced) { $interlaced = Get-FaultField $Probe 'interlaced' }
    $audioCount = Get-NoteProperty $Probe 'AudioCount'
    if ($null -eq $audioCount) { $audioCount = Get-FaultField $Probe 'audio_count' }
    $subs = Get-NoteProperty $Probe 'SubCount'
    if ($null -eq $subs) { $subs = Get-FaultField $Probe 'subtitles' }
    $bitrate = Get-NoteProperty $Probe 'VideoBitrate'
    if ($null -eq $bitrate) { $bitrate = Get-FaultField $Probe 'video_bitrate' }
    $durationNumber = 0.0
    [void][double]::TryParse([string]$duration, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$durationNumber)
    $sizeNumber = [int64]0
    [void][int64]::TryParse([string]$size, [ref]$sizeNumber)
    $widthNumber = 0
    [void][int]::TryParse([string]$width, [ref]$widthNumber)
    $heightNumber = 0
    [void][int]::TryParse([string]$height, [ref]$heightNumber)
    $audioNumber = 0
    [void][int]::TryParse([string]$audioCount, [ref]$audioNumber)
    $subNumber = 0
    [void][int]::TryParse([string]$subs, [ref]$subNumber)
    $bitNumber = [int64]0
    [void][int64]::TryParse([string]$bitrate, [ref]$bitNumber)
    return [pscustomobject]@{
        duration_sec = [math]::Round($durationNumber, 3)
        size_bytes = $sizeNumber
        video_codec = [string]$codec
        width = $widthNumber
        height = $heightNumber
        pix_fmt = [string]$pix
        ten_bit = [bool]$ten
        interlaced = [bool]$interlaced
        audio = @($audio)
        audio_count = $audioNumber
        subtitles = $subNumber
        video_bitrate = $bitNumber
    }
}

function Get-SourceMediaText {
    param([string]$Ffprobe, [string]$File)
    if ([string]::IsNullOrWhiteSpace($Ffprobe) -or [string]::IsNullOrWhiteSpace($File)) { return '' }
    if (-not (Test-Path -LiteralPath $File)) { return '' }
    try {
        $run = Invoke-CapturedProcess -File $Ffprobe -Arguments @(
            '-v', 'error',
            '-show_entries',
            'format=format_name,duration,size,bit_rate:stream=index,codec_type,codec_name,profile,width,height,pix_fmt,field_order,r_frame_rate,avg_frame_rate,nb_frames,duration,channels,channel_layout,sample_rate,bit_rate',
            '-of', 'compact',
            '--', $File
        )
    }
    catch {
        return [string]$_.Exception.Message
    }
    $text = ([string]$run.StdOut).Trim()
    if (-not $text) { $text = ([string]$run.StdErr).Trim() }
    if ($run.ExitCode -ne 0 -and -not $text) { return ("ffprobe exited " + $run.ExitCode) }
    if ($text.Length -gt 4000) { $text = $text.Substring(0, 4000) + "`n..." }
    return $text
}

function New-FaultRecord {
    param(
        [string]$Kind,
        [string]$Source,
        [string]$Reason,
        $Probe = $null,
        $OutProbe = $null,
        [int64]$OldBytes = 0,
        [int64]$NewBytes = 0,
        $OldGiBph = $null,
        $NewGiBph = $null,
        [int]$Kbps = 0,
        $Command = $null,
        [string]$HandBrakeLog = '',
        $HandBrakeCode = $null,
        [int]$Jobs = 0,
        [switch]$ReencodeAudio,
        [switch]$AutoDelete,
        [string]$Ffprobe = ''
    )
    $facts = Get-ProbeFacts $Probe
    $size = [int64]0
    if ($Source -and (Test-Path -LiteralPath $Source)) {
        try { $size = [int64](Get-Item -LiteralPath $Source).Length } catch { $size = 0 }
    }
    if ($size -le 0 -and $facts) { $size = [int64]$facts.size_bytes }
    $commandText = ''
    if ($null -ne $Command) {
        if ($Command -is [System.Array]) { $commandText = ConvertTo-ArgumentLine @($Command) }
        else { $commandText = [string]$Command }
    }
    $modified = ''
    if ($Source -and (Test-Path -LiteralPath $Source)) {
        try { $modified = (Get-Item -LiteralPath $Source).LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ss') } catch { $modified = '' }
    }
    $name = 'file'
    if ($Source) {
        $leaf = [IO.Path]::GetFileName($Source)
        if ($leaf) { $name = $leaf }
    }
    $media = ''
    if ($Ffprobe) { $media = Get-SourceMediaText -Ffprobe $Ffprobe -File $Source }
    return [pscustomobject]@{
        when = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
        kind = $(if ($Kind) { $Kind } else { 'check' })
        source = [string]$Source
        name = $name
        reason = (([string]$Reason) -replace '\s+', ' ').Trim()
        size_bytes = $size
        modified = $modified
        kbps = $Kbps
        jobs = $Jobs
        reencode_audio = [bool]$ReencodeAudio
        auto_delete = [bool]$AutoDelete
        handbrake_code = $HandBrakeCode
        command = $commandText
        old_bytes = $OldBytes
        new_bytes = $NewBytes
        old_gibph = $OldGiBph
        new_gibph = $NewGiBph
        source_probe = $facts
        output_probe = (Get-ProbeFacts $OutProbe)
        media = $media
        log = (Get-UsefulHandBrakeLines $HandBrakeLog)
    }
}

function Merge-FaultRow {
    param($Rows, $Record)
    $source = [string](Get-FaultField $Record 'source')
    $kept = New-Object System.Collections.Generic.List[object]
    foreach ($row in @($Rows)) {
        if ($null -eq $row) { continue }
        if ($source -and ([string](Get-FaultField $row 'source')) -eq $source) { continue }
        [void]$kept.Add($row)
    }
    if ($source) { [void]$kept.Add($Record) }
    # Every failed file stays marked. The GitHub page still shrinks a long report.
    if ($kept.Count -gt 200) {
        $tail = New-Object System.Collections.Generic.List[object]
        for ($i = $kept.Count - 200; $i -lt $kept.Count; $i++) { [void]$tail.Add($kept[$i]) }
        return ,$tail.ToArray()
    }
    return ,$kept.ToArray()
}

function ConvertTo-FaultRateText($Value) {
    if ($null -eq $Value -or [string]$Value -eq '') { return '' }
    $number = 0.0
    if (-not [double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) { return '' }
    return $number.ToString('0.000', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-FaultAudioText($Value) {
    $items = New-Object System.Collections.Generic.List[string]
    if ($null -ne $Value) {
        foreach ($item in @($Value)) {
            if ($null -eq $item) { continue }
            $text = [string]$item
            if ($text) { [void]$items.Add($text) }
        }
    }
    if ($items.Count -eq 0) { return 'none' }
    return ($items -join ',')
}

function Format-ProbeLine([string]$Label, $Facts) {
    if ($null -eq $Facts) { return '' }
    $codec = [string](Get-FaultField $Facts 'video_codec')
    $width = Get-FaultField $Facts 'width'
    if (-not $codec -and -not $width) { return '' }
    $audio = ConvertTo-FaultAudioText (Get-FaultField $Facts 'audio')
    $pix = [string](Get-FaultField $Facts 'pix_fmt')
    if (-not $pix) { $pix = '?' }
    if (-not $codec) { $codec = '?' }
    $duration = Get-FaultField $Facts 'duration_sec'
    if ($null -eq $duration) { $duration = 0 }
    $subs = Get-FaultField $Facts 'subtitles'
    if ($null -eq $subs) { $subs = 0 }
    $bitrate = Get-FaultField $Facts 'video_bitrate'
    if ($null -eq $bitrate) { $bitrate = 0 }
    $height = Get-FaultField $Facts 'height'
    if ($null -eq $height) { $height = 0 }
    if ($null -eq $width) { $width = 0 }
    return "$Label`: $codec ${width}x$height pix $pix duration ${duration}s audio $audio subtitles $subs bitrate $bitrate"
}

function Get-FaultLogLines($Value) {
    $lines = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Value) { return $lines }
    foreach ($line in @($Value)) {
        if ($null -eq $line) { continue }
        $text = [string]$line
        if ($text.Trim()) { [void]$lines.Add($text) }
    }
    return ,$lines
}

function Format-FaultReport {
    param($Records, [string]$Version, [string]$System)
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('Video Dehydrator found a file it could not finish.')
    [void]$lines.Add('')
    [void]$lines.Add("App version: $Version")
    [void]$lines.Add("System: $System")
    [void]$lines.Add('The original file was left in place. The new file was not kept.')
    [void]$lines.Add('This report is an encode failure or an end-check failure. A file that was only not smaller is not listed.')
    [void]$lines.Add('')
    foreach ($record in @($Records)) {
        if ($null -eq $record) { continue }
        $name = [string](Get-FaultField $record 'name')
        if (-not $name) { $name = [IO.Path]::GetFileName([string](Get-FaultField $record 'source')) }
        if (-not $name) { $name = 'file' }
        [void]$lines.Add("## $name")
        [void]$lines.Add('When: ' + [string](Get-FaultField $record 'when'))
        [void]$lines.Add('Kind: ' + [string](Get-FaultField $record 'kind'))
        [void]$lines.Add('Path: ' + [string](Get-FaultField $record 'source'))
        $size = Get-FaultField $record 'size_bytes'
        if ($null -eq $size) { $size = 0 }
        [void]$lines.Add("Size: $size bytes")
        $modified = [string](Get-FaultField $record 'modified')
        if ($modified) { [void]$lines.Add("Modified: $modified") }
        $kbps = Get-FaultField $record 'kbps'
        if ($null -eq $kbps) { $kbps = 0 }
        [void]$lines.Add("Target: $kbps kbps")
        [void]$lines.Add('Parallel jobs: ' + [string](Get-FaultField $record 'jobs'))
        $reencode = Get-FaultField $record 'reencode_audio'
        [void]$lines.Add('Re-encode audio: ' + $(if ($reencode) { 'yes' } else { 'no' }))
        $auto = Get-FaultField $record 'auto_delete'
        [void]$lines.Add('Delete originals: ' + $(if ($auto) { 'yes' } else { 'no' }))
        $code = Get-FaultField $record 'handbrake_code'
        $codeText = ''
        if ($null -ne $code -and [string]$code -ne '') { $codeText = [string]$code }
        [void]$lines.Add("HandBrake exit: $codeText")
        $oldBytes = Get-FaultField $record 'old_bytes'
        if ($null -eq $oldBytes) { $oldBytes = 0 }
        $newBytes = Get-FaultField $record 'new_bytes'
        if ($null -eq $newBytes) { $newBytes = 0 }
        [void]$lines.Add("Old size: $oldBytes bytes")
        [void]$lines.Add("New size: $newBytes bytes")
        $oldRate = ConvertTo-FaultRateText (Get-FaultField $record 'old_gibph')
        $newRate = ConvertTo-FaultRateText (Get-FaultField $record 'new_gibph')
        if ($oldRate) { [void]$lines.Add("Old GiB/h: $oldRate") }
        if ($newRate) { [void]$lines.Add("New GiB/h: $newRate") }
        [void]$lines.Add('Reason: ' + [string](Get-FaultField $record 'reason'))
        $sourceLine = Format-ProbeLine 'Source probe' (Get-FaultField $record 'source_probe')
        $outputLine = Format-ProbeLine 'Output probe' (Get-FaultField $record 'output_probe')
        if ($sourceLine) { [void]$lines.Add($sourceLine) }
        if ($outputLine) { [void]$lines.Add($outputLine) }
        $command = [string](Get-FaultField $record 'command')
        if ($command) { [void]$lines.Add('Command: ' + $command) }
        $media = ([string](Get-FaultField $record 'media')).Trim()
        if ($media) {
            [void]$lines.Add('ffprobe:')
            [void]$lines.Add($media)
        }
        $notes = Get-FaultLogLines (Get-FaultField $record 'log')
        if ($notes.Count -gt 0) {
            [void]$lines.Add('HandBrake notes:')
            foreach ($note in $notes) { [void]$lines.Add($note) }
        }
        [void]$lines.Add('')
    }
    return (($lines -join "`n").TrimEnd() + "`n")
}

function Get-FaultIssueUrl([string]$Title, [string]$Body) {
    $titlePart = [uri]::EscapeDataString([string]$Title)
    $bodyPart = ''
    try { $bodyPart = [uri]::EscapeDataString([string]$Body) }
    catch {
        # EscapeDataString refuses a string that would make a huge URL.
        # A stand-in keeps the shrink loop going until the notes fit.
        return ('x' * ([int]$script:FaultUrlLimit + 1))
    }
    return $script:FaultIssueUrl + '?title=' + $titlePart + '&body=' + $bodyPart
}

function Get-FaultRows($Records) {
    $rows = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Records) { return $rows }
    foreach ($row in $Records) {
        if ($null -ne $row) { [void]$rows.Add($row) }
    }
    return ,$rows
}

function Test-ShrinkFaultReport($Records) {
    $rows = Get-FaultRows $Records
    for ($n = 0; $n -lt $rows.Count; $n++) {
        $row = $rows[$n]
        $log = Get-FaultLogLines (Get-FaultField $row 'log')
        if ($log.Count -gt 4) {
            $kept = New-Object System.Collections.Generic.List[string]
            $half = [int]($log.Count / 2)
            for ($i = $half; $i -lt $log.Count; $i++) { [void]$kept.Add($log[$i]) }
            Set-FaultField $row 'log' $kept.ToArray()
            return $true
        }
    }
    for ($n = 0; $n -lt $rows.Count; $n++) {
        $row = $rows[$n]
        $log = Get-FaultLogLines (Get-FaultField $row 'log')
        if ($log.Count -gt 0) {
            Set-FaultField $row 'log' @()
            return $true
        }
    }
    for ($n = 0; $n -lt $rows.Count; $n++) {
        $row = $rows[$n]
        $media = [string](Get-FaultField $row 'media')
        if ($media.Length -gt 400) {
            $take = [Math]::Max(200, [int]($media.Length / 2))
            Set-FaultField $row 'media' $media.Substring(0, $take)
            return $true
        }
    }
    for ($n = 0; $n -lt $rows.Count; $n++) {
        $row = $rows[$n]
        if ([string](Get-FaultField $row 'media')) {
            Set-FaultField $row 'media' ''
            return $true
        }
    }
    return $false
}

function Get-FaultIssueRequest {
    param($Records, [string]$Version, [string]$System, [int]$Limit = 0)
    if ($Limit -le 0) { $Limit = [int]$script:FaultUrlLimit }
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($row in @($Records)) {
        if ($null -eq $row) { continue }
        $name = [string](Get-FaultField $row 'name')
        if (-not $name) { $name = 'file' }
        [void]$names.Add($name)
    }
    $title = 'Faulty source file'
    if ($names.Count -eq 1) { $title = 'Faulty source file: ' + $names[0] }
    elseif ($names.Count -gt 1) { $title = "Faulty source files ($($names.Count))" }
    $working = New-Object System.Collections.Generic.List[object]
    foreach ($row in @($Records)) {
        if ($null -eq $row) { continue }
        [void]$working.Add((Copy-FaultRecord $row))
    }
    $body = Format-FaultReport -Records @($working.ToArray()) -Version $Version -System $System
    $url = Get-FaultIssueUrl $title $body
    $trimmed = $false
    while ($url.Length -gt $Limit -and (Test-ShrinkFaultReport $working)) {
        $trimmed = $true
        $body = (Format-FaultReport -Records @($working.ToArray()) -Version $Version -System $System).TrimEnd() + "`n`nHandBrake notes were shortened so this link would open.`n"
        $url = Get-FaultIssueUrl $title $body
    }
    return [pscustomobject]@{ Title = $title; Body = $body; Url = $url; Trimmed = [bool]$trimmed }
}

function Assert-Engine {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function New-FakeProbe {
    param(
        [int]$Width,
        [int]$Height,
        [int64]$SizeBytes,
        [double]$DurationSec,
        [int64]$VideoBitrate = 0,
        [bool]$Efficient = $false,
        [bool]$Dolby = $false
    )
    return [pscustomobject]@{
        Width            = $Width
        Height           = $Height
        SizeBytes        = $SizeBytes
        DurationSec      = $DurationSec
        VideoBitrate     = $VideoBitrate
        AlreadyEfficient = $Efficient
        IsDolbyVision    = $Dolby
        SubCount         = 0
        AudioCount       = 0
    }
}

function Invoke-RecycleSidecarSelfTest {
    $owned = ((@(Get-PlexIgnoreLines) -join "`r`n") + "`r`n")
    Assert-Engine (Test-OwnedPlexIgnoreText $owned) 'owned plexignore text was rejected'
    Assert-Engine (-not (Test-OwnedPlexIgnoreText ($owned + "KeepMe`r`n"))) 'a plexignore with another line was accepted'
    Assert-Engine ($null -eq (Get-RecycleNamedPlan -Path '\\nas\media\Movies\Show\.plexignore' -LeafName 'notes.txt')) 'a non-plexignore name produced a plan'
    $named = Get-RecycleNamedPlan -Path '\\nas\media\Movies\Show\.plexignore' -LeafName '.plexignore'
    Assert-Engine ($named.RecycleFile -eq '\\nas\media\#recycle\Movies\Show\.plexignore') 'plexignore recycle path'
    Assert-Engine ($null -eq (Get-RecycleNamedPlan -Path '\\nas\media\#recycle\Movies\Show\.plexignore' -LeafName '.plexignore')) 'a plexignore already in #recycle produced a plan'
    $root = $null
    try {
        $root = Join-Path $env:TEMP ('vdh-plex-' + [guid]::NewGuid().ToString('n'))
        $recycleRoot = Join-Path $root '#recycle'
        $show = Join-Path $recycleRoot 'Movies\Show'
        New-Item -ItemType Directory -Force -Path $show | Out-Null
        $ignore = Join-Path $show '.plexignore'
        $bytes = [Text.Encoding]::UTF8.GetBytes($owned)
        [IO.File]::WriteAllBytes($ignore, $bytes)
        $other = Join-Path $recycleRoot 'Movies\other.txt'
        [IO.File]::WriteAllText($other, 'keep')
        $tv = Join-Path $recycleRoot 'TV'
        New-Item -ItemType Directory -Force -Path $tv | Out-Null
        $keep = Join-Path $tv 'keep.mkv'
        [IO.File]::WriteAllText($keep, 'video')
        $library = Join-Path $root 'library.txt'
        [IO.File]::WriteAllText($library, 'library')
        $plan = [pscustomobject]@{
            SourcePath  = '\\nas\media\Movies\Show\.plexignore'
            ShareRoot   = $root
            Relative    = 'Movies\Show\.plexignore'
            RecycleRoot = $recycleRoot
            RecycleFile = $ignore
            Name        = '.plexignore'
            AllowLocal  = $true
            DriveMap    = $null
        }
        $off = Invoke-RecyclePlexIgnorePurge -Plan ([pscustomobject]@{
            SourcePath = $plan.SourcePath; ShareRoot = $root; Relative = $plan.Relative
            RecycleRoot = $recycleRoot; RecycleFile = $ignore; Name = '.plexignore'
            AllowLocal = $false; DriveMap = $null
        }) -Length ([int64]$bytes.Length)
        Assert-Engine ($off.Status -eq 'skipped') 'a local plexignore root was accepted'
        Assert-Engine (Test-Path -LiteralPath $ignore) 'a local plexignore root removed the file'
        $wrong = Invoke-RecyclePlexIgnorePurge -Plan $plan -Length ([int64]($bytes.Length + 4))
        Assert-Engine ($wrong.Status -eq 'mismatch') 'a different plexignore size was deleted'
        Assert-Engine (Test-Path -LiteralPath $ignore) 'a different plexignore size removed the file'
        $extraDir = Join-Path $recycleRoot 'Movies\OtherShow'
        New-Item -ItemType Directory -Force -Path $extraDir | Out-Null
        $extra = Join-Path $extraDir '.plexignore'
        [IO.File]::WriteAllText($extra, ($owned + "KeepMe`r`n"))
        $extraPlan = [pscustomobject]@{
            SourcePath = $plan.SourcePath; ShareRoot = $root; Relative = 'Movies\OtherShow\.plexignore'
            RecycleRoot = $recycleRoot; RecycleFile = $extra; Name = '.plexignore'
            AllowLocal = $true; DriveMap = $null
        }
        $extraResult = Invoke-RecyclePlexIgnorePurge -Plan $extraPlan -Length ([int64](Get-Item -LiteralPath $extra).Length)
        Assert-Engine ($extraResult.Status -eq 'mismatch') 'a plexignore with other lines was deleted'
        Assert-Engine (Test-Path -LiteralPath $extra) 'a plexignore with other lines was removed'
        $purged = Invoke-RecyclePlexIgnorePurge -Plan $plan -Length ([int64]$bytes.Length)
        Assert-Engine ($purged.Status -eq 'purged') 'the owned plexignore was not removed'
        Assert-Engine (-not (Test-Path -LiteralPath $ignore)) 'the owned plexignore remained'
        Assert-Engine (-not (Test-Path -LiteralPath $show)) 'the empty show folder remained'
        Assert-Engine (Test-Path -LiteralPath (Join-Path $recycleRoot 'Movies')) 'a folder that still had a file was removed'
        Assert-Engine (Test-Path -LiteralPath $other) 'other.txt was removed'
        Assert-Engine (Test-Path -LiteralPath $keep) 'a video in another folder was removed'
        Assert-Engine (Test-Path -LiteralPath $extra) 'the other plexignore was removed'
        Assert-Engine ((Get-Content -LiteralPath $library -Raw) -eq 'library') 'the library file was removed'
        Assert-Engine (Test-Path -LiteralPath $recycleRoot) 'the recycle root was removed'
    }
    finally {
        if ($root -and (Test-Path -LiteralPath $root)) {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-DurationSelfTest {
    $span = Get-PacketSpanSec "N/A,0.000000,0.041708`r`nN/A,2801.423625,0.041708"
    Assert-Engine ($null -ne $span -and [math]::Abs($span - 2801.465333) -lt 0.001) 'packet span uses the last timestamp'
    $fromPts = Get-PacketSpanSec "1.000000,N/A,0.040000`n2.000000,N/A,0.040000"
    Assert-Engine ($null -ne $fromPts -and [math]::Abs($fromPts - 1.04) -lt 0.001) 'packet span can use a presentation time'
    Assert-Engine ($null -eq (Get-PacketSpanSec '')) 'an empty packet list has no span'
    $capped = Get-PacketSpanSec "0,0,99999`n10,10,0.040000"
    Assert-Engine ($null -ne $capped -and [math]::Abs($capped - 10.04) -lt 0.001) 'a bogus packet duration does not stretch the span'
    $kept = Get-DurationBasis -HeaderSec 3000.6 -OutputSec 2801.2 -IndexedSec 2801.465333
    Assert-Engine (-not $kept.Changed) 'a long header does not reject the real picture'
    Assert-Engine ([math]::Abs($kept.BasisSec - 2801.465333) -lt 0.001) 'the rate uses the real picture length'
    $dropped = Get-DurationBasis -HeaderSec 3000 -OutputSec 2801 -IndexedSec 3000
    Assert-Engine ($dropped.Changed) 'a short encode still fails when the picture is full length'
    Assert-Engine ([math]::Abs($dropped.BasisSec - 3000) -lt 0.001) 'a short encode keeps the header length'
    $normal = Get-DurationBasis -HeaderSec 100 -OutputSec 100.4 -IndexedSec 40
    Assert-Engine (-not $normal.Changed) 'a matching length does not look at the index'
    Assert-Engine ([math]::Abs($normal.BasisSec - 100) -lt 0.001) 'a matching length keeps the header'
    $shorter = Get-DurationBasis -HeaderSec 3000 -OutputSec 2000 -IndexedSec 2801
    Assert-Engine ($shorter.Changed) 'a file shorter than the picture still fails'
    $unread = Get-DurationBasis -HeaderSec 3000.6 -OutputSec 2801.2 -IndexedSec 0
    Assert-Engine ($unread.Changed) 'a long header still fails when the picture length cannot be read'
    $plow = Get-DurationBasis -HeaderSec 3075.6 -OutputSec 3072.5 -IndexedSec 3075.5 -PictureSec 3072.444 -AudioSec 3072.469
    Assert-Engine (-not $plow.Changed) 'a timestamp hole does not reject the pictures'
    Assert-Engine ([math]::Abs($plow.BasisSec - 3072.444) -lt 0.001) 'a timestamp hole uses the picture clock'
    $station = Get-DurationBasis -HeaderSec 3081.2 -OutputSec 3076.4 -IndexedSec 3081.2 -PictureSec 3076.365 -AudioSec 3076.288
    Assert-Engine (-not $station.Changed) 'Red River Station keeps the pictures'
    $fever = Get-DurationBasis -HeaderSec 2903.7 -OutputSec 2900.5 -IndexedSec 2903.7 -PictureSec 2900.440 -AudioSec 2900.480
    Assert-Engine (-not $fever.Changed) 'Gold Fever keeps the pictures'
    $cut = Get-DurationBasis -HeaderSec 2993.8 -OutputSec 2985.6 -IndexedSec 2993.8 -PictureSec 2993.8 -AudioSec 2993.8
    Assert-Engine ($cut.Changed) 'a shorter picture still fails'
    $audioCut = Get-DurationBasis -HeaderSec 3075.6 -OutputSec 3072.5 -IndexedSec 3075.5 -PictureSec 3072.444 -AudioSec 3075.6
    Assert-Engine ($audioCut.Changed) 'a timestamp hole still fails when the audio is longer'
    $silent = Get-DurationBasis -HeaderSec 3075.6 -OutputSec 3072.5 -IndexedSec 3075.5 -PictureSec 3072.444 -AudioSec -1
    Assert-Engine (-not $silent.Changed) 'a timestamp hole with no audio uses the picture clock'
    $unknown = Get-DurationBasis -HeaderSec 3075.6 -OutputSec 3072.5 -IndexedSec 3075.5 -PictureSec 3072.444 -AudioSec 0
    Assert-Engine ($unknown.Changed) 'a timestamp hole still fails when the audio clock was not read'
    Assert-Engine ((Get-AudioSamplesPerPacket -Codec 'aac' -Profile 'LC') -eq 1024) 'AAC-LC is 1024 samples'
    Assert-Engine ((Get-AudioSamplesPerPacket -Codec 'aac' -Profile 'HE-AAC') -eq 2048) 'HE-AAC is 2048 samples'
    Assert-Engine ([math]::Abs((Get-FrameSeconds '24000/1001') - (1001 / 24000.0)) -lt 0.0000001) '23.976 frame length'
    Assert-Engine ((Get-FrameSeconds '0/0') -eq 0) 'a missing frame rate has no length'
    Assert-Engine ((Get-PresentationCount "0.000,0.000,0.042`n0.042,0.042,0.042`nN/A,0.084,0.042") -eq 2) 'presentation count skips a missing time'
}

function Trim-FailureLog {
    param($Rows, $Record, [int]$Limit = 200)
    $clean = New-Object System.Collections.Generic.List[object]
    foreach ($row in @($Rows)) {
        if ($null -eq $row) { continue }
        if (-not [string](Get-FaultField $row 'source')) { continue }
        [void]$clean.Add($row)
    }
    if ($null -ne $Record -and [string](Get-FaultField $Record 'source')) { [void]$clean.Add($Record) }
    if ($clean.Count -gt $Limit) {
        $tail = New-Object System.Collections.Generic.List[object]
        for ($i = $clean.Count - $Limit; $i -lt $clean.Count; $i++) { [void]$tail.Add($clean[$i]) }
        return ,$tail.ToArray()
    }
    return ,$clean.ToArray()
}

function Read-ScanDone($Queue) {
    $done = $null
    $hits = New-Object System.Collections.Generic.List[string]
    $line = $null
    while ($Queue.TryDequeue([ref]$line)) {
        $msg = $line | ConvertFrom-Json
        if ($msg.Kind -eq 'hit') { [void]$hits.Add([string]$msg.Path) }
        elseif ($msg.Kind -eq 'done') { $done = $msg }
    }
    return @{ Done = $done; Hits = $hits }
}

function Test-ContinuousWalk {
    Assert-Engine ((Get-ContinuousIntervalSeconds '6h') -eq (6 * 3600)) '6 hour wait'
    Assert-Engine ((Get-ContinuousIntervalSeconds '12h') -eq (12 * 3600)) '12 hour wait'
    Assert-Engine ((Get-ContinuousIntervalSeconds '24h') -eq (24 * 3600)) '24 hour wait'
    Assert-Engine ((Get-ContinuousIntervalSeconds '7d') -eq (7 * 24 * 3600)) 'weekly wait'
    Assert-Engine ((Get-ContinuousIntervalSeconds '30d') -eq (30 * 24 * 3600)) 'monthly wait'
    Assert-Engine ((Get-ContinuousIntervalSeconds 'nope') -eq (24 * 3600)) 'an unknown wait is one day'
    Assert-Engine ((Format-WaitRemaining (6 * 3600)) -eq '6h') 'a 6 hour wait reads as 6h'
    Assert-Engine ((Format-WaitRemaining (30 * 24 * 3600)) -eq '30d') 'a month wait reads as 30d'
    Assert-Engine ((Format-WaitRemaining (90 * 60)) -eq '1h 30m') 'a wait can show hours and minutes'
    Assert-Engine ((Format-WaitRemaining 30) -eq '1m') 'the last minute of a wait still reads as 1m'
    $many = @()
    for ($n = 0; $n -lt 31; $n++) {
        $many = Merge-FaultRow -Rows $many -Record @{ source = "C:\Show\$n.mkv"; reason = 'stopped' }
    }
    $manyCount = 1
    if ($many -is [System.Array]) { $manyCount = $many.Count }
    Assert-Engine ($manyCount -eq 31) 'a run of failures keeps every file marked'
    $seed = New-Object System.Collections.Generic.List[object]
    [void]$seed.Add(@{ source = 'C:\a.mkv' })
    $trimmed = Trim-FailureLog -Rows $seed.ToArray() -Record @{ source = 'C:\b.mkv' } -Limit 2
    $trimmed = Trim-FailureLog -Rows $trimmed -Record @{ source = 'C:\c.mkv' } -Limit 2
    Assert-Engine ($trimmed.Count -eq 2 -and ([string](Get-FaultField $trimmed[0] 'source')) -eq 'C:\b.mkv' -and ([string](Get-FaultField $trimmed[1] 'source')) -eq 'C:\c.mkv') 'the failure log drops the oldest record'
    $root = Join-Path $env:TEMP ('vdh-walk-' + [guid]::NewGuid().ToString('n'))
    $showA = Join-Path $root 'A'
    $showB = Join-Path $root 'B'
    $season = Join-Path $showA 'Season'
    $hold = Join-Path $season '.vd-originals'
    New-Item -ItemType Directory -Force -Path $hold | Out-Null
    New-Item -ItemType Directory -Force -Path $showB | Out-Null
    foreach ($pair in @(
        @($showA, 'one.mkv'), @($season, 'two.mkv'), @($hold, 'old.mkv'),
        @($showB, 'three.mkv'), @($showB, 'skip.mkv'), @($showB, 'note.txt')
    )) {
        [IO.File]::WriteAllText((Join-Path $pair[0] $pair[1]), 'x')
    }
    $script:ScanProbeOverride = { param($File) [pscustomobject]@{ VideoCodec = 'h264'; Width = 1920; Height = 1080; DurationSec = 3600.0; SizeBytes = 8GB; VideoBitrate = 20000000 } }.GetNewClosure()
    $script:ScanDecisionOverride = { param($Probe) @{ Decision = 'bloated'; GiBph = 8.0; BudgetGiBph = 2.0; TargetKbps = 3000; EstimateBytes = 1GB; EstimateRough = $false; Reason = 'test' } }.GetNewClosure()
    try {
        $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
        $cancel = @{ Stop = $false }
        $skip = Join-Path $showB 'skip.mkv'
        Invoke-ScanFolder -Roots @($showA, $showB) -Blocked @($skip) -Recurse $true -Ffprobe 'ffprobe' -Queue $queue -Cancel $cancel -Limit 1
        $first = Read-ScanDone $queue
        Assert-Engine ($first.Hits.Count -eq 1) 'the first batch did not stop at one file'
        Assert-Engine ($first.Hits[0] -notmatch 'old\.mkv$' -and $first.Hits[0] -notmatch 'skip\.mkv$') 'the first batch listed a held or marked file'
        $resumeFiles = Copy-ScanStrings $first.Done.ResumeFiles
        $resumeDirs = Copy-ScanStrings $first.Done.ResumeDirs
        Assert-Engine (($resumeFiles.Count + $resumeDirs.Count) -gt 0) 'a stopped walk forgot where it was'
        $queue2 = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
        Invoke-ScanFolder -ResumeFiles $resumeFiles -ResumeDirs $resumeDirs -Blocked @($skip) -Recurse $true -Ffprobe 'ffprobe' -Queue $queue2 -Cancel $cancel -Limit 0
        $second = Read-ScanDone $queue2
        $again = @($second.Hits | Where-Object { $_ -eq $first.Hits[0] })
        Assert-Engine ($again.Count -eq 0) 'the next batch probed the same file'
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($hit in $second.Hits) { [void]$names.Add([IO.Path]::GetFileName([string]$hit)) }
        Assert-Engine ($names.Contains('two.mkv') -and $names.Contains('three.mkv')) 'the next batch missed a file'
        Assert-Engine ($names -notcontains 'old.mkv' -and $names -notcontains 'skip.mkv') 'the next batch listed a held or marked file'
        Assert-Engine ([int]$second.Done.Issues -eq 1) 'a marked file was scanned'
        Assert-Engine (-not [bool]$second.Done.Limited) 'the second batch did not finish the walk'
    }
    finally {
        $script:ScanProbeOverride = $null
        $script:ScanDecisionOverride = $null
        if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-EngineSelfTest {
    Test-ContinuousWalk
    Invoke-RecycleSelfTest
    Invoke-DurationSelfTest
    Invoke-RecycleSidecarSelfTest
    Assert-Engine ((Get-TargetKbps -Width 1920 -Height 1080) -eq 3000) '1080p target'
    Assert-Engine ((Get-TargetKbps -Width 3840 -Height 2160) -eq 12000) '4K target'
    Assert-Engine ((Get-TargetKbps -Width 1280 -Height 720) -eq 1333) '720p target'
    Assert-Engine ((Get-TargetKbps -Width 720 -Height 480) -eq 500) '480p target'
    Assert-Engine ((Get-TargetKbps -Width 1920 -Height 800) -eq 2222) 'scope target'
    Assert-Engine ((Get-TargetKbps -Width 4096 -Height 2160) -eq 12800) 'DCI 4K target'
    Assert-Engine ((Get-TargetKbps -Width 160 -Height 120) -eq 200) 'tiny picture floor'
    $budget1080 = Get-BudgetGiBPerHour -Width 1920 -Height 1080 -Efficient $false
    Assert-Engine ([math]::Abs($budget1080 - 2.0) -lt 0.0001) '1080p budget'
    $hevc1080 = Get-BudgetGiBPerHour -Width 1920 -Height 1080 -Efficient $true
    Assert-Engine ([math]::Abs($hevc1080 - 3.0) -lt 0.0001) '1080p HEVC line'
    $budget4k = Get-BudgetGiBPerHour -Width 3840 -Height 2160 -Efficient $false
    Assert-Engine ([math]::Abs($budget4k - 8.0) -lt 0.0001) '4K budget'
    Assert-Engine ($null -eq (Get-OverRatio $null 2)) 'missing rate has no overage'
    Assert-Engine ($null -eq (Get-OverRatio 4 0)) 'zero budget has no overage'
    Assert-Engine ([math]::Abs((Get-OverRatio 4 2) - 2) -lt 0.0001) 'twice the budget'
    Assert-Engine ((Get-OverBandId 1.2) -eq 'slight') 'barely over is slight'
    Assert-Engine ((Get-OverBandId 1.49) -eq 'slight') 'under 1.5x is slight'
    Assert-Engine ((Get-OverBandId 1.5) -eq 'heavy') '1.5x is heavy'
    Assert-Engine ((Get-OverBandId 2.9) -eq 'heavy') 'under 3x is heavy'
    Assert-Engine ((Get-OverBandId 3) -eq 'extreme') '3x is extreme'
    Assert-Engine ((Get-OverBandId 0.8) -eq '') 'under budget is not a band'
    Assert-Engine ((Format-OverRatio 2) -eq '2.00x') 'over format'
    Assert-Engine ((Format-OverRatio 1) -eq '1.00x') 'the budget line reads 1.00x'
    Assert-Engine ((Format-OverRatio 1.04) -eq '1.04x') 'a small overage keeps two decimals'
    Assert-Engine ((Format-OverRatio 1.004) -eq '1.004x') 'a tiny overage does not round back to 1.00x'
    Assert-Engine ((Format-OverRatio $null) -eq '') 'blank over format'

    $hour = 3600.0
    $bloated = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]3GB) -DurationSec $hour -VideoBitrate 15000000)
    Assert-Engine ($bloated.Decision -eq 'bloated' -and $bloated.TargetKbps -eq 3000) '1080p over budget is bloated'

    $lean = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]1.5GB) -DurationSec $hour -VideoBitrate 2500000)
    Assert-Engine ($lean.Decision -eq 'lean') '1080p under budget is lean'

    $hevcOk = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]2.5GB) -DurationSec $hour -VideoBitrate 5000000 -Efficient $true)
    Assert-Engine ($hevcOk.Decision -eq 'shrink') 'HEVC under 3 GiB/h with a high picture rate can shrink'
    $hevcAtTarget = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]2.5GB) -DurationSec $hour -VideoBitrate 3000000 -Efficient $true)
    Assert-Engine ($hevcAtTarget.Decision -eq 'lean') 'HEVC under the line with a picture at the target is left alone'

    $hevcFat = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]3.2GB) -DurationSec $hour -VideoBitrate 7000000 -Efficient $true)
    Assert-Engine ($hevcFat.Decision -eq 'bloated') 'HEVC over 3 GiB/h is bloated'

    $fourLean = Get-BloatDecision -Probe (New-FakeProbe -Width 3840 -Height 2160 -SizeBytes ([int64]7GB) -DurationSec $hour -VideoBitrate 12000000)
    Assert-Engine ($fourLean.Decision -eq 'lean') '4K under 8 GiB/h with a picture at the target is left alone'
    $underLine = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64](1.9GB)) -DurationSec $hour -VideoBitrate 4500000)
    Assert-Engine ($underLine.Decision -eq 'shrink') 'a file under the line with a high picture rate can shrink'
    Assert-Engine ($underLine.EstimateBytes -lt [int64](1.9GB)) 'the can-shrink estimate is smaller'
    $underMissing = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64](1.9GB)) -DurationSec $hour)
    Assert-Engine ($underMissing.Decision -eq 'lean') 'a missing picture rate under the line stays off the list'
    $tinyUnder = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64](1.9GB)) -DurationSec $hour -VideoBitrate 100000)
    Assert-Engine ($tinyUnder.Decision -eq 'lean') 'a tiny picture rate under the line stays off the list'

    $fourFat = Get-BloatDecision -Probe (New-FakeProbe -Width 3840 -Height 2160 -SizeBytes ([int64]9GB) -DurationSec $hour -VideoBitrate 20000000)
    Assert-Engine ($fourFat.Decision -eq 'bloated' -and $fourFat.TargetKbps -eq 12000) '4K over 8 GiB/h targets 12000 kbps'

    $fileBps = (2.5GB * 8.0) / $hour
    $withinRate = [int64]($fileBps * 0.5)
    $within = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]2.5GB) -DurationSec $hour -VideoBitrate $withinRate)
    Assert-Engine ($within.Decision -eq 'within') 'picture already at the target is not converted'

    $bogus = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]6GB) -DurationSec $hour -VideoBitrate 100000)
    Assert-Engine ($bogus.Decision -eq 'bloated') 'a tiny reported bitrate does not hide a huge file'

    $targetOnly = [int64][math]::Round((3000 * 1000.0 * $hour) / 8.0)
    $missingRate = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]3GB) -DurationSec $hour)
    Assert-Engine ($missingRate.Decision -eq 'bloated') 'a missing picture rate is still bloated'
    Assert-Engine ($missingRate.EstimateBytes -eq $targetOnly) 'a missing picture rate uses the target size'
    Assert-Engine ([bool]$missingRate.EstimateRough) 'a missing picture rate is not marked rough'
    $audioBytes = [int64](192000 * $hour / 8.0)
    $videoBytes = [int64](8000000 * $hour / 8.0)
    $withAudio = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ($videoBytes + $audioBytes) -DurationSec $hour -VideoBitrate 8000000)
    $keptAudio = [int64][math]::Round(((3000 * 1000.0) + 192000) * $hour / 8.0)
    Assert-Engine ($withAudio.EstimateBytes -eq $keptAudio) 'a known picture rate keeps the other tracks'
    Assert-Engine (-not [bool]$withAudio.EstimateRough) 'a known picture rate was marked rough'
    $headerRate = [pscustomobject]@{ bit_rate = '8000000'; tags = [pscustomobject]@{ BPS = '1000' } }
    Assert-Engine ((Get-StreamBitrate $headerRate $hour) -eq 8000000) 'header bitrate wins'
    $tagRate = [pscustomobject]@{ bit_rate = ''; tags = [pscustomobject]@{ BPS = '4500000' } }
    Assert-Engine ((Get-StreamBitrate $tagRate $hour) -eq 4500000) 'BPS tag fills a missing bitrate'
    $byteTags = New-Object psobject
    $byteTags | Add-Member -NotePropertyName 'NUMBER_OF_BYTES-eng' -NotePropertyValue '1800000000'
    Assert-Engine ((Get-StreamBitrate ([pscustomobject]@{ tags = $byteTags }) $hour) -eq 4000000) 'byte-count tag fills a missing bitrate'
    Assert-Engine ((Get-StreamBitrate ([pscustomobject]@{}) $hour) -eq 0) 'no bitrate stays unknown'

    $dv = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]8GB) -DurationSec $hour -Dolby $true)
    Assert-Engine ($dv.Decision -eq 'dv') 'Dolby Vision is left alone'
    $leanForce = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]1GB) -DurationSec $hour -VideoBitrate 1000000)
    Assert-Engine ($leanForce.Decision -eq 'lean') 'a small file was treated as bloated'
    Assert-Engine (Test-ForceConvertible $leanForce) 'Force refused a file under the budget'
    Assert-Engine (Test-ForceConvertible $withAudio) 'Force refused a bloated file'
    Assert-Engine (-not (Test-ForceConvertible $dv)) 'Force converted Dolby Vision'
    $noDurForce = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]2GB) -DurationSec 0)
    Assert-Engine (-not (Test-ForceConvertible $noDurForce)) 'Force converted a file with no duration'
    $forceReport = Format-ForceReport @(
        [pscustomobject]@{ Name = 'movie.mkv'; CanConvert = $true; SizeBytes = 4000MB; EstimateBytes = 1000MB; EstimateRough = $false; Reason = '' },
        [pscustomobject]@{ Name = 'tiny.mkv'; CanConvert = $true; SizeBytes = 100MB; EstimateBytes = 200MB; EstimateRough = $false; Reason = '' },
        [pscustomobject]@{ Name = 'vision.mkv'; CanConvert = $false; SizeBytes = 8GB; EstimateBytes = $null; Reason = 'Dolby Vision is left alone.' }
    )
    Assert-Engine ($forceReport -match '2 files can be converted') 'the force report missed the convertible files'
    Assert-Engine ($forceReport -match 'may not get smaller') 'the force report hid a file that may grow'
    Assert-Engine ($forceReport -match '1 file will be left alone') 'the force report missed a file left alone'
    Assert-Engine ($forceReport -match 'does not encode') 'the force report claimed it encoded'
    Assert-Engine ((Format-ForceReport @()) -eq 'No video files were found.') 'an empty force report was not empty'
    $forceRoot = Join-Path $env:TEMP ('vdh-force-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $forceRoot | Out-Null
    try {
        $forceSub = Join-Path $forceRoot 'Season'
        $forceHold = Join-Path $forceRoot '.vd-originals'
        New-Item -ItemType Directory -Force -Path $forceSub, $forceHold | Out-Null
        [IO.File]::WriteAllText((Join-Path $forceRoot 'show.mkv'), 'a')
        [IO.File]::WriteAllText((Join-Path $forceRoot 'notes.txt'), 'b')
        [IO.File]::WriteAllText((Join-Path $forceSub 'episode.mp4'), 'c')
        [IO.File]::WriteAllText((Join-Path $forceHold 'kept.mkv'), 'd')
        $forceOne = @(Get-ForceVideoPaths -Path (Join-Path $forceRoot 'show.mkv') -Recurse $true)
        Assert-Engine ($forceOne.Count -eq 1 -and $forceOne[0] -match 'show\.mkv$') 'Force did not keep the picked file'
        $forceFlat = @(Get-ForceVideoPaths -Path $forceRoot -Recurse $false)
        Assert-Engine ($forceFlat.Count -eq 1 -and ($forceFlat -join '|') -notmatch 'episode') 'Force included a subfolder when it was off'
        $forceDeep = @(Get-ForceVideoPaths -Path $forceRoot -Recurse $true)
        Assert-Engine ($forceDeep.Count -eq 2) 'Force missed a video in a subfolder'
        Assert-Engine (($forceDeep -join '|') -notmatch '\.vd-originals') 'Force included a held original'
        Assert-Engine (($forceDeep -join '|') -notmatch 'notes\.txt') 'Force included a text file'
    }
    finally {
        if (Test-Path -LiteralPath $forceRoot) { Remove-Item -LiteralPath $forceRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }


    $sameStamp = '[null @ 0000028ef7cc3f80] Application provided invalid, non monotonically increasing dts to muxer in stream 0: 10 >= 10 | [null @ 0000028ef7cc3f80] Application provided invalid, non monotonically increasing dts to muxer in stream 0: 18 >= 18'
    Assert-Engine (Test-HarmlessDecodeNote $sameStamp) 'equal timestamp notes are harmless'
    Assert-Engine (Test-HarmlessDecodeNote '') 'an empty decode note is harmless'
    Assert-Engine (-not (Test-HarmlessDecodeNote '[null @ 0000028ef7cc3f80] Application provided invalid, non monotonically increasing dts to muxer in stream 0: 10 >= 4')) 'a backwards timestamp is not harmless'
    Assert-Engine (-not (Test-HarmlessDecodeNote ($sameStamp + ' | Error while decoding stream'))) 'another decode message is not harmless'
    $aacNoise = '[aac @ 0xf8f3180] noise_facs_q 255 is invalid'
    $aacEnv = '[aac @ 0x46d12c00] env_facs_q 254 is invalid'
    Assert-Engine (Test-HarmlessDecodeNote $aacNoise) 'a recovered HE-AAC noise factor warning is harmless'
    Assert-Engine (Test-HarmlessDecodeNote ($aacEnv + ' | Last message repeated 3 times')) 'an HE-AAC envelope warning and its repeat are harmless'
    Assert-Engine (Test-HarmlessDecodeNote ($aacNoise + ' | ' + $aacEnv + ' | Application provided invalid, non monotonically increasing dts to muxer in stream 0: 210 >= 210')) 'HE-AAC factor warnings plus an equal timestamp are harmless'
    Assert-Engine (-not (Test-HarmlessDecodeNote ($aacNoise + ' | [mpeg4 @ 00000001] error while decoding'))) 'a picture error stays a failure beside the HE-AAC note'
    Assert-Engine (-not (Test-HarmlessDecodeNote '[aac @ 0xf8f3180] Prediction is not allowed in AAC-LC')) 'another AAC error stays a failure'
    Assert-Engine (-not (Test-HarmlessDecodeNote 'Last message repeated 3 times | [h264 @ 00000001] error while decoding')) 'a repeated line does not hide a picture error'
    $keptNotes = @(Get-UsefulHandBrakeLines "Encoding: task 1 of 2, 10.00 %`n[error] Could not open the source`nMuxing: 50 %")
    Assert-Engine ($keptNotes.Count -eq 1 -and $keptNotes[0] -eq '[error] Could not open the source') 'a fault report keeps the HandBrake error and drops the percent lines'
    $fault = [pscustomobject]@{
        when = '2026-11-11T16:42:27'
        kind = 'check'
        source = 'Z:\Movies\The Stingiest Man in Town (1978).mp4'
        name = 'The Stingiest Man in Town (1978).mp4'
        reason = 'duration changed from 2993.8s to 2985.6s'
        size_bytes = 427543074
        modified = '2026-11-01T12:00:00'
        kbps = 500
        jobs = 4
        reencode_audio = $false
        auto_delete = $true
        handbrake_code = 0
        command = 'HandBrakeCLI -i "Z:\Movies\The Stingiest Man in Town (1978).mp4"'
        old_bytes = 427543074
        new_bytes = 236000000
        old_gibph = 0.479
        new_gibph = 0.265
        source_probe = [pscustomobject]@{ video_codec = 'h264'; width = 720; height = 480; pix_fmt = 'yuv420p'; duration_sec = 2993.791; audio = @('aac'); subtitles = 0; video_bitrate = 1000000 }
        output_probe = [pscustomobject]@{ video_codec = 'hevc'; width = 720; height = 480; pix_fmt = 'yuv420p'; duration_sec = 2985.6; audio = @('aac'); subtitles = 0; video_bitrate = 500000 }
        media = 'stream|codec_name=h264|nb_frames=89724|duration=2993.790800'
        log = @('Encode done')
    }
    $report = Format-FaultReport -Records @($fault) -Version '1.0.10' -System 'Windows 11 (build 1)'
    Assert-Engine ($report -match 'App version: 1\.0\.10') 'a fault report names the app version'
    Assert-Engine ($report -match 'The Stingiest Man in Town \(1978\)\.mp4' -and $report -match 'duration changed from 2993\.8s to 2985\.6s') 'a fault report names the file and the failure'
    Assert-Engine ($report -match 'nb_frames=89724' -and $report -match 'HandBrakeCLI' -and $report -match 'h264 720x480') 'a fault report includes the probe and the command'
    Assert-Engine ($report -match 'original file was left in place') 'a fault report says the original stayed'
    $issue = Get-FaultIssueRequest -Records @($fault) -Version '1.0.10' -System 'Windows 11 (build 1)'
    Assert-Engine ($issue.Url.StartsWith($script:FaultIssueUrl + '?title=')) 'a fault report opens a Windows GitHub issue'
    Assert-Engine ($issue.Url -match 'body=' -and $issue.Url -match 'duration%20changed') 'the issue link carries the failure'
    $fatLog = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt 400; $i++) { [void]$fatLog.Add(('note ' + $i + (' x' * 80))) }
    $fat = Copy-FaultRecord $fault
    $fat['log'] = @($fatLog.ToArray())
    $short = Get-FaultIssueRequest -Records @($fat) -Version '1.0.10' -System 'Windows 11 (build 1)' -Limit 2500
    Assert-Engine ($short.Url.Length -le 2500 -and $short.Trimmed) 'a long HandBrake log shrinks to fit the link'
    Assert-Engine ($short.Body -match 'duration changed from 2993\.8s to 2985\.6s') 'a shortened report still has the failure'
    $again = Copy-FaultRecord $fault
    $again['reason'] = 'HandBrake stopped (3).'
    $merged = Merge-FaultRow -Rows @($fault) -Record $again
    Assert-Engine ($merged.Count -eq 1 -and ([string](Get-FaultField $merged[0] 'reason')) -eq 'HandBrake stopped (3).') 'a later failure replaces the same file'
    $made = New-FaultRecord -Kind 'check' -Source 'C:\missing\does-not-exist.mkv' -Reason "duration changed from 10s to 3s" -Kbps 200 -Jobs 1
    Assert-Engine ($made.kind -eq 'check' -and $made.reason.StartsWith('duration changed') -and $made.name -eq 'does-not-exist.mkv') 'a fault record keeps the kind and the file name'
    $ac3Tail = 'decode Last exit=-1094995529 [ac3 @ 00000200d45dad40] incomplete frame | [aist#0:1/ac3 @ 00000200d2731900] [dec:ac3 @ 00000200d45b9b40] corrupt decoded frame | [aist#0:1/ac3 @ 00000200d2731900] [dec:ac3 @ 00000200d45b9b40] Error processing packet in decoder: Invalid data found when processing input | [aist#0:1/ac3 @ 00000200d2731900] [dec:ac3 @ 00000200d45b9b40] Task finished with error code: -1094995529 (Invalid data found when processing input) | [aist#0:1/ac3 @ 00000200d2731900] [dec:ac3 @ 00000200d45b9b40] Terminating thread with return code -1094995529 (Invalid data found when processing input)'
    Assert-Engine (Test-TrailingAc3Note $ac3Tail) 'one trailing incomplete AC3 frame is the allowed note'
    $mixedTail = 'decode Last exit=-1094995529 ' + $sameStamp + ' | ' + ($ac3Tail -replace '^decode Last exit=-1094995529\s+', '')
    Assert-Engine (Test-TrailingAc3Note $mixedTail) 'equal timestamps plus one short AC3 frame are allowed'
    Assert-Engine (-not (Test-HarmlessDecodeNote $mixedTail)) 'the mixed note is not timestamps alone'
    Assert-Engine (-not (Test-TrailingAc3Note ($mixedTail -replace '10 >= 10', '10 >= 4'))) 'a backwards timestamp stays a failure beside the AC3 tail'
    Assert-Engine (-not (Test-TrailingAc3Note ($ac3Tail + ' | [mpeg4 @ 00000001] error while decoding'))) 'a picture error stays a failure'
    Assert-Engine (-not (Test-TrailingAc3Note ($ac3Tail + ' | [ac3 @ 00000001] incomplete frame'))) 'two incomplete AC3 frames stay a failure'
    Assert-Engine (-not (Test-TrailingAc3Note ($ac3Tail -replace 'decode Last', 'decode First'))) 'the first window does not use the tail exception'
    Assert-Engine (-not (Test-TrailingAc3Note '')) 'a blank note is not a trailing AC3 frame'
    $ac3Frame = New-Object byte[] 768
    $ac3Frame[0] = 0x0B
    $ac3Frame[1] = 0x77
    $ac3Frame[4] = 20
    Assert-Engine ((Get-Ac3FrameSize $ac3Frame 0) -eq 768) '192 kbps 48 kHz AC3 frame is 768 bytes'
    $ac3Whole = New-Object byte[] 1536
    [Buffer]::BlockCopy($ac3Frame, 0, $ac3Whole, 0, 768)
    [Buffer]::BlockCopy($ac3Frame, 0, $ac3Whole, 768, 768)
    Assert-Engine (-not (Test-Ac3ShortTailBytes $ac3Whole)) 'a complete AC3 tail is not short'
    $ac3Short = New-Object byte[] (1536 + 288)
    [Buffer]::BlockCopy($ac3Whole, 0, $ac3Short, 0, 1536)
    $ac3Short[1536] = 0x0B
    $ac3Short[1537] = 0x77
    $ac3Short[1540] = 20
    Assert-Engine (Test-Ac3ShortTailBytes $ac3Short) 'a copied AC3 tail that ends mid-frame is short'
    $ac3Prefixed = New-Object byte[] (20 + $ac3Short.Length)
    [Buffer]::BlockCopy($ac3Short, 0, $ac3Prefixed, 20, $ac3Short.Length)
    Assert-Engine (Test-Ac3ShortTailBytes $ac3Prefixed) 'junk before the AC3 frames still shows the short tail'
    Assert-Engine (Test-CopiedAc3 @('ac3') @('ac3')) 'copied AC3 stays AC3'
    Assert-Engine (-not (Test-CopiedAc3 @('ac3') @('aac'))) 'AC3 re-encoded to AAC is not the tail exception'
    Assert-Engine (-not (Test-CopiedAc3 @('aac') @('aac'))) 'AAC does not use the AC3 tail exception'
    Assert-Engine (-not (Test-CopiedAc3 @('ac3', 'ac3') @('ac3', 'aac'))) 'one changed AC3 track blocks the exception'

    Assert-Engine (Test-CopyableAudioCodec 'aac') 'aac can be copied'
    Assert-Engine (Test-CopyableAudioCodec 'AC3') 'ac3 can be copied'
    Assert-Engine (-not (Test-CopyableAudioCodec 'wmav2')) 'wmav2 cannot be copied'
    Assert-Engine (-not (Test-CopyableAudioCodec 'vorbis')) 'vorbis cannot be copied'
    Assert-Engine (-not (Test-CopyableAudioCodec '')) 'a blank codec cannot be copied'
    Assert-Engine ((Get-AudioFallbackReason 'using fallback encoder') -eq 'audio could not be copied') 'a fallback encode is rejected'
    Assert-Engine ((Get-AudioFallbackReason 'using fallback encoder' -AllowReencode) -eq '') 'a chosen re-encode is allowed'
    Assert-Engine ((Get-AudioFallbackReason 'encoded fine') -eq '') 'a clean log has no audio failure'
    $blockedAudio = @(Get-AudioChangeReasons -SourceCodecs @('wmav2') -OutputCodecs @('aac'))
    Assert-Engine ($blockedAudio.Count -eq 1 -and $blockedAudio[0] -match 'wmav2 to aac') 'wmav2 re-encode is rejected when left off'
    $allowedAudio = @(Get-AudioChangeReasons -SourceCodecs @('wmav2') -OutputCodecs @('aac') -AllowReencode)
    Assert-Engine ($allowedAudio.Count -eq 0) 'wmav2 re-encode to aac is kept when turned on'
    $mixedAudio = @(Get-AudioChangeReasons -SourceCodecs @('aac', 'wmav2') -OutputCodecs @('aac', 'aac') -AllowReencode)
    Assert-Engine ($mixedAudio.Count -eq 0) 'copied aac plus re-encoded wmav2 is kept'
    $copyBroken = @(Get-AudioChangeReasons -SourceCodecs @('ac3') -OutputCodecs @('aac') -AllowReencode)
    Assert-Engine ($copyBroken.Count -eq 1) 'audio that can be copied is still required to stay as it was'
    $droppedAudio = @(Get-AudioChangeReasons -SourceCodecs @('wmav2') -OutputCodecs @() -AllowReencode)
    Assert-Engine (($droppedAudio -join ' ') -match 'tracks changed') 'a dropped track still fails when re-encode is on'
    $probeForArgs = New-FakeProbe -Width 640 -Height 480 -SizeBytes 1000000 -DurationSec 60
    $offArgs = (Get-HandBrakeArguments -Source 'in.wmv' -Temp 'out.mkv' -Probe $probeForArgs -VideoKbps 444 -Encoder 'x265') -join ' '
    $onArgs = (Get-HandBrakeArguments -Source 'in.wmv' -Temp 'out.mkv' -Probe $probeForArgs -VideoKbps 444 -Encoder 'x265' -ReencodeAudio) -join ' '
    Assert-Engine ($offArgs -match '--audio-fallback none') 'audio fallback stays off'
    Assert-Engine ($onArgs -match '--audio-fallback av_aac' -and $onArgs -match '--aencoder copy') 'audio fallback re-encodes to AAC'
    $bigger = Get-LargerFileNote -Reason 'the new file is not smaller; the new file is not smaller per hour' -SourceBytes 46391948 -NewBytes 55000000 -TargetKbps 200 -SourceCodecs @('aac') -OutputCodecs @('aac')
    Assert-Engine ($bigger -match 'left in place' -and $bigger -match '200 kbps' -and $bigger -match 'copied as it was' -and $bigger -match [regex]::Escape((Format-ByteSize 46391948)) -and $bigger -match 'more than this file already used') 'a larger file explains why'
    $biggerRe = Get-LargerFileNote -Reason 'the new file is not smaller per hour' -SourceBytes 100000000 -NewBytes 120000000 -TargetKbps 444 -SourceCodecs @('wmav2') -OutputCodecs @('aac')
    Assert-Engine ($biggerRe -match 're-encoded to AAC' -and $biggerRe -match '444 kbps') 'a larger re-encoded file says the audio changed'
    Assert-Engine ((Get-LargerFileNote -Reason 'audio could not be copied' -SourceBytes 100 -NewBytes 50 -TargetKbps 200) -eq '') 'another failure does not get the size note'
    Assert-Engine (Test-SizeSkipReason 'the new file is not smaller') 'a larger file is a skip'
    Assert-Engine (Test-SizeSkipReason 'the new file is not smaller; the new file is not smaller per hour') 'both size reasons are a skip'
    Assert-Engine (-not (Test-SizeSkipReason 'audio could not be copied; the new file is not smaller')) 'a size reason mixed with another problem is still a failure'
    Assert-Engine (-not (Test-SizeSkipReason 'audio could not be copied')) 'a real problem is not a skip'
    Assert-Engine (-not (Test-SizeSkipReason '')) 'a blank reason is not a skip'
    $remembered = @(Merge-SkipRow -Rows @() -Path 'C:\Show\A.mkv' -SizeBytes 1000 -TargetKbps 3000)
    Assert-Engine ($remembered.Count -eq 1) 'a size skip was not remembered'
    Assert-Engine (Test-RememberedSkip -Rows $remembered -Path 'c:\show\a.mkv' -SizeBytes 1000 -TargetKbps 3000) 'the same file was not ignored'
    Assert-Engine (Test-RememberedSkip -Rows $remembered -Path 'C:\Show\A.mkv' -SizeBytes 1000 -TargetKbps 4000) 'a higher target was not ignored'
    Assert-Engine (-not (Test-RememberedSkip -Rows $remembered -Path 'C:\Show\A.mkv' -SizeBytes 1000 -TargetKbps 1500)) 'a smaller target stayed ignored'
    Assert-Engine (-not (Test-RememberedSkip -Rows $remembered -Path 'C:\Show\A.mkv' -SizeBytes 999 -TargetKbps 3000)) 'a changed file stayed ignored'
    $tighter = @(Merge-SkipRow -Rows $remembered -Path 'C:\Show\A.mkv' -SizeBytes 1000 -TargetKbps 1500)
    Assert-Engine (Test-RememberedSkip -Rows $tighter -Path 'C:\Show\A.mkv' -SizeBytes 1000 -TargetKbps 1500) 'a later skip did not keep the smaller target'
    Assert-Engine (-not (Test-RememberedSkip -Rows $tighter -Path 'C:\Show\A.mkv' -SizeBytes 1000 -TargetKbps 1499)) 'a target under the remembered one stayed ignored'
    $roundTrip = @(Convert-SkipRows (Format-SkipJson $tighter))
    Assert-Engine (Test-RememberedSkip -Rows $roundTrip -Path 'C:\Show\A.mkv' -SizeBytes 1000 -TargetKbps 1500) 'a remembered skip did not survive saving'
    $cleared = @(Remove-SkipRow -Rows $roundTrip -Path 'c:\show\a.mkv')
    Assert-Engine ($cleared.Count -eq 0) 'clearing a skip left the file'
    Assert-Engine ((Format-SkipJson @()) -eq '') 'an empty skip list was written'

    $fraction = Get-HandBrakeFraction 'Encoding: task 1 of 2, 50.00 % (12.00 fps, avg 10.00 fps, ETA 00h00m10s)'
    Assert-Engine ([math]::Abs($fraction - 25) -lt 0.01) 'pass 1 progress'
    $fraction2 = Get-HandBrakeFraction 'Encoding: task 2 of 2, 50.00 %'
    Assert-Engine ([math]::Abs($fraction2 - 75) -lt 0.01) 'pass 2 progress'
    Assert-Engine ($null -eq (Get-HandBrakeFraction 'nothing to see')) 'non progress line'
    $parsed = Get-HandBrakeProgress 'Encoding: task 1 of 2, 50.00 % (12.00 fps, avg 10.00 fps, ETA 00h00m10s)'
    Assert-Engine ($null -ne $parsed -and $parsed.Task -eq 1 -and [math]::Abs($parsed.AvgFps - 10) -lt 0.01 -and $parsed.EtaSeconds -eq 10) 'pass 1 ETA'
    $parsedLate = Get-HandBrakeProgress 'Encoding: task 2 of 2, 100 % (ETA 01h02m03s)'
    Assert-Engine ($null -ne $parsedLate -and $parsedLate.EtaSeconds -eq 3723) 'a long ETA'
    Assert-Engine ((Get-HandBrakeProgress 'Encoding: task 2 of 2, 50.00 %').EtaSeconds -lt 0) 'a line without an ETA'
    Assert-Engine ((Get-PixelSeconds 1920 1080 60) -eq 124416000) 'pixel-seconds'
    Assert-Engine ((Get-PixelSeconds 0 1080 60) -eq 0) 'a missing width has no pixel-seconds'
    Assert-Engine ((Format-RemainingTime 10) -eq 'about 10 sec') 'a short remaining time'
    Assert-Engine ((Format-RemainingTime 360) -eq 'about 6 min') 'a minute remaining time'
    Assert-Engine ((Format-RemainingTime 15000) -eq 'about 4 hr 10 min') 'an hour remaining time'
    Assert-Engine ((Format-RemainingTime 7200) -eq 'about 2 hr') 'a whole-hour remaining time'
    Assert-Engine ([math]::Abs((Get-LiveEncodeRate -Pass1Sec 10 -PassElapsedSec 10 -PassFraction 0.5 -PixelSeconds 1000) - 0.03) -lt 0.000001) 'live encode rate'
    Assert-Engine ((Get-LiveEncodeRate -Pass1Sec 10 -PassElapsedSec 7 -PassFraction 0.5 -PixelSeconds 1000) -eq 0) 'a short sample is not a rate'
    Assert-Engine ((Get-LiveEncodeRate -Pass1Sec 0 -PassElapsedSec 30 -PassFraction 0.5 -PixelSeconds 1000) -eq 0) 'a missing first pass is not a rate'
    Assert-Engine ((Get-MedianSample @(10, 40, 12)) -eq 12) 'a spike does not move the median'
    Assert-Engine ([math]::Abs((Get-EncodeRate -LiveRate 4 -FinishedRates @(2) -PassFraction 0.05) - 2.5) -lt 0.001) 'an early live rate is a quarter of the blend'
    Assert-Engine ([math]::Abs((Get-EncodeRate -LiveRate 4 -FinishedRates @(2) -PassFraction 0.5) - 3) -lt 0.001) 'a later live rate shares the blend'
    Assert-Engine ((Get-EncodeRate -LiveRate 0 -FinishedRates @(2, 4)) -eq 3) 'no live rate uses the finished average'
    Assert-Engine ((Get-EncodeRate -LiveRate 4 -FinishedRates @()) -eq 4) 'no finished rate uses the live rate'
    $passOnly = Get-RemainingEstimate -Progress $parsed -PassElapsedSec 5 -PassRatio 0 -Waiting @() -Phase 'encode'
    Assert-Engine ($passOnly.FileKind -eq 'pass' -and -not $passOnly.HaveBatch) 'the first pass is not a batch time'
    Assert-Engine ($passOnly.Text -eq 'This file: first pass, about 10 sec left. Estimated time remaining: estimating') 'the first pass says it is estimating the batch'
    $withRatio = Get-RemainingEstimate -Progress $parsed -PassElapsedSec 20 -Pass1Sec 0 -PassRatio 3 -Waiting @() -Phase 'encode'
    Assert-Engine ($withRatio.FileKind -eq 'full' -and $withRatio.HaveBatch -and [math]::Abs($withRatio.FileSeconds - 130) -lt 0.01) 'a learned ratio fills in the second pass'
    Assert-Engine ($withRatio.Text -match 'Estimated time remaining: about 2 min') 'one file still labels the batch'
    $pass2 = Get-HandBrakeProgress 'Encoding: task 2 of 2, 50.00 % (8.00 fps, avg 8.00 fps, ETA 00h01m00s)'
    $waiting = @([pscustomobject]@{ PixelSeconds = 120; TenBit = $false; Known = $true })
    $batch = Get-RemainingEstimate -Progress $pass2 -PassElapsedSec 60 -Pass1Sec 20 -Rate8 1 -Rate10 0 -Waiting $waiting -Phase 'encode'
    Assert-Engine ($batch.HaveBatch -and [math]::Abs($batch.FileSeconds - 90) -lt 0.01 -and [math]::Abs($batch.BatchSeconds - 240) -lt 0.01) 'the batch adds the files still waiting'
    Assert-Engine ($batch.Text -match '^This file: about 2 min left\. Estimated time remaining: about 4 min$') 'the batch line is labeled'
    $tenOnly = Get-RemainingEstimate -Progress $pass2 -Rate8 1 -Rate10 0 -Waiting @([pscustomobject]@{ PixelSeconds = 1000; TenBit = $true; Known = $true }) -Phase 'encode'
    Assert-Engine (-not $tenOnly.HaveBatch -and $tenOnly.Text -match 'Estimated time remaining: estimating') 'a 10-bit file does not use the 8-bit speed'
    $unknown = Get-RemainingEstimate -Progress $pass2 -Rate8 1 -Waiting @([pscustomobject]@{ PixelSeconds = 0; TenBit = $false; Known = $false }) -Phase 'encode'
    Assert-Engine (-not $unknown.HaveBatch) 'a file without a length stays on estimating'
    $checking = Get-RemainingEstimate -Phase 'check' -Waiting @()
    Assert-Engine ($checking.FileKind -eq 'check' -and $checking.HaveBatch -and $checking.Text -eq 'This file: about 30 sec left. Estimated time remaining: about 30 sec') 'the check is the short tail'

    $frame = Get-CompareFrameInfo
    Assert-Engine ($frame.Width -eq 1920 -and $frame.Height -eq 540 -and $frame.Bytes -eq (1920 * 540 * 3)) 'compare frame size'

    $anchor1080 = $null
    $anchor720 = $null
    $anchor480 = $null
    foreach ($anchor in (Get-BudgetAnchors)) {
        if ($anchor.Id -eq '1080') { $anchor1080 = $anchor }
        if ($anchor.Id -eq '720') { $anchor720 = $anchor }
        if ($anchor.Id -eq '480') { $anchor480 = $anchor }
    }
    Assert-Engine ((Get-BudgetChoiceLabel -Anchor $anchor1080 -PickId 'recommended') -eq 'Recommended, 2 GiB/h') '1080p recommended label'
    Assert-Engine ((Get-BudgetChoiceLabel -Anchor $anchor1080 -PickId 'half') -eq 'Half, 1 GiB/h') '1080p half label'
    Assert-Engine ((Get-BudgetChoiceLabel -Anchor $anchor720 -PickId 'recommended') -eq 'Recommended, 0.89 GiB/h') '720p recommended label'
    Assert-Engine ((Get-BudgetChoiceLabel -Anchor $anchor480 -PickId 'recommended') -eq 'Recommended, 0.33 GiB/h') '480p recommended label'
    Assert-Engine ((Get-NearestBudgetAnchor -Width 1920 -Height 800).Id -eq '1080') 'scope uses 1080p'
    Assert-Engine ((Get-NearestBudgetAnchor -Width 2560 -Height 1440).Id -eq '1080') '1440p is nearer 1080p'
    $savedPicks = Get-BudgetPickPack
    try {
        Set-BudgetPicks '1080=half'
        Assert-Engine ((Get-TargetKbps -Width 1920 -Height 1080) -eq 1500) '1080p half target'
        Assert-Engine ([math]::Abs((Get-BudgetGiBPerHour -Width 1920 -Height 1080 -Efficient $false) - 1.0) -lt 0.0001) '1080p half budget'
        Assert-Engine ([math]::Abs((Get-BudgetGiBPerHour -Width 1920 -Height 1080 -Efficient $true) - 1.5) -lt 0.0001) '1080p half HEVC line'
        Assert-Engine ((Get-TargetKbps -Width 1920 -Height 800) -eq 1111) 'scope follows the 1080p budget'
        Assert-Engine ((Get-TargetKbps -Width 3840 -Height 2160) -eq 12000) '4K stays recommended when only 1080p changes'
        Set-BudgetPicks '2160=double;720=nope'
        Assert-Engine ((Get-TargetKbps -Width 3840 -Height 2160) -eq 24000) '4K double target'
        Assert-Engine ([math]::Abs((Get-BudgetGiBPerHour -Width 3840 -Height 2160 -Efficient $false) - 16.0) -lt 0.0001) '4K double budget'
        Assert-Engine ((Get-TargetKbps -Width 1280 -Height 720) -eq 1333) 'unknown budget choice is ignored'
        Set-BudgetPicks '1080=half'
        $halfHevc = Get-BloatDecision -Probe (New-FakeProbe -Width 1920 -Height 1080 -SizeBytes ([int64]2.5GB) -DurationSec 3600 -VideoBitrate 5000000 -Efficient $true)
        Assert-Engine ($halfHevc.Decision -eq 'bloated') 'HEVC over the lowered line is bloated'
    }
    finally {
        Set-BudgetPicks $savedPicks
    }

    $guard = Join-Path $env:TEMP 'vd-not-an-original.mp4'
    [IO.File]::WriteAllText($guard, 'keep')
    $threw = $false
    try { Remove-KeptOriginal -KeptPath $guard -NewPath $guard } catch { $threw = $true }
    Assert-Engine $threw 'delete guard'
    Assert-Engine ((Get-Content -LiteralPath $guard -Raw) -eq 'keep') 'guard did not delete'
    Remove-Item -LiteralPath $guard -Force

    $plexDir = Join-Path $env:TEMP ('vdh-plex-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $plexDir | Out-Null
    try {
        $plexHold = Join-Path $plexDir '.vd-originals'
        New-Item -ItemType Directory -Force -Path $plexHold | Out-Null
        $plexNew = Join-Path $plexDir 'clip.mkv'
        $plexA = Join-Path $plexHold 'a.avi'
        $plexB = Join-Path $plexHold 'b.avi'
        [IO.File]::WriteAllText($plexNew, 'new')
        [IO.File]::WriteAllText($plexA, 'a')
        [IO.File]::WriteAllText($plexB, 'b')
        Add-PlexIgnore -Directory $plexDir
        $plexFile = Join-Path $plexDir '.plexignore'
        Assert-Engine (Test-Path -LiteralPath $plexFile) 'plexignore was not written'
        Assert-Engine (Remove-KeptOriginal -KeptPath $plexA -NewPath $plexNew) 'first original was not deleted'
        Assert-Engine (Test-Path -LiteralPath $plexHold) 'holding folder was removed while another original remains'
        Assert-Engine (Test-Path -LiteralPath $plexFile) 'plexignore was removed while another original remains'
        Assert-Engine (Remove-KeptOriginal -KeptPath $plexB -NewPath $plexNew) 'last original was not deleted'
        Assert-Engine (-not (Test-Path -LiteralPath $plexHold)) 'holding folder stayed after the last original'
        Assert-Engine (-not (Test-Path -LiteralPath $plexFile)) 'plexignore stayed after the last original'

        New-Item -ItemType Directory -Force -Path $plexHold | Out-Null
        $plexC = Join-Path $plexHold 'c.avi'
        [IO.File]::WriteAllText($plexC, 'c')
        [IO.File]::WriteAllText($plexFile, "KeepMe`r`n.vd-originals`r`n.vd-originals/*`r`n")
        Remove-Item -LiteralPath $plexC -Force
        Remove-EmptyDirectory -Directory $plexHold
        Assert-Engine (-not (Test-Path -LiteralPath $plexHold)) 'auto cleanup left the holding folder'
        Assert-Engine (Test-Path -LiteralPath $plexFile) 'a plexignore with other lines was deleted'
        $plexLeft = [IO.File]::ReadAllText($plexFile)
        Assert-Engine ($plexLeft -match '(?m)^\s*KeepMe\s*$') 'other plexignore lines were dropped'
        Assert-Engine ($plexLeft -notmatch '(?m)^\s*\.vd-originals(\/\*)?\s*$') 'holding-folder lines stayed in plexignore'
    }
    finally {
        if (Test-Path -LiteralPath $plexDir) { Remove-Item -LiteralPath $plexDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    $busyDir = Join-Path $env:TEMP ('vdh-busy-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $busyDir | Out-Null
    try {
        $show = Join-Path $busyDir 'Season'
        New-Item -ItemType Directory -Force -Path $show | Out-Null
        $hold = Join-Path $show '.vd-originals'
        $plan = [pscustomobject]@{
            Source  = Join-Path $show 'Episode.mkv'
            HoldDir = $hold
            Temp    = Join-Path $hold 'Episode.vd.tmp.mkv'
        }
        $marker = Add-HoldBusyMarker -Plan $plan
        Assert-Engine ($marker -eq (Join-Path $hold 'Episode.vd.busy')) 'busy marker name'
        Assert-Engine (([IO.File]::ReadAllText($marker).Trim()) -eq [string]$PID) 'busy marker records this process'
        Assert-Engine (Test-Path -LiteralPath (Join-Path $show '.plexignore')) 'busy marker restored the plex ignore'
        $other = Join-Path $hold 'Finished.mkv'
        [IO.File]::WriteAllText($other, 'kept')
        Remove-Item -LiteralPath $other -Force
        Remove-EmptyDirectory -Directory $hold
        Assert-Engine (Test-Path -LiteralPath $hold) 'a live encode marker let the holding folder be removed'
        Assert-Engine (Test-Path -LiteralPath $marker) 'a live encode marker was deleted'
        $dead = Join-Path $hold 'Old.vd.busy'
        [IO.File]::WriteAllText($dead, '99999999')
        Remove-EmptyDirectory -Directory $hold
        Assert-Engine (-not (Test-Path -LiteralPath $dead)) 'a marker from a closed process stayed'
        Assert-Engine (Test-Path -LiteralPath $hold) 'a closed marker removed the folder while another encode is running'
        Remove-HoldBusyMarker -Plan $plan
        Remove-EmptyDirectory -Directory $hold
        Assert-Engine (-not (Test-Path -LiteralPath $hold)) 'the holding folder stayed after the last encode marker was removed'
        Assert-Engine (-not (Test-Path -LiteralPath (Join-Path $show '.plexignore'))) 'plex ignore stayed after the holding folder was removed'
    }
    finally {
        if (Test-Path -LiteralPath $busyDir) { Remove-Item -LiteralPath $busyDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    $undoDir = Join-Path $env:TEMP ('vdh-undo-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $undoDir | Out-Null
    try {
        $holdDir = Join-Path $undoDir '.vd-originals'
        New-Item -ItemType Directory -Force -Path $holdDir | Out-Null
        $source = Join-Path $undoDir 'clip.avi'
        $new = Join-Path $undoDir 'clip.mkv'
        $kept = Join-Path $holdDir 'clip.avi'
        [IO.File]::WriteAllText($kept, 'original-bytes')
        [IO.File]::WriteAllText($new, 'new-bytes')
        [void](Undo-ReplacedFile -Source $source -KeptPath $kept -NewPath $new)
        Assert-Engine ((Get-Content -LiteralPath $source -Raw) -eq 'original-bytes') 'undo restored the original'
        Assert-Engine (-not (Test-Path -LiteralPath $new)) 'undo deleted the new file'
        Assert-Engine (-not (Test-Path -LiteralPath $kept)) 'undo removed the held original'
        Assert-Engine (-not (Test-Path -LiteralPath $holdDir)) 'undo removed the empty holding folder'

        New-Item -ItemType Directory -Force -Path $holdDir | Out-Null
        $source2 = Join-Path $undoDir 'movie.mkv'
        $kept2 = Join-Path $holdDir 'movie.mkv'
        [IO.File]::WriteAllText($kept2, 'orig-mkv')
        [IO.File]::WriteAllText($source2, 'new-mkv')
        [void](Undo-ReplacedFile -Source $source2 -KeptPath $kept2 -NewPath $source2)
        Assert-Engine ((Get-Content -LiteralPath $source2 -Raw) -eq 'orig-mkv') 'undo restored over the new mkv'

        $outside = Join-Path $undoDir 'not-held.avi'
        [IO.File]::WriteAllText($outside, 'x')
        $blocked = $false
        try { Undo-ReplacedFile -Source $source -KeptPath $outside -NewPath $new } catch { $blocked = $true }
        Assert-Engine $blocked 'undo refuses a file outside .vd-originals'
        Assert-Engine ((Get-Content -LiteralPath $outside -Raw) -eq 'x') 'undo left the outside file'

        New-Item -ItemType Directory -Force -Path $holdDir | Out-Null
        [IO.File]::WriteAllText($source, 'stranger')
        [IO.File]::WriteAllText($kept, 'original-bytes')
        [IO.File]::WriteAllText($new, 'new-bytes')
        $occupied = $false
        try { Undo-ReplacedFile -Source $source -KeptPath $kept -NewPath $new } catch { $occupied = $true }
        Assert-Engine $occupied 'undo refuses an occupied original place'
        Assert-Engine ((Get-Content -LiteralPath $source -Raw) -eq 'stranger') 'undo left the other file'
        Assert-Engine ((Get-Content -LiteralPath $new -Raw) -eq 'new-bytes') 'undo left the new file'
        Assert-Engine ((Get-Content -LiteralPath $kept -Raw) -eq 'original-bytes') 'undo left the held original'
    }
    finally {
        if (Test-Path -LiteralPath $undoDir) { Remove-Item -LiteralPath $undoDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    Assert-Engine ((Get-EncoderThreadCount 528 400 16) -eq 3) 'sd pictures use 3 threads'
    Assert-Engine ((Get-EncoderThreadCount 720 480 16) -eq 3) '480p uses 3 threads'
    Assert-Engine ((Get-EncoderThreadCount 1280 720 16) -eq 4) '720p uses 4 threads'
    Assert-Engine ((Get-EncoderThreadCount 1920 1080 16) -eq 8) '1080p uses 8 threads'
    Assert-Engine ((Get-EncoderThreadCount 3840 2160 16) -eq 8) '4k uses 8 threads'
    Assert-Engine ((Get-EncoderThreadCount 0 0 16) -eq 8) 'a missing size stays at 8'
    Assert-Engine ((Get-EncoderThreadCount 1920 1080 4) -eq 4) 'thread count stays inside the node'
    Assert-Engine ((Get-SystemReserve 32) -eq 2 -and (Get-SystemReserve 4) -eq 1) '100% leaves cores for the system'
    Assert-Engine ((Get-TargetCoreBudget 32 100) -eq 30) '100% on 32 cores uses 30'
    Assert-Engine ((Get-TargetCoreBudget 32 95) -eq 28 -and (Get-TargetCoreBudget 32 75) -eq 22) 'lower cpu use is a share of the safe budget'
    Assert-Engine ((Get-TargetCoreBudget 32 50) -eq 15 -and (Get-TargetCoreBudget 32 25) -eq 7) 'half and quarter cpu use'
    $split = @(Get-SplitCoreBudget -NodeCores @(16, 16) -Budget 30)
    Assert-Engine ($split.Count -eq 2 -and $split[0] -eq 15 -and $split[1] -eq 15) 'a 30 core budget splits across two processors'
    Assert-Engine ((Get-DynamicLaneCount -Files 100 -Budget 30) -eq 10) 'lane count follows the budget'
    Assert-Engine ((Get-DynamicLaneCount -Files 1 -Budget 30) -eq 1) 'one file stays one file'
    $admission = New-EncodeAdmission -NodeCores @(32)
    for ($index = 0; $index -lt 10; $index++) {
        Assert-Engine ((Invoke-AdmitHead -Admission $admission -Key ([string]$index) -Threads 3) -ge 0) 'ten small files fit in 32 cores'
    }
    $free = 0
    foreach ($item in @($admission.Free)) { $free += [int]$item }
    Assert-Engine ($free -eq 2) 'ten small files leave 2 cores'
    Assert-Engine ((Invoke-AdmitHead -Admission $admission -Key 'big' -Threads 8) -lt 0) 'a large file waits when 8 cores are not free'
    Assert-Engine (-not $admission.Running.ContainsKey('later')) 'a later small file does not pass a waiting large file'
    Undo-Admit -Admission $admission -Key '0'
    Undo-Admit -Admission $admission -Key '1'
    Assert-Engine ((Invoke-AdmitHead -Admission $admission -Key 'big' -Threads 8) -ge 0) 'the large file starts once 8 cores are free'
    Assert-Engine (-not $admission.Running.ContainsKey('later')) 'the file behind the large one is still waiting'
}

function Invoke-PipelineTest {
    $tools = Get-BundledTools
    foreach ($path in @($tools.Ffmpeg, $tools.Ffprobe, $tools.HandBrake)) {
        if (-not (Test-Path -LiteralPath $path)) { throw "Missing tool: $path" }
    }
    $dir = Join-Path $env:TEMP ('video-dehydrator-test-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    try {
        $bloated = Join-Path $dir 'bloated.mp4'
        $lean = Join-Path $dir 'lean.mp4'
        $made = Invoke-CapturedProcess -File $tools.Ffmpeg -Arguments @(
            '-y', '-hide_banner', '-loglevel', 'error',
            '-f', 'lavfi', '-i', 'testsrc=size=640x360:rate=24:duration=4,noise=alls=100:allf=t',
            '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=4',
            '-c:v', 'libx264', '-preset', 'veryfast', '-b:v', '6000k', '-minrate', '5000k', '-maxrate', '7000k', '-bufsize', '3000k', '-pix_fmt', 'yuv420p',
            '-c:a', 'aac', '-b:a', '128k', '-shortest', $bloated
        )
        if ($made.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $bloated)) {
            throw "Could not make the test video. $($made.StdErr)"
        }
        $madeLean = Invoke-CapturedProcess -File $tools.Ffmpeg -Arguments @(
            '-y', '-hide_banner', '-loglevel', 'error',
            '-f', 'lavfi', '-i', 'testsrc=size=640x360:rate=24:duration=4',
            '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=4',
            '-c:v', 'libx264', '-b:v', '180k', '-pix_fmt', 'yuv420p',
            '-c:a', 'aac', '-b:a', '64k', '-shortest', $lean
        )
        if ($madeLean.ExitCode -ne 0) { throw "Could not make the lean video. $($madeLean.StdErr)" }

        $probe = Get-MediaProbe -Ffprobe $tools.Ffprobe -File $bloated
        $decision = Get-BloatDecision -Probe $probe
        if ($decision.Decision -ne 'bloated') { throw "Test video was $($decision.Decision), expected bloated. GiB/h=$($decision.GiBph) budget=$($decision.BudgetGiBph)" }
        $leanProbe = Get-MediaProbe -Ffprobe $tools.Ffprobe -File $lean
        $leanDecision = Get-BloatDecision -Probe $leanProbe
        if ($leanDecision.Decision -eq 'bloated') { throw "Lean video was marked bloated. GiB/h=$($leanDecision.GiBph) budget=$($leanDecision.BudgetGiBph)" }

        $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
        $cancel = @{ Stop = $false }
        Invoke-ScanFolder -Root $dir -Recurse $true -Ffprobe $tools.Ffprobe -Queue $queue -Cancel $cancel
        $hits = 0
        $done = $null
        while ($queue.Count -gt 0) {
            $line = $null
            if (-not $queue.TryDequeue([ref]$line)) { break }
            $msg = $line | ConvertFrom-Json
            if ($msg.Kind -eq 'hit') {
                $hits++
                if (-not ($msg.PSObject.Properties.Name -contains 'TenBit')) { throw 'Scan hit omitted TenBit' }
                if ([bool]$msg.TenBit) { throw 'The 8-bit test video was marked 10-bit' }
            }
            if ($msg.Kind -eq 'done') { $done = $msg }
        }
        if ($hits -ne 1) { throw "Scan found $hits bloated files, expected 1." }
        if ($null -eq $done) { throw 'Scan did not finish.' }

        $plan = Get-ReplacePlan -Source $bloated
        if ($plan.Blocked) { throw 'Replace plan was blocked before the encode.' }
        New-Item -ItemType Directory -Force -Path $plan.HoldDir | Out-Null
        $encoder = Get-EncoderName -Probe $probe
        $hbArgs = Get-HandBrakeArguments -Source $bloated -Temp $plan.Temp -Probe $probe -VideoKbps $decision.TargetKbps -Encoder $encoder
        Write-Output ("ENCODE " + (ConvertTo-ArgumentLine $hbArgs))
        $encoded = Invoke-CapturedProcess -File $tools.HandBrake -Arguments $hbArgs
        if ($encoded.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $plan.Temp)) {
            $tail = (($encoded.StdOut + "`n" + $encoded.StdErr) -split "`r?`n" | Where-Object { $_ } | Select-Object -Last 12) -join ' | '
            throw "HandBrake failed ($($encoded.ExitCode)). $tail"
        }
        $log = $encoded.StdOut + "`n" + $encoded.StdErr
        $verify = Test-EncodedFile -Ffmpeg $tools.Ffmpeg -Ffprobe $tools.Ffprobe -Temp $plan.Temp -SourceProbe $probe -HandBrakeLog $log
        if (-not $verify.Ok) { throw "Verify failed: $($verify.Reason)" }
        $swap = Invoke-ReplaceWithEncode -Source $bloated -TempFile $plan.Temp -DeleteOriginal $false
        if (-not (Test-Path -LiteralPath $swap.NewPath)) { throw 'New file is missing after the swap.' }
        if (-not (Test-Path -LiteralPath $swap.KeptPath)) { throw 'Original was not kept.' }
        if (Test-Path -LiteralPath $bloated) { throw 'Original path was not cleared.' }
        $newItem = Get-Item -LiteralPath $swap.NewPath
        if ($newItem.Length -ge $swap.OldBytes) { throw 'New file is not smaller.' }
        if ($swap.KeptPath -notmatch '\\.vd-originals\\') { throw 'Original was not moved into .vd-originals.' }

        $raw = Join-Path $dir 'frame.raw'
        $compare = Get-CompareArguments -Left $swap.KeptPath -Right $swap.NewPath -StartSec 0.5 -FrameCount 1 -Output $raw
        $frameRun = Invoke-CapturedProcess -File $tools.Ffmpeg -Arguments $compare
        if ($frameRun.ExitCode -ne 0) { throw "Compare frame failed. $($frameRun.StdErr)" }
        $info = Get-CompareFrameInfo
        $rawItem = Get-Item -LiteralPath $raw
        if ($rawItem.Length -ne $info.Bytes) { throw "Compare frame was $($rawItem.Length) bytes, expected $($info.Bytes)." }

        $removed = Remove-KeptOriginal -KeptPath $swap.KeptPath -NewPath $swap.NewPath
        if (-not $removed) { throw 'Original was not deleted.' }
        if (Test-Path -LiteralPath $swap.KeptPath) { throw 'Held original is still on disk.' }
        if (-not (Test-Path -LiteralPath $swap.NewPath)) { throw 'Delete removed the new file too.' }
        Write-Output 'PIPELINE OK'
    }
    finally {
        if (Test-Path -LiteralPath $dir) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($args -contains '-PipelineTest') {
        try {
            Invoke-PipelineTest
            exit 0
        }
        catch {
            Write-Output ("PIPELINE FAIL: " + $_.Exception.Message)
            Write-Output $_.ScriptStackTrace
            exit 1
        }
    }
    if ($args -contains '-SelfTest') {
        try {
            Invoke-EngineSelfTest
            Write-Output 'SELF TEST OK'
            exit 0
        }
        catch {
            Write-Output ("SELF TEST FAIL: " + $_.Exception.Message)
            Write-Output $_.ScriptStackTrace
            exit 1
        }
    }
    Write-Output 'Open Video Dehydrator from the folder above this one.'
    exit 0
}
