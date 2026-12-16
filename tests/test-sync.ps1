# Checks the copy logic on made-up folders in %TEMP%. It never touches Claude's real folders.
# Run:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\test-sync.ps1
param([string]$Script = (Join-Path $PSScriptRoot '..\ClaudeSessionBridge.ps1'))
$ErrorActionPreference = 'Stop'
$T = Join-Path $env:TEMP ('csb-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$A = '11111111-1111-1111-1111-111111111111'; $B = '22222222-2222-2222-2222-222222222222'
$O1 = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'; $O2 = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
$home_ = Join-Path $T 'home'; $root = Join-Path $T 'sessions'; $tr = Join-Path $T 'transcripts'
$pool = Join-Path $home_ 'pool'
New-Item -ItemType Directory -Force $pool, $tr, "$root\$A", "$root\$B" | Out-Null
$now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
function Rec($dir, $id, $t, $title) {
    '{"sessionId":"local_' + $id + '","cliSessionId":"cli' + $id + '","title":"' + $title + '","lastActivityAt":' + $t + ',"createdAt":' + $t + '}' |
        Set-Content -LiteralPath (Join-Path $dir "local_$id.json") -Encoding ASCII -NoNewline
    (Get-Item (Join-Path $dir "local_$id.json")).LastWriteTimeUtc = [DateTimeOffset]::FromUnixTimeMilliseconds($t).UtcDateTime
}
foreach ($i in 's1', 's2', 's3') { New-Item -ItemType File -Force "$tr\x\cli$i.jsonl" | Out-Null }
Rec $pool 's1' ($now - 100000) 'one'
Rec $pool 's2' ($now - 100000) 'two'
# old layout: every folder is a link to the pool
foreach ($p in "$root\$A\$O1", "$root\$A\$O2", "$root\$B\$O1") { New-Item -ItemType Junction -Path $p -Target $pool | Out-Null }

$env:CSB_HOME = $home_; $env:CSB_TEST_ROOT = $root; $env:CSB_TEST_TRANSCRIPTS = $tr; $env:CSB_TEST_DATA = '1'
$fail = 0
function Check($cond, $msg) { if ($cond) { Write-Host "PASS $msg" -ForegroundColor Green } else { Write-Host "FAIL $msg" -ForegroundColor Red; $script:fail++ } }
function Ids($p) { @(Get-ChildItem -LiteralPath $p -Filter 'local_*.json' | ForEach-Object { $_.BaseName.Substring(6) } | Sort-Object) -join ',' }
function Title($p, $id) { (Get-Content -LiteralPath (Join-Path $p "local_$id.json") -Raw | ConvertFrom-Json).title }
function IsLink($p) { [bool]((Get-Item -LiteralPath $p -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) }
function Run { & powershell -NoProfile -ExecutionPolicy Bypass -File $Script sync | Out-Null; if ($LASTEXITCODE) { throw "sync exit $LASTEXITCODE" } }

# 1. Claude closed: links become real folders holding every session; B gets the O2 folder too
$env:CSB_TEST_OPEN = $null
Run
foreach ($p in "$root\$A\$O1", "$root\$A\$O2", "$root\$B\$O1", "$root\$B\$O2") {
    Check ((Test-Path $p) -and -not (IsLink $p)) "real folder: $(Split-Path $p -Leaf) under $((Split-Path (Split-Path $p) -Leaf).Substring(0,4))"
    Check ((Ids $p) -eq 's1,s2') "has s1,s2: $p"
}
Check ((Ids $pool) -eq 's1,s2') 'pool still intact'

# 2. Claude open in A/O1: a new chat, a renamed chat, a deleted chat there
$open = "$root\$A\$O1"
Rec $open 's3' ($now - 5000) 'three'
Rec $open 's1' ($now - 4000) 'one renamed'
Remove-Item "$open\local_s2.json"; Set-Content "$open\deleted_s2" ([string]($now - 3000)) -Encoding ASCII -NoNewline
$before = (Get-ChildItem $open | ForEach-Object { $_.Name + '@' + $_.LastWriteTimeUtc.Ticks }) -join '|'
$env:CSB_TEST_OPEN = "$A/$O1"
Run
$after = (Get-ChildItem $open | ForEach-Object { $_.Name + '@' + $_.LastWriteTimeUtc.Ticks }) -join '|'
Check ($before -eq $after) 'open folder untouched while Claude runs'
foreach ($p in "$root\$A\$O2", "$root\$B\$O1", "$root\$B\$O2") {
    Check ((Ids $p) -eq 's1,s3') "new chat arrives, deleted chat leaves: $p ($(Ids $p))"
    Check ((Title $p 's1') -eq 'one renamed') "rename arrives: $p"
}

# 3. Open org unknown for account A: A's folders are left alone, B's still get updates
Rec "$root\$B\$O1" 's1' ($now - 1000) 'renamed in B'
$env:CSB_TEST_OPEN = "$A/"
$aO2 = (Get-ChildItem "$root\$A\$O2" | ForEach-Object { $_.Name + '@' + $_.LastWriteTimeUtc.Ticks }) -join '|'
Run
Check ($aO2 -eq ((Get-ChildItem "$root\$A\$O2" | ForEach-Object { $_.Name + '@' + $_.LastWriteTimeUtc.Ticks }) -join '|')) 'unknown org: all of that login''s folders untouched'
Check ((Title "$root\$B\$O2" 's1') -eq 'renamed in B') 'other login still updated'

# 4. Nothing known about what's open: writes nowhere
$env:CSB_TEST_OPEN = '/'
Rec "$root\$B\$O2" 's1' ($now - 500) 'latest'
Run
Check ((Title "$root\$B\$O1" 's1') -eq 'renamed in B') 'nothing known: no folder written'

# 5. Claude closed again: every folder identical, newest wins
$env:CSB_TEST_OPEN = $null
Run
foreach ($p in "$root\$A\$O1", "$root\$A\$O2", "$root\$B\$O1", "$root\$B\$O2") {
    Check ((Ids $p) -eq 's1,s3') "closed sync ids: $p"
    Check ((Title $p 's1') -eq 'latest') "closed sync newest wins: $p"
}

Remove-Item -Recurse -Force $T
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASSED' -ForegroundColor Green }
