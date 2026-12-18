# Stages throwaway demo data and captures the Microsoft Store screenshots on a CI runner (a silent
# desktop): the drive in File Explorer, the Syncs & Backups view and the Packs card. Nothing here is
# real data, no account is used and nothing is bought. Run from the repository root.
param([Parameter(Mandatory)][string]$Bin, [string]$Out = 'shots')
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing, System.Windows.Forms
$Bin = (Resolve-Path $Bin).Path
New-Item -ItemType Directory -Force $Out | Out-Null
$Out = (Resolve-Path $Out).Path
$Debug = Join-Path (Split-Path $Out) 'shots-debug'; New-Item -ItemType Directory -Force $Debug | Out-Null
$esl = Join-Path $Bin 'esl.exe'
$gui = Join-Path $Bin 'EnterSpaceLight.exe'

Add-Type @'
using System; using System.Runtime.InteropServices;
public static class Win {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct DEVMODE {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
    public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra; public int dmFields;
    public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
    public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
    public short dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
  }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool EnumDisplaySettingsW(string dev, int mode, ref DEVMODE dm);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int ChangeDisplaySettingsW(ref DEVMODE dm, int flags);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern IntPtr FindWindow(string cls, string title);
  [DllImport("shell32.dll")] public static extern UIntPtr SHAppBarMessage(uint msg, ref APPBARDATA d);
  [StructLayout(LayoutKind.Sequential)] public struct APPBARDATA { public uint cbSize; public IntPtr hWnd; public uint uCallbackMessage, uEdge; public int l, t, r, b; public IntPtr lParam; }
}
'@

function Log($m) { Write-Host "== $m" }

# --- the screen: 1920x1080 (the runner's virtual display lists it, but only for \\.\DISPLAY1) ---
$dm = New-Object Win+DEVMODE; $dm.dmSize = 220
[void][Win]::EnumDisplaySettingsW('\\.\DISPLAY1', -1, [ref]$dm)
$dm.dmPelsWidth = 1920; $dm.dmPelsHeight = 1080; $dm.dmFields = 0x180000
Log ("set display: " + [Win]::ChangeDisplaySettingsW([ref]$dm, 0))
Start-Sleep 3
$screen = [Windows.Forms.Screen]::PrimaryScreen.Bounds
Log "screen $($screen.Width)x$($screen.Height)"
if ($screen.Width -lt 1366) { throw 'the screen is too small for Store screenshots' }

# --- taskbar out of the way ---
$ab = New-Object Win+APPBARDATA; $ab.cbSize = [Runtime.InteropServices.Marshal]::SizeOf($ab)
$ab.hWnd = [Win]::FindWindow('Shell_TrayWnd', $null); $ab.lParam = [IntPtr]1
[void][Win]::SHAppBarMessage(0xA, [ref]$ab)

function Capture($name, $dir = $Out) {
  [void][Win]::SetCursorPos($screen.Width - 40, [int]($screen.Height / 2))
  Start-Sleep -Milliseconds 700
  $bmp = New-Object Drawing.Bitmap $screen.Width, $screen.Height
  $g = [Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($screen.Location, [Drawing.Point]::Empty, $screen.Size)
  $g.Dispose()
  $bmp.Save((Join-Path $dir $name), [Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  Log "captured $name"
}

# --- demo data: neutral names, generated pictures (blue, teal, violet, green), plain text ---
function Picture($path, $w, $h, $c1, $c2, $seed) {
  New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
  $bmp = New-Object Drawing.Bitmap $w, $h
  $g = [Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'
  $rect = New-Object Drawing.Rectangle 0, 0, $w, $h
  $br = New-Object Drawing.Drawing2D.LinearGradientBrush $rect, $c1, $c2, 90
  $g.FillRectangle($br, $rect)
  $rnd = New-Object Random $seed
  $g.FillEllipse((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(200, 240, 246, 255))), [int]($w * (0.15 + 0.6 * $rnd.NextDouble())), [int]($h * 0.12), [int]($h * 0.16), [int]($h * 0.16))
  foreach ($k in 0..2) {
    $shade = [Drawing.Color]::FromArgb(255, [int](20 + $k * 18), [int](50 + $k * 25), [int](80 + $k * 20))
    $pts = @(); $pts += New-Object Drawing.Point 0, $h
    $x = 0; while ($x -le $w + 80) { $pts += New-Object Drawing.Point $x, ([int]($h * (0.55 + 0.12 * $k) - $rnd.Next(0, [int]($h * 0.2)))); $x += [int]($w / 5) }
    $pts += New-Object Drawing.Point $w, $h
    $g.FillPolygon((New-Object Drawing.SolidBrush $shade), [Drawing.Point[]]$pts)
  }
  $g.Dispose()
  $bmp.Save($path, [Drawing.Imaging.ImageFormat]::Jpeg); $bmp.Dispose()
}
function Text($path, $body, $daysAgo) {
  New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
  Set-Content -LiteralPath $path -Value $body
  (Get-Item -LiteralPath $path).LastWriteTime = (Get-Date).AddDays(-$daysAgo).AddMinutes(-(Get-Random -Max 600))
}
$C = [Drawing.Color]
$pics = 'C:\Users\Public\Pictures'
$palette = @(
  @('Lake morning', $C::FromArgb(40, 90, 170), $C::FromArgb(150, 205, 235)), @('Harbour', $C::FromArgb(20, 70, 120), $C::FromArgb(120, 190, 220)),
  @('Pine ridge', $C::FromArgb(25, 100, 100), $C::FromArgb(140, 215, 205)), @('Evening walk', $C::FromArgb(70, 50, 140), $C::FromArgb(170, 150, 225)),
  @('Meadow', $C::FromArgb(40, 120, 80), $C::FromArgb(170, 225, 200)), @('City lights', $C::FromArgb(25, 35, 90), $C::FromArgb(100, 130, 200)),
  @('Foggy hills', $C::FromArgb(70, 100, 130), $C::FromArgb(205, 220, 235)), @('Quiet bay', $C::FromArgb(30, 110, 150), $C::FromArgb(160, 220, 240)),
  @('Snow path', $C::FromArgb(90, 120, 170), $C::FromArgb(225, 235, 250)), @('River bend', $C::FromArgb(20, 90, 110), $C::FromArgb(130, 200, 200)))
$n = 0
foreach ($p in $palette) {
  $n++
  Picture (Join-Path $pics ("$($p[0]).jpg")) 1600 1000 $p[1] $p[2] $n
  (Get-Item (Join-Path $pics "$($p[0]).jpg")).LastWriteTime = (Get-Date).AddDays(-3 * $n)
}
$docs = 'C:\Users\Public\Documents'
Text "$docs\Household budget 2026.csv" "Month,Income,Spending`nJan,3200,2410`nFeb,3200,2288`nMar,3200,2530" 9
Text "$docs\Meeting notes.txt" "Agenda`n- Review the schedule`n- Confirm the venue`n- Assign follow-ups" 4
Text "$docs\Travel checklist.txt" "Passport`nChargers`nTickets`nMap" 15
Text "$docs\Recipe collection.md" "# Recipes`n- Tomato soup`n- Garden salad`n- Rice bowls" 22
Text "$docs\Letter to landlord.txt" "Dear neighbour, this is a sample letter for the demo." 31
Text "$docs\Reading list.md" "# Reading`n1. A novel`n2. A field guide`n3. An atlas" 6
$proj = 'C:\Users\Public\Projects'
Text "$proj\Garden planner\plan.md" "# Garden planner`nBeds, paths and a compost corner." 12
Text "$proj\Garden planner\plants.csv" "Name,Bed`nBasil,1`nMint,2`nChives,2" 12
Text "$proj\Website\index.html" "<html><body>Hello</body></html>" 5
Text "$proj\Website\notes.txt" "Colour palette: blue, teal, white." 5
Text "$proj\Photo book\outline.md" "# Photo book`nChapters by season." 18
$cloud = 'C:\Demo\Cloud'
# What is already on the cloud storage when the drive first appears (the sync jobs add more later)
Text "$cloud\Welcome.txt" "Your cloud drive." 40
Text "$cloud\Household budget 2026.csv" "Month,Income,Spending`nJan,3200,2410`nFeb,3200,2288" 9
Text "$cloud\Meeting notes.txt" "Agenda`n- Review the schedule`n- Confirm the venue" 3
Text "$cloud\Reading list.md" "# Reading`n1. A novel`n2. A field guide" 6
Text "$cloud\Packing checklist.txt" "Passport`nChargers`nTickets" 14
Text "$cloud\Recipe collection.md" "# Recipes`n- Tomato soup`n- Garden salad" 21
Text "$cloud\Receipts 2026.csv" "Date,Shop,Amount`n2026-02-03,Market,18.40" 30
Text "$cloud\Archive\2025 taxes.csv" "Item,Amount`nSample,1" 200
Text "$cloud\Archive\Old notes.txt" "Notes from last year." 260
Text "$cloud\Documents\Lease agreement.txt" "Sample document." 75
Text "$cloud\Documents\Insurance summary.txt" "Sample document." 52
Text "$cloud\Work\Quarterly plan.md" "# Plan`nGoals for the quarter." 8
Text "$cloud\Work\Team contacts.csv" "Name,Role`nSam,Lead`nRiley,Design" 11
Text "$cloud\Music\Playlist ideas.txt" "Quiet mornings`nLong drives" 17
Text "$cloud\Shared\Trip itinerary.md" "# Itinerary`nDay 1: arrive." 5
$k = 0
foreach ($p in $palette[0..3]) { $k++; Picture "$cloud\Photos\Holiday\$($p[0]).jpg" 1600 1000 $p[1] $p[2] (20 + $k) }
foreach ($p in $palette[4..6]) { $k++; Picture "$cloud\Photos\Family\$($p[0]).jpg" 1600 1000 $p[1] $p[2] (20 + $k) }
Picture "$cloud\Wallpaper.jpg" 1920 1080 $palette[5][1] $palette[5][2] 50
$cloudFiles = (Get-ChildItem $cloud -Recurse -File | Measure-Object).Count
Log "staged $cloudFiles cloud files"
New-Item -ItemType Directory -Force 'C:\Demo\Backups' | Out-Null
Set-Content 'C:\Demo\Backups\.keep' ''

# --- rclone.conf and settings.json (what the app reads at start; the drive and the jobs are
# there before first start, as for an existing user) ---
$conf = Join-Path $env:APPDATA 'rclone'
New-Item -ItemType Directory -Force $conf | Out-Null
Set-Content (Join-Path $conf 'rclone.conf') "[cloud]`ntype = alias`nremote = $cloud`n"
$settings = [ordered]@{
  version = 1
  mounts  = @([ordered]@{ id = 'a1b2c3d4e5f6'; name = 'My Cloud'; remote = 'cloud:'; mountPoint = ''; autoMount = $true; readOnly = $false })
  jobs    = @(
    [ordered]@{ id = 'b1c2d3e4f5a6'; name = 'Documents backup'; kind = 'sync'; enabled = $true; source = $docs; dest = 'C:\Demo\Backups\Documents'; triggers = @{ daily = '21:00' }; filters = @()
      backup = [ordered]@{ id = '3F2A9C1E-6B7D-4E58-9A10-5C4D7E8F2B31'; template = 'folder'; namespace = 'Documents'; retentionDays = 90; created = (Get-Date).AddDays(-14).ToString('o') } },
    [ordered]@{ id = 'c1d2e3f4a5b6'; name = 'Photos to My Cloud'; kind = 'copy'; enabled = $true; source = $pics; dest = 'cloud:Photos'; triggers = @{ every = '6h' }; filters = @() },
    [ordered]@{ id = 'e1f2a3b4c5d6'; name = 'Pictures to backup disk'; kind = 'copy'; enabled = $true; source = $pics; dest = 'C:\Demo\Backups\Pictures'; triggers = @{ every = '12h' }; filters = @() },
    [ordered]@{ id = 'd1e2f3a4b5c6'; name = 'Projects mirror'; kind = 'sync'; enabled = $true; source = $proj; dest = 'cloud:Projects'; triggers = @{ daily = '08:30' }; filters = @() })
  prefs   = [ordered]@{}
}
$cfgDir = Join-Path $env:APPDATA 'EnterSpaceLight'
New-Item -ItemType Directory -Force $cfgDir | Out-Null
$settings | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $cfgDir 'settings.json')

# --- start the app the way sign-in does (tray, no window) ---
Start-Process $gui -ArgumentList 'run'
$ok = $false
foreach ($t in 1..40) { Start-Sleep 1; & $esl status *> $null; if ($LASTEXITCODE -eq 0) { $ok = $true; break } }
if (-not $ok) { throw 'the app did not start' }
$st = & $esl status --json | ConvertFrom-Json
Log ("drive: " + ($st.mounts | ForEach-Object { "$($_.name) $($_.state.status) $($_.state.mountPoint) $($_.state.error)" }))
foreach ($t in 1..60) {
  $st = & $esl status --json | ConvertFrom-Json
  if (($st.mounts | Where-Object { $_.state.status -eq 'mounted' }).Count -ge 1) { break }
  Start-Sleep 2
}
foreach ($j in 'Documents backup', 'Photos to My Cloud', 'Pictures to backup disk', 'Projects mirror') { & $esl sync $j }
foreach ($t in 1..90) {
  $st = & $esl status --json | ConvertFrom-Json
  $done = @($st.jobs | Where-Object { $_.state.last -and -not $_.state.running }).Count
  if ($done -ge 4) { break }
  Start-Sleep 2
}
& $esl status
$drive = ($st.mounts | Select-Object -First 1).state.mountPoint
Log "drive at $drive"
if ($drive.Length -eq 2) { $drive += '\' }
# Open every file once so Explorer shows them as on this PC (and can draw thumbnails)
Get-ChildItem $drive -Recurse -File | ForEach-Object { [void][IO.File]::ReadAllBytes($_.FullName) }
Start-Sleep 3
Get-ChildItem $drive -Recurse | ForEach-Object { Log ("  " + $_.FullName + " " + $_.Attributes) }

# --- blue folder icon for Explorer (Windows draws folders yellow; this is the demo machine's own
# shell setting, nothing in the app) ---
$icoPng = Join-Path $env:TEMP 'folder.png'
$bmp = New-Object Drawing.Bitmap 256, 256
$g = [Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'
$g.FillPath((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(255, 36, 99, 190))), (& {
  $gp = New-Object Drawing.Drawing2D.GraphicsPath
  $gp.AddPolygon([Drawing.Point[]]@((New-Object Drawing.Point 20, 60), (New-Object Drawing.Point 100, 60), (New-Object Drawing.Point 120, 84), (New-Object Drawing.Point 236, 84), (New-Object Drawing.Point 236, 210), (New-Object Drawing.Point 20, 210))); $gp }))
$front = New-Object Drawing.Rectangle 20, 108, 216, 112
$g.FillRectangle((New-Object Drawing.Drawing2D.LinearGradientBrush $front, ([Drawing.Color]::FromArgb(255, 120, 185, 245)), ([Drawing.Color]::FromArgb(255, 60, 140, 225)), 90), $front)
$g.Dispose()
$ms = New-Object IO.MemoryStream; $bmp.Save($ms, [Drawing.Imaging.ImageFormat]::Png); $png = $ms.ToArray(); $bmp.Dispose()
$ico = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter $ico
$w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]1); $w.Write([byte]0); $w.Write([byte]0); $w.Write([byte]0); $w.Write([byte]0)
$w.Write([uint16]1); $w.Write([uint16]32); $w.Write([uint32]$png.Length); $w.Write([uint32]22); $w.Write($png); $w.Flush()
$icoPath = 'C:\Demo\folder.ico'; [IO.File]::WriteAllBytes($icoPath, $ico.ToArray())
$k = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons'
New-Item -Force $k | Out-Null
foreach ($n in '3', '4') { New-ItemProperty -Force -Path $k -Name $n -Value "$icoPath,0" -PropertyType String | Out-Null }
Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
Start-Sleep 8
ie4uinit.exe -show
$ab.hWnd = [Win]::FindWindow('Shell_TrayWnd', $null)
[void][Win]::SHAppBarMessage(0xA, [ref]$ab)

# --- shot 1: the drive in File Explorer ---
Start-Process explorer.exe $drive
Start-Sleep 6
$shell = New-Object -ComObject Shell.Application
$win = $shell.Windows() | Where-Object { $_.Name -eq 'File Explorer' } | Select-Object -Last 1
if ($win) { [void][Win]::ShowWindow([IntPtr]$win.HWND, 3); [void][Win]::SetForegroundWindow([IntPtr]$win.HWND) }
Start-Sleep 4
Capture '01-drives-in-file-explorer.png'
# Status column: right-click a header, More..., tick Status (Windows PowerShell has UI Automation)
$ui = @'
param([int]$hwnd, $dbg)
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class M { [DllImport("user32.dll")] public static extern void mouse_event(int f, int x, int y, int d, int e); [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y); }
"@
$A = [Windows.Automation.AutomationElement]
$root = $A::FromHandle([IntPtr][int]$hwnd)
function Find($scope, $type, $name) {
  $c = New-Object Windows.Automation.AndCondition((New-Object Windows.Automation.PropertyCondition($A::ControlTypeProperty, $type)), (New-Object Windows.Automation.PropertyCondition($A::NameProperty, $name)))
  $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $c)
}
$hdr = Find $root ([Windows.Automation.ControlType]::SplitButton) 'Date modified'
if (-not $hdr) { 'no header; elements: ' + ((($root.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -match 'modified|Name|Type' } | ForEach-Object { $_.Current.ControlType.ProgrammaticName + ':' + $_.Current.Name }) | Select-Object -First 15) -join ' | '); return }
$r = $hdr.Current.BoundingRectangle
[M]::SetCursorPos([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2)); Start-Sleep -Milliseconds 300
[M]::mouse_event(8, 0, 0, 0, 0); [M]::mouse_event(16, 0, 0, 0, 0); Start-Sleep 2
$desk = $A::RootElement
$items = $desk.FindAll([Windows.Automation.TreeScope]::Descendants, (New-Object Windows.Automation.PropertyCondition($A::ControlTypeProperty, [Windows.Automation.ControlType]::MenuItem)))
'menu: ' + (($items | ForEach-Object { $_.Current.Name }) -join ' | ')
$more = $items | Where-Object { $_.Current.Name -like 'More*' } | Select-Object -First 1
$status = $items | Where-Object { $_.Current.Name -eq 'Status' } | Select-Object -First 1
if ($status) { $status.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke(); 'status via menu'; return }
if ($more) {
  $more.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke(); Start-Sleep 3
  $dlg = $desk.FindFirst([Windows.Automation.TreeScope]::Children, (New-Object Windows.Automation.PropertyCondition($A::NameProperty, 'Choose Details')))
  if (-not $dlg) { 'no details dialog'; return }
  $cb = Find $dlg ([Windows.Automation.ControlType]::CheckBox) 'Status'
  if ($cb) { $cb.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle(); 'status ticked' } else { 'no status checkbox' }
  $ok = Find $dlg ([Windows.Automation.ControlType]::Button) 'OK'
  if ($ok) { $ok.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
}
'@
if ($win) {
  Set-Content "$env:TEMP\col.ps1" $ui
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\col.ps1" ([int]$win.HWND) $Debug 2>&1 | ForEach-Object { Log "columns: $_" }
  Start-Sleep 2
  Capture 'explorer-with-columns.png' $Debug
  Capture '01-drives-in-file-explorer.png' $Debug
}
if ($win) { try { $win.Navigate("${drive}Photos"); Start-Sleep 5; $win.Document.CurrentViewMode = 5; Start-Sleep 6; Capture 'explorer-photos.png' $Debug } catch { Log "photos view: $_" } }
if ($win) { try { $win.Quit() } catch {} }
Get-Process explorer -ErrorAction SilentlyContinue | Out-Null

# --- shots 2 and 3: the app window ---
$edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $edge) { throw 'no Edge' }
$url = & {
  $api = Get-Content (Join-Path $env:LOCALAPPDATA 'EnterSpaceLight\api.json') | ConvertFrom-Json
  $r = Invoke-RestMethod -Method Post -Uri "$($api.url)/api/login-code" -Headers @{ Authorization = "Bearer $($api.token)"; 'X-ESL' = '1' }
  "$($r.url)/login?code=$($r.code)"
}
Start-Process $edge -ArgumentList "--app=$url", '--remote-debugging-port=9222', '--user-data-dir=C:\Demo\edge-profile', '--no-first-run', '--no-default-browser-check', '--force-device-scale-factor=1.25', '--window-position=0,0', "--window-size=$($screen.Width),$($screen.Height)"
Start-Sleep 8
$ew = Get-Process msedge -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
if ($ew) { [void][Win]::ShowWindow($ew.MainWindowHandle, 3); [void][Win]::SetForegroundWindow($ew.MainWindowHandle) } else { Log 'no Edge window' }
Start-Sleep 2
npm install --no-save --prefix "$env:RUNNER_TEMP/pw" playwright-core | Out-Null
$env:NODE_PATH = "$env:RUNNER_TEMP/pw/node_modules"
$mjs = Join-Path $PSScriptRoot 'store-screenshots.mjs'
Copy-Item $mjs "$env:RUNNER_TEMP/pw/ui.mjs"
Push-Location "$env:RUNNER_TEMP/pw"
try {
  node ui.mjs syncs; if ($LASTEXITCODE) { throw 'syncs view' }
  Start-Sleep 2; Capture '02-syncs-and-backups.png'
  node ui.mjs packs; if ($LASTEXITCODE) { throw 'packs view' }
  Start-Sleep 2; Capture '03-optional-packs.png'
} finally { Pop-Location }
Get-ChildItem $Out | Format-Table Name, Length
