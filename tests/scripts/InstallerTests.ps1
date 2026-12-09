#requires -Version 7.0
param()

$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$installer = Join-Path $repoRoot 'installer/install.ps1'
$testParent = Join-Path $repoRoot '.work/installer-tests'
$testRoot = Join-Path $testParent ([Guid]::NewGuid().ToString('N'))
$utf8 = [Text.UTF8Encoding]::new($false)
$freshConfig = "[Logging]`r`nUnityLogListening = false`r`n[Logging.Console]`r`nEnabled = false`r`n"
$passed = 0
$powershell = (Get-Command powershell.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
[IO.Directory]::CreateDirectory($testRoot) | Out-Null

function Write-Fixture([string]$Path, [string]$Text = 'fixture') {
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) | Out-Null
    [IO.File]::WriteAllText($Path, $Text, $utf8)
}

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Text([string]$Path, [string]$Expected) {
    Assert-True (Test-Path -LiteralPath $Path -PathType Leaf) "Missing fixture output: $Path"
    $actual = [IO.File]::ReadAllText($Path)
    if ($actual -cne $Expected) { throw "Unexpected content in ${Path}: <$actual>, expected <$Expected>" }
}

function Invoke-InstallerCase([string]$Name, [scriptblock]$Test) {
    & $Test
    $script:passed++
    Write-Output "PASS installer: $Name"
}

function New-Package([string]$Name) {
    $root = Join-Path $testRoot $Name
    foreach ($relative in @(
        'BepInEx/core/BepInEx.Core.dll', 'BepInEx/core/BepInEx.Unity.IL2CPP.dll', 'BepInEx/core/Il2CppInterop.Runtime.dll',
        'BepInEx/patchers/runtime-patcher.dll', 'dotnet/coreclr.dll', 'dotnet/host/fxr/fixture.dll',
        'winhttp.dll', 'doorstop_config.ini', '.doorstop_version', 'changelog.txt', 'LICENSE-BepInEx.txt',
        'BepInEx/plugins/AstralPartyKoreanPlugin/AstralPartyKoreanPlugin.dll',
        'BepInEx/plugins/AstralPartyKoreanPlugin/astralkorean_fonts.bundle'
    )) { Write-Fixture (Join-Path $root $relative) "package:$relative" }
    Write-Fixture (Join-Path $root 'BepInEx/config/BepInEx.cfg') $freshConfig
    Write-Fixture (Join-Path $root 'original-game.dat') 'must never be copied'
    Copy-Item -LiteralPath $installer -Destination (Join-Path $root 'install.ps1')
    Copy-Item -LiteralPath (Join-Path $repoRoot 'installer/install.bat') -Destination (Join-Path $root 'install.bat')
    return $root
}

function New-Game([string]$Root, [string]$Variant = 'INT') {
    Write-Fixture (Join-Path $Root "AstralParty_$Variant.exe") 'original executable'
    Write-Fixture (Join-Path $Root 'AstralParty_Data/globalgamemanagers') 'original game data'
    return $Root
}

function New-Steam([string]$Name) {
    $root = Join-Path $testRoot "$Name/Steam"
    $library = Join-Path $testRoot "$Name/Second Steam Library"
    [IO.Directory]::CreateDirectory($library) | Out-Null
    $escaped = $library.Replace('\', '\\')
    Write-Fixture (Join-Path $root 'steamapps/libraryfolders.vdf') @"
"libraryfolders"
{
    "0" { "path" "$($root.Replace('\', '\\'))" }
    "1"
    {
        "path" "$escaped"
        "apps" { "2622000" "123" }
    }
}
"@
    return @{ Root = $root; Library = $library }
}

# The child really executes the installer in Windows PowerShell 5.1. Only process discovery, the Steam
# session registry entry and launching are replaced, so tests cannot inspect or launch real games or Steam.
$runner = Join-Path $testRoot 'run-installer.ps1'
Write-Fixture $runner @'
#requires -Version 5.1
param([string]$Installer, [string]$ArgumentsPath, [string]$StateRoot, [string]$Mode)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1) { throw 'Expected Windows PowerShell 5.1.' }
[IO.File]::WriteAllText((Join-Path $StateRoot 'ansi-codepage.txt'), [string][Text.Encoding]::Default.CodePage)
# Mode nosteam: Steam is closed until the installer starts it.
function Test-FakeSteamRunning {
    if ($Mode -ne 'nosteam') { return $true }
    return [IO.File]::Exists((Join-Path $StateRoot 'steam.json'))
}
function Get-Process {
    param([string[]]$Name, [string]$ErrorAction)
    if ($Name -contains 'steam') {
        if (-not (Test-FakeSteamRunning)) { return }
        return [pscustomobject]@{ ProcessName = 'steam'; Id = 4242; MainWindowHandle = [IntPtr]::Zero }
    }
    if ($Mode -eq 'running') { return [pscustomobject]@{ ProcessName = 'AstralParty_INT' } }
    # After the fake launch, report the game with a window so the installer stops waiting.
    if ([IO.File]::Exists((Join-Path $StateRoot 'launch.json'))) { return [pscustomobject]@{ ProcessName = $Name[0]; MainWindowHandle = [IntPtr]1 } }
    $retried = Join-Path $StateRoot 'retried'
    if ($Mode -eq 'retry' -and -not [IO.File]::Exists($retried)) {
        [IO.File]::WriteAllText($retried, 'first probe')
        return [pscustomobject]@{ ProcessName = 'AstralParty_CN' }
    }
}
$registryPath = Join-Path $StateRoot 'registry.json'
$registryEntries = $null
if ([IO.File]::Exists($registryPath)) { $registryEntries = [IO.File]::ReadAllText($registryPath) | ConvertFrom-Json }
function Get-ItemProperty {
    param([string]$LiteralPath, [string]$ErrorAction)
    if ($LiteralPath -eq 'HKCU:\Software\Valve\Steam\ActiveProcess') {
        # Signed in only while the fake Steam runs; a closed Steam leaves a stale pid with no account.
        if (Test-FakeSteamRunning) { return [pscustomobject]@{ pid = 4242; ActiveUser = 77 } }
        return [pscustomobject]@{ pid = 4242; ActiveUser = 0 }
    }
    if ($null -ne $registryEntries) {
        $entry = $registryEntries.PSObject.Properties[$LiteralPath]
        if ($null -ne $entry) { return $entry.Value }
    }
}
function Start-Process {
    param([string]$FilePath, [string]$WorkingDirectory, [string[]]$ArgumentList)
    if ($Mode -eq 'launchfail') { throw (New-Object ComponentModel.Win32Exception('Simulated launch failure')) }
    if ([IO.Path]::GetFileName($FilePath) -eq 'steam.exe') {
        $gameStarted = [IO.File]::Exists((Join-Path $StateRoot 'launch.json'))
        @{ FilePath = $FilePath; ArgumentList = $ArgumentList; GameStartedFirst = $gameStarted } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $StateRoot 'steam.json') -Encoding UTF8
        return
    }
    @{ FilePath = $FilePath; WorkingDirectory = $WorkingDirectory; SteamAppId = $env:SteamAppId; SteamGameId = $env:SteamGameId } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $StateRoot 'launch.json') -Encoding UTF8
}
$arguments = @{}
$values = [IO.File]::ReadAllText($ArgumentsPath) | ConvertFrom-Json
foreach ($property in $values.PSObject.Properties) { $arguments[$property.Name] = $property.Value }
& $Installer @arguments
exit $LASTEXITCODE
'@

function Invoke-Install([hashtable]$Arguments, [string[]]$InputLines = @(), [string]$Mode = '', [hashtable]$Registry = @{}) {
    $state = Join-Path $testRoot ('invocation-' + [Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($state) | Out-Null
    $argumentsPath = Join-Path $state 'arguments.json'
    Write-Fixture $argumentsPath ($Arguments | ConvertTo-Json)
    if ($Registry.Count -gt 0) { Write-Fixture (Join-Path $state 'registry.json') ($Registry | ConvertTo-Json -Depth 4) }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $powershell
    $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Installer "{1}" -ArgumentsPath "{2}" -StateRoot "{3}"' -f $runner, $installer, $argumentsPath, $state
    if ($Mode) { $start.Arguments += ' -Mode "' + $Mode + '"' }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        $process.Start() | Out-Null
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        foreach ($line in $InputLines) { $process.StandardInput.WriteLine($line) }
        $process.StandardInput.Close()
        if (-not $process.WaitForExit(30000)) { $process.Kill(); throw 'Installer child timed out (unexpected prompt or hang).' }
        $result = [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult(); State = $state }
        $script:windowsAnsiCodePage = [int][IO.File]::ReadAllText((Join-Path $state 'ansi-codepage.txt'))
        return $result
    } finally { $process.Dispose() }
}

function Assert-Success($Result) {
    if ($Result.ExitCode -ne 0) { throw "Installer failed: $($Result.Output)" }
}

function Assert-OriginalGame([string]$Root, [string]$Variant = 'INT') {
    Assert-Text (Join-Path $Root "AstralParty_$Variant.exe") 'original executable'
    Assert-Text (Join-Path $Root 'AstralParty_Data/globalgamemanagers') 'original game data'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $Root 'original-game.dat'))) 'Installer copied an unrelated root file.'
}

try {
    $package = New-Package 'full package'
    $emptySteam = New-Steam 'empty'
    $plugin = 'BepInEx/plugins/AstralPartyKoreanPlugin'
    $cfgRelative = 'BepInEx/config/BepInEx.cfg'
    $consoleLf = "[Logging.Console]`nEnabled = false`n"
    $consoleCrLf = "[Logging.Console]`r`nEnabled = false`r`n"

    Invoke-InstallerCase 'distribution encodings: ASCII batch and BOM UTF-8 PowerShell' {
        $bytes = [IO.File]::ReadAllBytes($installer)
        Assert-True ($bytes.Length -gt 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) 'Installer needs a UTF-8 BOM for Korean in Windows PowerShell.'
        $batchBytes = [IO.File]::ReadAllBytes((Join-Path $repoRoot 'installer/install.bat'))
        Assert-True (@($batchBytes | Where-Object { $_ -gt 127 }).Count -eq 0) 'Batch must be ASCII.'
        $batch = [Text.Encoding]::ASCII.GetString($batchBytes)
        Assert-True ($batch.Contains('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*') -and $batch.Contains('pause')) 'Batch must forward arguments and pause.'
    }
    Invoke-InstallerCase 'single installation discovered in escaped second Steam library; fresh runtime and NoLaunch' {
        $steam = New-Steam 'single'
        $game = New-Game (Join-Path $steam.Library 'steamapps/common/Astral Party/8vJXnINT')
        $result = Invoke-Install @{ PackageRoot = $package; SteamRoot = $steam.Root; Yes = $true; NoLaunch = $true }
        Assert-Success $result
        foreach ($relative in @('BepInEx/core/BepInEx.Core.dll', 'dotnet/host/fxr/fixture.dll', 'winhttp.dll', 'doorstop_config.ini', '.doorstop_version', 'changelog.txt', 'LICENSE-BepInEx.txt', 'BepInEx/patchers/runtime-patcher.dll')) {
            Assert-Text (Join-Path $game $relative) "package:$relative"
        }
        Assert-Text (Join-Path $game $cfgRelative) $freshConfig
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game 'install.ps1'))) 'Installer scripts must not be copied.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $result.State 'launch.json'))) '-NoLaunch launched the game.'
        Assert-OriginalGame $game
    }
    Invoke-InstallerCase 'multiple editions require a choice; Edition selects CN without prompting' {
        $steam = New-Steam 'multiple'
        $int = New-Game (Join-Path $steam.Root 'steamapps/common/Astral Party/8vJXnINT')
        $cn = New-Game (Join-Path $steam.Root 'steamapps/common/Astral Party/8vJXn6CN') 'CN'
        $result = Invoke-Install @{ PackageRoot = $package; SteamRoot = $steam.Root; Yes = $true; NoLaunch = $true }
        Assert-True ($result.ExitCode -ne 0) 'Ambiguous non-interactive discovery must fail.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $int 'BepInEx'))) 'Ambiguous selection modified INT.'
        Assert-Success (Invoke-Install @{ PackageRoot = $package; SteamRoot = $steam.Root; Edition = 'CN'; Yes = $true; NoLaunch = $true })
        Assert-Text (Join-Path $cn "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"
        Assert-OriginalGame $cn 'CN'
        # Global (INT) is listed first even though its path sorts after 8vJXn6CN.
        $result = Invoke-Install @{ PackageRoot = $package; SteamRoot = $steam.Root; NoLaunch = $true } @('1')
        Assert-Success $result
        Assert-Text (Join-Path $int "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"
        Assert-True ($result.Output.Contains("  1. [글로벌 INT] $int") -and $result.Output.Contains("  2. [중국 CN] $cn")) "Edition choices are not labeled or ordered: $($result.Output)"
    }
    Invoke-InstallerCase 'no discovered game rejects Yes, accepts explicit GameRoot or prompted folder' {
        $result = Invoke-Install @{ PackageRoot = $package; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true }
        Assert-True ($result.ExitCode -ne 0) 'Missing discovered game must fail without prompting under Yes.'
        $explicit = New-Game (Join-Path $testRoot 'explicit game')
        Assert-Success (Invoke-Install @{ PackageRoot = $package; SteamRoot = $emptySteam.Root; GameRoot = $explicit; Yes = $true; NoLaunch = $true })
        $prompted = New-Game (Join-Path $testRoot 'prompted game')
        Assert-Success (Invoke-Install @{ PackageRoot = $package; SteamRoot = $emptySteam.Root; NoLaunch = $true } @('"' + $prompted + '"'))
        Assert-Text (Join-Path $prompted "$plugin/astralkorean_fonts.bundle") "package:$plugin/astralkorean_fonts.bundle"
        $result = Invoke-Install @{ PackageRoot = $package; SteamRoot = $emptySteam.Root; NoLaunch = $true } @('')
        Assert-True ($result.ExitCode -ne 0) 'Cancelling folder prompt should return a nonzero exit.'
    }
    Invoke-InstallerCase 'existing runtime stays intact, legacy paths removed, plugin overwritten and cache retained' {
        $game = New-Game (Join-Path $testRoot 'existing runtime')
        $existingRuntime = @('BepInEx/core/BepInEx.Core.dll', 'BepInEx/core/BepInEx.Unity.IL2CPP.dll', 'dotnet/coreclr.dll', 'dotnet/host/fxr/fixture.dll', 'winhttp.dll', 'doorstop_config.ini')
        foreach ($relative in $existingRuntime) {
            Write-Fixture (Join-Path $game $relative) "existing:$relative"
        }
        $legacy = @(
            'BepInEx/patchers/AstralPartyKoreanPlugin.dataUnity3dRedirect.dll',
            'BepInEx/patchers/AstralPartyKoreanPlugin.dataUnity3dRedirect.dll.removed',
            'BepInEx/patchers/AstralParty.DataUnity3dRedirect.dll',
            'BepInEx/patchers/AstralParty.DataUnity3dRedirect.dll.removed',
            'BepInEx/plugins/AstralPartyKoreanPatch/nested/old.dll', 'BepInEx/AstralPartyKoreanPatch/cache.json', 'BepInEx/data-redirect.log'
        )
        foreach ($relative in $legacy) { Write-Fixture (Join-Path $game $relative) 'obsolete' }
        Write-Fixture (Join-Path $game 'BepInEx/patchers/unrelated.dll') 'keep unrelated patcher'
        Write-Fixture (Join-Path $game "$plugin/AstralPartyKoreanPlugin.dll") 'old plugin'
        Write-Fixture (Join-Path $game "$plugin/astralkorean_fonts.bundle") 'old fonts'
        Write-Fixture (Join-Path $game "$plugin/translation-pack/latest.json") 'cached pointer'
        Write-Fixture (Join-Path $game "$plugin/translation-pack/123.json.gz") 'cached pack'
        foreach ($staged in @('astralkorean_fonts.bundle.new', '.update.json', '.update.json.sig')) { Write-Fixture (Join-Path $game "$plugin/$staged") 'stale staging' }
        Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
        foreach ($relative in $existingRuntime) {
            Assert-Text (Join-Path $game $relative) "existing:$relative"
        }
        foreach ($relative in $legacy + @('BepInEx/plugins/AstralPartyKoreanPatch', 'BepInEx/AstralPartyKoreanPatch')) {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $game $relative))) "Legacy path survived: $relative"
        }
        Assert-Text (Join-Path $game 'BepInEx/patchers/unrelated.dll') 'keep unrelated patcher'
        foreach ($name in @('AstralPartyKoreanPlugin.dll', 'astralkorean_fonts.bundle')) { Assert-Text (Join-Path $game "$plugin/$name") "package:$plugin/$name" }
        Assert-Text (Join-Path $game "$plugin/translation-pack/latest.json") 'cached pointer'
        Assert-Text (Join-Path $game "$plugin/translation-pack/123.json.gz") 'cached pack'
        foreach ($staged in @('astralkorean_fonts.bundle.new', '.update.json', '.update.json.sig')) {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $game "$plugin/$staged"))) "Manual install kept stale update staging: $staged"
        }
        Assert-OriginalGame $game
    }
    $requiredRuntime = @('BepInEx/core/BepInEx.Core.dll', 'BepInEx/core/BepInEx.Unity.IL2CPP.dll', 'dotnet/coreclr.dll', 'doorstop_config.ini', 'winhttp.dll')
    foreach ($missing in $requiredRuntime) {
        Invoke-InstallerCase "partial runtime repaired when $missing is missing" {
            $game = New-Game (Join-Path $testRoot ('p-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)))
            foreach ($relative in $requiredRuntime) {
                if ($relative -ne $missing) { Write-Fixture (Join-Path $game $relative) 'partial runtime' }
            }
            Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
            foreach ($relative in $requiredRuntime) {
                Assert-Text (Join-Path $game $relative) "package:$relative"
            }
        }
    }
    $configCases = @(
        # BepInEx parses the whole right-hand side, so inline notes move to their own "#" line above a bare value.
        @{ Name = 'inline notes moved off the value and UTF-8 BOM'; Encoding = [Text.UTF8Encoding]::new($true); Before = "# 설정`r`n[Logging]`r`n  UnityLogListening = true  # keep comment`r`nOther = unchanged`r`n[Logging.Console]`r`nEnabled = true ; console`r`nPreventClose = true`r`n[Else]`r`nUnityLogListening = true`r`nEnabled = true`r`n"; After = "# 설정`r`n[Logging]`r`n  # keep comment`r`n  UnityLogListening = false`r`nOther = unchanged`r`n[Logging.Console]`r`n# console`r`nEnabled = false`r`nPreventClose = true`r`n[Else]`r`nUnityLogListening = true`r`nEnabled = true`r`n" },
        @{ Name = 'insert into section with UTF-16 LE'; Encoding = [Text.Encoding]::Unicode; Before = "[Logging]`n# 설정`nOther = true`n[Logging.Console]`nLogLevels = All`n[Else]`nKeep = yes`n"; After = "[Logging]`nUnityLogListening = false`n# 설정`nOther = true`n[Logging.Console]`nEnabled = false`nLogLevels = All`n[Else]`nKeep = yes`n" },
        @{ Name = 'append section without final newline and UTF-8 no BOM'; Encoding = $utf8; Before = "[Other]`nUnityLogListening = true`nEnabled = true`nKeep = value"; After = "[Other]`nUnityLogListening = true`nEnabled = true`nKeep = value`n[Logging]`nUnityLogListening = false`n$consoleLf" },
        @{ Name = 'header at EOF'; Encoding = [Text.Encoding]::BigEndianUnicode; Before = '[Logging]'; After = "[Logging]`r`nUnityLogListening = false`r`n$consoleCrLf" },
        @{ Name = 'duplicate keys in repeated Logging sections'; Encoding = $utf8; Before = "[Logging]`nUnityLogListening=true`nUnityLogListening = TRUE ; note`n[Logging]`nUnityLogListening = true`n[Logging.Console]`nEnabled=true`n[Logging.Console]`nEnabled = TRUE`n"; After = "[Logging]`nUnityLogListening=false`n# note`nUnityLogListening = false`n[Logging]`nUnityLogListening = false`n[Logging.Console]`nEnabled=false`n[Logging.Console]`nEnabled = false`n" },
        @{ Name = 'ANSI codepage'; Encoding = $utf8; Before = ''; After = '' }
    )
    foreach ($case in $configCases) {
        Invoke-InstallerCase "config preserves everything except the target key: $($case.Name)" {
            # Use the local Windows ANSI codepage for the BOM-less legacy case.
            if ($case.Name -eq 'ANSI codepage') {
                $codepage = $script:windowsAnsiCodePage
                $case.Encoding = [Text.Encoding]::GetEncoding($codepage)
                $case.Before = "; legacy comment`r`n[Logging]`r`nUnityLogListening = true`r`n"
                $case.After = "; legacy comment`r`n[Logging]`r`nUnityLogListening = false`r`n$consoleCrLf"
                if ($codepage -eq 949) {
                    $case.Before = "; 한글 설정`r`n[Logging]`r`nUnityLogListening = true`r`n"
                    $case.After = "; 한글 설정`r`n[Logging]`r`nUnityLogListening = false`r`n$consoleCrLf"
                } elseif ($codepage -eq 1252) {
                    $case.Before = "; café`r`n[Logging]`r`nUnityLogListening = true`r`n"
                    $case.After = "; café`r`n[Logging]`r`nUnityLogListening = false`r`n$consoleCrLf"
                }
            }
            $game = New-Game (Join-Path $testRoot ('cfg-' + [Guid]::NewGuid().ToString('N')))
            $cfg = Join-Path $game $cfgRelative
            [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cfg)) | Out-Null
            [IO.File]::WriteAllText($cfg, $case.Before, $case.Encoding)
            Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
            $expected = @($case.Encoding.GetPreamble()) + @($case.Encoding.GetBytes($case.After))
            Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes($cfg)) -ceq [Convert]::ToBase64String([byte[]]$expected)) "Config content or encoding changed unexpectedly: $($case.Name)"
        }
    }
    Invoke-InstallerCase 'self-extracted package skips self-copies but cleans legacy and fixes config' {
        $game = New-Package 'self extracted'
        New-Game $game | Out-Null
        # This root intentionally contains the unrelated package fixture file.
        Remove-Item -LiteralPath (Join-Path $game 'original-game.dat')
        Write-Fixture (Join-Path $game $cfgRelative) "[Logging]`r`nUnityLogListening = true`r`n"
        Write-Fixture (Join-Path $game 'BepInEx/patchers/AstralParty.DataUnity3dRedirect.dll.removed') 'old'
        Write-Fixture (Join-Path $game "$plugin/translation-pack/latest.json") 'self cache'
        $installArguments = @{ PackageRoot = $game; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true }
        # Exercise the shipped script's default PackageRoot as well as self-copy detection.
        $savedInstaller = $script:installer
        try {
            $script:installer = Join-Path $game 'install.ps1'
            $installArguments.Remove('PackageRoot')
            Assert-Success (Invoke-Install $installArguments)
        } finally { $script:installer = $savedInstaller }
        Assert-Text (Join-Path $game $cfgRelative) "[Logging]`r`nUnityLogListening = false`r`n$consoleCrLf"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game 'BepInEx/patchers/AstralParty.DataUnity3dRedirect.dll.removed'))) 'Self-extracted install did not clean legacy.'
        Assert-Text (Join-Path $game "$plugin/translation-pack/latest.json") 'self cache'
        Assert-Text (Join-Path $game "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"
        Assert-OriginalGame $game
    }
    Invoke-InstallerCase 'direct -File launch like install.bat resolves the default PackageRoot' {
        # Windows PowerShell 5.1 leaves $PSScriptRoot empty in [CmdletBinding()] parameter defaults under -File.
        # A folder without the game stops right after package validation, before the real running-game check.
        $notGame = Join-Path $testRoot 'direct file not game'
        [IO.Directory]::CreateDirectory($notGame) | Out-Null
        $output = (@(& $powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $package 'install.ps1') -GameRoot $notGame -SteamRoot $emptySteam.Root -Yes -NoLaunch 2>&1) -join "`n")
        Assert-True ($LASTEXITCODE -ne 0) 'Installer accepted a folder without the game.'
        # The expected failure must not leak to callers that run this script in-process (scripts/test.ps1).
        $global:LASTEXITCODE = 0
        Assert-True ($output.Contains('AstralParty_INT.exe') -and -not $output.Contains('GetFullPath')) "Direct launch failed before game selection: $output"
        Assert-True (@(Get-ChildItem -LiteralPath $notGame -Force).Count -eq 0) 'Installer wrote into a folder without the game.'
    }
    Invoke-InstallerCase 'running game rejected without writes; interactive close-and-retry works' {
        $game = New-Game (Join-Path $testRoot 'running game')
        $installArguments = @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true }
        $result = Invoke-Install $installArguments @() 'running'
        Assert-True ($result.ExitCode -ne 0) 'Running game was not rejected.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game 'BepInEx'))) 'Installer wrote while game was running.'
        $installArguments.Remove('Yes')
        Assert-Success (Invoke-Install $installArguments @('') 'retry')
        Assert-Text (Join-Path $game "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"
    }
    Invoke-InstallerCase 'Yes launches chosen executable directly with Steam app variables and waits for its window' {
        $game = New-Game (Join-Path $testRoot 'launch game') 'CN'
        $result = Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root; Edition = 'CN'; Yes = $true }
        Assert-Success $result
        $launch = [IO.File]::ReadAllText((Join-Path $result.State 'launch.json')) | ConvertFrom-Json
        Assert-True ($launch.FilePath -ceq (Join-Path $game 'AstralParty_CN.exe') -and $launch.WorkingDirectory -ceq $game) 'Launch path or working directory differs.'
        Assert-True ($launch.SteamAppId -ceq '2622000' -and $launch.SteamGameId -ceq '2622000') 'Running Steam must receive a direct launch without the Steam relaunch.'
        Assert-True ($result.Output.Contains('게임 창이 열렸습니다')) "Installer did not report the game window: $($result.Output)"
        $result = Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root; Edition = 'CN'; Yes = $true } @() 'nosteam'
        Assert-Success $result
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $result.State 'launch.json'))) 'Without a Steam client to start, the game must not be launched directly.'
        Assert-True ($result.Output.Contains('Steam을 찾지 못해')) "Installer did not explain the skipped launch: $($result.Output)"
    }
    Invoke-InstallerCase 'closed Steam is started and signed in before the game launches directly' {
        $game = New-Game (Join-Path $testRoot 'closed steam game')
        $steam = New-Steam 'closed'
        Write-Fixture (Join-Path $steam.Root 'steam.exe') 'steam client'
        $result = Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $steam.Root; Yes = $true } @() 'nosteam'
        Assert-Success $result
        $client = [IO.File]::ReadAllText((Join-Path $result.State 'steam.json')) | ConvertFrom-Json
        Assert-True ($client.FilePath -ceq (Join-Path $steam.Root 'steam.exe') -and (@($client.ArgumentList) -join ' ') -ceq '-silent') 'Steam was not started silently from its install folder.'
        Assert-True (-not $client.GameStartedFirst) 'The game started before Steam, which makes Steam launch a second game process.'
        $launch = [IO.File]::ReadAllText((Join-Path $result.State 'launch.json')) | ConvertFrom-Json
        Assert-True ($launch.FilePath -ceq (Join-Path $game 'AstralParty_INT.exe')) 'Game was not launched after Steam signed in.'
        Assert-True ($launch.SteamAppId -ceq '2622000' -and $launch.SteamGameId -ceq '2622000') 'Game launched after Steam start must skip the Steam relaunch.'
        Assert-True ($result.Output.Contains('게임 창이 열렸습니다')) "Installer did not report the game window: $($result.Output)"
        $result = Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root } @('N')
        Assert-Success $result
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $result.State 'launch.json'))) 'Declined launch still launched.'
    }
    Invoke-InstallerCase 'missing drive or invalid path in Steam config is skipped without failing discovery or launch' {
        $usedDrives = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
        $missingDrive = [char[]]('Z', 'Y', 'X', 'W', 'V', 'U', 'T', 'S', 'R', 'Q', 'P', 'O', 'N', 'M', 'L', 'K', 'J', 'I', 'H', 'G', 'F', 'E', 'D') |
            Where-Object { $usedDrives -notcontains ([string]$_) } | Select-Object -First 1
        Assert-True ($null -ne $missingDrive) 'Expected an unused drive letter for missing-drive regression checks.'
        $steam = New-Steam 'miss'
        $game = New-Game (Join-Path $steam.Library 'steamapps/common/Astral Party/8vJXnINT')
        Write-Fixture (Join-Path $steam.Root 'steamapps/libraryfolders.vdf') @"
"libraryfolders"
{
    "0" { "path" "$($steam.Root.Replace('\', '\\'))" }
    "1" { "path" "${missingDrive}:\\SteamLibrary" }
    "2" { "path" "C:\\bad|library" }
    "3" { "path" "$($steam.Library.Replace('\', '\\'))" }
}
"@
        Assert-Success (Invoke-Install @{ PackageRoot = $package; SteamRoot = $steam.Root; Yes = $true; NoLaunch = $true })
        Assert-Text (Join-Path $game "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"

        # Stale HKCU SteamPath on a nonexistent drive falls through to a valid HKLM InstallPath.
        $registrySteam = Join-Path $testRoot 'reg/Steam'
        $registryGame = New-Game (Join-Path $registrySteam 'steamapps/common/Astral Party/8vJXnINT')
        $result = Invoke-Install @{ PackageRoot = $package; Yes = $true; NoLaunch = $true } @() '' @{
            'HKCU:\Software\Valve\Steam' = @{ SteamPath = "${missingDrive}:/Steam" }
            'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' = @{ InstallPath = $registrySteam }
        }
        Assert-Success $result
        Assert-Text (Join-Path $registryGame "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"

        # Missing-drive SteamRoot and invalid manual prompt entries never raise DriveNotFoundException or GetFullPath errors.
        $missingSteam = "${missingDrive}:\Steam"
        $result = Invoke-Install @{ PackageRoot = $package; SteamRoot = $missingSteam; Yes = $true; NoLaunch = $true }
        Assert-True ($result.ExitCode -ne 0 -and $result.Output.Contains('Steam에서 게임을 찾지 못했습니다')) "Unexpected failure for missing-drive SteamRoot: $($result.Output)"

        $prompted = New-Game (Join-Path $testRoot 'miss-p')
        $result = Invoke-Install @{ PackageRoot = $package; SteamRoot = $missingSteam; NoLaunch = $true } @("${missingDrive}:\MissingGame", 'C:\bad|path', $prompted)
        Assert-Success $result
        Assert-Text (Join-Path $prompted "$plugin/astralkorean_fonts.bundle") "package:$plugin/astralkorean_fonts.bundle"

        $launchGame = New-Game (Join-Path $testRoot 'miss-l')
        $result = Invoke-Install @{ PackageRoot = $package; GameRoot = $launchGame; SteamRoot = $missingSteam; Yes = $true } @() 'nosteam'
        Assert-Success $result
        Assert-True ($result.Output.Contains('Steam을 찾지 못해')) "Missing-drive SteamRoot failed during launch check: $($result.Output)"
    }
    Invoke-InstallerCase 'install.bat detects missing install.ps1 and resolves PowerShell without PATH' {
        $batchOnly = Join-Path $testRoot 'bat-zip'
        [IO.Directory]::CreateDirectory($batchOnly) | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'installer/install.bat') -Destination (Join-Path $batchOnly 'install.bat')
        $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', '/d /c ""' + (Join-Path $batchOnly 'install.bat') + '""')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [Diagnostics.Process]::Start($psi)
        try {
            $proc.StandardInput.WriteLine('')
            $proc.StandardInput.Close()
            $out = $proc.StandardOutput.ReadToEnd() + $proc.StandardError.ReadToEnd()
            Assert-True ($proc.WaitForExit(15000)) 'install.bat timed out when install.ps1 was missing.'
            Assert-True ($proc.ExitCode -eq 1 -and $out.Contains('install.ps1 was not found') -and -not $out.Contains('-File parameter')) "Unexpected missing-script batch output: $out"
        } finally { $proc.Dispose() }

        $noPath = Join-Path $testRoot 'bat-path (1)'
        [IO.Directory]::CreateDirectory($noPath) | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'installer/install.bat') -Destination (Join-Path $noPath 'install.bat')
        Write-Fixture (Join-Path $noPath 'install.ps1') "Write-Output 'NO_PATH_OK'; exit 0`n"
        $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', '/d /c ""' + (Join-Path $noPath 'install.bat') + '""')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.Environment['PATH'] = ''
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [Diagnostics.Process]::Start($psi)
        try {
            $proc.StandardInput.WriteLine('')
            $proc.StandardInput.Close()
            $out = $proc.StandardOutput.ReadToEnd() + $proc.StandardError.ReadToEnd()
            Assert-True ($proc.WaitForExit(15000)) 'install.bat timed out with empty PATH.'
            Assert-True ($proc.ExitCode -eq 0 -and $out.Contains('NO_PATH_OK')) "install.bat failed when PATH was empty: $out"
        } finally { $proc.Dispose() }
    }
    Invoke-InstallerCase 'incompatible BepInEx runtime (disabled doorstop, Mono target, x86 winhttp, old version) is repaired' {
        $makeFull = {
            param([string]$Name)
            $g = New-Game (Join-Path $testRoot $Name)
            foreach ($r in $requiredRuntime) { Write-Fixture (Join-Path $g $r) "existing:$r" }
            return $g
        }
        # Disabled doorstop_config.ini
        $g1 = & $makeFull 'bad-ds1'
        Write-Fixture (Join-Path $g1 'doorstop_config.ini') "[General]`r`nenabled = false`r`ntarget_assembly = BepInEx\core\BepInEx.Unity.IL2CPP.dll`r`n"
        Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $g1; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
        Assert-Text (Join-Path $g1 'doorstop_config.ini') 'package:doorstop_config.ini'

        # Mono doorstop target_assembly
        $g2 = & $makeFull 'bad-ds2'
        Write-Fixture (Join-Path $g2 'doorstop_config.ini') "[General]`r`nenabled = true`r`ntarget_assembly = BepInEx\core\BepInEx.Preloader.dll`r`n"
        Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $g2; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
        Assert-Text (Join-Path $g2 'doorstop_config.ini') 'package:doorstop_config.ini'

        # 32-bit x86 PE winhttp.dll (MZ header + PE\0\0 + machine 0x014C)
        $g3 = & $makeFull 'bad-x86'
        $x86Pe = [byte[]]::new(0x50)
        $x86Pe[0] = 0x4D; $x86Pe[1] = 0x5A; $x86Pe[0x3C] = 0x40
        $x86Pe[0x40] = 0x50; $x86Pe[0x41] = 0x45; $x86Pe[0x44] = 0x4C; $x86Pe[0x45] = 0x01
        [IO.File]::WriteAllBytes((Join-Path $g3 'winhttp.dll'), $x86Pe)
        Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $g3; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
        Assert-Text (Join-Path $g3 'winhttp.dll') 'package:winhttp.dll'

        # Outdated BepInEx.Core.dll (6.0.0-be.787) replaced, while 6.0.0-be.788 is kept intact.
        $gOld = & $makeFull 'bad-ver'
        $gNew = & $makeFull 'ok-ver'
        $oldDll = Join-Path $gOld 'BepInEx/core/BepInEx.Core.dll'
        $newDll = Join-Path $gNew 'BepInEx/core/BepInEx.Core.dll'
        Remove-Item -LiteralPath $oldDll, $newDll
        & $powershell -NoProfile -Command "Add-Type -OutputAssembly '$oldDll' -OutputType Library -TypeDefinition '[assembly: System.Reflection.AssemblyVersion(""6.0.0.0"")] [assembly: System.Reflection.AssemblyInformationalVersion(""6.0.0-be.787+old"")] public class S1 {}'"
        & $powershell -NoProfile -Command "Add-Type -OutputAssembly '$newDll' -OutputType Library -TypeDefinition '[assembly: System.Reflection.AssemblyVersion(""6.0.0.0"")] [assembly: System.Reflection.AssemblyInformationalVersion(""6.0.0-be.788+ok"")] public class S2 {}'"
        Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $gOld; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
        Assert-Text $oldDll 'package:BepInEx/core/BepInEx.Core.dll'
        Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = $gNew; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
        Assert-True ([Diagnostics.FileVersionInfo]::GetVersionInfo($newDll).ProductVersion.StartsWith('6.0.0-be.788')) 'Compatible BepInEx 6.0.0-be.788 was overwritten.'
    }
    Invoke-InstallerCase 'overlong package or game path is rejected cleanly before writing files' {
        $longGame = New-Game (Join-Path $testRoot ('g/' + ('a' * 80)))
        $result = Invoke-Install @{ PackageRoot = $package; GameRoot = $longGame; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true }
        Assert-True ($result.ExitCode -ne 0 -and $result.Output.Contains('게임 폴더 경로가 너무 깁니다')) "Long GameRoot did not produce clear MAX_PATH message: $($result.Output)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $longGame 'BepInEx'))) 'Overlong GameRoot created BepInEx before failing.'

        $longPkg = Join-Path $testRoot ('k/' + ('b' * 80))
        [IO.Directory]::CreateDirectory($longPkg) | Out-Null
        $okGame = New-Game (Join-Path $testRoot 'lp-ok')
        $result = Invoke-Install @{ PackageRoot = $longPkg; GameRoot = $okGame; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true }
        Assert-True ($result.ExitCode -ne 0 -and $result.Output.Contains('압축을 푼 폴더 경로가 너무 깁니다')) "Long PackageRoot did not produce clear MAX_PATH message: $($result.Output)"
    }
    Invoke-InstallerCase 'read-only BepInEx.cfg updated and Mark of the Web cleared on copied payload' {
        $motwPkg = New-Package 'motw-p'
        $srcDll = Join-Path $motwPkg "$plugin/AstralPartyKoreanPlugin.dll"
        Set-Content -LiteralPath $srcDll -Stream 'Zone.Identifier' -Value "[ZoneTransfer]`r`nZoneId=3"
        $game = New-Game (Join-Path $testRoot 'ro-motw')
        $cfg = Join-Path $game $cfgRelative
        Write-Fixture $cfg "[Logging]`r`nUnityLogListening = true`r`n"
        [IO.File]::SetAttributes($cfg, [IO.FileAttributes]::ReadOnly)
        try {
            Assert-Success (Invoke-Install @{ PackageRoot = $motwPkg; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
            Assert-Text $cfg "[Logging]`r`nUnityLogListening = false`r`n$consoleCrLf"
            $dstDll = Join-Path $game "$plugin/AstralPartyKoreanPlugin.dll"
            $motw = Get-Item -LiteralPath $dstDll -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue
            Assert-True ($null -eq $motw) 'Zone.Identifier Mark of the Web was not stripped from copied plugin DLL.'
        } finally {
            if ([IO.File]::Exists($cfg)) { [IO.File]::SetAttributes($cfg, [IO.FileAttributes]::Normal) }
        }
    }
    Invoke-InstallerCase 'launch error after completed install warns without reporting install failure' {
        $game = New-Game (Join-Path $testRoot 'l-fail')
        $result = Invoke-Install @{ PackageRoot = $package; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true } @() 'launchfail'
        Assert-Success $result
        Assert-True ($result.Output.Contains('설치는 완료되었지만') -and -not $result.Output.Contains('설치 실패')) "Launch failure misreported as install failure: $($result.Output)"
        Assert-Text (Join-Path $game "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"
    }
    Invoke-InstallerCase 'empty HKCU Steam folder falls through to HKLM and config/libraryfolders.vdf; .exe and single-quoted paths accepted' {
        $emptyHkcu = Join-Path $testRoot 'hkcu-0'
        [IO.Directory]::CreateDirectory($emptyHkcu) | Out-Null
        $hklmSteam = Join-Path $testRoot 'hklm-s'
        $hklmLib = Join-Path $testRoot 'hklm-l'
        $game = New-Game (Join-Path $hklmLib 'steamapps/common/Astral Party/8vJXnINT')
        Write-Fixture (Join-Path $hklmSteam 'steam.exe') 'steam client'
        Write-Fixture (Join-Path $hklmSteam 'config/libraryfolders.vdf') @"
"libraryfolders"
{
    "0" { "path" "$($hklmLib.Replace('\', '\\'))" }
}
"@
        $result = Invoke-Install @{ PackageRoot = $package; Yes = $true } @() 'nosteam' @{
            'HKCU:\Software\Valve\Steam' = @{ SteamPath = $emptyHkcu }
            'HKLM:\SOFTWARE\Valve\Steam' = @{ InstallPath = $hklmSteam }
        }
        Assert-Success $result
        Assert-Text (Join-Path $game "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"
        $client = [IO.File]::ReadAllText((Join-Path $result.State 'steam.json')) | ConvertFrom-Json
        Assert-True ($client.FilePath -ceq (Join-Path $hklmSteam 'steam.exe')) 'Wait-SteamReady did not prefer the Steam root containing steam.exe.'

        # Accept direct .exe path in -GameRoot and PowerShell drag-and-drop syntax in manual prompt.
        $exeGame = New-Game (Join-Path $testRoot 'exe-in')
        Assert-Success (Invoke-Install @{ PackageRoot = $package; GameRoot = (Join-Path $exeGame 'AstralParty_INT.exe'); SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true })
        Assert-Text (Join-Path $exeGame "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"

        $quotedGame = New-Game (Join-Path $testRoot 'sq-in')
        $dragInput = "& '" + (Join-Path $quotedGame 'AstralParty_INT.exe') + "'"
        Assert-Success (Invoke-Install @{ PackageRoot = $package; SteamRoot = $emptySteam.Root; NoLaunch = $true } @($dragInput))
        Assert-Text (Join-Path $quotedGame "$plugin/AstralPartyKoreanPlugin.dll") "package:$plugin/AstralPartyKoreanPlugin.dll"
    }
    Invoke-InstallerCase 'incomplete payload rejected before game writes' {
        $broken = New-Package 'broken package'
        Remove-Item -LiteralPath (Join-Path $broken "$plugin/astralkorean_fonts.bundle")
        $game = New-Game (Join-Path $testRoot 'broken target')
        $result = Invoke-Install @{ PackageRoot = $broken; GameRoot = $game; SteamRoot = $emptySteam.Root; Yes = $true; NoLaunch = $true }
        Assert-True ($result.ExitCode -ne 0) 'Incomplete plugin payload was accepted.'
        Assert-True ($result.Output.Contains('Windows Defender')) "Incomplete payload did not mention antivirus quarantine hint: $($result.Output)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game 'BepInEx'))) 'Incomplete payload modified the game.'
    }
    Write-Output "Installer checks passed: $passed"
} finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $parent = [IO.Path]::GetFullPath($testParent).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $resolved.StartsWith($parent, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected installer test fixture location.' }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
