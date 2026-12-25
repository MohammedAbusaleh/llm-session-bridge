<#
.SYNOPSIS
  Claude Session Bridge - share Claude desktop (Code tab) sessions across all your accounts on Windows.

.DESCRIPTION
  The Claude desktop app keeps the Code-tab sidebar in one folder per account and organization:
      ...\claude-code-sessions\<account-id>\<org-id>\local_<session>.json
  The chat transcripts themselves live in %USERPROFILE%\.claude\projects, which every account
  already shares. The sidebar entries are the only part that is split by account.

  This tool merges every account/org folder into one shared pool and copies the result back into each
  folder: with Claude closed at every account switch, and every 7 minutes into the folders Claude is not
  using. (Folders used to be junctions to the pool; Claude no longer saves into links, see Invoke-Sync.)

  Commands:
    install    Back up, copy sessions into every folder, start the tray icon.
    sync       Copy sessions between account folders now (the tray runs this every 7 minutes).
    status     Show each account/org folder and its session count.
    repair     Same as sync.
    watch      Background loop used by the watcher (you do not need to run it yourself).
    uninstall  Turn every junction back into a real folder holding a full copy of the pool.

    save <Name>    Remember the account Claude is signed in to now, under a name (e.g. Personal, Team).
                   Also creates a "Claude - <Name>" shortcut on the Desktop and in the Start menu.
    switch <Name>  Restart Claude signed in to that saved account. No Google sign-in needed.
    accounts       List saved accounts.
    forget <Name>  Delete a saved account and its shortcuts.

  Claude must be closed for install, repair and uninstall. The script waits for it to close
  and starts it again afterwards. "switch" closes Claude for you.

  Sessions whose transcript no longer exists on disk (and that have been idle for 2+ days) are
  left out of the shared sidebar. They are kept in the backup folder, not deleted.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('install', 'status', 'repair', 'watch', 'tick', 'tray', 'uninstall', 'save', 'switch', 'accounts', 'forget', 'rename', 'connectors', 'share-connector', 'keep-connector', 'link', 'sync')]
    [string]$Command = 'status',
    [Parameter(Position = 1)]
    [string]$Name,
    [Parameter(Position = 2)]
    [string]$NewName,
    [switch]$NoRelaunch,
    [int]$WaitMinutes = 10
)

$ErrorActionPreference = 'Stop'
$BridgeHome = if ($env:CSB_HOME) { $env:CSB_HOME } else { Join-Path $env:LOCALAPPDATA 'ClaudeSessionBridge' }
$Pool       = Join-Path $BridgeHome 'pool'
$Backups    = Join-Path $BridgeHome 'backups'
$LogFile    = Join-Path $BridgeHome 'bridge.log'
$Profiles   = Join-Path $BridgeHome 'accounts'
$Transcripts = Join-Path $env:USERPROFILE '.claude\projects'
$OrphanIdleMs = 2 * 24 * 3600 * 1000
$TaskName   = 'ClaudeSessionBridge'
$GuidRx     = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

function Write-Log([string]$Msg, [string]$Color = 'Gray') {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Msg
    if ($Command -ne 'watch') { Write-Host $Msg -ForegroundColor $Color }
    try { New-Item -ItemType Directory -Force $BridgeHome | Out-Null; Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
}

# ---------------------------------------------------------------- locate data
function Get-SessionRoots {
    if ($env:CSB_TEST_ROOT) { return @($env:CSB_TEST_ROOT) }   # testing only
    $candidates = @()
    $candidates += Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Claude-Data') -Directory -Filter 'claude_*' -EA SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'claude-code-sessions' }
    $candidates += Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter 'Claude_*' -EA SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'LocalCache\Roaming\Claude\claude-code-sessions' }
    $candidates += Join-Path $env:APPDATA 'Claude\claude-code-sessions'
    $candidates | Where-Object { Test-Path $_ } | Select-Object -Unique
}

function Test-Junction([string]$Path) {
    $i = Get-Item -LiteralPath $Path -Force -EA SilentlyContinue
    return ($i -and ($i.Attributes -band [IO.FileAttributes]::ReparsePoint))
}

# Every <account>\<org> folder under every root
function Get-OrgFolders([string]$Root) {
    Get-ChildItem -LiteralPath $Root -Directory -Force -EA SilentlyContinue | Where-Object { $_.Name -match $GuidRx } | ForEach-Object {
        $acct = $_
        Get-ChildItem -LiteralPath $acct.FullName -Directory -Force -EA SilentlyContinue | Where-Object { $_.Name -match $GuidRx } | ForEach-Object {
            [pscustomobject]@{ Root = $Root; Account = $acct.Name; Org = $_.Name; Path = $_.FullName; Linked = [bool](Test-Junction $_.FullName) }
        }
    }
}

# ------------------------------------------------------------- claude process
function Get-ClaudeDesktop {
    if ($env:CSB_TEST_ROOT) { return $null }   # testing against a copy: the real app is irrelevant
    Get-Process -Name claude -EA SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch {}
        $p -and ($p -like '*\WindowsApps\Claude_*' -or $p -like '*\AnthropicClaude\*' -or $p -like '*\Programs\Claude\*')
    }
}

function Wait-ClaudeClosed {
    if (-not (Get-ClaudeDesktop)) { return $false }
    Write-Log "Claude is running. Quit it now: tray icon (bottom-right) -> Quit, or File -> Exit." 'Yellow'
    Write-Log "Waiting up to $WaitMinutes minutes..." 'Yellow'
    $deadline = (Get-Date).AddMinutes($WaitMinutes)
    while (Get-ClaudeDesktop) {
        if ((Get-Date) -gt $deadline) { throw 'Claude did not close in time. Nothing was changed.' }
        Start-Sleep -Seconds 2
    }
    Start-Sleep -Seconds 2   # let it finish flushing files
    return $true
}

# Finding Claude in the Start menu takes over a second, so "switch" starts looking while Claude closes.
$script:appLookup = $null
function Start-AppLookup {
    if ($NoRelaunch -or $env:CSB_TEST_DATA) { return }
    $ps = [powershell]::Create().AddScript({ Get-StartApps -EA SilentlyContinue | Where-Object { $_.Name -eq 'Claude' } | Select-Object -First 1 })
    $script:appLookup = @{ Shell = $ps; Handle = $ps.BeginInvoke() }
}

function Start-ClaudeDesktop {
    if ($NoRelaunch -or $env:CSB_TEST_DATA) { return }
    $app = $null
    if ($script:appLookup) { try { $app = $script:appLookup.Shell.EndInvoke($script:appLookup.Handle) | Select-Object -First 1 } catch {} }
    if (-not $app) { $app = Get-StartApps -EA SilentlyContinue | Where-Object { $_.Name -eq 'Claude' } | Select-Object -First 1 }
    if ($app) { Start-Process "shell:AppsFolder\$($app.AppID)"; Write-Log 'Started Claude.' 'Green' }
}

# Asks apps to quit the way Windows does before an update or shutdown (Restart Manager). Claude handles
# this by quitting cleanly, which writes its sign-in cookies to disk first. A forced kill loses any sign-in
# made in the last moments, and then the saved copy holds an old cookie that the server has already retired.
Add-Type -ErrorAction SilentlyContinue -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CsbRestartManager {
    [StructLayout(LayoutKind.Sequential)]
    struct RM_UNIQUE_PROCESS { public int dwProcessId; public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime; }
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmStartSession(out uint h, int flags, StringBuilder key);
    [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint h);
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] static extern int RmRegisterResources(uint h, uint nFiles, string[] files, uint nApps, RM_UNIQUE_PROCESS[] apps, uint nSvc, string[] svcs);
    [DllImport("rstrtmgr.dll")] static extern int RmShutdown(uint h, uint flags, IntPtr callback);
    // Returns the Win32 result of RmShutdown (0 = every app agreed to close).
    public static int Shutdown(int[] pids, DateTime[] startTimes) {
        uint h; var key = new StringBuilder(64);
        int r = RmStartSession(out h, 0, key);
        if (r != 0) return r;
        try {
            var apps = new RM_UNIQUE_PROCESS[pids.Length];
            for (int i = 0; i < pids.Length; i++) {
                long ft = startTimes[i].ToFileTime();
                apps[i].dwProcessId = pids[i];
                apps[i].ProcessStartTime.dwLowDateTime = (int)(ft & 0xFFFFFFFF);
                apps[i].ProcessStartTime.dwHighDateTime = (int)(ft >> 32);
            }
            r = RmRegisterResources(h, 0, null, (uint)apps.Length, apps, 0, null);
            if (r != 0) return r;
            return RmShutdown(h, 0, IntPtr.Zero);   // 0 = ask politely, never force
        } finally { RmEndSession(h); }
    }
}
'@

function Stop-Gracefully($Procs) {
    # Only the top process owns windows and decides to quit; its helpers exit with it.
    $ids = @($Procs | ForEach-Object Id)
    $top = @($Procs | Where-Object {
        $pp = (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)" -EA SilentlyContinue).ParentProcessId
        $ids -notcontains $pp
    })
    if (-not $top) { $top = $Procs }
    try { return [CsbRestartManager]::Shutdown([int[]]@($top | ForEach-Object Id), [DateTime[]]@($top | ForEach-Object StartTime)) }
    catch { return -1 }
}

function Stop-ClaudeDesktop {
    $procs = @(Get-ClaudeDesktop)
    if (-not $procs) { return }
    Write-Log 'Closing Claude...' 'Yellow'
    $r = Stop-Gracefully $procs
    # A non-zero result means Windows already waited for Claude and gave up, so don't wait as long again.
    $deadline = (Get-Date).AddSeconds($(if ($r -eq 0) { 30 } else { 10 }))
    while ((Get-ClaudeDesktop) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    if (Get-ClaudeDesktop) {
        # Last resort. A sign-in from the last few seconds may be lost, and then Claude asks for it again once.
        Write-Log "Claude did not quit on request (code $r); forcing it closed." 'Yellow'
        Get-ClaudeDesktop | Stop-Process -Force -EA SilentlyContinue
        $deadline = (Get-Date).AddSeconds(20)
        while (Get-ClaudeDesktop) {
            if ((Get-Date) -gt $deadline) { throw 'Claude did not close. Nothing was changed.' }
            Start-Sleep -Milliseconds 500
        }
    }
    Start-Sleep -Seconds 1
}

function Install-Self {
    # Keep a private copy so the tray app survives moving or deleting the download folder.
    New-Item -ItemType Directory -Force $BridgeHome | Out-Null
    $self = Join-Path $BridgeHome 'ClaudeSessionBridge.ps1'
    if ($PSCommandPath -ne $self) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $self -Force
        $tray = Join-Path $PSScriptRoot 'ClaudeAccountsTray.ps1'
        if (Test-Path $tray) { Copy-Item -LiteralPath $tray -Destination (Join-Path $BridgeHome 'ClaudeAccountsTray.ps1') -Force }
    }
    # wscript starts PowerShell with no window at all (no flash at sign-in)
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $trayPath = Join-Path $BridgeHome 'ClaudeAccountsTray.ps1'
    $vbs = "CreateObject(""WScript.Shell"").Run """"""$ps"""" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """"$trayPath"""""", 0, False"
    Set-Content -LiteralPath (Join-Path $BridgeHome 'StartTray.vbs') -Value $vbs -Encoding ASCII
    return $self
}

# ------------------------------------------------------------ saved accounts
# The desktop app keeps its sign-in in config.json (oauth:* entries, encrypted by Windows for this user
# on this PC) plus its browser cookies and storage. Saving an account copies exactly those; switching
# puts another account's copy back. Nothing is decrypted, and the copies only work for this Windows user.
$AuthPaths = @('Network\Cookies', 'Network\Cookies-journal', 'Local Storage', 'Session Storage', 'IndexedDB')

function Get-DataDir {
    if ($env:CSB_TEST_DATA) { return $env:CSB_TEST_DATA }
    $r = @(Get-SessionRoots) | Select-Object -First 1
    if (-not $r) { throw 'Could not find the Claude desktop data folder.' }
    return (Split-Path $r -Parent)
}

$ValueRx = '("(?:[^"\\]|\\.)*"|null|true|false|-?\d+(?:\.\d+)?)'
function Get-AuthEntries([string]$ConfigText) {
    $h = [ordered]@{}
    foreach ($m in [regex]::Matches($ConfigText, '"((?:oauth:[^"]*)|lastKnownAccountUuid)"\s*:\s*' + $ValueRx)) { $h[$m.Groups[1].Value] = $m.Groups[2].Value }
    return $h
}

function Set-AuthEntries([string]$ConfigPath, $Entries) {
    # Edits only the sign-in entries as text, so every other setting stays byte-for-byte the same.
    $text = [IO.File]::ReadAllText($ConfigPath)
    foreach ($k in @((Get-AuthEntries $text).Keys)) {
        if (-not $Entries.Contains($k)) {
            $e = [regex]::Escape($k)
            $text = [regex]::Replace($text, ',\s*"' + $e + '"\s*:\s*' + $ValueRx, '')
            $text = [regex]::Replace($text, '"' + $e + '"\s*:\s*' + $ValueRx + '\s*,?', '')
        }
    }
    foreach ($k in $Entries.Keys) {
        $e = [regex]::Escape($k); $v = $Entries[$k]
        $rx = '("' + $e + '"\s*:\s*)' + $ValueRx
        if ([regex]::IsMatch($text, $rx)) {
            $text = [regex]::Replace($text, $rx, { param($m) $m.Groups[1].Value + $v })
        } else {
            $i = $text.LastIndexOf('}')
            $body = $text.Substring(0, $i).TrimEnd()
            $sep = if ($body.EndsWith('{')) { '' } else { ',' }
            $text = $body + $sep + '"' + $k + '":' + $v + $text.Substring($i)
        }
    }
    $null = $text | ConvertFrom-Json   # refuse to write anything that is not valid JSON
    [IO.File]::WriteAllText($ConfigPath, $text, (New-Object Text.UTF8Encoding($false)))
}

function Get-CurrentAccountUuid {
    $cfg = Join-Path (Get-DataDir) 'config.json'
    if (-not (Test-Path $cfg)) { return $null }
    $e = Get-AuthEntries ([IO.File]::ReadAllText($cfg))
    if ($e.Contains('lastKnownAccountUuid')) { return $e['lastKnownAccountUuid'].Trim('"') }
    return $null
}

# One login (email) can belong to several organizations, e.g. a personal plan and a team plan.
# Those share an account ID, so a saved entry is really "account + organization". The app records the
# organization it is using in plan-usage-history.json each time it checks usage (on switch and every few
# minutes); the newest sample is the organization in use right now.
function Get-UsageSamples {
    $p = Join-Path (Get-DataDir) 'plan-usage-history.json'
    $j = Read-Json $p
    if ($j -and $j.samples) { return @($j.samples | Where-Object { $_.org -and $_.t } | Sort-Object { [double]$_.t }) }
    return @()
}

function Get-LiveOrg {
    $s = Get-UsageSamples | Select-Object -Last 1
    if ($s) { return [pscustomobject]@{ Org = $s.org; At = [double]$s.t } }
    return $null
}

function Get-OrgAt([double]$Ms) {
    # organization in use at a moment in the past (newest sample at or before it)
    $s = Get-UsageSamples | Where-Object { [double]$_.t -le $Ms } | Select-Object -Last 1
    if ($s) { return $s.org }
    return $null
}

$StateFile = Join-Path $BridgeHome 'current.json'
function Set-CurrentName([string]$AccountName) {
    [pscustomobject]@{ name = $AccountName; at = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() } | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

function Get-SavedAccounts {
    Get-ChildItem -LiteralPath $Profiles -Directory -EA SilentlyContinue | Where-Object { $_.Name -notlike '*.saving' } | ForEach-Object {
        $pf = Join-Path $_.FullName 'profile.json'
        $m = Read-Json $pf
        if ($m) {
            $org = $m.orgUuid
            if (-not $org -and $m.savedAt) {
                # entries saved by an older version: work out the organization from when it was saved
                $ms = ([DateTimeOffset][datetime]$m.savedAt).ToUnixTimeMilliseconds()
                $org = Get-OrgAt $ms
                if ($org) { $m | Add-Member -NotePropertyName orgUuid -NotePropertyValue $org -Force; $m | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $pf -Encoding UTF8 }
            }
            [pscustomobject]@{ Name = $_.Name; AccountUuid = $m.accountUuid; OrgUuid = $org; SavedAt = $m.savedAt; Dir = $_.FullName }
        }
    }
}

# Which saved entry Claude is using right now, or $null if it is not one of them.
function Get-CurrentProfile {
    $acct = Get-CurrentAccountUuid
    if (-not $acct) { return $null }
    $cands = @(Get-SavedAccounts | Where-Object { $_.AccountUuid -eq $acct })
    if (-not $cands) { return $null }
    $live = Get-LiveOrg
    $state = Read-Json $StateFile
    $byState = if ($state) { $cands | Where-Object { $_.Name -eq $state.name } | Select-Object -First 1 } else { $null }
    # Right after a switch the usage file still shows the old organization; trust what we just restored.
    if ($byState -and (-not $live -or $live.At -le [double]$state.at)) { return $byState }
    if ($live) {
        $byOrg = $cands | Where-Object { $_.OrgUuid -eq $live.Org }
        if ($byState -and ($byOrg | Where-Object { $_.Name -eq $byState.Name })) { return $byState }
        if ($byOrg) { return ($byOrg | Select-Object -First 1) }
        return $null   # signed in to an organization that has not been saved
    }
    if ($cands.Count -eq 1) { return $cands[0] }
    return $byState
}

# ---------------------------------------------------------------- connectors
# Connectors added on claude.ai belong to one Claude account. The same service can also be added once on
# this PC (Claude Code "user" scope, ~/.claude.json); then every account's Code tab has it. The tray learns
# which connectors each account uses (from the session records Claude writes) and offers, once per
# connector, to make it PC-wide. Nothing is shared unless the person chooses it.
$BuiltinConnectorHosts = @('api.anthropic.com', 'claude.ai', 'sandbox.claudemcpcontent.com', 'claudemcpcontent.com')
$ConnectorChoices = Join-Path $BridgeHome 'connector-choices.json'

function Get-NormalUrl([string]$u) {
    if (-not $u) { return '' }
    ($u -replace '\?.*$', '' -replace '/+$', '').ToLowerInvariant()
}

function Test-BuiltinConnector([string]$Url) {
    try { $h = ([uri]$Url).Host.ToLowerInvariant() } catch { return $true }
    foreach ($b in $BuiltinConnectorHosts) { if ($h -eq $b -or $h.EndsWith(".$b")) { return $true } }
    $false
}

# Connectors seen in sessions that were active since a moment (ms since epoch).
function Get-RecentConnectors([double]$SinceMs) {
    $found = @{}
    Get-ChildItem -LiteralPath $Pool -Filter 'local_*.json' -EA SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -gt [DateTimeOffset]::FromUnixTimeMilliseconds([long]$SinceMs).UtcDateTime } | ForEach-Object {
        $j = Read-Json $_.FullName
        if (-not $j -or [double]$j.lastActivityAt -lt $SinceMs) { return }
        foreach ($c in @($j.remoteMcpServersConfig)) {
            if ($c.url -and $c.name -and -not (Test-BuiltinConnector $c.url)) { $found[(Get-NormalUrl $c.url)] = [pscustomobject]@{ name = [string]$c.name; url = [string]$c.url } }
        }
    }
    @($found.Values)
}

function Get-AccountConnectors([string]$AccountName) {
    $j = Read-Json (Join-Path (Join-Path $Profiles $AccountName) 'connectors.json')
    if ($j) { return $j }
    return $null
}

# Remember which connectors an account has. Returns the names of ones seen for the first time.
function Update-AccountConnectors([string]$AccountName, [double]$SinceMs) {
    $dir = Join-Path $Profiles $AccountName
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $recent = @(Get-RecentConnectors $SinceMs)
    $p = Join-Path $dir 'connectors.json'
    $j = Read-Json $p
    $items = @{}
    if ($j) { foreach ($i in @($j.items)) { if ($i.url) { $items[(Get-NormalUrl $i.url)] = $i } } }
    $hadSession = [bool]($j -and $j.observed)
    $new = @()
    foreach ($c in $recent) { $k = Get-NormalUrl $c.url; if (-not $items.ContainsKey($k)) { $new += $c.name }; $items[$k] = $c }
    # "observed" means a session has run in this account since we started watching, so an empty list is real.
    $sawSession = $hadSession -or [bool](Get-ChildItem -LiteralPath $Pool -Filter 'local_*.json' -EA SilentlyContinue | Where-Object { [double](Read-Json $_.FullName).lastActivityAt -ge $SinceMs } | Select-Object -First 1)
    if ($new -or ($sawSession -and -not $hadSession)) {
        [pscustomobject]@{ observed = $sawSession; historyImported = [bool]($j -and $j.historyImported); items = @($items.Values) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $p -Encoding UTF8
    }
    $new
}

# Before install, sessions were kept per account and organization; the install backup still has them in
# those folders. Use them so each saved account knows its connectors from day one.
function Import-HistoricConnectors {
    $moved = @(Get-ChildItem -LiteralPath $Backups -Directory -EA SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'moved' } | Where-Object { Test-Path $_ })
    if (-not $moved) { return }
    foreach ($a in @(Get-SavedAccounts)) {
        if (-not $a.OrgUuid) { continue }
        $p = Join-Path $a.Dir 'connectors.json'
        $j = Read-Json $p
        if ($j -and $j.historyImported) { continue }
        $items = @{}
        if ($j) { foreach ($i in @($j.items)) { if ($i.url) { $items[(Get-NormalUrl $i.url)] = $i } } }
        $sessions = 0
        foreach ($m in $moved) {
            $dir = Join-Path (Join-Path $m $a.AccountUuid) $a.OrgUuid
            foreach ($f in Get-ChildItem -LiteralPath $dir -Filter 'local_*.json' -EA SilentlyContinue) {
                $sessions++
                foreach ($c in @((Read-Json $f.FullName).remoteMcpServersConfig)) {
                    if ($c.url -and $c.name -and -not (Test-BuiltinConnector $c.url)) { $items[(Get-NormalUrl $c.url)] = [pscustomobject]@{ name = [string]$c.name; url = [string]$c.url } }
                }
            }
        }
        $observed = [bool](($j -and $j.observed) -or $sessions -gt 0)
        [pscustomobject]@{ observed = $observed; historyImported = $true; items = @($items.Values) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $p -Encoding UTF8
    }
}

# Servers every account already has: added on this PC, or provided by an enabled Claude Code plugin.
function Get-PcWideMcpUrls {
    $urls = New-Object System.Collections.Generic.HashSet[string]
    # Claude Code keeps its files in CLAUDE_CONFIG_DIR when that is set, otherwise in ~/.claude (+ ~/.claude.json)
    $cfgDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' }
    foreach ($p in @((Join-Path $cfgDir '.claude.json'), (Join-Path $env:USERPROFILE '.claude.json')) | Select-Object -Unique) {
        $cj = Read-Json $p
        if ($cj -and $cj.mcpServers) { $cj.mcpServers.PSObject.Properties | ForEach-Object { if ($_.Value.url) { [void]$urls.Add((Get-NormalUrl $_.Value.url)) } } }
    }
    $settings = Read-Json (Join-Path $cfgDir 'settings.json')
    $pluginRoot = Join-Path $cfgDir 'plugins'
    if ($settings -and $settings.enabledPlugins -and (Test-Path $pluginRoot)) {
        $mcpFiles = @(Get-ChildItem $pluginRoot -Recurse -Filter '.mcp.json' -EA SilentlyContinue)
        foreach ($e in $settings.enabledPlugins.PSObject.Properties | Where-Object { $_.Value }) {
            $plugin, $market = $e.Name -split '@', 2
            foreach ($f in $mcpFiles | Where-Object { $_.FullName -like "*\$market\*" -and $_.FullName -like "*\$plugin\*" }) {
                $m = Read-Json $f.FullName
                $servers = if ($m.mcpServers) { $m.mcpServers } else { $m }
                if ($servers) { $servers.PSObject.Properties | ForEach-Object { if ($_.Value.url) { [void]$urls.Add((Get-NormalUrl $_.Value.url)) } } }
            }
        }
    }
    , $urls
}

function Get-ConnectorChoices { $j = Read-Json $ConnectorChoices; if ($j) { $j } else { [pscustomobject]@{} } }
function Set-ConnectorChoice([string]$Url, [string]$Choice) {
    $j = Get-ConnectorChoices
    $j | Add-Member -NotePropertyName (Get-NormalUrl $Url) -NotePropertyValue $Choice -Force
    $j | ConvertTo-Json | Set-Content -LiteralPath $ConnectorChoices -Encoding UTF8
}

# Every connector seen in any saved account, with where it is available and what the person chose.
function Get-ConnectorOverview {
    $pcWide = Get-PcWideMcpUrls
    $choices = Get-ConnectorChoices
    $map = @{}
    foreach ($a in @(Get-SavedAccounts)) {
        $cj = Get-AccountConnectors $a.Name
        if (-not $cj) { continue }
        foreach ($i in @($cj.items)) {
            $k = Get-NormalUrl $i.url
            if (-not $map[$k]) { $map[$k] = [pscustomobject]@{ Name = $i.name; Url = $i.url; Accounts = @(); PcWide = $pcWide.Contains($k); Choice = $choices.$k } }
            $map[$k].Accounts += $a.Name
        }
    }
    @($map.Values | Sort-Object Name)
}

function Get-ClaudeCli {
    $c = Get-Command claude -EA SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    $root = Join-Path (Get-DataDir) 'claude-code'
    $exe = Get-ChildItem $root -Recurse -Filter 'claude.exe' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($exe) { return $exe.FullName }
    throw "Couldn't find the Claude Code command-line tool."
}

function Save-Account([string]$AccountName) {
    $data = Get-DataDir
    $cfg = Join-Path $data 'config.json'
    $entries = Get-AuthEntries ([IO.File]::ReadAllText($cfg))
    if (-not ($entries.Keys | Where-Object { $_ -like 'oauth:*' })) { throw 'Claude is not signed in right now, so there is nothing to save.' }
    $uuid = $entries['lastKnownAccountUuid'].Trim('"')
    $live = Get-LiveOrg
    $org = if ($live) { $live.Org } else { $null }
    $dir = Join-Path $Profiles $AccountName
    $tmp = "$dir.saving"
    Remove-Item -LiteralPath $tmp -Recurse -Force -EA SilentlyContinue
    New-Item -ItemType Directory -Force $tmp | Out-Null
    foreach ($p in $AuthPaths) {
        $src = Join-Path $data $p
        if (Test-Path -LiteralPath $src -PathType Container) { & robocopy $src (Join-Path $tmp "files\$p") /MIR /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null }
        elseif (Test-Path -LiteralPath $src) { New-Item -ItemType Directory -Force (Split-Path (Join-Path $tmp "files\$p")) | Out-Null; Copy-Item -LiteralPath $src -Destination (Join-Path $tmp "files\$p") -Force }
    }
    [pscustomobject]@{ name = $AccountName; accountUuid = $uuid; orgUuid = $org; savedAt = (Get-Date).ToString('s'); entries = $entries } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $tmp 'profile.json') -Encoding UTF8
    $keep = Join-Path $dir 'connectors.json'
    if (Test-Path -LiteralPath $keep) { Copy-Item -LiteralPath $keep -Destination (Join-Path $tmp 'connectors.json') -Force }
    Remove-Item -LiteralPath $dir -Recurse -Force -EA SilentlyContinue
    Move-Item -LiteralPath $tmp -Destination $dir

    # Entries for other organizations of the same login share its sign-in tokens. The tokens refresh
    # over time (and an old one can stop working), so give them all the newest copy.
    foreach ($o in @(Get-SavedAccounts | Where-Object { $_.AccountUuid -eq $uuid -and $_.Name -ne $AccountName })) {
        $pf = Join-Path $o.Dir 'profile.json'
        $m = Read-Json $pf
        if (-not $m) { continue }
        $new = [ordered]@{}
        $m.entries.PSObject.Properties | Where-Object { $_.Name -notlike 'oauth:*' } | ForEach-Object { $new[$_.Name] = $_.Value }
        foreach ($k in $entries.Keys) { if ($k -like 'oauth:*') { $new[$k] = $entries[$k] } }
        $m.entries = [pscustomobject]$new
        $m | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $pf -Encoding UTF8
    }
    return [pscustomobject]@{ AccountUuid = $uuid; OrgUuid = $org }
}

function Restore-Account($Account) {
    $data = Get-DataDir
    $m = Read-Json (Join-Path $Account.Dir 'profile.json')
    $entries = [ordered]@{}; $m.entries.PSObject.Properties | ForEach-Object { $entries[$_.Name] = [string]$_.Value }
    foreach ($p in $AuthPaths) {
        $src = Join-Path $Account.Dir "files\$p"; $dst = Join-Path $data $p
        if (Test-Path -LiteralPath $src -PathType Container) { & robocopy $src $dst /MIR /R:2 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null }
        elseif (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination $dst -Force }
        else { Remove-Item -LiteralPath $dst -Recurse -Force -EA SilentlyContinue }
    }
    Set-AuthEntries (Join-Path $data 'config.json') $entries
}

function Remove-LegacyShortcuts {
    # Earlier versions made a "Claude - <Name>" shortcut per account; the tray app replaces them.
    if ($env:CSB_TEST_DATA) { return }
    $startDir = Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Accounts'
    foreach ($d in $startDir, [Environment]::GetFolderPath('Desktop')) {
        Get-ChildItem $d -Filter 'Claude - *.lnk' -EA SilentlyContinue | Where-Object {
            try { (New-Object -ComObject WScript.Shell).CreateShortcut($_.FullName).Arguments -like '*ClaudeSessionBridge.ps1*' } catch { $false }
        } | Remove-Item -Force
    }
}

function Assert-Name { if (-not $Name -or $Name -notmatch '^[\w .-]{1,40}$') { throw 'Give a short account name, e.g.:  save Personal' } }

# ------------------------------------------------------------------- merging
function Read-Json([string]$Path) { try { Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $null } }

function Get-SessionStamp([IO.FileInfo]$File) {
    # Newest-wins key for a session file: lastActivityAt, else file time (ms since epoch)
    $j = Read-Json $File.FullName
    $t = 0
    if ($j) { foreach ($k in 'lastActivityAt', 'lastFocusedAt', 'createdAt') { if ($j.$k) { $t = [math]::Max($t, [double]$j.$k) } } }
    $ft = ([DateTimeOffset]$File.LastWriteTimeUtc).ToUnixTimeMilliseconds()
    return [math]::Max($t, $ft)
}

function Get-TranscriptIds {
    $set = New-Object System.Collections.Generic.HashSet[string]
    if ($env:CSB_TEST_TRANSCRIPTS) { $dir = $env:CSB_TEST_TRANSCRIPTS } else { $dir = $Transcripts }
    Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.jsonl' -EA SilentlyContinue | ForEach-Object { [void]$set.Add($_.BaseName) }
    return , $set
}

# A session is stale when none of its transcripts exist anymore and it has been idle for a while.
function Test-Orphan([string]$Path, $Ids) {
    $j = Read-Json $Path
    if (-not $j) { return $false }
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $last = 0; foreach ($k in 'lastActivityAt', 'createdAt') { if ($j.$k) { $last = [math]::Max($last, [double]$j.$k) } }
    if ($nowMs - $last -lt $OrphanIdleMs) { return $false }
    $cands = @($j.cliSessionId, $j.lastAssistantCliSessionId) + @($j.priorCliSessionIds) | Where-Object { $_ }
    if (-not $cands) { return $false }
    foreach ($c in $cands) { if ($Ids.Contains([string]$c)) { return $false } }
    return $true
}

function Merge-IntoPool([string[]]$Sources, [string]$HiddenDir) {
    New-Item -ItemType Directory -Force $Pool | Out-Null
    $ids = if ($HiddenDir) { Get-TranscriptIds } else { $null }
    $hidden = 0
    $all = @($Pool) + $Sources | Where-Object { Test-Path $_ } | Select-Object -Unique

    $best = @{}   # uuid -> @{ Stamp; File }
    $tomb = @{}   # uuid -> @{ Stamp; File }
    $archived = New-Object System.Collections.Generic.HashSet[string]
    $other = @{}  # filename -> newest FileInfo
    $dirs = @{}   # dirname -> list of source dirs
    # Most folders hold identical copies. Copying keeps size and time, so a file with the same name, size
    # and time as one already read is the same file, and is skipped. (Reading them all took ~20 seconds.)
    $seen = New-Object System.Collections.Generic.HashSet[string]

    foreach ($src in $all) {
        foreach ($f in Get-ChildItem -LiteralPath $src -Force -EA SilentlyContinue) {
            if ($f.PSIsContainer) { if (-not $dirs[$f.Name]) { $dirs[$f.Name] = @() }; $dirs[$f.Name] += $f.FullName; continue }
            if (-not $seen.Add("$($f.Name)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)")) { continue }
            if ($f.Name -match '^local_(.+)\.json$') {
                $id = $Matches[1]; $s = Get-SessionStamp $f
                if (-not $best[$id] -or $s -gt $best[$id].Stamp) { $best[$id] = @{ Stamp = $s; File = $f } }
            } elseif ($f.Name -match '^deleted_(.+)$') {
                $id = $Matches[1]; $s = 0
                [double]::TryParse((Get-Content -LiteralPath $f.FullName -Raw).Trim(), [ref]$s) | Out-Null
                if ($s -le 0) { $s = ([DateTimeOffset]$f.LastWriteTimeUtc).ToUnixTimeMilliseconds() }
                if (-not $tomb[$id] -or $s -gt $tomb[$id].Stamp) { $tomb[$id] = @{ Stamp = $s; File = $f } }
            } elseif ($f.Name -eq 'archived-sessions.idx') {
                $j = Read-Json $f.FullName
                if ($j -and $j.archived) { $j.archived | ForEach-Object { [void]$archived.Add($_) } }
            } elseif ($f.Name -eq 'scheduled-tasks.json') {
                # keep the newest file that actually has tasks; otherwise the newest one
                $j = Read-Json $f.FullName; $n = @($j.scheduledTasks).Count
                $cur = $other[$f.Name]
                $curN = if ($cur) { @((Read-Json $cur.FullName).scheduledTasks).Count } else { -1 }
                if (-not $cur -or ($n -gt 0 -and $curN -eq 0) -or (($n -gt 0) -eq ($curN -gt 0) -and $f.LastWriteTimeUtc -gt $cur.LastWriteTimeUtc)) { $other[$f.Name] = $f }
            } else {
                if (-not $other[$f.Name] -or $f.LastWriteTimeUtc -gt $other[$f.Name].LastWriteTimeUtc) { $other[$f.Name] = $f }
            }
        }
    }

    $added = 0
    foreach ($id in $best.Keys) {
        $dest = Join-Path $Pool "local_$id.json"
        if ($tomb[$id] -and $tomb[$id].Stamp -ge $best[$id].Stamp) { Remove-Item -LiteralPath $dest -Force -EA SilentlyContinue; continue }
        if ($ids -and (Test-Orphan $best[$id].File.FullName $ids)) {
            New-Item -ItemType Directory -Force $HiddenDir | Out-Null
            Copy-Item -LiteralPath $best[$id].File.FullName -Destination (Join-Path $HiddenDir "local_$id.json") -Force
            Remove-Item -LiteralPath $dest -Force -EA SilentlyContinue
            $hidden++; continue
        }
        if ($best[$id].File.FullName -ne $dest) {
            if (-not (Test-Path $dest)) { $added++ }
            Copy-Item -LiteralPath $best[$id].File.FullName -Destination $dest -Force
        }
    }
    foreach ($id in $tomb.Keys) {
        $dest = Join-Path $Pool "deleted_$id"
        if ($tomb[$id].File.FullName -ne $dest) { Copy-Item -LiteralPath $tomb[$id].File.FullName -Destination $dest -Force }
    }
    foreach ($name in $other.Keys) {
        $dest = Join-Path $Pool $name
        if ($other[$name].FullName -ne $dest) { Copy-Item -LiteralPath $other[$name].FullName -Destination $dest -Force }
    }
    # archive index: union, minus sessions whose winning record says "not archived"
    $keep = @($archived | Where-Object {
        $id = $_ -replace '^local_', ''
        $p = Join-Path $Pool "local_$id.json"
        -not (Test-Path $p) -or ((Read-Json $p).isArchived -ne $false)
    })
    if ($archived.Count -gt 0) {
        ([pscustomobject]@{ v = 1; archived = $keep } | ConvertTo-Json -Compress) |
            Set-Content -LiteralPath (Join-Path $Pool 'archived-sessions.idx') -Encoding ASCII -NoNewline
    }
    foreach ($name in $dirs.Keys) {
        $dest = Join-Path $Pool $name
        foreach ($d in $dirs[$name]) { if ($d -ne $dest) { & robocopy $d $dest /E /XO /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null } }
    }
    if ($hidden) { Write-Log "Hid $hidden old session(s) whose transcripts are gone (kept in $HiddenDir)." 'DarkGray' }
    return $added
}

# ------------------------------------------------------------------- sharing by copying
# Since its December 2026 update, Claude refuses to save a sidebar entry into a folder that is a link
# ("Refusing non-directory at private dir path"), so sessions made while the folders were links were
# lost at the next restart. Every account/org folder is now a real folder, and the tool copies sessions
# between them through the pool:
#   - Claude closed (account switch): merge every folder into the pool, then mirror the pool into each.
#   - Claude running (every 7 minutes): merge every folder into the pool, then copy it out to every
#     folder except the one Claude has open. That folder is never written while Claude runs.

function Convert-ToRealFolder($Folder) {
    [IO.Directory]::Delete($Folder.Path, $false)          # removes the link only, never the pool
    New-Item -ItemType Directory -Force $Folder.Path | Out-Null
    & robocopy $Pool $Folder.Path /E /XO /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
}

# The account/org folder Claude has open. Org is $null when it can't be told, account $null likewise.
function Get-OpenFolderKey {
    $acct = Get-CurrentAccountUuid
    $live = Get-LiveOrg
    [pscustomobject]@{ Account = $acct; Org = $(if ($live) { $live.Org } else { $null }) }
}

function Test-MayWriteWhileOpen($Folder, $Open) {
    if (-not $Open.Account) { return $false }                       # can't tell what's open: write nowhere
    if ($Folder.Account -ne $Open.Account) { return $true }
    if (-not $Open.Org) { return $false }                           # this login, unknown org: leave all its folders
    return ($Folder.Org -ne $Open.Org)
}

function Remove-Tombstoned([string]$Folder) {
    # deletes the copies of sessions the pool marks as deleted (deleted in any account = deleted in all)
    foreach ($t in Get-ChildItem -LiteralPath $Pool -Filter 'deleted_*' -File -EA SilentlyContinue) {
        $id = $t.Name.Substring(8)
        if ([IO.File]::Exists("$Pool\local_$id.json")) { continue }
        $copy = "$Folder\local_$id.json"
        if ([IO.File]::Exists($copy)) { Remove-Item -LiteralPath $copy -Force -EA SilentlyContinue }
    }
}

function Invoke-Sync([string]$Reason) {
    $roots = @(Get-SessionRoots)
    if (-not $roots) { throw 'Could not find the Claude desktop claude-code-sessions folder.' }
    $folders = @($roots | ForEach-Object { Get-OrgFolders $_ })
    $open = $null
    if (Get-ClaudeDesktop) { $open = Get-OpenFolderKey }
    if ($env:CSB_TEST_OPEN) {   # testing only: "<account>/<org>" Claude pretends to have open ("/" = can't tell)
        $a, $o = $env:CSB_TEST_OPEN -split '/', 2
        $open = [pscustomobject]@{ Account = $(if ($a) { $a } else { $null }); Org = $(if ($o) { $o } else { $null }) }
    }

    # Folders still linked from older versions: Claude can't save into them, so make them real.
    foreach ($f in @($folders | Where-Object Linked)) {
        Convert-ToRealFolder $f
        $f.Linked = $false
        Write-Log ("Made {0}\{1} a real folder." -f $f.Account.Substring(0, 8), $f.Org.Substring(0, 8))
    }

    # Every account x org pair we know about gets a folder, so a switch to any of them finds your sessions.
    foreach ($r in $roots) {
        $orgs = @($folders | Where-Object { $_.Root -eq $r } | ForEach-Object Org | Select-Object -Unique)
        foreach ($a in @(Get-ChildItem -LiteralPath $r -Directory -Force | Where-Object { $_.Name -match $GuidRx })) {
            foreach ($o in $orgs) {
                $p = Join-Path $a.FullName $o
                if (-not (Test-Path -LiteralPath $p)) {
                    New-Item -ItemType Directory -Force $p | Out-Null
                    $folders += [pscustomobject]@{ Root = $r; Account = $a.Name; Org = $o; Path = $p; Linked = $false }
                }
            }
        }
    }

    $hiddenDir = if ($open) { $null } else { Join-Path $Backups 'hidden-no-transcript' }
    $added = Merge-IntoPool -Sources ($folders | ForEach-Object Path) -HiddenDir $hiddenDir

    $written = 0
    foreach ($f in $folders) {
        if ($open) {
            if (-not (Test-MayWriteWhileOpen $f $open)) { continue }
            & robocopy $Pool $f.Path /E /XO /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
            Remove-Tombstoned $f.Path
        } else {
            & robocopy $Pool $f.Path /MIR /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
        }
        $written++
    }
    $count = @(Get-ChildItem $Pool -Filter 'local_*.json').Count
    $how = if ($open) { 'while Claude is open' } else { 'with Claude closed' }
    if ($added -or -not $open) { Write-Log "Synced $count sessions into $written folder(s) $how ($Reason)." }
}

# ------------------------------------------------------------------- watcher
function Stop-Tray {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -EA SilentlyContinue |
        Where-Object { ($_.CommandLine -like '*ClaudeAccountsTray.ps1*' -or $_.CommandLine -like '*ClaudeSessionBridge.ps1*watch*') -and $_.ProcessId -ne $PID } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -EA SilentlyContinue }
}

function Register-Watcher {
    # The tray app (Claude Accounts) starts at sign-in. It switches accounts and links new account folders.
    Install-Self | Out-Null
    $vbs = Join-Path $BridgeHome 'StartTray.vbs'
    $wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
    Remove-LegacyShortcuts
    Stop-Tray
    try {
        $action    = New-ScheduledTaskAction -Execute $wscript -Argument "`"$vbs`""
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
        Remove-Item (Join-Path ([Environment]::GetFolderPath('Startup')) 'ClaudeSessionBridge.lnk') -Force -EA SilentlyContinue
    } catch {
        $sh = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Startup')) 'ClaudeSessionBridge.lnk'))
        $sh.TargetPath = $wscript; $sh.Arguments = "`"$vbs`""; $sh.Save()
    }
    # Start menu entry to bring the tray icon back if you quit it
    $startDir = Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Accounts'
    New-Item -ItemType Directory -Force $startDir | Out-Null
    $sh = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $startDir 'Claude Accounts.lnk'))
    $sh.TargetPath = $wscript; $sh.Arguments = "`"$vbs`""; $sh.Description = 'Tray icon for switching Claude accounts'
    try { $pkg = Get-AppxPackage -Name 'Claude' -EA SilentlyContinue | Select-Object -First 1; if ($pkg) { $sh.IconLocation = (Join-Path $pkg.InstallLocation 'app\Claude.exe') + ',0' } } catch {}
    $sh.Save()
    Start-Process $wscript -ArgumentList "`"$vbs`""
    Write-Log 'Tray icon installed. It starts when you sign in to Windows (look near the clock).' 'Green'
}

function Unregister-Watcher {
    try { Stop-ScheduledTask -TaskName $TaskName -EA SilentlyContinue; Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -EA SilentlyContinue } catch {}
    Remove-Item (Join-Path ([Environment]::GetFolderPath('Startup')) 'ClaudeSessionBridge.lnk') -Force -EA SilentlyContinue
    Remove-Item (Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Accounts') -Recurse -Force -EA SilentlyContinue
    Remove-Item "HKCU:\Software\Classes\AppUserModelId\$ToastAppId" -Recurse -Force -EA SilentlyContinue
    Remove-Item "HKCU:\Software\Classes\$ProtocolName" -Recurse -Force -EA SilentlyContinue
    Stop-Tray
}

# ---------------------------------------------------------------- look: badges, person icon, notifications
Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
$Palette = @('#D97757', '#2F7DD1', '#2E9E6B', '#8E5BD6', '#C2417A', '#C98A12', '#1E9AA8', '#5F6B7A')
$IconDir = Join-Path $BridgeHome 'icons'
$ToastAppId = 'ClaudeSessionBridge.ClaudeAccounts'
$ProtocolName = 'claudeaccounts'

function Get-Initials([string]$n) {
    $w = @($n -split '[\s._-]+' | Where-Object { $_ })
    if ($w.Count -ge 2) { return ($w[0].Substring(0, 1) + $w[-1].Substring(0, 1)).ToUpper() }
    if ($w.Count -eq 1) { return $w[0].Substring(0, [Math]::Min(2, $w[0].Length)).ToUpper() }
    '?'
}
function Get-AccountColor([string]$n) {
    $h = 0; foreach ($ch in $n.ToCharArray()) { $h = ($h * 31 + [int]$ch) % 1000003 }
    [System.Drawing.ColorTranslator]::FromHtml($Palette[$h % $Palette.Count])
}
function New-AvatarBitmap([string]$n, [int]$Size) {
    $bmp = New-Object System.Drawing.Bitmap($Size, $Size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAliasGridFit'
    $brush = New-Object System.Drawing.SolidBrush((Get-AccountColor $n))
    $g.FillEllipse($brush, 0, 0, $Size - 1, $Size - 1)
    $txt = Get-Initials $n
    $fs = if ($txt.Length -ge 2) { $Size * 0.40 } else { $Size * 0.52 }
    $font = New-Object System.Drawing.Font('Segoe UI Semibold', [single]$fs, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $sf = New-Object System.Drawing.StringFormat; $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    $g.DrawString($txt, $font, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, [single]($Size * 0.03), $Size, $Size)), $sf)
    $g.Dispose(); $brush.Dispose(); $font.Dispose()
    $bmp
}
# The app's own logo: a white person on a warm circle.
function New-PersonBitmap([int]$Size, [string]$Hex = '#D97757') {
    $bmp = New-Object System.Drawing.Bitmap($Size, $Size)
    $g = [System.Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'
    $bg = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml($Hex))
    $g.FillEllipse($bg, 0, 0, $Size - 1, $Size - 1)
    $clip = New-Object System.Drawing.Drawing2D.GraphicsPath; $clip.AddEllipse(0, 0, $Size - 1, $Size - 1); $g.SetClip($clip)
    $w = [System.Drawing.Brushes]::White
    $hd = $Size * 0.36; $g.FillEllipse($w, [single](($Size - $hd) / 2), [single]($Size * 0.17), [single]$hd, [single]$hd)          # head
    $bw = $Size * 0.70; $g.FillEllipse($w, [single](($Size - $bw) / 2), [single]($Size * 0.60), [single]$bw, [single]($Size * 0.62))  # shoulders
    $g.Dispose(); $bg.Dispose()
    $bmp
}
function Save-Png($Bitmap, [string]$Path) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    $Bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png); $Bitmap.Dispose()
    $Path
}
function Get-AvatarPng([string]$n) {
    $safe = ($n -replace '[^\w.-]', '_')
    $p = Join-Path $IconDir "avatar-$safe.png"
    if (-not (Test-Path $p)) { Save-Png (New-AvatarBitmap $n 96) $p | Out-Null }
    $p
}
function Get-PersonPng { $p = Join-Path $IconDir 'person.png'; if (-not (Test-Path $p)) { Save-Png (New-PersonBitmap 256) $p | Out-Null }; $p }

# Gives notifications their own name and logo ("Claude Accounts") instead of "Windows PowerShell", and
# registers the claudeaccounts: link that notification buttons use. Both live under HKCU only.
function Register-NotificationApp {
    $logo = Get-PersonPng
    $k = "HKCU:\Software\Classes\AppUserModelId\$ToastAppId"
    New-Item -Path $k -Force | Out-Null
    Set-ItemProperty $k -Name DisplayName -Value 'Claude Accounts'
    Set-ItemProperty $k -Name IconUri -Value $logo
    Set-ItemProperty $k -Name IconBackgroundColor -Value 'FFD97757'
    Set-ItemProperty $k -Name ShowInSettings -Value 1 -Type DWord
    $vbs = Join-Path $BridgeHome 'OpenLink.vbs'
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $self = Join-Path $BridgeHome 'ClaudeSessionBridge.ps1'
    # The link arrives as one argument; quotes are stripped and the 'link' command validates the rest.
    $code = @'
Set a = WScript.Arguments
If a.Count > 0 Then
  q = Chr(34)
  link = Replace(a(0), q, "")
  CreateObject("WScript.Shell").Run q & "__PS__" & q & " -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File " & q & "__SELF__" & q & " link " & q & link & q, 0, False
End If
'@
    Set-Content -LiteralPath $vbs -Value ($code.Replace('__PS__', $ps).Replace('__SELF__', $self)) -Encoding ASCII
    $pk = "HKCU:\Software\Classes\$ProtocolName"
    New-Item -Path "$pk\shell\open\command" -Force | Out-Null
    Set-ItemProperty $pk -Name '(default)' -Value 'URL:Claude Accounts'
    Set-ItemProperty $pk -Name 'URL Protocol' -Value ''
    Set-ItemProperty "$pk\shell\open\command" -Name '(default)' -Value ("`"$env:WINDIR\System32\wscript.exe`" `"$vbs`" `"%1`"")
}

function ConvertTo-XmlText([string]$s) { [Security.SecurityElement]::Escape($s) }

# Shows a Windows notification as "Claude Accounts". $Badge = account name for the round picture
# (person logo if empty). $Buttons = @(@{ Text; Link }) where Link is a claudeaccounts: link.
# Returns $false if notifications are not available, so the caller can fall back.
function Show-Toast([string]$Title, [string]$Text, [string]$Badge, $Buttons, [string]$Tag = 'status', [switch]$Long) {
    try {
        if (-not (Test-Path "HKCU:\Software\Classes\AppUserModelId\$ToastAppId")) { Register-NotificationApp }
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $img = if ($Badge) { Get-AvatarPng $Badge } else { Get-PersonPng }
        $imgUri = ([uri]$img).AbsoluteUri
        $acts = ''
        if ($Buttons) {
            $acts = '<actions>' + (($Buttons | ForEach-Object {
                if ($_.Link) { "<action content=""$(ConvertTo-XmlText $_.Text)"" activationType=""protocol"" arguments=""$(ConvertTo-XmlText $_.Link)""/>" }
                else { "<action content=""$(ConvertTo-XmlText $_.Text)"" activationType=""system"" arguments=""dismiss""/>" }
            }) -join '') + '</actions>'
        }
        $dur = if ($Long) { ' duration="long"' } else { '' }
        $xml = "<toast$dur activationType=""protocol"" launch=""${ProtocolName}:open""><visual><binding template=""ToastGeneric"">" +
               "<text>$(ConvertTo-XmlText $Title)</text><text>$(ConvertTo-XmlText $Text)</text>" +
               "<image placement=""appLogoOverride"" hint-crop=""circle"" src=""$imgUri""/></binding></visual>" +
               "<audio silent=""true""/>$acts</toast>"
        $doc = New-Object Windows.Data.Xml.Dom.XmlDocument; $doc.LoadXml($xml)
        $t = New-Object Windows.UI.Notifications.ToastNotification($doc)
        $t.Tag = $Tag; $t.Group = 'claude-accounts'   # a newer status replaces the older one
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($ToastAppId).Show($t)
        return $true
    } catch { return $false }
}

# Links from notification buttons. Only acts on connectors the tool learned from your own accounts, so a
# link from anywhere else can't add an arbitrary server.
function Invoke-NotificationLink([string]$Link) {
    if ($Link -notmatch '^claudeaccounts:(?<a>open|share|keep)(?:\?u=(?<u>[^&\s]+))?/?$') { throw "Not a Claude Accounts link." }
    $act = $Matches['a']
    if ($act -eq 'open') { $NoRelaunch = $false; Start-ClaudeDesktop; return }
    $url = [uri]::UnescapeDataString($Matches['u'])
    $known = $null
    foreach ($a in @(Get-SavedAccounts)) {
        $cj = Get-AccountConnectors $a.Name
        foreach ($i in @($cj.items)) { if ((Get-NormalUrl $i.url) -eq (Get-NormalUrl $url)) { $known = $i; $from = $a.Name } }
    }
    if (-not $known) { throw "That connector isn't one Claude Accounts has seen in your accounts." }
    if ($act -eq 'keep') {
        Set-ConnectorChoice $known.url 'keep'
        [void](Show-Toast 'Got it' "$($known.name) stays in $from. You won't be asked again." $from $null 'connector')
        return
    }
    if ((Get-PcWideMcpUrls).Contains((Get-NormalUrl $known.url))) { Set-ConnectorChoice $known.url 'shared'; return }
    $id = ($known.name.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'); if (-not $id) { $id = 'connector' }
    $out = & (Get-ClaudeCli) mcp add --scope user --transport http $id $known.url 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { [void](Show-Toast "Couldn't add $($known.name)" $out.Trim() $null $null 'connector'); throw $out }
    Set-ConnectorChoice $known.url 'shared'
    [void](Show-Toast "$($known.name) is in every account now" "In a Code session, type /mcp and sign in to $($known.name) once." $null $null 'connector')
}

function Invoke-Tick {
    # Kept for older tray versions that still call "tick".
    Invoke-Sync 'tick'
}

function Invoke-Watch {
    Write-Log 'Watcher started.'
    while ($true) {
        try { Invoke-Tick } catch { Write-Log "Watcher error: $($_.Exception.Message)" }
        Start-Sleep -Seconds 420
    }
}

# The tray app dot-sources this file to share these functions without running a command.
if ($env:CSB_LIBRARY) { return }

# ----------------------------------------------------------------- commands
switch ($Command) {
    'status' {
        $roots = @(Get-SessionRoots)
        if (-not $roots) { Write-Log 'No Claude desktop session folder found.' 'Red'; break }
        foreach ($r in $roots) {
            Write-Host "`n$r" -ForegroundColor Cyan
            Get-OrgFolders $r | ForEach-Object {
                $n = @(Get-ChildItem -LiteralPath $_.Path -Filter 'local_*.json' -EA SilentlyContinue).Count
                $st = if ($_.Linked) { 'LINK (Claude cannot save here; run repair)' } else { 'folder ' }
                $c = if ($_.Linked) { 'Red' } else { 'Green' }
                Write-Host ("  {0}  account {1}  org {2}  {3,3} sessions" -f $st, $_.Account.Substring(0, 8), $_.Org.Substring(0, 8), $n) -ForegroundColor $c
            }
        }
        $pc = if (Test-Path $Pool) { @(Get-ChildItem $Pool -Filter 'local_*.json').Count } else { 0 }
        $w = [bool](Get-ScheduledTask -TaskName $TaskName -EA SilentlyContinue) -or (Test-Path (Join-Path ([Environment]::GetFolderPath('Startup')) 'ClaudeSessionBridge.lnk'))
        Write-Host "`nShared pool: $Pool ($pc sessions). Copied into each folder at every switch and every 7 minutes."
        Write-Host "Tray icon set to start at sign-in: $w"
    }
    'install' {
        $stamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
        if (Test-Path $Pool) { & robocopy $Pool (Join-Path $Backups "$stamp-install\pool") /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null }
        Invoke-Sync 'install'
        Register-Watcher
        Write-Log 'Done. Every account shares one Code sidebar, copied at each switch and every 7 minutes.' 'Green'
    }
    'repair' {
        Invoke-Sync 'repair'
        Write-Log 'Repair finished.' 'Green'
    }
    'sync' { Invoke-Sync 'timer' }
    'watch' { Invoke-Watch }
    'tick'  { Invoke-Tick }
    'tray'  { Install-Self | Out-Null; Start-Process (Join-Path $env:WINDIR 'System32\wscript.exe') -ArgumentList ('"' + (Join-Path $BridgeHome 'StartTray.vbs') + '"') }
    'accounts' {
        $cur = Get-CurrentProfile
        $saved = @(Get-SavedAccounts)
        if (-not $saved) { Write-Host 'No saved accounts yet. Sign in to Claude, then run:  save <Name>' }
        foreach ($a in $saved) {
            $mark = if ($cur -and $a.Name -eq $cur.Name) { '* ' } else { '  ' }
            $org = if ($a.OrgUuid) { $a.OrgUuid.Substring(0, 8) } else { '?' }
            Write-Host ("{0}{1,-16} account {2}  org {3}  saved {4}" -f $mark, $a.Name, $a.AccountUuid.Substring(0, 8), $org, $a.SavedAt)
        }
        if (-not $cur -and (Get-CurrentAccountUuid)) { Write-Host '  (Claude is signed in to an account/organization that is not saved yet)' }
    }
    'save' {
        Assert-Name
        $live = Get-LiveOrg
        $dup = Get-SavedAccounts | Where-Object { $_.AccountUuid -eq (Get-CurrentAccountUuid) -and $live -and $_.OrgUuid -eq $live.Org -and $_.Name -ne $Name }
        if ($dup) { Write-Log "This account and organization are already saved as '$($dup.Name -join ', ')'. Saving it as '$Name' too." 'Yellow' }
        $wasRunning = [bool](Get-ClaudeDesktop)
        Stop-ClaudeDesktop
        $r = Save-Account $Name
        Set-CurrentName $Name
        $orgTxt = if ($r.OrgUuid) { " (organization $($r.OrgUuid.Substring(0, 8)))" } else { '' }
        Write-Log "Saved the current account as '$Name'$orgTxt. Switch to it from the Claude Accounts tray icon." 'Green'
        if ($wasRunning) { Start-ClaudeDesktop }
    }
    'switch' {
        Assert-Name
        $target = Get-SavedAccounts | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
        if (-not $target) { throw "No saved account named '$Name'. Saved: $((Get-SavedAccounts).Name -join ', ')" }
        Start-AppLookup
        Stop-ClaudeDesktop
        try { Invoke-Sync 'switch' } catch { Write-Log "Could not copy sessions between accounts: $($_.Exception.Message)" 'Yellow' }
        $cur = Get-CurrentProfile
        if ($cur -and $cur.Name -eq $target.Name) { Write-Log "Already on '$Name'." }
        else {
            $acct = Get-CurrentAccountUuid
            if ($acct) {
                # Re-save what we are leaving (its sign-in refreshes over time). If it is not a saved entry,
                # keep it under an "Unsaved" name instead of overwriting another entry.
                $leavingName = if ($cur) { $cur.Name } else {
                    $lo = Get-LiveOrg
                    'Unsaved ' + $acct.Substring(0, 8) + $(if ($lo) { '-' + $lo.Org.Substring(0, 8) } else { '' })
                }
                try { Save-Account $leavingName | Out-Null } catch { Write-Log "Could not save the current account first: $($_.Exception.Message)" 'Yellow' }
            }
            Restore-Account $target
            Set-CurrentName $target.Name
            Write-Log "Switched to '$Name'." 'Green'
        }
        Start-ClaudeDesktop
    }
    'connectors' {
        Import-HistoricConnectors
        $all = @(Get-ConnectorOverview)
        if (-not $all) { Write-Host 'No connectors seen yet. They show up here after you use Claude in each saved account.' }
        foreach ($c in $all) {
            $where = if ($c.PcWide) { 'all accounts (on this PC)' } else { 'only in ' + ($c.Accounts -join ', ') }
            $ch = if ($c.Choice -eq 'keep') { '  [kept in its account]' } else { '' }
            Write-Host ("{0,-16} {1}{2}" -f $c.Name, $where, $ch)
        }
    }
    'share-connector' {
        # usage: share-connector <Name> <Url>  (the URL is passed in the second slot)
        $url = $NewName
        if (-not $Name -or -not $url -or $url -notmatch '^https://') { throw 'usage: share-connector <Name> <https URL>' }
        if ((Get-PcWideMcpUrls).Contains((Get-NormalUrl $url))) { Write-Log "$Name is already available in every account." 'Green'; Set-ConnectorChoice $url 'shared'; break }
        $id = ($Name.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'); if (-not $id) { $id = 'connector' }
        $cli = Get-ClaudeCli
        $out = & $cli mcp add --scope user --transport http $id $url 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "Couldn't add ${Name}: $($out.Trim())" }
        Set-ConnectorChoice $url 'shared'
        Write-Log "$Name is now available in every account's Code tab. The first time a session uses it, sign in to $Name once (type /mcp in a session)." 'Green'
    }
    'keep-connector' {
        $url = $NewName
        if (-not $url) { throw 'usage: keep-connector <Name> <URL>' }
        Set-ConnectorChoice $url 'keep'
        Write-Log "OK, $Name stays in its own account. You won't be asked again." 'Green'
    }
    'link' {   # a claudeaccounts: link from a notification button
        try { Invoke-NotificationLink $Name } catch { Write-Log "Link refused: $($_.Exception.Message)"; exit 1 }
    }
    'rename' {
        Assert-Name
        if (-not $NewName -or $NewName -notmatch '^[\w .-]{1,40}$') { throw 'Give the new name, e.g.:  rename "Unsaved 563a8dfc" Personal' }
        $src = Join-Path $Profiles $Name; $dst = Join-Path $Profiles $NewName
        if (-not (Test-Path -LiteralPath $src)) { throw "No saved account named '$Name'." }
        if ((Test-Path -LiteralPath $dst) -and $Name -ne $NewName) { throw "'$NewName' is already used." }
        Move-Item -LiteralPath $src -Destination $dst
        $pf = Join-Path $dst 'profile.json'; $m = Read-Json $pf; $m.name = $NewName; $m | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $pf -Encoding UTF8
        $state = Read-Json $StateFile
        if ($state -and $state.name -eq $Name) { $state.name = $NewName; $state | ConvertTo-Json | Set-Content -LiteralPath $StateFile -Encoding UTF8 }
        Write-Log "Renamed '$Name' to '$NewName'." 'Green'
    }
    'forget' {
        Assert-Name
        if (-not (Test-Path -LiteralPath (Join-Path $Profiles $Name))) { throw "No saved account named '$Name'." }
        Remove-Item -LiteralPath (Join-Path $Profiles $Name) -Recurse -Force -EA SilentlyContinue
        Write-Log "Forgot '$Name'." 'Green'
    }
    'uninstall' {
        Unregister-Watcher
        $wasRunning = Wait-ClaudeClosed
        $n = 0
        foreach ($f in @(Get-SessionRoots | ForEach-Object { Get-OrgFolders $_ } | Where-Object Linked)) {
            [IO.Directory]::Delete($f.Path, $false)          # removes the junction only, never the pool
            New-Item -ItemType Directory -Force $f.Path | Out-Null
            & robocopy $Pool $f.Path /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
            $n++
        }
        Write-Log "Unlinked $n folder(s). Each one keeps a full copy of your sessions. The pool stays at $Pool." 'Green'
        Start-ClaudeDesktop
    }
}

exit 0
