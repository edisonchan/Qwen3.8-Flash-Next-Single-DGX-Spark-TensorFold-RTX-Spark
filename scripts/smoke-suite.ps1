# smoke-suite.ps1 -- repeatable Windows-side smoke tests (idempotent, engine-safe).
# Run:  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\smoke-suite.ps1
#       pwsh      -NoProfile -File scripts\smoke-suite.ps1
# Root auto-detection: prefers the -Root parameter, then walks up from the script
# location until a directory containing menu.ps1 is found (so the file works both
# in-repo at scripts\ and as a standalone copy anywhere).
# NEVER launches or stops the engine; DRY_RUN / missing paths / already-stopped paths only.
# Exit code 0 = all pass, 1 = at least one fail. Each case prints PASS/FAIL with evidence.
#
# Why this file exists: interactive menu debugging in 2026-12 surfaced three 5.1 parse
# breakages (mojibake fullwidth punctuation in UTF-8-no-BOM files) that ad-hoc testing
# kept rediscovering. This suite makes those regressions repeatable:
#   T1  every script parses under BOTH pwsh 7 and Windows PowerShell 5.1 (catches encoding bugs)
#   T2-T5 build.ps1 preflight: full detect, single-tool -InstallZig/-InstallVsBt, missing-tool path
#   T6-T11 menu [7] toolchain-setup routing (auto/Zig/VS/CUDA/back/invalid) via extracted functions
#   T12-T14 start.ps1 DRY_RUN + missing-paths error, stop.ps1 no-engine cleanliness
#   T15 config.ps1 malformed .env_windows tolerance
#   T16 menu language switch round-trip (writes MENU_LANG into .env_windows, restores original)
#   T17 encoding invariants: BOM present on files containing Chinese, no mojibake artifacts

param([switch]$Quiet, [string]$Root)

$ErrorActionPreference = 'Continue'
if (-not $Root) {
  # walk up from the script's own directory looking for menu.ps1 (repo root marker)
  $d = $PSScriptRoot
  for ($i = 0; $i -lt 5 -and $d; $i++) {
    if (Test-Path (Join-Path $d 'menu.ps1')) { $Root = $d; break }
    $d = Split-Path -Parent $d
  }
}
if (-not $Root -or -not (Test-Path (Join-Path $Root 'menu.ps1'))) {
  Write-Error "smoke-suite: cannot locate repo root (menu.ps1 marker). Pass -Root <path>."
  exit 2
}
Write-Output ("smoke-suite root: " + $Root)
$script:PASS = 0; $script:FAIL = 0; $script:CASES = @()

function Record {
  param([string]$Name, [bool]$Ok, [string]$Evidence = '')
  if ($Ok) { $script:PASS++ } else { $script:FAIL++ }
  $script:CASES += ('{0}  {1}  {2}' -f ($(if ($Ok) { 'PASS' } else { 'FAIL' })), $Name, $Evidence)
}

function Test-Parse {
  param([string]$Shell, [string]$File)
  & $Shell -NoProfile -NonInteractive -Command "`$err=`$null;`$null=[System.Management.Automation.Language.Parser]::ParseFile('$File',[ref]`$null,[ref]`$err); if(`$err){exit 1}else{exit 0}" 2>$null
  return ($LASTEXITCODE -eq 0)
}

function Extract-Fn {
  param([string]$Src, [string]$Name)
  $m = [regex]::Match($Src, ('function ' + [regex]::Escape($Name) + '\s*\{'), 'Multiline')
  if (-not $m.Success) { return $null }
  $depth = 0; $start = $m.Index
  for ($i = $m.Index + $m.Length - 1; $i -lt $Src.Length; $i++) {
    if ($Src[$i] -eq '{') { $depth++ } elseif ($Src[$i] -eq '}') { $depth--; if ($depth -eq 0) { return $Src.Substring($start, $i - $start + 1) } }
  }
  return $null
}

$scripts = @('menu.ps1','build.ps1','start.ps1','stop.ps1',
             'scripts\config.ps1','scripts\download-model.ps1','scripts\apply-patches.ps1',
             'scripts\banner.ps1','scripts\build-gpl-video.ps1','scripts\build-video.ps1',
             'scripts\package-release.ps1','scripts\smoke-suite.ps1')

# ---- T1: parse under both interpreters ----
foreach ($shell in @('pwsh','powershell')) {
  if (-not (Get-Command $shell -ErrorAction SilentlyContinue)) { Record ("T1 skip: $shell not installed") $true 'interpreter absent (pwsh-first menu.bat handles it)'; continue }
  foreach ($f in $scripts) {
    $full = Join-Path $Root $f
    if (-not (Test-Path $full)) { Record ("T1 parse $f") $false 'file missing'; continue }
    Record ("T1 parse $f under $shell") (Test-Parse $Shell $full) ''
  }
}

# ---- T17: encoding invariants (BOM on CJK files, no mojibake) ----
$artifacts = @([char]0x951B,[char]0x947F,[char]0x949A,[char]0x93C6,[char]0x9525,[char]0x94C4,[char]0x946B,[char]0x9579,[char]0x93A4,[char]0x94DC,[char]0x94C3,[char]0x9452,[char]0x946D,[char]0x9482,[char]0x94ED,[char]0x9493)
foreach ($f in @('menu.ps1','scripts\download-model.ps1')) {
  $full = Join-Path $Root $f
  $bytes = [System.IO.File]::ReadAllBytes($full)
  $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191)
  $text = if ($hasBom) { [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3) } else { [System.Text.Encoding]::UTF8.GetString($bytes) }
  $hasCJK = $text -match '[\u4E00-\u9FFF]'
  if (-not $hasCJK) { Record ("T17 encoding $f") $true 'no CJK (BOM optional)'; continue }
  $moji = $false
  foreach ($a in $artifacts) { if ($text.Contains([string]$a)) { $moji = $true; break } }
  Record ("T17 encoding $f") ($hasBom -and -not $moji) ("BOM=$hasBom mojibake=$moji")
}

# ---- T2-T5: build.ps1 preflight paths ----
$out = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'build.ps1') -PreflightOnly 2>&1
$okLines = ($out | Select-String '\[ OK \]').Count
Record 'T2 build.ps1 -PreflightOnly full detection' (($LASTEXITCODE -eq 0) -and (($out | Select-String 'PreflightOnly: detection complete').Count -gt 0)) "OK-lines=$okLines"

$out = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'build.ps1') -PreflightOnly -InstallZig 2>&1
Record 'T3 -InstallZig single-tool mode' (($LASTEXITCODE -eq 0) -and (($out | Select-String 'single-tool install mode').Count -gt 0)) ''

$out = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'build.ps1') -PreflightOnly -InstallVsBt 2>&1
Record 'T4 -InstallVsBt single-tool mode' (($LASTEXITCODE -eq 0) -and (($out | Select-String 'single-tool install mode').Count -gt 0)) ''

# missing tool with NoAutoSetup: detection must print MISS + actionable hint, PreflightOnly exits 0 (detect-only never throws)
# 6>&1 needed: Write-Host rides the Information stream (6) in pwsh 7, invisible to plain 2>&1
$out = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'build.ps1') -PreflightOnly -ZigExe 'D:\nope\zig.exe' -NoAutoSetup 6>&1 2>&1
$miss = ($out | Select-String 'Zig not found').Count -gt 0
$hint = ($out | Select-String 'ZIG_DIR|install Zig manually|To install Zig manually').Count -gt 0
Record 'T5 missing Zig + NoAutoSetup -> MISS + hint, no crash' ($miss -and $hint) "exit=$LASTEXITCODE (0 expected: detect-only)"

# ---- T6-T11: menu [7] routing via extracted functions (mocked Read-Host) ----
$menuSrc = [System.IO.File]::ReadAllText((Join-Path $Root 'menu.ps1'), [System.Text.Encoding]::UTF8)
foreach ($fnName in @('Do-ToolchainCheck','Do-ToolchainSetup','Do-CudaInstall','Get-BuildZigArgs','Save-ZigDirToEnv','Read-EnvValue','Set-EnvValue','Get-Effective')) {
  $body = Extract-Fn $menuSrc $fnName
  if ($body) { Invoke-Expression $body } else { Record ("T6 extract $fnName") $false 'not found'; continue }
}
$script:Lang = 'en'
function L { param($en,$zh) if ($script:Lang -eq 'zh') { return $zh }; return $en }
# Say/SayErr stubs log into a StringBuilder instead of Write-Host: menu output is then
# assertable regardless of interpreter (5.1 cannot redirect Write-Host via 6>&1).
$script:MenuLog = New-Object System.Text.StringBuilder
function Say { param($m) [void]$script:MenuLog.AppendLine("[menu] $m") }
function SayErr { param($m) [void]$script:MenuLog.AppendLine("[menu][ERR] $m") }
function Pause-Back { }
function Run-Child { param($p,$a) $script:RanChild = @{ p=$p; a=$a }; return 0 }
$script:Answers = @()
function global:Read-Host { param($m) $a = $script:Answers[0]; if ($script:Answers.Count -gt 1) { $script:Answers = $script:Answers[1..($script:Answers.Count-1)] }; return $a }
# mock global Write-Host so Do-ToolchainSetup's direct Write-Host calls (e.g. the CUDA
# branch) land in MenuLog too -- Write-Host is not capturable via 6>&1 under 5.1.
function global:Write-Host { param([object]$Object) if ($null -ne $Object) { [void]$script:MenuLog.AppendLine([string]$Object) } }

$script:RanChild = $null
$null = Do-ToolchainCheck 2>&1
Record 'T6 menu[6] routes to build -PreflightOnly' (($null -ne $script:RanChild) -and ($script:RanChild.a -contains '-PreflightOnly')) ''

$script:Answers = @('1','y'); $script:RanChild = $null
$null = Do-ToolchainSetup 2>&1
Record 'T7 menu[7]->[1] auto path' (($null -ne $script:RanChild) -and ($script:RanChild.a -contains 'preflight')) ''

$script:Answers = @('2'); $script:RanChild = $null
$null = Do-ToolchainSetup 2>&1
Record 'T8 menu[7]->[2] Zig-only' (($null -ne $script:RanChild) -and ($script:RanChild.a -contains '-InstallZig')) ''

$script:Answers = @('3'); $script:RanChild = $null
$null = Do-ToolchainSetup 2>&1
Record 'T9 menu[7]->[3] VS-only' (($null -ne $script:RanChild) -and ($script:RanChild.a -contains '-InstallVsBt')) ''

$script:Answers = @('4','3'); $script:RanChild = $null
$script:MenuLog.Length = 0
$null = Do-ToolchainSetup 2>&1
$c134 = $script:MenuLog.ToString() -match 'cuda-13-4-3-download-archive'
$c135 = $script:MenuLog.ToString() -match 'cuda-downloads'
Record 'T10 menu[7]->[4]->[3] CUDA official links, no child run' ($c134 -and $c135 -and ($null -eq $script:RanChild)) ("links=" + ($script:MenuLog.ToString() -match 'cuda-'))

# Do-CudaInstall sub-menu: invalid choice and back must not download or elevate (safe dry-runs)
$script:Answers = @('4','9'); $script:RanChild = $null
$script:MenuLog.Length = 0
$null = Do-ToolchainSetup 2>&1
Record 'T10b menu[7]->[4] invalid CUDA choice, no download' ($null -eq $script:RanChild) ''
$script:Answers = @('4','0'); $script:RanChild = $null
$script:MenuLog.Length = 0
$null = Do-ToolchainSetup 2>&1
Record 'T10c menu[7]->[4] back exits sub-menu, no download' ($null -eq $script:RanChild) ''

$script:Answers = @('0'); $script:RanChild = $null
$null = Do-ToolchainSetup 2>&1
Record 'T11 menu[7]->[0] back does nothing' ($null -eq $script:RanChild) ''

$script:Answers = @('zz'); $script:RanChild = $null
$script:MenuLog.Length = 0
$null = Do-ToolchainSetup 2>&1
Record 'T12 menu[7] invalid choice message' ($script:MenuLog.ToString() -match 'invalid choice') ''

# ---- T13-T15: start/stop paths ----
$env:DRY_RUN = '1'
$out = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'start.ps1') 2>&1
$env:DRY_RUN = $null
Record 'T13 start.ps1 DRY_RUN prints engine command, no launch' (($out | Select-String 'tensorfold-native serve|DRY RUN|dry run').Count -gt 0) "exit=$LASTEXITCODE"

$env:CHECKPOINT = 'D:\definitely\missing\weights.safetensors'
$env:DIST_DIR = 'D:\definitely\missing\dist'
$out = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'start.ps1') 2>&1
$env:CHECKPOINT = $null; $env:DIST_DIR = $null
Record 'T14 start.ps1 missing paths -> actionable error, nonzero exit' ((($out | Select-String 'missing|MISSING|not found').Count -gt 0) -and ($LASTEXITCODE -ne 0)) "exit=$LASTEXITCODE"

$out = & pwsh -NoProfile -NonInteractive -File (Join-Path $Root 'stop.ps1') 2>&1
Record 'T15 stop.ps1 no-engine-running exits cleanly' ($LASTEXITCODE -eq 0) ''

# ---- T16: config.ps1 malformed .env_windows tolerance ----
$envCopy = Join-Path $env:TEMP 'env_windows_malformed_smoke'
Copy-Item (Join-Path $Root '.env_windows') $envCopy -Force
@'


GARBAGE LINE WITHOUT EQUALS
=NOKEY
PORT=notanumber
'@ | Add-Content $envCopy -Encoding UTF8
$origDir = Get-Location
# config.ps1 reads ./.env_windows relative to its own root; copy the malformed file over a temp root instead
$tmpRoot = Join-Path $env:TEMP 'smoke-config-root'
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
Copy-Item (Join-Path $Root 'scripts\config.ps1') $tmpRoot -Force
Copy-Item $envCopy (Join-Path $tmpRoot '.env_windows') -Force
$out = & pwsh -NoProfile -NonInteractive -Command ". '$tmpRoot\config.ps1'; Write-Output ('CONFIG-OK=' + `$?)" 2>&1
$ok = ($out | Select-String 'CONFIG-OK=True').Count -gt 0
Record 'T16 config.ps1 tolerates malformed .env_windows' $ok ($out | Select-Object -First 1)
Remove-Item $envCopy, $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
Set-Location $origDir

# ---- T16b: language switch round-trip via extracted Set-EnvValue (restores original bytes) ----
$langEnv = Join-Path $Root '.env_windows'
$orig = [System.IO.File]::ReadAllText($langEnv, [System.Text.Encoding]::UTF8)
try {
  $EnvFile = $langEnv
  Set-EnvValue 'MENU_LANG' 'zh'
  $zhOk = ([System.IO.File]::ReadAllText($langEnv, [System.Text.Encoding]::UTF8)) -match 'MENU_LANG=zh'
  Set-EnvValue 'MENU_LANG' 'en'
  $enOk = ([System.IO.File]::ReadAllText($langEnv, [System.Text.Encoding]::UTF8)) -match 'MENU_LANG=en'
  Record 'T16b language switch MENU_LANG zh->en round-trip' ($zhOk -and $enOk) ''
} catch {
  Record 'T16b language switch round-trip' $false ("exception: " + $_.Exception.Message)
} finally {
  [System.IO.File]::WriteAllText($langEnv, $orig, (New-Object System.Text.UTF8Encoding($false)))
}

# ---- tally ----
Write-Output ''
Write-Output '====================================================='
Write-Output ("SMOKE SUITE RESULT: PASS=$script:PASS FAIL=$script:FAIL TOTAL=" + ($script:PASS + $script:FAIL))
Write-Output '====================================================='
foreach ($c in $script:CASES) { Write-Output $c }
if ($script:FAIL -gt 0) { exit 1 } else { exit 0 }
