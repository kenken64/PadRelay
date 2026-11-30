param([switch]$StartMinimized)
$ErrorActionPreference = 'Stop'
$forwardedSwitch = if ($StartMinimized) { '-StartMinimized' } else { '' }
$windowsPowerShell = if ($env:SystemRoot) {
    Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
} else {
    $null
}
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    if ($PSVersionTable.PSEdition -ne 'Desktop' -and $env:SystemRoot -and (Test-Path -LiteralPath $windowsPowerShell) -and $PSCommandPath) {
        Start-Process -FilePath $windowsPowerShell -WindowStyle Hidden -ArgumentList "-STA -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" $forwardedSwitch"
        exit
    }
    throw 'This UI needs a single-threaded apartment. Run it with Windows PowerShell.'
}

$wpfReady = $true
try {
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
} catch {
    $wpfReady = $false
}
if (-not $wpfReady) {
    if ($PSVersionTable.PSEdition -ne 'Desktop' -and $windowsPowerShell -and (Test-Path -LiteralPath $windowsPowerShell) -and $PSCommandPath) {
        Start-Process -FilePath $windowsPowerShell -WindowStyle Hidden -ArgumentList "-STA -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" $forwardedSwitch"
        exit
    }
    throw 'WPF is not available. Run this script with Windows PowerShell.'
}

$darkTitleSource = @'
using System;
using System.Runtime.InteropServices;
public static class PadRelayDarkTitle {
    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
    public static void Apply(IntPtr hwnd) {
        int value = 1;
        if (DwmSetWindowAttribute(hwnd, 20, ref value, sizeof(int)) != 0) {
            DwmSetWindowAttribute(hwnd, 19, ref value, sizeof(int));
        }
    }
}
'@
if (-not ('PadRelayDarkTitle' -as [type])) {
    try { Add-Type -TypeDefinition $darkTitleSource -ErrorAction Stop } catch {}
}

$title = 'PadRelay'
try {
    $xamlPath = Join-Path $PSScriptRoot 'ReceiverUi.xaml'
    [xml]$xaml = Get-Content -LiteralPath $xamlPath -Raw -Encoding UTF8
    $window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
} catch {
    [Windows.MessageBox]::Show($_.Exception.Message, $title) | Out-Null
    throw
}

$names = @(
    'StatusBadge','StatusDot','StatusText','RestartButton','StartButton',
    'PairingCode','QrButton','QrPopup','PairQrImage','AddressText','CopyButton','PairingStatusDot','PairingStatus',
    'GamepadButton','MonitorButton','ModeDetail','GamepadStatusIcon','GamepadStatus',
    'GamepadWarning','GamepadWarningText',
    'LeftStick','RightStick','LeftDot','LeftValues','RightDot','RightValues','LTFill','RTFill',
    'LTPercent','RTPercent','LTTrack','RTTrack',
    'DpadUp','DpadLeft','DpadDown','DpadRight','LiveDot','LiveText','Player1','Player2',
    'ActivityBox','ClearButton','ButtonGrid',
    'ModelVisibility','ModelEyeSlash','CharacterCard','ConnectedPreview','Dashboard','PreviewHost','ArenaView','WukongPreview','FullscreenOverlay','FullscreenHost','EnterFullscreen','ExitFullscreen',
    'CharacterName','ChooseModel','ChooseModelP2','FullscreenChooseModel','FullscreenChooseModelP2','CharacterP1','CharacterP2','WukongCamera','WukongFloor','SpinButton','SlamButton','JumpButton','FightButton','DodgeButton','RunToggle','ResetCamera','WukongHint',
    'P1Hud','P2Hud','P1Vitals','P2Vitals','P1Fighter','P2Fighter','P1Health','P2Health','KnockoutText'
)
$script:ui = @{}
foreach ($name in $names) {
    $script:ui[$name] = $window.FindName($name)
    if ($null -eq $script:ui[$name]) { throw "ReceiverUi.xaml is missing the $name element." }
}

function New-Brush([string]$hex) {
    return [Windows.Media.SolidColorBrush]::new(
        [Windows.Media.ColorConverter]::ConvertFromString($hex)
    )
}

$script:accent = New-Brush '#2DD4BF'
$script:ink = New-Brush '#090D17'
$script:textPrimary = New-Brush '#F3FAF6'
$script:textSecondary = New-Brush '#A8BCBA'
$script:textTertiary = New-Brush '#7F9491'
$script:chipOffBg = New-Brush '#0BFFFFFF'
$script:chipOffStroke = New-Brush '#12FFFFFF'
$script:chipOffText = New-Brush '#A8BCBA'
$script:dpadOffBg = New-Brush '#0BFFFFFF'
$script:dpadOffStroke = New-Brush '#12FFFFFF'

$script:running = $false
$script:receiver = $null
$script:mode = 'gamepad'
$script:pin = $null
$script:address = 'Unavailable'
$script:players = @{}
$script:selectedPlayer = 'P1'
$script:logPath = $null
$script:errPath = $null
$script:logState = @{ Position = [long]0; Residual = '' }
$script:errState = @{ Position = [long]0; Residual = '' }
$script:chips = @{}
$script:chipDefs = [ordered]@{
    A = 0x1000; B = 0x2000; X = 0x4000; Y = 0x8000
    LB = 0x0100; RB = 0x0200; Back = 0x0020; Start = 0x0010
    Guide = 0x0400; LS = 0x0040; RS = 0x0080
}
$script:inputNames = [ordered]@{ Up = 0x0001; Down = 0x0002; Left = 0x0004; Right = 0x0008 }
foreach ($name in $script:chipDefs.Keys) { $script:inputNames[$name] = $script:chipDefs[$name] }
$script:playerCards = @{ P1 = $script:ui.Player1; P2 = $script:ui.Player2 }

function Get-ReceiverExe {
    $bundled = Join-Path $PSScriptRoot 'padrelay-receiver.exe'
    if (Test-Path -LiteralPath $bundled) { return $bundled }
    # Cargo can place builds outside the checkout through its environment or config.
    if (Get-Command cargo -ErrorAction SilentlyContinue) {
        $manifest = Join-Path $PSScriptRoot 'Cargo.toml'
        $metadata = cargo metadata --no-deps --format-version 1 --manifest-path $manifest 2>$null
        if ($LASTEXITCODE -eq 0 -and $metadata) {
            $target = ($metadata | ConvertFrom-Json).target_directory
            foreach ($profile in 'release','debug') {
                $candidate = Join-Path $target "$profile\padrelay-receiver.exe"
                if (Test-Path -LiteralPath $candidate) { return $candidate }
            }
        }
    }
    $release = Join-Path $PSScriptRoot 'target\release\padrelay-receiver.exe'
    if (Test-Path -LiteralPath $release) { return $release }
    $debug = Join-Path $PSScriptRoot 'target\debug\padrelay-receiver.exe'
    if (Test-Path -LiteralPath $debug) { return $debug }
    return $null
}

function Get-WindowsAddress {
    try {
        $config = Get-NetIPConfiguration |
            Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' } |
            Select-Object -First 1
        if ($config) {
            $address = @($config.IPv4Address)[0]
            if ($address) { return $address.IPAddress }
        }
    } catch {}
    try {
        $address = Get-NetIPAddress -AddressFamily IPv4 |
            Where-Object {
                $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and
                $_.PrefixOrigin -ne 'WellKnown'
            } |
            Sort-Object InterfaceMetric |
            Select-Object -First 1
        if ($address) { return $address.IPAddress }
    } catch {}
    try {
        $address = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
            Where-Object {
                $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
                -not $_.IPAddressToString.StartsWith('169.254.')
            } |
            Select-Object -First 1
        if ($address) { return $address.IPAddressToString }
    } catch {}
    return 'Unavailable'
}

function Set-Status([string]$text, [string]$color) {
    $brush = New-Brush $color
    $script:ui.StatusText.Text = $text
    $script:ui.StatusText.Foreground = $brush
    $script:ui.StatusDot.Fill = $brush
    $script:ui.StatusBadge.Background = New-Brush ("#1A" + $color.Substring(1))
    $script:ui.StatusBadge.BorderBrush = New-Brush ("#33" + $color.Substring(1))
}

function Set-PairingStatus([string]$text, [string]$color) {
    $script:ui.PairingStatus.Text = $text
    $script:ui.PairingStatus.Foreground = New-Brush $color
    $script:ui.PairingStatusDot.Fill = New-Brush $color
}

function Set-Live([string]$text, [string]$color) {
    $script:ui.LiveText.Text = $text
    $script:ui.LiveDot.Fill = New-Brush $color
}

function Add-Activity([string]$message, [string]$level = 'info') {
    $color = switch ($level) {
        'success' { '#74E0C8' }
        'warning' { '#F5C56B' }
        'error'   { '#FF8A8A' }
        default   { '#9FB3B0' }
    }
    $paragraph = [Windows.Documents.Paragraph]::new()
    $paragraph.Margin = [Windows.Thickness]::new(0, 0, 0, 2)
    $run = [Windows.Documents.Run]::new((Get-Date -Format 'HH:mm:ss.fff') + '  ' + $message)
    $run.Foreground = New-Brush $color
    $run.FontFamily = [Windows.Media.FontFamily]::new('Consolas')
    $run.FontSize = 12
    $paragraph.Inlines.Add($run)
    $script:ui.ActivityBox.Document.Blocks.Add($paragraph)
    while ($script:ui.ActivityBox.Document.Blocks.Count -gt 400) {
        $script:ui.ActivityBox.Document.Blocks.Remove($script:ui.ActivityBox.Document.Blocks.FirstBlock)
    }
    $script:ui.ActivityBox.ScrollToEnd()
}

function Build-Chips {
    foreach ($name in $script:chipDefs.Keys) {
        $chip = [Windows.Controls.Border]::new()
        $chip.Height = 34
        $chip.Margin = [Windows.Thickness]::new(4.5)
        $chip.CornerRadius = [Windows.CornerRadius]::new(7)
        $chip.Background = $script:chipOffBg
        $chip.BorderBrush = $script:chipOffStroke
        $chip.BorderThickness = [Windows.Thickness]::new(1)

        $label = [Windows.Controls.TextBlock]::new()
        $label.Text = $name
        $label.FontSize = 12
        $label.FontWeight = [Windows.FontWeights]::SemiBold
        $label.Foreground = $script:chipOffText
        $label.HorizontalAlignment = 'Center'
        $label.VerticalAlignment = 'Center'
        $chip.Child = $label

        [void]$script:ui.ButtonGrid.Children.Add($chip)
        $script:chips[$name] = $chip
    }
}

function Set-Chip([string]$name, [bool]$on) {
    $chip = $script:chips[$name]
    if ($on) {
        $chip.Background = $script:accent
        $chip.BorderBrush = $script:accent
        $chip.Child.Foreground = $script:ink
    } else {
        $chip.Background = $script:chipOffBg
        $chip.BorderBrush = $script:chipOffStroke
        $chip.Child.Foreground = $script:chipOffText
    }
}

function Set-Dpad([string]$name, [bool]$on) {
    $pad = $script:ui[$name]
    if ($on) {
        $pad.Background = $script:accent
        $pad.BorderBrush = $script:accent
        $pad.Child.Foreground = $script:ink
    } else {
        $pad.Background = $script:dpadOffBg
        $pad.BorderBrush = $script:dpadOffStroke
        $pad.Child.Foreground = $script:textSecondary
    }
}

function Set-WukongFullscreen([bool]$enabled) {
    if ($enabled -eq ($script:ui.FullscreenOverlay.Visibility -eq 'Visible')) { return }
    if ($enabled) {
        $script:dashboardWindow = @{
            State = $window.WindowState; Style = $window.WindowStyle; Resize = $window.ResizeMode
            MaxWidth = $window.MaxWidth; MaxHeight = $window.MaxHeight
        }
        $script:ui.PreviewHost.Child = $null
        $script:ui.FullscreenHost.Child = $script:ui.ArenaView
        $script:ui.Dashboard.Visibility = 'Collapsed'
        $script:ui.FullscreenOverlay.Visibility = 'Visible'
        $window.WindowState = 'Normal'
        $window.MaxWidth = [double]::PositiveInfinity
        $window.MaxHeight = [double]::PositiveInfinity
        $window.WindowStyle = 'None'
        $window.ResizeMode = 'NoResize'
        $window.WindowState = 'Maximized'
        [void]$script:ui.ExitFullscreen.Focus()
    } else {
        $window.WindowState = 'Normal'
        $window.ResizeMode = $script:dashboardWindow.Resize
        $window.WindowStyle = $script:dashboardWindow.Style
        $window.MaxWidth = $script:dashboardWindow.MaxWidth
        $window.MaxHeight = $script:dashboardWindow.MaxHeight
        $window.WindowState = $script:dashboardWindow.State
        $script:ui.FullscreenHost.Child = $null
        $script:ui.PreviewHost.Child = $script:ui.ArenaView
        $script:ui.FullscreenOverlay.Visibility = 'Collapsed'
        $script:ui.Dashboard.Visibility = 'Visible'
        $script:ui.WukongCamera.FieldOfView = 49
        [void]$script:ui.EnterFullscreen.Focus()
    }
    Update-VersusMode
}

function Get-AnimationRole([string]$name) {
    $key = (($name -split ':')[-1] -replace '^(?i:mixamorig[0-9]*|bip[0-9]+)[_ .-]*','').ToLowerInvariant()
    $side = ''
    if ($key -match '^(left|right)[_ .-]*(.+)$') {
        $side = $Matches[1].Substring(0,1).ToUpperInvariant()
        $key = $Matches[2]
    } elseif ($key -match '^(.+?)[_ .-](left|right|l|r)$') {
        $side = $Matches[2].Substring(0,1).ToUpperInvariant()
        $key = $Matches[1]
    } elseif ($key -match '^([lr])[_ .-](.+)$') {
        $side = $Matches[1].ToUpperInvariant()
        $key = $Matches[2]
    }
    $key = $key -replace '[_ .-]',''
    $roles = @{
        hips='Hips'; pelvis='Hips'; spine='Spine'; chest='Chest'; spine1='Chest'; upperchest='Chest'
        clavicle='Clavicle'; shoulder='Clavicle'; arm='UpperArm'; upperarm='UpperArm'
        forearm='Forearm'; lowerarm='Forearm'; hand='Hand'; wrist='Hand'
        thigh='Thigh'; upleg='Thigh'; upperleg='Thigh'; shin='Shin'; calf='Shin'; leg='Shin'; lowerleg='Shin'
        foot='Foot'; ankle='Foot'; toe='Toe'; toebase='Toe'; neck='Neck'; head='Head'
    }
    if (!$roles.ContainsKey($key)) { return $name }
    if ($side) { return $roles[$key] + '.' + $side }
    return $roles[$key]
}

function Read-CharacterRig([string]$path) {
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($bytes.Length -lt 28 -or [BitConverter]::ToUInt32($bytes,0) -ne 0x46546C67 -or
        [BitConverter]::ToUInt32($bytes,4) -ne 2) { throw 'Choose a binary glTF 2.0 file.' }
    $jsonLength = [BitConverter]::ToInt32($bytes, 12)
    $model = [Text.Encoding]::UTF8.GetString($bytes, 20, $jsonLength) | ConvertFrom-Json
    $binaryStart = 28 + $jsonLength
    if ($model.skins.Count -ne 1 -or $model.buffers.Count -ne 1) {
        throw 'Choose a character with one embedded buffer and one compatible humanoid skin.'
    }
    $jointNames = foreach ($index in $model.skins[0].joints) { Get-AnimationRole $model.nodes[$index].name }
    foreach ($required in 'Hips','Chest','UpperArm.R','Hand.R','Thigh.L','Thigh.R','Shin.L','Shin.R') {
        if ($required -cnotin $jointNames) { throw "Missing character joint: $required." }
    }
    foreach ($node in $model.nodes) {
        if ($node.matrix -or $node.rotation -or $node.scale -or
            ($null -ne $node.mesh -and ($node.translation -or $node.skin -ne 0))) {
            throw 'This player supports translation-only bind joints and meshes stored in bind space.'
        }
    }
    $rig = [WukongRig]::new()
    $skin = $model.skins[0]
    $parents = @{}
    foreach ($nodeIndex in $skin.joints) {
        foreach ($child in $model.nodes[$nodeIndex].children) { $parents[$child] = $nodeIndex }
    }
    $nodeToBone = @{}
    $jointMap = [int[]]::new($skin.joints.Count)
    while ($nodeToBone.Count -lt $skin.joints.Count) {
        $previous = $nodeToBone.Count
        for ($i=0; $i -lt $skin.joints.Count; $i++) {
            $nodeIndex = $skin.joints[$i]
            if ($nodeToBone.ContainsKey($nodeIndex)) { continue }
            $parent = -1
            if ($parents.ContainsKey($nodeIndex)) {
                $p = $parents[$nodeIndex]
                if (!$nodeToBone.ContainsKey($p)) { continue }
                $parent = $nodeToBone[$p]
            }
            $t = $model.nodes[$nodeIndex].translation
            if (!$t) { $t = @(0,0,0) }
            $jointMap[$i] = $nodeToBone.Count
            $nodeToBone[$nodeIndex] = $jointMap[$i]
            $rig.AddBone($jointNames[$i], $parent, $t[0], $t[1], $t[2])
        }
        if ($nodeToBone.Count -eq $previous) { throw 'The skeleton contains an invalid joint hierarchy.' }
    }
    $rig.NormalizeBindHeight()
    foreach ($mesh in $model.meshes) {
        foreach ($part in $mesh.primitives) {
            $position = $model.accessors[$part.attributes.POSITION]
            if ($null -eq $part.attributes.NORMAL -or $null -eq $part.attributes.JOINTS_0 -or
                $null -eq $part.attributes.WEIGHTS_0 -or $null -eq $part.indices -or
                ($null -ne $part.mode -and $part.mode -ne 4)) {
                throw 'Meshes need indexed triangles, normals and four joint weights per vertex.'
            }
            $normal = $model.accessors[$part.attributes.NORMAL]
            $index = $model.accessors[$part.indices]
            $joints = $model.accessors[$part.attributes.JOINTS_0]
            $weights = $model.accessors[$part.attributes.WEIGHTS_0]
            $accessors = @($position,$normal,$index,$joints,$weights)
            $formats = @(5126,5126,5123,5121,5126)
            $types = @('VEC3','VEC3','SCALAR','VEC4','VEC4')
            $sizes = @(12,12,2,4,16)
            $offsets = for ($i=0; $i -lt $accessors.Count; $i++) {
                $acc = $accessors[$i]
                $view = $model.bufferViews[$acc.bufferView]
                $length = [long]$acc.count * $sizes[$i]
                $start = $binaryStart + $view.byteOffset + $acc.byteOffset
                if ($acc.componentType -ne $formats[$i] -or $acc.type -ne $types[$i] -or
                    ($view.byteStride -and $view.byteStride -ne $sizes[$i]) -or $acc.sparse -or
                    $acc.count -le 0 -or ($i -ne 2 -and $acc.count -ne $position.count) -or
                    $length + $acc.byteOffset -gt $view.byteLength -or $start + $length -gt $bytes.Length) {
                    throw 'Unsupported or invalid vertex layout. Use the packed layout of the bundled characters.'
                }
                $start
            }
            $color = @(1,1,1,1)
            if ($null -ne $part.material) {
                $factor = $model.materials[$part.material].pbrMetallicRoughness.baseColorFactor
                if ($factor) { $color = $factor }
            }
            $rig.AddMesh($bytes, $offsets[0], $offsets[1],
                $position.count, $offsets[2], $index.count, $offsets[3], $offsets[4], $jointMap, $color[0], $color[1], $color[2])
        }
    }
    $character = [IO.Path]::GetFileNameWithoutExtension($path) -replace '(?i)[ _-]+rigged$','' -replace '[ _-]+',' '
    $rig.BindEquipment(($character -in 'Tang Seng','Tang Jeng'))
    if ($character -in 'Bull Demon King','Sha Seng','Tang Seng','Tang Jeng') { $rig.UseTwoHandedPush() }
    return $rig
}

$script:assetDirectory = Join-Path $PSScriptRoot 'assets'

function Get-CharacterFiles {
    if (Test-Path -LiteralPath $script:assetDirectory -PathType Container) {
        Get-ChildItem -LiteralPath $script:assetDirectory -Filter '*.glb' -File | Sort-Object Name
    }
}

$script:chineseNames = @{
    'Bull Demon King' = '牛魔王'
    'Princess Iron Fan' = '铁扇公主'
    'Sha Seng' = '沙僧'
    'Sun Wukong' = '孙悟空'
    'Tang Seng' = '唐僧'
    'Zhu Bajie' = '猪八戒'
}

function Get-CharacterName([string]$path) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($path)
    $name = (($stem -replace '(?i)[ _-]+rigged$','') -replace '[ _)-]+',' ').Trim()
    if ($name -eq 'Tang Jeng') { $name = 'Tang Seng' }
    if ($script:chineseNames.ContainsKey($name)) { return "$name ($($script:chineseNames[$name]))" }
    if ($name) { return $name }
    return $stem
}

$script:actors = @{}
$script:rigs = @{}
$script:characterPaths = @{}
$script:neutral = [int[]]@(0,0,0,0,0,0,0)
$script:modelPickers = @{
    P1 = @($script:ui.ChooseModel,$script:ui.FullscreenChooseModel)
    P2 = @($script:ui.ChooseModelP2,$script:ui.FullscreenChooseModelP2)
}

function Update-FighterHealth([string]$slot) {
    $actor = $script:actors[$slot]
    $script:ui["${slot}Health"].Value = $actor.Health
    $script:ui["${slot}Vitals"].Text = if ($actor.Health -eq 0) {
        "KO  ·  Respawn in $($actor.RespawnSeconds)s"
    } elseif ($actor.Protected) {
        "$($actor.Health) HP  ·  Protected"
    } else {
        "$($actor.Health) HP"
    }
}

function Update-VersusMode {
    $full = $script:ui.FullscreenOverlay.Visibility -eq 'Visible'
    $script:versus = $full -and $script:ui.CharacterP1.Content -and $script:ui.CharacterP2.Content
    if (!$script:versus) { $script:ui.KnockoutText.Visibility = 'Collapsed' }
    foreach ($slot in 'P1','P2') {
        if ($script:actors[$slot]) { $script:actors[$slot].SetVersus($script:versus,($slot -eq 'P2')) }
        $present = $full -and $script:ui["Character$slot"].Content
        $script:ui["${slot}Hud"].Visibility = if ($present) { 'Visible' } else { 'Collapsed' }
        if ($present) { Update-FighterHealth $slot }
    }
}

function Update-PreviewRoster {
    if (!$script:previewCamera) { return }
    foreach ($slot in 'P1','P2') {
        $hostVisual = $script:ui["Character$slot"]
        $actor = $script:actors[$slot]
        if (!$script:players.ContainsKey($slot) -or !$actor) { $hostVisual.Content = $null; continue }
        $other = if ($slot -eq 'P1') { 'P2' } else { 'P1' }
        if (!$hostVisual.Content -and $script:players.Count -eq 2 -and $script:ui["Character$other"].Content) {
            $actor.JoinBeside($script:actors[$other],$script:previewCamera.Orbit,($slot -eq 'P2'))
        }
        $hostVisual.Content = $actor.Model
    }
    $hasCharacter = $script:ui.CharacterP1.Content -or $script:ui.CharacterP2.Content
    $script:ui.ConnectedPreview.Visibility = if ($hasCharacter) { 'Visible' } else { 'Collapsed' }
    if (!$hasCharacter) { Set-WukongFullscreen $false }
    $script:ui.EnterFullscreen.IsEnabled = $hasCharacter
    Update-VersusMode
}

function Reset-PreviewActor([string]$slot) {
    if (!$script:rigs[$slot]) { return }
    $script:ui["Character$slot"].Content = $null
    $script:actors[$slot] = [WukongScene]::new($script:rigs[$slot])
    $script:actors[$slot].Step(0,$script:previewCamera.Orbit,$null)
}

function Select-Character([string]$slot,[string]$path) {
    $rig = Read-CharacterRig $path
    $script:rigs[$slot] = $rig
    if ($script:actors[$slot]) {
        $script:actors[$slot].SelectRig($rig)
    } else {
        Reset-PreviewActor $slot
        if ($script:players[$slot]) { $script:actors[$slot].ApplyReport($script:players[$slot].Values,$false) }
    }
    $script:characterPaths[$slot] = $path
    $name = Get-CharacterName $path
    $shortName = ($name -replace ' \(.*\)$','')
    $script:ui["${slot}Fighter"].Text = "$slot   $shortName"
    foreach ($picker in $script:modelPickers[$slot]) {
        $picker.Content = "$slot · $shortName ▾"
        $picker.ToolTip = "Choose $slot model · $name"
    }
    Update-PreviewRoster
}

function Show-CharacterPicker($button) {
    $menu = [Windows.Controls.ContextMenu]::new()
    $menu.PlacementTarget = $button
    $menu.Placement = 'Bottom'
    $files = @(Get-CharacterFiles)
    $names = @{}
    foreach ($file in $files) { $names[(Get-CharacterName $file.Name)]++ }
    foreach ($file in $files) {
        $item = [Windows.Controls.MenuItem]::new()
        $name = Get-CharacterName $file.Name
        $item.Header = if ($names[$name] -gt 1) { "$name — $($file.BaseName.Replace('_','__'))" } else { $name }
        $item.Tag = @{ Slot = $button.Tag; Path = $file.FullName }
        $item.IsChecked = $file.FullName -eq $script:characterPaths[$button.Tag]
        $item.Add_Click({
            param($sender,$eventArgs)
            try { Select-Character $sender.Tag.Slot $sender.Tag.Path }
            catch { [void][Windows.MessageBox]::Show($window,$_.Exception.Message,'Could not load character','OK','Warning') }
        })
        [void]$menu.Items.Add($item)
    }
    if (!$files.Count) {
        $item = [Windows.Controls.MenuItem]::new()
        $item.Header = 'Add a GLB to server/assets'
        $item.IsEnabled = $false
        [void]$menu.Items.Add($item)
    }
    $menu.IsOpen = $true
}

function Initialize-Wukong {
    try {
        $references = @([Windows.Media.Media3D.Model3D].Assembly.Location,
                        [Windows.DependencyObject].Assembly.Location,'System.Xaml.dll')
        Add-Type -Path (Join-Path $PSScriptRoot 'WukongMesh.cs') -ReferencedAssemblies $references
        $arenaDirectory = Join-Path $script:assetDirectory 'flower-fruit-mountain'
        $script:ui.WukongFloor.Content = [MountainArena]::LoadGround((Join-Path $arenaDirectory 'arena-ground.jpg'))
        $panorama = [MountainArena]::CreatePanorama((Join-Path $arenaDirectory 'clouded-panorama.jpg'))
        $script:ui.ArenaView.Background = $panorama
        $script:previewCamera = [PreviewCamera]::new($script:ui.WukongCamera,$panorama)
        $files = @(Get-CharacterFiles)
        foreach ($slot in 'P1','P2') {
            $preferred = if ($slot -eq 'P1') { 'Sun_Wukong_Rigged.glb' } else { 'Zhu_Bajie_Rigged.glb' }
            foreach ($file in ($files | Sort-Object { $_.Name -ne $preferred }, Name)) {
                try { Select-Character $slot $file.FullName; break }
                catch { Add-Activity ($file.Name + ': ' + $_.Exception.Message) 'warning' }
            }
        }
        if (!$script:actors.Count) { $script:ui.WukongHint.Text = 'Add a compatible GLB to server/assets, then choose a model.' }
    } catch {
        $script:ui.WukongHint.Text = 'Model preview unavailable.'
        Add-Activity $_.Exception.Message 'warning'
    }
}

$script:pointerAxes = @{}
$script:phoneStick = @{ Left = @(0,0); Right = @(0,0) }

function Show-Stick([string]$side, [int]$x, [int]$y) {
    $dot = $script:ui[$side + 'Dot']
    [Windows.Controls.Canvas]::SetLeft($dot, 48 + 38 * ($x / 32768.0))
    [Windows.Controls.Canvas]::SetTop($dot, 48 - 38 * ($y / 32768.0))
    $script:ui[$side + 'Values'].Text = "$x  $y"

}

function Set-PhoneStick([string]$side, [int]$x, [int]$y) {
    $script:phoneStick[$side] = @($x,$y)
    if (!$script:ui[$side + 'Stick'].IsMouseCaptured) { Show-Stick $side $x $y }
}

function Move-PointerStick($pad, $eventArgs) {
    $point = $eventArgs.GetPosition($pad)
    $x = $point.X - $pad.ActualWidth / 2
    $y = $pad.ActualHeight / 2 - $point.Y
    $radius = [Math]::Max(38.0, [Math]::Sqrt($x*$x + $y*$y))
    $axes = @([int](32767 * $x / $radius),[int](32767 * $y / $radius))
    $script:pointerAxes[$pad.Tag] = $axes
    Show-Stick $pad.Tag $axes[0] $axes[1]
}

function Reset-Input {
    Set-PhoneStick Left 0 0
    Set-PhoneStick Right 0 0
    foreach ($name in $script:chipDefs.Keys) { Set-Chip $name $false }
    foreach ($name in 'DpadUp','DpadLeft','DpadDown','DpadRight') { Set-Dpad $name $false }
    $script:ui.LTFill.Width = 0
    $script:ui.RTFill.Width = 0
    $script:ui.LTPercent.Text = '0%'
    $script:ui.RTPercent.Text = '0%'
}

function Set-Input([int]$flags, [int]$lt, [int]$rt, [int]$lx, [int]$ly, [int]$rx, [int]$ry) {
    Set-PhoneStick Left $lx $ly
    Set-PhoneStick Right $rx $ry
    foreach ($name in $script:chipDefs.Keys) {
        Set-Chip $name (($flags -band [int]$script:chipDefs[$name]) -ne 0)
    }
    foreach ($direction in 'Up','Down','Left','Right') {
        Set-Dpad "Dpad$direction" (($flags -band $script:inputNames[$direction]) -ne 0)
    }

    $track = $script:ui.LTTrack.ActualWidth
    if ($track -le 0) { $track = 180 }
    $script:ui.LTFill.Width = [Math]::Round($track * [Math]::Max(0, [Math]::Min(255, $lt)) / 255.0, 1)
    $track = $script:ui.RTTrack.ActualWidth
    if ($track -le 0) { $track = 180 }
    $script:ui.RTFill.Width = [Math]::Round($track * [Math]::Max(0, [Math]::Min(255, $rt)) / 255.0, 1)
    $script:ui.LTPercent.Text = [string][int][Math]::Round([Math]::Max(0, [Math]::Min(255, $lt)) / 255.0 * 100) + '%'
    $script:ui.RTPercent.Text = [string][int][Math]::Round([Math]::Max(0, [Math]::Min(255, $rt)) / 255.0 * 100) + '%'
}

function Update-ModeVisuals {
    $selected = $script:accent
    $transparent = [Windows.Media.Brushes]::Transparent
    if ($script:mode -eq 'gamepad') {
        $script:ui.GamepadButton.Background = $selected
        $script:ui.GamepadButton.Foreground = $script:ink
        $script:ui.MonitorButton.Background = $transparent
        $script:ui.MonitorButton.Foreground = $script:textSecondary
        $script:ui.ModeDetail.Text = 'Supports two Xbox 360 gamepads through ViGEmBus.'
    } else {
        $script:ui.GamepadButton.Background = $transparent
        $script:ui.GamepadButton.Foreground = $script:textSecondary
        $script:ui.MonitorButton.Background = $selected
        $script:ui.MonitorButton.Foreground = $script:ink
        $script:ui.ModeDetail.Text = 'Pairs and shows input without creating a gamepad.'
    }
    Update-GamepadStatus
}

function Update-GamepadStatus {
    if ($script:mode -eq 'monitor') {
        $script:ui.GamepadStatusIcon.Foreground = New-Brush '#F5C56B'
        $script:ui.GamepadStatus.Text = 'Input is visible here but games receive nothing.'
    } elseif ($script:running) {
        $script:ui.GamepadStatusIcon.Foreground = New-Brush '#74E0C8'
        $script:ui.GamepadStatus.Text = 'Each paired phone controls its own Xbox 360 gamepad.'
    } else {
        $script:ui.GamepadStatusIcon.Foreground = New-Brush '#F5C56B'
        $script:ui.GamepadStatus.Text = 'The virtual controller is created when the receiver starts.'
    }
}

function Update-Controls {
    if ($script:running) {
        $script:ui.StartButton.Content = '■  Stop'
        $script:ui.StartButton.Style = $window.Resources['SecondaryButton']
        $script:ui.RestartButton.IsEnabled = $true
    } else {
        $script:ui.StartButton.Content = '▶  Start receiver'
        $script:ui.StartButton.Style = $window.Resources['PrimaryButton']
        $script:ui.RestartButton.IsEnabled = $false
    }
}

function Set-Mode([string]$mode) {
    if ($script:mode -eq $mode) { return }
    $script:mode = $mode
    $script:ui.GamepadWarning.Visibility = 'Collapsed'
    Update-ModeVisuals
    if ($script:running) { Restart-Receiver }
}

function Read-NewLines([string]$path, [hashtable]$state) {
    if ([string]::IsNullOrEmpty($path) -or -not (Test-Path -LiteralPath $path)) { return @() }
    $stream = $null
    $reader = $null
    try {
        $stream = [System.IO.File]::Open(
            $path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
        [void]$stream.Seek([long]$state.Position, [System.IO.SeekOrigin]::Begin)
        $reader = [System.IO.StreamReader]::new($stream)
        $text = $reader.ReadToEnd()
        $state.Position = $stream.Position
    } catch {
        return @()
    } finally {
        if ($reader) { $reader.Dispose() } elseif ($stream) { $stream.Dispose() }
    }

    $text = [string]$state.Residual + $text
    $parts = $text -split "`r?`n"
    if ($text.EndsWith("`n")) {
        $state.Residual = ''
        if ($parts.Length -gt 0) { $parts = $parts[0..($parts.Length - 2)] }
    } else {
        $state.Residual = $parts[-1]
        if ($parts.Length -le 1) { $parts = @() } else { $parts = $parts[0..($parts.Length - 2)] }
    }
    return @($parts | Where-Object { $_ -ne '' })
}

function Show-GamepadWarning([string]$message) {
    $script:ui.GamepadWarning.Visibility = 'Visible'
    $script:ui.GamepadWarningText.Text = $message
}

function Clear-PairingQr {
    $script:ui.QrPopup.IsOpen = $false
    $script:ui.QrButton.IsEnabled = $false
    $script:ui.PairQrImage.Source = $null
}

function Set-PairingQr([string]$matrix) {
    $rows = $matrix.Split('/')
    $n = $rows.Count
    if ($n -lt 21 -or $n -gt 177) { return }
    $size = $n + 8
    $pixels = [byte[]]::new($size * $size)
    for ($i=0; $i -lt $pixels.Length; $i++) { $pixels[$i] = 255 }
    for ($y=0; $y -lt $n; $y++) {
        if ($rows[$y].Length -ne $n -or $rows[$y] -match '[^01]') { return }
        for ($x=0; $x -lt $n; $x++) {
            if ($rows[$y][$x] -eq '1') { $pixels[($y+4)*$size+$x+4] = 0 }
        }
    }
    $script:ui.PairQrImage.Source = [Windows.Media.Imaging.BitmapSource]::Create(
        $size,$size,96,96,[Windows.Media.PixelFormats]::Gray8,$null,$pixels,$size)
    $script:ui.PairQrImage.Width = $script:ui.PairQrImage.Height = $size * 8
    $script:ui.QrButton.IsEnabled = $true
}

function Get-InputSummary([int[]]$values) {
    $parts = @(
        foreach ($name in $script:inputNames.Keys) {
            if ($values[0] -band $script:inputNames[$name]) { $name }
        }
        if ($values[1]) { 'LT {0}%' -f [Math]::Round($values[1] * 100 / 255) }
        if ($values[2]) { 'RT {0}%' -f [Math]::Round($values[2] * 100 / 255) }
        if ($values[3] -or $values[4]) { 'L ({0}, {1})' -f $values[3],$values[4] }
        if ($values[5] -or $values[6]) { 'R ({0}, {1})' -f $values[5],$values[6] }
    )
    if ($parts.Count) { return $parts -join ' · ' }
    return 'Neutral'
}

function Update-PlayerCards {
    foreach ($slot in 'P1','P2') {
        $entry = $script:players[$slot]
        $card = $script:playerCards[$slot]
        $card.IsEnabled = $null -ne $entry
        $card.IsChecked = $card.IsEnabled -and $slot -eq $script:selectedPlayer
        $card.Tag = if ($entry) { $entry.Peer } else { 'Open slot' }
        $card.Content = if (!$entry) { 'Disconnected' } elseif ($entry.Stalled) { 'Input paused' } else { Get-InputSummary $entry.Values }
        $card.ToolTip = if ($entry) { "Inspect $slot · $($entry.Peer)" } else { $null }
    }
}

function Clear-Players {
    foreach ($slot in @($script:players.Keys)) { Reset-PreviewActor $slot }
    $script:players.Clear()
    Update-PreviewRoster
    $script:selectedPlayer = 'P1'
    Update-PlayerCards
}

function Update-Players([bool]$refreshInput = $true) {
    Update-PlayerCards
    $count = $script:players.Count
    Set-Status "$count/2 connected" $(if ($count) { '#74E0C8' } else { '#38BDF8' })
    Set-PairingStatus $(if ($count -eq 2) { 'Both players connected' } else { 'Scan to join with a phone' }) '#74E0C8'
    $entry = $script:players[$script:selectedPlayer]
    if ($refreshInput) { Reset-Input }
    if ($entry) {
        if ($refreshInput) {
            $values = $entry.Values
            Set-Input @values
        }
        if ($entry.Stalled) { Set-Live "$script:selectedPlayer idle" '#F5C56B' }
        else { Set-Live "$script:selectedPlayer live" '#74E0C8' }
    } else { Set-Live "$script:selectedPlayer offline" '#66706F' }
}

foreach ($slot in $script:playerCards.Keys) {
    $script:playerCards[$slot].Add_Checked({
        param($sender, $eventArgs)
        $slot = if ($sender -eq $script:ui.Player1) { 'P1' } else { 'P2' }
        if ($slot -ne $script:selectedPlayer -and $script:players.ContainsKey($slot)) {
            $script:selectedPlayer = $slot
            Update-Players
        }
    })
}

function Handle-ReceiverLine([string]$line) {
    if ($line.StartsWith('[PAIR-QR] ')) { Set-PairingQr $line.Substring(10); return }
    if ($line -match '^\[STATE\] (P[12]) (.*)$') {
        $slot = $Matches[1]
        $values = [int[]]($Matches[2] -split ' ')
        if ($values.Count -eq 7 -and $script:players.ContainsKey($slot)) {
            $script:players[$slot].Values = $values
            if (!$script:players[$slot].Stalled) {
                $script:playerCards[$slot].Content = Get-InputSummary $values
            }
            if ($script:actors[$slot]) { $script:actors[$slot].ApplyReport($values,$script:modelVisible) }
            if ($slot -eq $script:selectedPlayer) { Set-Input @values }
        }
        return
    }

    $message = $line
    if ($line -match '^\d{4}-\d{2}-\d{2}T\S+\s+(.*)$') { $message = $Matches[1] }
    $level = 'info'
    if ($message -match '^\[CONNECTED\]|Pairing code|^\[RESUMED\]') { $level = 'success' }
    elseif ($message -match '^\[PAIRING FAILED\]|^\[STALLED\]|^\[DISCONNECTED\]|Cannot ') { $level = 'warning' }
    if ($message -match 'Cannot open ViGEmBus') {
        $level = 'error'
        Show-GamepadWarning ($message -replace '^Cannot open ViGEmBus', 'Install ViGEmBus, then restart the receiver.')
    }

    if ($message -match 'Pairing code (\d{6})') {
        $script:pin = $Matches[1]
        $script:ui.PairingCode.Text = $script:pin
    }
    if ($message -match '^\[LISTENING\]') {
        Reset-Input
        Set-Status 'Waiting for phone' '#38BDF8'
        Set-PairingStatus 'Listening on TCP 26760' '#38BDF8'
        Set-Live 'No phone' '#66706F'
    } elseif ($message -match '^\[(CONNECTED|DISCONNECTED|STALLED|RESUMED)\] (P[12]) (\S+)') {
        $eventName, $slot, $peerAddress = $Matches[1], $Matches[2], $Matches[3]
        $previousSelection = $script:selectedPlayer
        switch ($eventName) {
            'CONNECTED' {
                if (!$script:players.Count) { $script:selectedPlayer = $slot }
                $script:players[$slot] = @{ Peer = $peerAddress; Stalled = $false; Values = @(0,0,0,0,0,0,0) }
            }
            'DISCONNECTED' {
                $script:players.Remove($slot)
                Reset-PreviewActor $slot
                if (!$script:players.Count) {
                    $script:selectedPlayer = 'P1'
                } elseif ($slot -eq $script:selectedPlayer) {
                    $script:selectedPlayer = @($script:players.Keys)[0]
                }
            }
            'STALLED' { if ($script:players[$slot]) { $script:players[$slot].Stalled = $true } }
            'RESUMED' { if ($script:players[$slot]) { $script:players[$slot].Stalled = $false } }
        }
        Update-PreviewRoster
        Update-Players ($slot -eq $script:selectedPlayer -or $previousSelection -ne $script:selectedPlayer)
    } elseif ($message -match '^\[FULL\]') {
        $level = 'warning'
    }
    Add-Activity $message $level
}

function Read-ReceiverLog {
    if (-not $script:running) { return }

    foreach ($line in (Read-NewLines $script:logPath $script:logState)) {
        Handle-ReceiverLine $line
    }
    foreach ($line in (Read-NewLines $script:errPath $script:errState)) {
        Handle-ReceiverLine $line
    }

    if ($script:receiver -and $script:receiver.HasExited) {
        $code = $script:receiver.ExitCode
        Reset-Input
        $script:ui.PairingCode.Text = '------'
        Clear-PairingQr
        Set-Status 'Error' '#FF8A8A'
        Set-PairingStatus ("Receiver exited with code " + $code) '#FF8A8A'
        Set-Live 'No phone' '#66706F'
        Add-Activity ("Receiver exited with code " + $code + ". Check the activity log above.") 'error'
        Clear-Players
        $script:receiver = $null
        $script:running = $false
        Update-Controls
        Update-GamepadStatus
    }
}

function Start-Receiver {
    if ($script:running) { return }
    $exe = Get-ReceiverExe
    if (-not $exe) {
        Set-Status 'Error' '#FF8A8A'
        Add-Activity 'Receiver executable not found. Build it with cargo build --locked --release --manifest-path server/Cargo.toml.' 'error'
        return
    }

    $script:address = Get-WindowsAddress
    $script:ui.AddressText.Text = $script:address
    $existing = Get-NetTCPConnection -State Listen -LocalPort 26760 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($existing) {
        try {
            $process = Get-Process -Id $existing.OwningProcess -ErrorAction Stop
            if ($process.ProcessName -eq 'padrelay-receiver' -or $process.Path -eq $exe) {
                Stop-Process -Id $process.Id -Force
                Wait-Process -Id $process.Id -Timeout 2 -ErrorAction SilentlyContinue
                Start-Sleep -Milliseconds 300
                Add-Activity 'Replaced an existing receiver process.' 'warning'
            } else {
                throw ("TCP port 26760 is used by " + $process.ProcessName + ".")
            }
        } catch {
            Set-Status 'Error' '#FF8A8A'
            Add-Activity $_.Exception.Message 'error'
            return
        }
    }

    $script:logPath = Join-Path $env:TEMP ('padrelay-ui-' + [Guid]::NewGuid().ToString('N') + '.log')
    $script:errPath = $script:logPath + '.err'
    $script:logState = @{ Position = [long]0; Residual = '' }
    $script:errState = @{ Position = [long]0; Residual = '' }
    $script:pin = $null
    Clear-Players
    $script:ui.PairingCode.Text = '------'
    Clear-PairingQr
    $script:ui.GamepadWarning.Visibility = 'Collapsed'
    Reset-Input

    $arguments = @('--ui','--qr-host',$script:address)
    if ($script:mode -eq 'monitor') { $arguments += '--monitor' }
    try {
        $script:receiver = Start-Process -FilePath $exe -ArgumentList $arguments -WindowStyle Hidden `
            -RedirectStandardOutput $script:logPath -RedirectStandardError $script:errPath -PassThru
    } catch {
        Set-Status 'Error' '#FF8A8A'
        Add-Activity $_.Exception.Message 'error'
        return
    }

    $script:running = $true
    Update-Controls
    Update-ModeVisuals
    Set-Status 'Starting...' '#38BDF8'
    Set-PairingStatus 'Starting receiver on TCP 26760' '#38BDF8'
    Add-Activity ('Starting receiver in ' + $script:mode + ' mode.') 'info'
    Read-ReceiverLog
}

function Stop-Receiver([bool]$quiet = $false) {
    if ($script:receiver -and -not $script:receiver.HasExited) {
        $processId = $script:receiver.Id
        try {
            Stop-Process -Id $processId -Force
            Wait-Process -Id $processId -Timeout 2 -ErrorAction SilentlyContinue
        } catch {}
    }
    $script:receiver = $null
    $script:running = $false
    Reset-Input
    $script:ui.PairingCode.Text = '------'
    Clear-PairingQr
    Clear-Players
    $script:ui.GamepadWarning.Visibility = 'Collapsed'
    Set-Status 'Stopped' '#8A9A97'
    Set-PairingStatus 'Receiver is not listening' '#7F9491'
    Set-Live 'No phone' '#66706F'
    if (-not $quiet) { Add-Activity 'Receiver stopped.' 'info' }
    Update-Controls
    Update-ModeVisuals
}

function Restart-Receiver {
    if (-not $script:running) {
        Start-Receiver
        return
    }
    Add-Activity 'Restarting receiver with a new pairing code.' 'info'
    Stop-Receiver $true
    $restart = [Windows.Threading.DispatcherTimer]::new()
    $restart.Interval = [TimeSpan]::FromMilliseconds(350)
    $restart.Add_Tick({
        param($sender,$e)
        $sender.Stop()
        Start-Receiver
    })
    $restart.Start()
}

$workArea = [Windows.SystemParameters]::WorkArea
$window.MaxWidth = $workArea.Width
$window.MaxHeight = $workArea.Height
if ($window.Height -gt $workArea.Height - 16) {
    $window.Height = [Math]::Max(680, $workArea.Height - 16)
}
if ($window.Width -gt $workArea.Width - 16) {
    $window.Width = [Math]::Max(1000, $workArea.Width - 16)
}

foreach ($pad in $script:ui.LeftStick,$script:ui.RightStick) {
    $pad.Add_MouseLeftButtonDown({
        param($sender, $e)
        if ($sender.CaptureMouse()) { Move-PointerStick $sender $e }
        $e.Handled = $true
    })
    $pad.Add_MouseMove({
        param($sender, $e)
        if ($sender.IsMouseCaptured) { Move-PointerStick $sender $e }
    })
    $pad.Add_MouseLeftButtonUp({
        param($sender, $e)
        $sender.ReleaseMouseCapture()
    })
    $pad.Add_LostMouseCapture({
        param($sender, $e)
        $script:pointerAxes.Remove($sender.Tag)
        $axes = $script:phoneStick[$sender.Tag]
        Show-Stick $sender.Tag $axes[0] $axes[1]
    })
}
function Initialize-PreviewControls {
    Initialize-Wukong
    if (!('WukongScene' -as [type])) { return }
    foreach ($slot in 'P1','P2') {
        foreach ($picker in $script:modelPickers[$slot]) {
            $picker.Add_Click({ param($sender,$e) Show-CharacterPicker $sender })
        }
    }
    $script:ui.EnterFullscreen.Add_Click({ Set-WukongFullscreen $true })
    $script:ui.ExitFullscreen.Add_Click({ Set-WukongFullscreen $false })
    $script:ui.FullscreenHost.Add_SizeChanged({
        $hostPanel = $script:ui.FullscreenHost
        if ($script:ui.FullscreenOverlay.Visibility -eq 'Visible' -and $hostPanel.ActualHeight -gt 0) {
            # WPF uses horizontal FOV. Preserve the preview's vertical framing on wide displays.
            $aspect = $hostPanel.ActualWidth / $hostPanel.ActualHeight
            $script:ui.WukongCamera.FieldOfView = 360/[Math]::PI * [Math]::Atan(0.292 * $aspect)
        }
    })
    $script:ui.JumpButton.Add_Click({ if ($script:actors[$script:selectedPlayer]) { $script:actors[$script:selectedPlayer].Jump() } })
    $script:ui.DodgeButton.Add_Click({ if ($script:actors[$script:selectedPlayer]) { $script:actors[$script:selectedPlayer].Dodge() } })
    $script:ui.SpinButton.Add_Click({ if ($script:actors[$script:selectedPlayer]) { $script:actors[$script:selectedPlayer].Spin() } })
    $script:ui.SlamButton.Add_Click({ if ($script:actors[$script:selectedPlayer]) { $script:actors[$script:selectedPlayer].Slam() } })
    $script:ui.FightButton.Add_Click({ if ($script:actors[$script:selectedPlayer]) { $script:actors[$script:selectedPlayer].Attack() } })
    $script:ui.ResetCamera.Add_Click({ if ($script:previewCamera) { $script:previewCamera.Reset() } })
    $window.Add_PreviewKeyDown({
        param($sender,$e)
        if (!$script:modelVisible -or !$script:ui.EnterFullscreen.IsEnabled) { return }
        $fullscreen = $script:ui.FullscreenOverlay.Visibility -eq 'Visible'
        if ($e.Key -eq 'F11' -or ($fullscreen -and $e.Key -eq 'Escape')) {
            if (!$e.IsRepeat) { Set-WukongFullscreen (!$fullscreen) }
            $e.Handled = $true
            return
        }
        if ($script:actors[$script:selectedPlayer] -and $e.Key -in 'I','J','K','L','U') {
            if (!$e.IsRepeat) {
                switch ($e.Key) {
                    'U' { $script:actors[$script:selectedPlayer].Spin() }
                    'I' { $script:actors[$script:selectedPlayer].Slam() }
                    'J' { $script:actors[$script:selectedPlayer].Jump() }
                    'K' { $script:actors[$script:selectedPlayer].Attack() }
                    'L' { $script:actors[$script:selectedPlayer].Dodge() }
                }
            }
            $e.Handled = $true
        }
    })
    $script:frameClock = [Diagnostics.Stopwatch]::StartNew()
    $script:frameTimer = [Windows.Threading.DispatcherTimer]::new()
    $script:frameTimer.Interval = [TimeSpan]::FromMilliseconds(33)
    $script:frameTimer.Add_Tick({
        $dt = $script:frameClock.Elapsed.TotalSeconds
        $script:frameClock.Restart()
        if ($window.WindowState -eq 'Minimized' -or !$script:players.Count -or !$script:previewCamera) { return }
        $dt = [Math]::Min(0.08,$dt)
        $turn = $script:phoneStick.Right
        if ($script:pointerAxes.Right) { $turn = $script:pointerAxes.Right }
        $script:previewCamera.Turn($dt,$turn[0]/32768.0,$turn[1]/32768.0)
        foreach ($slot in 'P1','P2') {
            if (!$script:ui["Character$slot"].Content) { continue }
            $actor = $script:actors[$slot]
            $values = $script:neutral
            if ($script:players[$slot]) { $values = $script:players[$slot].Values }
            $actor.MoveX = $values[3]/32768.0
            $actor.MoveY = $values[4]/32768.0
            $selected = $slot -eq $script:selectedPlayer
            if ($selected -and $script:pointerAxes.Left) {
                $actor.MoveX = $script:pointerAxes.Left[0]/32768.0
                $actor.MoveY = $script:pointerAxes.Left[1]/32768.0
            }
            $actor.Running = ($values[0] -band 0x0200) -or ($selected -and $script:ui.RunToggle.IsChecked)
            $otherSlot = if ($slot -eq 'P1') { 'P2' } else { 'P1' }
            $other = if ($script:ui["Character$otherSlot"].Content) { $script:actors[$otherSlot] }
            $actor.Step($dt,$script:previewCamera.Orbit,$other)
        }
        $first = $script:actors.P1
        $second = $null
        if ($script:ui.CharacterP2.Content) {
            if ($script:ui.CharacterP1.Content) { $second = $script:actors.P2 } else { $first = $script:actors.P2 }
        }
        if ($script:versus) {
            [WukongScene]::ResolveHits($first,$second)
            Update-FighterHealth 'P1'
            Update-FighterHealth 'P2'
            $knockedOut = $first.Health -eq 0 -or $second.Health -eq 0
            $script:ui.KnockoutText.Visibility = if ($knockedOut) { 'Visible' } else { 'Collapsed' }
            if ($knockedOut) {
                $script:ui.KnockoutText.Text = if ($first.Health -eq $second.Health) { 'DOUBLE K.O.' } else { 'K.O.' }
            }
        }
        $view = $script:ui.WukongPreview
        $script:previewCamera.Frame($dt,$view.ActualWidth/[Math]::Max(1,$view.ActualHeight),$first,$second)
    })
}

function Set-ModelVisibility([bool]$visible) {
    $script:modelVisible = $visible
    $script:ui.CharacterCard.Visibility = if ($visible) { 'Visible' } else { 'Collapsed' }
    $script:ui.ModelEyeSlash.Visibility = if ($visible) { 'Collapsed' } else { 'Visible' }
    $label = if ($visible) { 'Hide 3D model' } else { 'Show 3D model' }
    $script:ui.ModelVisibility.ToolTip = $label
    [Windows.Automation.AutomationProperties]::SetName($script:ui.ModelVisibility, $label)
    if ($visible) {
        if (!$script:frameTimer) { Initialize-PreviewControls }
        if ($script:frameTimer) {
            $script:frameClock.Restart()
            $script:frameTimer.Start()
        }
    } elseif ($script:frameTimer) {
        $script:frameTimer.Stop()
    }
}

# Preserve the existing preference location across the PadRelay rename.
$script:previewSettings = 'HKCU:\Software\Kishi Wi-Fi Receiver'
$preference = Get-ItemProperty -LiteralPath $script:previewSettings -Name ShowModel -ErrorAction SilentlyContinue
Set-ModelVisibility ($null -eq $preference -or $preference.ShowModel -ne 0)
$script:ui.ModelVisibility.Add_Click({
    Set-ModelVisibility (!$script:modelVisible)
    try {
        [void](New-Item -Path $script:previewSettings -Force)
        [void](New-ItemProperty -LiteralPath $script:previewSettings -Name ShowModel -Value ([int]$script:modelVisible) -PropertyType DWord -Force)
    } catch { Add-Activity 'Could not save the model visibility preference.' 'warning' }
})
Build-Chips
$script:address = Get-WindowsAddress
$script:ui.AddressText.Text = $script:address
$script:ui.RestartButton.IsEnabled = $false
Update-ModeVisuals
Update-Controls
Reset-Input
Set-Status 'Stopped' '#8A9A97'
Set-PairingStatus 'Receiver is not listening' '#7F9491'

$script:ui.StartButton.Add_Click({
    if ($script:running) { Stop-Receiver } else { Start-Receiver }
})
$script:ui.RestartButton.Add_Click({ Restart-Receiver })
$script:ui.GamepadButton.Add_Click({ Set-Mode 'gamepad' })
$script:ui.MonitorButton.Add_Click({ Set-Mode 'monitor' })
$script:ui.QrButton.Add_Click({ $script:ui.QrPopup.IsOpen = $true })
$script:ui.CopyButton.Add_Click({
    if ($script:address -ne 'Unavailable') {
        try {
            [Windows.Clipboard]::SetText($script:address)
            Add-Activity ('Copied ' + $script:address + ' to the clipboard.') 'info'
        } catch {
            Add-Activity 'Could not access the clipboard.' 'warning'
        }
    }
})
$script:ui.ClearButton.Add_Click({
    $script:ui.ActivityBox.Document.Blocks.Clear()
})

$timer = [Windows.Threading.DispatcherTimer]::new()
$timer.Interval = [TimeSpan]::FromMilliseconds(100)
$timer.Add_Tick({ Read-ReceiverLog })
$timer.Start()

$window.Add_SourceInitialized({
    try {
        $helper = [Windows.Interop.WindowInteropHelper]::new($window)
        [PadRelayDarkTitle]::Apply($helper.Handle)
    } catch {}
})

$window.Add_Closed({
    $timer.Stop()
    if ($script:frameTimer) { $script:frameTimer.Stop() }
    Stop-Receiver $true
})

$window.Add_Loaded({
    Start-Receiver
})

try {
    if ($StartMinimized) { $window.WindowState = 'Minimized' }
    [void]$window.ShowDialog()
} finally {
    if ($script:running -or $script:receiver) { Stop-Receiver $true }
}
