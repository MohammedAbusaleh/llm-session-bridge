<#
  Claude Accounts - tray app for Claude Session Bridge.
  Right-click the tray icon to switch accounts, save the signed-in account, or open Claude.
  It also links any new account folder, which is the job the background watcher used to do.
  All real work is done by ClaudeSessionBridge.ps1 (next to this file), run hidden.
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

# one tray icon per Windows user
$mutexName = 'Local\ClaudeSessionBridgeTray' + $(if ($env:CSB_HOME) { '-' + [Math]::Abs($env:CSB_HOME.GetHashCode()) } else { '' })
$script:mutex = New-Object System.Threading.Mutex($false, $mutexName)
if (-not $script:mutex.WaitOne(0)) { exit }

$BridgeHome = if ($env:CSB_HOME) { $env:CSB_HOME } else { Join-Path $env:LOCALAPPDATA 'ClaudeSessionBridge' }
$Main       = Join-Path $PSScriptRoot 'ClaudeSessionBridge.ps1'
$Profiles   = Join-Path $BridgeHome 'accounts'
$PsExe      = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$GuidRx     = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

# ------------------------------------------------------------------ reading state (cheap, no side effects)
# Load the bridge script's functions (it returns before running any command in library mode), so the tray
# and the bridge always agree on which saved entry is current.
$env:CSB_LIBRARY = '1'
. $Main
Remove-Item Env:CSB_LIBRARY
$ErrorActionPreference = 'Stop'

function Get-CurrentUuid { try { Get-CurrentAccountUuid } catch { $null } }
function Get-Saved { @(try { Get-SavedAccounts | Sort-Object Name } catch { }) }
function Get-Current { try { Get-CurrentProfile } catch { $null } }

# ------------------------------------------------------------------ running the bridge script hidden
$script:job = $null

function Start-Bridge([string[]]$BridgeArgs, [string]$BusyText, [scriptblock]$OnDone, $Ctx) {
    if ($script:job) { Show-Tip 'Claude' 'Still working on the last request...' 'Warning'; return }
    $quoted = ($BridgeArgs | ForEach-Object { '"' + ($_ -replace '"', '') + '"' }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $PsExe
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Main`" $quoted"
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $script:job = @{ Proc = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync(); OnDone = $OnDone; Ctx = $Ctx }
    $script:tray.Text = "Claude Accounts - $BusyText"
}

function Clear-Ansi([string]$s) { ($s -replace ([string][char]27 + '\[[\d;]*m'), '').Trim() }

function Watch-Job {
    if (-not $script:job -or -not $script:job.Proc.HasExited) { return }
    $j = $script:job; $script:job = $null
    $out = Clear-Ansi $j.Out.Result; $err = Clear-Ansi $j.Err.Result
    $ok = $j.Proc.ExitCode -eq 0
    Update-Tooltip
    if ($j.OnDone) { & $j.OnDone $ok $out $err $j.Ctx }
}

# ------------------------------------------------------------------ UI
function Show-Tip([string]$Title, [string]$Text, [string]$Kind = 'Info', [string]$Badge) {
    $script:pendingNudge = $null   # a click on this tip is not a connector choice
    # Windows notification as "Claude Accounts" with the account's badge; old-style balloon if that's unavailable
    if (Show-Toast $Title $Text $Badge $null 'status') { return }
    $script:tray.ShowBalloonTip(3000, $Title, $Text, [System.Windows.Forms.ToolTipIcon]::$Kind)
}

# ------------------------------------------------------------------ connector nudges (opt-in, once per connector)
$script:pendingNudge = $null
$script:nudgeAt = $null
$script:askedThisRun = @{}

# When the account we just left has a connector the new one doesn't, offer to make it available everywhere.
function Get-NudgeFor([string]$Prev, [string]$Now) {
    if (-not $Prev -or -not $Now -or $Prev -eq $Now) { return $null }
    $nowC = Get-AccountConnectors $Now
    $prevC = Get-AccountConnectors $Prev
    if (-not $nowC -or -not $nowC.observed -or -not $prevC) { return $null }   # don't guess about an account we haven't seen in use
    $pc = Get-PcWideMcpUrls; $choices = Get-ConnectorChoices
    $nowUrls = @($nowC.items | ForEach-Object { Get-NormalUrl $_.url })
    foreach ($i in @($prevC.items)) {
        $k = Get-NormalUrl $i.url
        if ($pc.Contains($k) -or $nowUrls -contains $k -or $choices.$k -or $script:askedThisRun[$k]) { continue }
        return [pscustomobject]@{ Name = $i.name; Url = $i.url; From = $Prev }
    }
    $null
}

function Show-Nudge($n) {
    $script:askedThisRun[(Get-NormalUrl $n.Url)] = $true
    $u = [uri]::EscapeDataString($n.Url)
    $keep = "Keep in $($n.From)"; if ($keep.Length -gt 28) { $keep = 'Keep it there' }
    $shown = Show-Toast "$($n.Name) is only in $($n.From)" "Add it to all your accounts' Code tab, or keep it just there (good for work tools)." $n.From @(
        @{ Text = 'Add to all accounts'; Link = "claudeaccounts:share?u=$u" },
        @{ Text = $keep; Link = "claudeaccounts:keep?u=$u" },
        @{ Text = 'Not now' }
    ) 'connector' -Long
    if ($shown) { return }
    $script:tray.ShowBalloonTip(10000, "$($n.Name) is only connected in $($n.From)",
        "Click to choose whether to make it available in all your accounts, or keep it there.", [System.Windows.Forms.ToolTipIcon]::Info)
    $script:pendingNudge = $n   # set after showing, so the BalloonTipClicked handler knows what this tip was about
}

# The choice window: share everywhere / keep in its account / ask later.
function Show-ConnectorChoice($n) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Claude Accounts - connector'; $f.StartPosition = 'CenterScreen'; $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.TopMost = $true; $f.ClientSize = New-Object System.Drawing.Size(460, 210)
    $f.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point(18, 16); $lbl.Size = New-Object System.Drawing.Size(424, 110)
    $where = if ($n.From) { "is connected only in $($n.From)" } else { 'is connected in only one account' }
    $lbl.Text = "$($n.Name) $where. Connectors added on claude.ai stay with that account.`n`n" +
        "You can also add $($n.Name) once on this PC. Then it's there in every account's Code tab, and you sign in to $($n.Name) the first time you use it. (The Chat tab keeps each account's own connectors.)`n`n" +
        "Keep it where it is if it's only meant for that account, for example a work tool."
    $f.Controls.Add($lbl)
    $mk = { param($text, $x, $w, $result) $b = New-Object System.Windows.Forms.Button; $b.Text = $text; $b.Location = New-Object System.Drawing.Point($x, 160); $b.Size = New-Object System.Drawing.Size($w, 32); $b.DialogResult = $result; $f.Controls.Add($b); $b }
    $share = & $mk 'Add to all accounts' 18 150 ([System.Windows.Forms.DialogResult]::Yes)
    $keepText = if ($n.From) { "Keep only in $($n.From)" } else { 'Keep it as is' }
    if ($keepText.Length -gt 26) { $keepText = 'Keep it in that account' }
    [void](& $mk $keepText 176 170 ([System.Windows.Forms.DialogResult]::No))
    $later = & $mk 'Ask later' 354 88 ([System.Windows.Forms.DialogResult]::Cancel)
    $f.AcceptButton = $share; $f.CancelButton = $later
    $r = $f.ShowDialog(); $f.Dispose()
    if ($r -eq [System.Windows.Forms.DialogResult]::Yes) {
        Start-Bridge @('share-connector', $n.Name, $n.Url) "adding $($n.Name)..." {
            param($ok, $out, $err, $nm)
            if ($ok) { Show-Tip "$nm is in every account now" "In a Code session, type /mcp and sign in to $nm once." }
            else { Show-Tip "Couldn't add $nm" (Get-FirstError $err $out) 'Error' }
        } $n.Name
    } elseif ($r -eq [System.Windows.Forms.DialogResult]::No) {
        try { Set-ConnectorChoice $n.Url 'keep'; Show-Tip 'Got it' "$($n.Name) stays in its own account. You won't be asked again." } catch {}
    }
}

# Learn which connectors the current account uses: sessions active since this organization became current.
function Update-CurrentConnectors {
    $c = Get-Current
    if (-not $c) { return }
    $since = 0
    $samples = @(try { Get-UsageSamples } catch { })
    for ($i = $samples.Count - 1; $i -ge 0 -and $samples[$i].org -eq $c.OrgUuid; $i--) { $since = [double]$samples[$i].t }
    $st = Read-Json $StateFile
    if ($st -and $st.name -eq $c.Name) { $since = [math]::Max($since, [double]$st.at) }
    if ($since -le 0) { return }
    [void](Update-AccountConnectors $c.Name $since)
}

function Get-LastLine([string]$s) { ($s -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) }

function Get-FirstError([string]$err, [string]$out) {
    $line = ($err -split "`r?`n" | Where-Object { $_.Trim() -and $_ -notmatch '^\s*(At |\+|CategoryInfo|FullyQualifiedErrorId)' } | Select-Object -First 1)
    if (-not $line) { $line = Get-LastLine $out }
    if (-not $line) { $line = 'Something went wrong. See bridge.log in ' + $BridgeHome }
    $line
}

# Account badges (New-AvatarBitmap) and notifications (Show-Toast) come from the bridge script.
$script:iconFor = $null
function Set-TrayIcon($Acct) {
    $key = if ($Acct) { $Acct.Name } else { '' }
    if ($script:iconFor -eq $key -and $script:tray.Icon) { return }
    $script:iconFor = $key
    if ($Acct) {
        $bmp = New-AvatarBitmap $Acct.Name 32
        $script:tray.Icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    } else { $script:tray.Icon = $script:appIcon }
}

# ------------------------------------------------------------------ "show on taskbar" (Windows 11 keeps this per program)
function Get-PinEntry {
    Get-ChildItem 'HKCU:\Control Panel\NotifyIconSettings' -EA SilentlyContinue | Where-Object {
        (Get-ItemProperty $_.PSPath -EA SilentlyContinue).ExecutablePath -like '*\WindowsPowerShell\v1.0\powershell.exe'
    } | Select-Object -First 1
}
function Get-Pinned { $e = Get-PinEntry; if ($e) { [bool]((Get-ItemProperty $e.PSPath).IsPromoted -eq 1) } else { $null } }
function Set-Pinned([bool]$On) {
    $e = Get-PinEntry
    if (-not $e) { [System.Windows.Forms.MessageBox]::Show("Windows hasn't registered this icon yet. Open Settings > Personalization > Taskbar > Other system tray icons and turn on 'Windows PowerShell'.", 'Claude Accounts') | Out-Null; return }
    Set-ItemProperty $e.PSPath -Name IsPromoted -Value ([int]$On) -Type DWord
}

function Update-Tooltip {
    $c = Get-Current
    $label = if ($c) { $c.Name } elseif (Get-CurrentUuid) { 'not saved yet' } else { 'signed out' }
    $t = "Claude Accounts - $label"
    $script:tray.Text = $t.Substring(0, [Math]::Min(63, $t.Length))
    Set-TrayIcon $c
}

# Did Claude drop to its sign-in page since a given time? (reads the end of Claude's own log)
$ClaudeLog = Join-Path $env:LOCALAPPDATA 'Claude\Logs\main.log'
function Test-SignInPrompted([datetime]$Since) {
    if (-not (Test-Path $ClaudeLog)) { return $false }
    try {
        $fs = [IO.File]::Open($ClaudeLog, 'Open', 'Read', 'ReadWrite,Delete')
        try {
            $len = [Math]::Min(400KB, $fs.Length); [void]$fs.Seek(-$len, 'End')
            $buf = New-Object byte[] $len; [void]$fs.Read($buf, 0, $len)
        } finally { $fs.Close() }
        $text = [Text.Encoding]::UTF8.GetString($buf)
        foreach ($m in [regex]::Matches($text, '(?m)^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) \[info\] \[signin\] window \d+ at the login page')) {
            if ([datetime]$m.Groups[1].Value -ge $Since) { return $true }
        }
    } catch {}
    $false
}

# After a switch, wait for Claude to report which organization it opened in, and say so if it isn't the expected one.
$script:verify = $null
function Test-SwitchResult {
    $v = $script:verify
    if (-not $v) { return }
    if (-not $v.Warned -and (Test-SignInPrompted $v.Started)) {
        # The saved sign-in was already retired by the server (e.g. saved by an older version, or signed out on the web).
        $v.Warned = $true
        Show-Tip "Sign in to $($v.Name) once" "The saved sign-in had expired. Sign in now; it's kept for next time when you switch away." 'Warning' $v.Name
    }
    $live = try { Get-LiveOrg } catch { $null }
    if ($live -and $live.At -gt $v.Since) {
        $script:verify = $null
        Update-Tooltip
        if (-not $v.Org -or $live.Org -eq $v.Org) {
            Show-Tip "You're on $($v.Name)" 'Claude is ready in this account.' 'Info' $v.Name
            $n = try { Get-NudgeFor $v.Prev $v.Name } catch { $null }
            if ($n) { $script:nudgeAt = @{ At = (Get-Date).AddSeconds(8); Nudge = $n } }   # after the "You're on" tip
        }
        else {
            Show-Tip "Claude opened a different organization" ("Pick the $($v.Name) organization in Claude's account menu, then choose 'Update saved sign-in for $($v.Name)' here.") 'Warning'
        }
    } elseif ((Get-Date) -gt $v.Until) { $script:verify = $null }
}

function Invoke-Switch([string]$AccountName) {
    $t = Get-Saved | Where-Object { $_.Name -eq $AccountName } | Select-Object -First 1
    $prev = Get-Current
    try { Update-CurrentConnectors } catch {}   # record the account we're leaving before it's gone
    Start-Bridge @('switch', $AccountName) "switching to $AccountName..." {
        param($ok, $out, $err, $ctx)
        if ($ok) {
            Show-Tip "Switching to $($ctx.Name)" 'Claude is restarting in this account...' 'Info' $ctx.Name
            $script:verify = @{ Name = $ctx.Name; Org = $ctx.Org; Prev = $ctx.Prev; Since = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); Started = (Get-Date).AddSeconds(-1); Until = (Get-Date).AddMinutes(3); Warned = $false }
        }
        else { Show-Tip "Could not switch to $($ctx.Name)" (Get-FirstError $err $out) 'Error' }
    } @{ Name = $AccountName; Org = $t.OrgUuid; Prev = $(if ($prev) { $prev.Name } else { $null }) }
}

function Test-NameOk([string]$n) {
    if ($n -match '^[\w .-]{1,40}$') { return $true }
    [System.Windows.Forms.MessageBox]::Show('Use letters, numbers, spaces, dots or dashes (up to 40).', 'Claude Accounts') | Out-Null
    $false
}

function Invoke-Save([string]$UpdateName) {
    if (-not (Get-CurrentUuid)) { [System.Windows.Forms.MessageBox]::Show('Sign in to an account in Claude first, then save it here.', 'Claude Accounts') | Out-Null; return }
    if ($UpdateName) { $name = $UpdateName }
    else {
        $name = [Microsoft.VisualBasic.Interaction]::InputBox(
            "Name for the account and organization Claude is using now (for example Personal or Team).`n`nIf one login has several organizations, open each one in Claude and save it under its own name.`n`nClaude restarts once while it's saved.",
            'Save current account', '').Trim()
        if (-not $name -or -not (Test-NameOk $name)) { return }
        if (Get-Saved | Where-Object { $_.Name -eq $name }) {
            $r = [System.Windows.Forms.MessageBox]::Show("'$name' is already saved. Replace it with what Claude is using now?", 'Claude Accounts', 'YesNo', 'Warning')
            if ($r -ne 'Yes') { return }
        }
    }
    Start-Bridge @('save', $name) "saving $name..." {
        param($ok, $out, $err, $n)
        if ($ok) { Show-Tip 'Account saved' "Click this icon to switch to $n any time." }
        else { Show-Tip 'Could not save the account' (Get-FirstError $err $out) 'Error' }
    } $name
}

function Invoke-Rename([string]$Old) {
    $new = [Microsoft.VisualBasic.Interaction]::InputBox("New name for '$Old':", 'Rename saved account', $Old).Trim()
    if (-not $new -or $new -eq $Old -or -not (Test-NameOk $new)) { return }
    Start-Bridge @('rename', $Old, $new) "renaming $Old..." { param($ok, $out, $err) if (-not $ok) { Show-Tip 'Could not rename it' (Get-FirstError $err $out) 'Error' } }
}

function Invoke-Forget([string]$AccountName) {
    $r = [System.Windows.Forms.MessageBox]::Show("Remove the saved sign-in for '$AccountName'?`n`nYour sessions are not affected. You'll need to sign in to that account again to save it.", 'Claude Accounts', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    Start-Bridge @('forget', $AccountName) "removing $AccountName..." { param($ok, $out, $err) if (-not $ok) { Show-Tip 'Could not remove it' (Get-FirstError $err $out) 'Error' } }
}

function Open-Claude {
    $app = Get-StartApps -EA SilentlyContinue | Where-Object { $_.Name -eq 'Claude' } | Select-Object -First 1
    if ($app) { Start-Process "shell:AppsFolder\$($app.AppID)" }
}

function Add-Item($Items, [string]$Text, [scriptblock]$OnClick, [bool]$Enabled = $true) {
    $i = New-Object System.Windows.Forms.ToolStripMenuItem($Text)
    $i.Enabled = $Enabled
    if ($OnClick) { $i.add_Click($OnClick) }
    [void]$Items.Add($i)
    $i
}

function Build-Menu {
    $m = $script:menu
    $m.Items.Clear()
    $busy = [bool]$script:job
    $cur = Get-CurrentUuid
    $saved = @(Get-Saved)
    $current = Get-Current

    $head = if ($busy) { 'Working...' } elseif ($current) { "Signed in as $($current.Name)" } elseif ($cur) { 'This account/organization is not saved yet' } else { 'Not signed in' }
    $h = Add-Item $m.Items $head $null $false
    $h.Font = New-Object System.Drawing.Font($h.Font, [System.Drawing.FontStyle]::Bold)
    [void]$m.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    if (-not $saved) { [void](Add-Item $m.Items 'No saved accounts yet' $null $false) }
    foreach ($a in $saved) {
        $it = Add-Item $m.Items $a.Name {
            $n = $this.Tag
            $c = Get-Current
            if ($c -and $c.Name -eq $n) { Open-Claude } else { Invoke-Switch $n }
        } (-not $busy)
        $it.Tag = $a.Name
        $it.Image = New-AvatarBitmap $a.Name 16
        if ($current -and $a.Name -eq $current.Name) {
            $it.Font = New-Object System.Drawing.Font($it.Font, [System.Drawing.FontStyle]::Bold)
            $it.Text = "$($a.Name)   (current)"
        }
    }
    [void]$m.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    [void](Add-Item $m.Items 'Save current account as...' { Invoke-Save } (-not $busy -and [bool]$cur))
    if ($current) {
        $u = Add-Item $m.Items "Update saved sign-in for $($current.Name)" { Invoke-Save $this.Tag } (-not $busy)
        $u.Tag = $current.Name
    }
    if ($saved) {
        $rn = Add-Item $m.Items 'Rename saved account' $null (-not $busy)
        foreach ($a in $saved) { $x = Add-Item $rn.DropDownItems $a.Name { Invoke-Rename $this.Tag }; $x.Tag = $a.Name }
        $rm = Add-Item $m.Items 'Remove saved account' $null (-not $busy)
        foreach ($a in $saved) { $x = Add-Item $rm.DropDownItems $a.Name { Invoke-Forget $this.Tag }; $x.Tag = $a.Name }
    }
    [void]$m.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

    # Connectors: where each one is available, and a way to change that
    $cm = Add-Item $m.Items 'Connectors' $null $true
    $overview = @(try { Get-ConnectorOverview } catch { })
    if (-not $overview) { [void](Add-Item $cm.DropDownItems 'None seen yet (they appear as you use each account)' $null $false) }
    foreach ($c in $overview) {
        if ($c.PcWide) { $x = Add-Item $cm.DropDownItems "$($c.Name)  -  in all accounts" $null $false; $x.Checked = $true; continue }
        $label = if ($c.Choice -eq 'keep') { "$($c.Name)  -  kept in $($c.Accounts -join ', ')" } else { "$($c.Name)  -  only in $($c.Accounts -join ', ')..." }
        $x = Add-Item $cm.DropDownItems $label { Show-ConnectorChoice $this.Tag } (-not $busy)
        $x.Tag = [pscustomobject]@{ Name = $c.Name; Url = $c.Url; From = $(if ($c.Accounts.Count -eq 1) { $c.Accounts[0] } else { $null }) }
    }
    [void]$m.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void](Add-Item $m.Items 'Open Claude' { Open-Claude })
    [void](Add-Item $m.Items 'Session sharing status' {
        Start-Bridge @('status') 'checking...' { param($ok, $out, $err) [System.Windows.Forms.MessageBox]::Show(($out + "`n" + $err).Trim(), 'Session sharing status') | Out-Null }
    } (-not $busy))
    [void](Add-Item $m.Items 'Open backups folder' { $b = Join-Path $BridgeHome 'backups'; New-Item -ItemType Directory -Force $b | Out-Null; Start-Process explorer.exe $b })
    $pin = Add-Item $m.Items 'Always show this icon on the taskbar' { Set-Pinned (-not $this.Checked) }
    $pin.Checked = [bool](Get-Pinned)
    [void]$m.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void](Add-Item $m.Items 'Quit tray icon' { $script:tray.Visible = $false; [System.Windows.Forms.Application]::Exit() })
}

# ------------------------------------------------------------------ icon
$icon = $null
try {
    $pkg = Get-AppxPackage -Name 'Claude' -EA SilentlyContinue | Select-Object -First 1
    if ($pkg) { $exe = Join-Path $pkg.InstallLocation 'app\Claude.exe'; if (Test-Path $exe) { $icon = [System.Drawing.Icon]::ExtractAssociatedIcon($exe) } }
} catch {}
if (-not $icon) { $icon = [System.Drawing.SystemIcons]::Application }
$script:appIcon = $icon   # shown when Claude isn't on a saved account

$script:menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:menu.add_Opening({ Build-Menu })
Build-Menu   # so the menu has items before its first open

$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:tray.Icon = $icon
$script:tray.ContextMenuStrip = $script:menu
$script:tray.Visible = $true
$script:tray.add_DoubleClick({ Open-Claude })
# left click opens the menu too
$script:tray.add_MouseUp({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $mi = [System.Windows.Forms.NotifyIcon].GetMethod('ShowContextMenu', [Reflection.BindingFlags]'Instance,NonPublic')
        if ($mi) { $mi.Invoke($script:tray, $null) }
    }
})
Update-Tooltip

# ------------------------------------------------------------------ timers
$jobTimer = New-Object System.Windows.Forms.Timer
$jobTimer.Interval = 500
$jobTimer.add_Tick({ try { Watch-Job } catch {} })

$verifyTimer = New-Object System.Windows.Forms.Timer
$verifyTimer.Interval = 3000
$verifyTimer.add_Tick({
    try { Test-SwitchResult } catch {}
    try { if ($script:nudgeAt -and (Get-Date) -ge $script:nudgeAt.At) { $n = $script:nudgeAt.Nudge; $script:nudgeAt = $null; Show-Nudge $n } } catch {}
})

$script:tray.add_BalloonTipClicked({ $n = $script:pendingNudge; $script:pendingNudge = $null; if ($n) { Show-ConnectorChoice $n } })

# Learn connectors: once at start (from the pre-install history), then every minute for the current account.
try { Import-HistoricConnectors } catch {}
try { if (-not $env:CSB_TEST_DATA) { Register-NotificationApp } } catch {}   # notifications appear as "Claude Accounts"
$connTimer = New-Object System.Windows.Forms.Timer
$connTimer.Interval = 60000
$connTimer.add_Tick({ try { if (-not $script:job) { Update-CurrentConnectors } } catch {} })
$connTimer.Start()
$verifyTimer.Start()
$jobTimer.Start()

# Copies sessions between accounts every 7 minutes (and once shortly after the tray starts). Claude
# can't save into linked folders anymore, so each account keeps its own copy. Switching from the tray
# also copies them, with Claude closed.
$syncTimer = New-Object System.Windows.Forms.Timer
$syncTimer.Interval = 15000
$script:lastSync = [datetime]::MinValue
$script:firstSync = (Get-Date).AddSeconds(30)
$syncTimer.add_Tick({
    try {
        $due = if ($script:lastSync -eq [datetime]::MinValue) { (Get-Date) -ge $script:firstSync } else { ((Get-Date) - $script:lastSync).TotalMinutes -ge 7 }
        if (-not $script:job -and $due) {
            $script:lastSync = Get-Date
            Start-Bridge @('sync') 'copying sessions between accounts...' {
                param($ok, $out, $err)
                if (-not $ok) { Show-Tip 'Claude Accounts' 'Copying sessions between accounts failed. See bridge.log.' 'Warning' }
            }
        }
        Update-Tooltip
    } catch {}
})
$syncTimer.Start()

if (-not (Get-Saved)) { Show-Tip 'Claude Accounts' 'Sign in to Claude, then right-click this icon and choose "Save current account".' }

if ($env:CSB_TRAY_SELFTEST) {
    # testing only: build the menu, switch to the named account through the normal path, record, exit
    $script:st = 0; $script:stOut = Join-Path $BridgeHome 'tray-selftest.txt'
    $stTimer = New-Object System.Windows.Forms.Timer; $stTimer.Interval = 1000
    $stTimer.add_Tick({
        $dump = { Build-Menu; ($script:menu.Items | ForEach-Object { if ($_ -is [System.Windows.Forms.ToolStripSeparator]) { '---' } else { ('[x] ' * [int]$_.Checked) + $_.Text + (' (disabled)' * [int](-not $_.Enabled)) } }) -join "`n" }
        if ($script:st -eq 0) {
            "BEFORE`n$(& $dump)`nTOOLTIP: $($script:tray.Text)" | Set-Content $script:stOut
            Invoke-Switch $env:CSB_TRAY_SELFTEST; $script:st = 1
            Add-Content $script:stOut "BUSY TOOLTIP: $($script:tray.Text)"
        } elseif ($script:st -eq 1 -and -not $script:job) {
            Add-Content $script:stOut "AFTER`n$(& $dump)`nTOOLTIP: $($script:tray.Text)"
            if (-not $env:CSB_TRAY_SELFTEST_ORG) { [System.Windows.Forms.Application]::Exit(); return }
            # pretend to be Claude reporting usage for the organization it opened in
            $pf = Join-Path (Get-DataDir) 'plan-usage-history.json'; $j = Get-Content $pf -Raw | ConvertFrom-Json
            $j.samples = @($j.samples) + [pscustomobject]@{ t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 1000; org = $env:CSB_TRAY_SELFTEST_ORG }
            $j | ConvertTo-Json -Depth 4 | Set-Content $pf
            $script:st = 2; $script:stWait = (Get-Date).AddSeconds(30)
        } elseif ($script:st -eq 2) {
            if ($script:pendingNudge -or (Get-Date) -gt $script:stWait) {
                $n = $script:pendingNudge
                Add-Content $script:stOut ("NUDGE: " + $(if ($n) { "$($n.Name) from $($n.From) ($($n.Url))" } else { 'none' }))
                $cm = $script:menu.Items | Where-Object { $_.Text -eq 'Connectors' }
                Add-Content $script:stOut ("CONNECTORS MENU: " + (($cm.DropDownItems | ForEach-Object { $_.Text }) -join ' | '))
                [System.Windows.Forms.Application]::Exit()
            }
        }
    })
    $stTimer.Start()
}

[System.Windows.Forms.Application]::Run()
$script:tray.Dispose()
$script:mutex.ReleaseMutex()
