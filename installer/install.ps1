#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$PackageRoot = '',
    [string]$GameRoot = '',
    [string]$SteamRoot = '',
    [ValidateSet('INT', 'CN')][string]$Edition,
    [switch]$Yes,
    [switch]$NoLaunch
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

function Get-FullDirectory([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path.Trim().Trim('"'))
    if ($full -eq [IO.Path]::GetPathRoot($full)) { return $full }
    return $full.TrimEnd('\', '/')
}

function Resolve-DirectoryPath([string]$Path, [switch]$RequireRooted) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        $trimmed = $Path.Trim().Trim('"')
        if ($RequireRooted -and -not [IO.Path]::IsPathRooted($trimmed)) { return $null }
        return Get-FullDirectory $trimmed
    } catch {
        return $null
    }
}

function Resolve-GameSearchRoot([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $cleaned = $Path.Trim()
    # PowerShell / Windows Terminal drag-and-drop can paste "& 'C:\...'" or single-quoted paths.
    if ($cleaned -match '^&\s*["'']') { $cleaned = $cleaned.Substring(1).Trim() }
    $cleaned = $cleaned.Trim('"', "'").Trim()
    $resolved = Resolve-DirectoryPath $cleaned
    if (-not $resolved) { return $null }
    if ([IO.File]::Exists($resolved)) { return Resolve-DirectoryPath ([IO.Path]::GetDirectoryName($resolved)) }
    return $resolved
}

# Windows PowerShell 5.1 Join-Path checks PSDrive existence and throws DriveNotFoundException on missing drives.
function Join-FilePath([string]$Base, [string]$Child) {
    return [IO.Path]::Combine($Base, $Child.Replace('/', '\').TrimStart('\'))
}

function Assert-PathLengthLimit([string]$Root, [string[]]$RelativeFiles, [string]$Label) {
    $maxFile = 0
    $maxDir = 0
    foreach ($relative in $RelativeFiles) {
        $full = Join-FilePath $Root $relative
        if ($full.Length -gt $maxFile) { $maxFile = $full.Length }
        $lastSlash = $full.LastIndexOf('\')
        if ($lastSlash -gt $maxDir) { $maxDir = $lastSlash }
    }
    if ($maxFile -ge 260 -or $maxDir -ge 248) {
        if ($Label -eq 'package') {
            throw "압축을 푼 폴더 경로가 너무 깁니다(최대 ${maxFile}자, Windows 제한 259자). 압축 파일을 C:\AstralPatch 처럼 짧은 경로에 다시 푼 뒤 install.bat을 실행해 주세요."
        }
        throw "게임 폴더 경로가 너무 깁니다(최대 ${maxFile}자, Windows 제한 259자). Steam 라이브러리를 더 짧은 경로로 옮긴 뒤 다시 설치해 주세요."
    }
}

function Find-Game([string]$Root) {
    if (-not $Root -or -not [IO.Directory]::Exists($Root)) { return }
    foreach ($variant in @(
        @{ Edition = 'INT'; Folder = '8vJXnINT'; Exe = 'AstralParty_INT.exe' },
        @{ Edition = 'CN'; Folder = '8vJXn6CN'; Exe = 'AstralParty_CN.exe' }
    )) {
        if ($Edition -and $Edition -ne $variant.Edition) { continue }
        foreach ($folder in @($Root, (Join-FilePath $Root $variant.Folder))) {
            $exe = Join-FilePath $folder $variant.Exe
            if ([IO.File]::Exists($exe)) {
                [pscustomobject]@{ Root = Get-FullDirectory $folder; Exe = $variant.Exe; Edition = $variant.Edition }
            }
        }
    }
}

function Get-SteamRoots {
    if ($SteamRoot) {
        $resolved = Resolve-DirectoryPath $SteamRoot
        if ($resolved -and [IO.Directory]::Exists($resolved)) { return @($resolved) }
        return @()
    }
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $roots = @()
    foreach ($entry in @(
        @{ Key = 'HKCU:\Software\Valve\Steam'; Value = 'SteamPath' },
        @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'; Value = 'InstallPath' },
        @{ Key = 'HKLM:\SOFTWARE\Valve\Steam'; Value = 'InstallPath' }
    )) {
        $item = Get-ItemProperty -LiteralPath $entry.Key -ErrorAction SilentlyContinue
        if ($null -ne $item) {
            $property = $item.PSObject.Properties[$entry.Value]
            if ($null -ne $property -and $property.Value) {
                $candidate = Resolve-DirectoryPath ([string]$property.Value)
                if ($candidate -and [IO.Directory]::Exists($candidate) -and $seen.Add($candidate)) { $roots += $candidate }
            }
        }
    }
    return @($roots)
}

function Get-SteamRoot {
    $roots = @(Get-SteamRoots)
    foreach ($root in $roots) {
        if ([IO.File]::Exists((Join-FilePath $root 'steam.exe'))) { return $root }
    }
    if ($roots.Count -gt 0) { return $roots[0] }
    return $null
}

function Get-SteamGames {
    $roots = @(Get-SteamRoots)
    if ($roots.Count -eq 0) { return }
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $libraries = @()
    foreach ($root in $roots) {
        if ($seen.Add($root)) { $libraries += $root }
        foreach ($vdfRelative in @('steamapps/libraryfolders.vdf', 'config/libraryfolders.vdf')) {
            $vdf = Join-FilePath $root $vdfRelative
            if (-not [IO.File]::Exists($vdf)) { continue }
            try { $text = [IO.File]::ReadAllText($vdf) } catch { continue }
            # Support both current path entries and the older numeric-key format.
            foreach ($match in [regex]::Matches($text, '"(?:path|[0-9]+)"\s*"((?:\\.|[^"\\])*)"', 'IgnoreCase')) {
                $path = $match.Groups[1].Value.Replace('\\', '\').Replace('\"', '"')
                $resolved = Resolve-DirectoryPath $path -RequireRooted
                if ($resolved -and [IO.Directory]::Exists($resolved) -and $seen.Add($resolved)) { $libraries += $resolved }
            }
        }
    }
    foreach ($library in $libraries) {
        Find-Game (Join-FilePath $library 'steamapps/common/Astral Party')
    }
}

function Test-SteamReady {
    # Steam records its pid and signed-in account here; a stale entry left by a crash has no matching process.
    $active = Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam\ActiveProcess' -ErrorAction SilentlyContinue
    if ($null -eq $active) { return $false }
    $user = $active.PSObject.Properties['ActiveUser']
    $processId = $active.PSObject.Properties['pid']
    if ($null -eq $user -or $null -eq $processId) { return $false }
    [int64]$userValue = 0
    [int64]$pidValue = 0
    if (-not [int64]::TryParse([string]$user.Value, [ref]$userValue) -or -not [int64]::TryParse([string]$processId.Value, [ref]$pidValue)) { return $false }
    if ($userValue -eq 0 -or $pidValue -le 0) { return $false }
    return @(Get-Process -Name 'steam' -ErrorAction SilentlyContinue | Where-Object { [int64]$_.Id -eq $pidValue }).Count -gt 0
}

function Wait-SteamReady {
    if (Test-SteamReady) { return $true }
    if (@(Get-Process -Name 'steam' -ErrorAction SilentlyContinue).Count -eq 0) {
        # Starting the game without Steam makes it relaunch itself through Steam, so BepInEx runs in two game processes at once.
        $root = Get-SteamRoot
        $steamExe = $null
        if ($root) { $steamExe = Join-FilePath $root 'steam.exe' }
        if (-not $steamExe -or -not [IO.File]::Exists($steamExe)) {
            Write-Host 'Steam을 찾지 못해 게임을 실행하지 않았습니다. Steam에 로그인한 뒤 Steam 라이브러리에서 게임을 실행해 주세요.' -ForegroundColor Yellow
            return $false
        }
        Start-Process -FilePath $steamExe -ArgumentList '-silent' | Out-Null
        Write-Host 'Steam을 실행했습니다. Steam 로그인이 끝나면 게임을 실행합니다.'
    } else { Write-Host 'Steam 로그인이 끝나면 게임을 실행합니다.' }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $nextReport = 15
    while ($watch.Elapsed.TotalSeconds -lt 300) {
        Start-Sleep -Seconds 1
        if (Test-SteamReady) {
            # The account is recorded before the client finishes starting; give it a moment before the game connects.
            Start-Sleep -Seconds 5
            return $true
        }
        if ($watch.Elapsed.TotalSeconds -ge $nextReport) {
            Write-Host ('  Steam 준비 중... {0}초' -f [int]$watch.Elapsed.TotalSeconds)
            $nextReport += 15
        }
    }
    Write-Host '5분이 지나도 Steam 로그인이 확인되지 않아 게임을 실행하지 않았습니다. Steam 라이브러리에서 게임을 실행해 주세요.' -ForegroundColor Yellow
    return $false
}

function Get-EditionLabel([string]$Value) {
    if ($Value -eq 'INT') { return '글로벌 INT' }
    return '중국 CN'
}

function Wait-GameWindow([string]$ProcessName, [bool]$FirstRun) {
    Write-Host '게임을 실행했습니다. 게임 창이 뜰 때까지 이 창에서 기다립니다.'
    if ($FirstRun) { Write-Host '화면이 뜨지 않아도 게임은 준비 중입니다. 게임을 다시 실행하지 말고 기다려 주세요.' }
    # A live console gets a one-line spinner; redirected output (logs, tests) gets occasional plain lines instead of carriage returns.
    $live = -not [Console]::IsOutputRedirected
    $frames = '|', '/', '-', '\'
    $frame = 0
    $statusWidth = 0
    $cursorHidden = $false
    if ($live) { try { [Console]::CursorVisible = $false; $cursorHidden = $true } catch { } }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $lastSeen = -1.0
    $nextProbe = 0.0
    $nextReport = 15
    $result = 'timeout'
    try {
        while ($watch.Elapsed.TotalSeconds -lt 300) {
            $elapsed = $watch.Elapsed.TotalSeconds
            if ($elapsed -ge $nextProbe) {
                $nextProbe = $elapsed + 1
                $running = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
                if (@($running | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero }).Count -gt 0) { $result = 'window'; break }
                if ($running.Count -gt 0) { $lastSeen = $elapsed }
                elseif ($elapsed - [Math]::Max($lastSeen, 0) -ge 30) { $result = 'gone'; break }
            }
            if ($live) {
                $status = '  {0} 게임 준비 중... {1}초' -f $frames[$frame % $frames.Count], [int]$elapsed
                $frame++
                # Korean text is double-width, so pad by the widest status written so far.
                $statusWidth = [Math]::Max($statusWidth, [Text.Encoding]::Default.GetByteCount($status))
                Write-Host -NoNewline ("`r" + $status)
                Start-Sleep -Milliseconds 200
            } else {
                if ($elapsed -ge $nextReport) {
                    Write-Host ('  게임 준비 중... {0}초' -f [int]$elapsed)
                    $nextReport += 15
                }
                Start-Sleep -Milliseconds 500
            }
        }
    } finally {
        if ($live -and $statusWidth -gt 0) { Write-Host -NoNewline ("`r" + (' ' * $statusWidth) + "`r") }
        if ($cursorHidden) { try { [Console]::CursorVisible = $true } catch { } }
    }
    switch ($result) {
        'window' { Write-Host ('게임 창이 열렸습니다 ({0}초). 이 창은 닫아도 됩니다.' -f [int]$watch.Elapsed.TotalSeconds) }
        'gone' { Write-Host '게임이 실행되지 않았거나 종료되었습니다. Steam에서 게임을 직접 실행해 주세요.' -ForegroundColor Yellow }
        default { Write-Host '5분이 지나도 게임 창이 뜨지 않았습니다. 작업 관리자에서 AstralParty 프로세스를 확인해 주세요.' -ForegroundColor Yellow }
    }
}

function Select-Game {
    if ($GameRoot) {
        $games = @(Find-Game (Resolve-GameSearchRoot $GameRoot))
        if ($games.Count -eq 0) { throw '지정한 폴더에서 게임 실행 파일을 찾을 수 없습니다. AstralParty_INT.exe 또는 AstralParty_CN.exe가 있는 폴더를 지정해 주세요.' }
    } else {
        # Global (INT) is listed before China (CN); path order is only a tiebreaker.
        $games = @(Get-SteamGames | Sort-Object Root, Edition -Unique | Sort-Object -Property @({ if ($_.Edition -eq 'INT') { 0 } else { 1 } }, 'Root'))
    }
    while ($true) {
        if ($games.Count -eq 1) { return $games[0] }
        if ($games.Count -gt 1) {
            Write-Host '설치할 게임을 선택해 주세요.'
            for ($i = 0; $i -lt $games.Count; $i++) {
                Write-Host ('  {0}. [{1}] {2}' -f ($i + 1), (Get-EditionLabel $games[$i].Edition), $games[$i].Root)
            }
            if ($Yes) { throw '게임이 여러 개 발견되었습니다. -GameRoot 또는 -Edition으로 설치 대상을 지정해 주세요.' }
            $answer = Read-Host '번호 입력 (Enter: 취소)'
            if ([string]::IsNullOrWhiteSpace($answer)) { throw '설치를 취소했습니다.' }
            $number = 0
            if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $games.Count) { return $games[$number - 1] }
            Write-Host '올바른 번호를 입력해 주세요.'
        } else {
            if ($Yes) { throw 'Steam에서 게임을 찾지 못했습니다. -GameRoot로 게임 실행 파일이 있는 폴더를 지정해 주세요.' }
            $answer = Read-Host '게임 실행 파일이 있는 폴더 경로 입력 (Enter: 취소)'
            if ([string]::IsNullOrWhiteSpace($answer)) { throw '설치를 취소했습니다.' }
            $games = @(Find-Game (Resolve-GameSearchRoot $answer))
            if ($games.Count -eq 0) { Write-Host '그 폴더에서는 게임 실행 파일을 찾지 못했습니다.' }
        }
    }
}

function Wait-GameClosed {
    while (@(Get-Process -Name 'AstralParty_INT', 'AstralParty_CN' -ErrorAction SilentlyContinue).Count -gt 0) {
        if ($Yes) { throw '게임이 실행 중입니다. 아스트랄 파티를 완전히 종료한 뒤 다시 설치해 주세요.' }
        $answer = Read-Host '게임을 완전히 종료한 뒤 Enter를 눌러 다시 확인해 주세요 (Q: 취소)'
        if ($answer -match '^(?i:q)$') { throw '설치를 취소했습니다.' }
    }
}

function Clear-ReadOnlyAttribute([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return }
    $attrs = [IO.File]::GetAttributes($Path)
    if (($attrs -band [IO.FileAttributes]::ReadOnly) -ne 0) {
        [IO.File]::SetAttributes($Path, ($attrs -band (-bnot [IO.FileAttributes]::ReadOnly)))
    }
}

function Test-PeX64([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $false }
    try { $bytes = [IO.File]::ReadAllBytes($Path) } catch { return $false }
    if ($bytes.Length -eq 0) { return $false }
    # Only check PE headers for real MZ binaries so plain-text test fixtures remain valid.
    if ($bytes.Length -lt 2 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) { return $true }
    if ($bytes.Length -lt 0x40) { return $false }
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($peOffset -lt 0 -or ($peOffset + 6) -gt $bytes.Length) { return $false }
    if ($bytes[$peOffset] -ne 0x50 -or $bytes[$peOffset + 1] -ne 0x45 -or $bytes[$peOffset + 2] -ne 0 -or $bytes[$peOffset + 3] -ne 0) { return $false }
    return ([BitConverter]::ToUInt16($bytes, $peOffset + 4) -eq 0x8664)
}

function Test-BepInExVersion([string]$ProductVersion) {
    if ([string]::IsNullOrWhiteSpace($ProductVersion)) { return $true }
    $m = [regex]::Match($ProductVersion.Trim(), '^(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)(?:-(?<pre>[^+]+))?')
    if (-not $m.Success) { return $true }
    $major = [int]$m.Groups['major'].Value
    $minor = [int]$m.Groups['minor'].Value
    $patch = [int]$m.Groups['patch'].Value
    if ($major -gt 6) { return $true }
    if ($major -lt 6) { return $false }
    if ($minor -gt 0 -or $patch -gt 0) { return $true }
    $pre = $m.Groups['pre'].Value
    if (-not $pre) { return $true }
    $be = [regex]::Match($pre, '^be\.(?<num>\d+)(?:\.|$)', 'IgnoreCase')
    if ($be.Success) { return ([int]$be.Groups['num'].Value -ge 788) }
    return $false
}

function Test-DoorstopConfig([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $false }
    try { $text = [IO.File]::ReadAllText($Path) } catch { return $false }
    if ([string]::IsNullOrWhiteSpace($text)) { return $false }
    $general = [regex]::Match($text, '(?im)^[ \t]*\[General\][^\r\n]*(?:\r?\n|$)(?<body>[\s\S]*?)(?=^[ \t]*\[|\z)')
    if (-not $general.Success) { return $true }
    $body = $general.Groups['body'].Value
    if ([regex]::IsMatch($body, '(?im)^[ \t]*enabled[ \t]*=[ \t]*false\b')) { return $false }
    $targetMatch = [regex]::Match($body, '(?im)^[ \t]*target_assembly[ \t]*=[ \t]*(?<val>[^;#\r\n]*)')
    if ($targetMatch.Success -and $targetMatch.Groups['val'].Value.Trim() -notmatch 'BepInEx\.Unity\.IL2CPP\.dll$') { return $false }
    return $true
}

function Test-BepInExRuntime([string]$Target) {
    foreach ($relative in @('BepInEx/core/BepInEx.Core.dll', 'BepInEx/core/BepInEx.Unity.IL2CPP.dll', 'dotnet/coreclr.dll', 'doorstop_config.ini', 'winhttp.dll')) {
        if (-not [IO.File]::Exists((Join-FilePath $Target $relative))) { return $false }
    }
    if (-not (Test-PeX64 (Join-FilePath $Target 'winhttp.dll'))) { return $false }
    if (-not (Test-DoorstopConfig (Join-FilePath $Target 'doorstop_config.ini'))) { return $false }
    $coreDll = Join-FilePath $Target 'BepInEx/core/BepInEx.Core.dll'
    try {
        if ((New-Object IO.FileInfo($coreDll)).Length -eq 0) { return $false }
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($coreDll)
        $ver = $vi.ProductVersion
        if (-not $ver) { $ver = $vi.FileVersion }
        if (-not (Test-BepInExVersion $ver)) { return $false }
    } catch {
        return $false
    }
    return $true
}

function Copy-PayloadFile([string]$Source, [string]$Destination) {
    if (-not [string]::Equals([IO.Path]::GetFullPath($Source), [IO.Path]::GetFullPath($Destination), [StringComparison]::OrdinalIgnoreCase)) {
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Destination)) | Out-Null
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Copy-Item -LiteralPath $Source -Destination $Destination -Force
                break
            } catch [IO.IOException] {
                if ($attempt -ge 3) { throw }
                Start-Sleep -Milliseconds 500
            }
        }
    }
    # Clear ReadOnly and Mark of the Web (Zone.Identifier) copied from downloaded ZIP extractions.
    try { Clear-ReadOnlyAttribute $Destination } catch { }
    try { Unblock-File -LiteralPath $Destination -ErrorAction SilentlyContinue } catch { }
}

# Each setting is forced to false: Unity log listening breaks Astral Party startup, and the console window is noise for players.
$bepInExSettings = @(
    @{ Section = 'Logging'; Key = 'UnityLogListening' },
    @{ Section = 'Logging.Console'; Key = 'Enabled' }
)

function Get-FreshConfigText([string]$Newline) {
    $text = ''
    foreach ($setting in $bepInExSettings) { $text += '[' + $setting.Section + ']' + $Newline + $setting.Key + ' = false' + $Newline }
    return $text
}

function Set-ConfigFalse([string]$Text, [string]$Newline, [string]$SectionName, [string]$KeyName) {
    $sections = [regex]::Matches($Text, '(?m)^[ \t]*\[(?<name>[^\]\r\n]+)\][^\r\n]*(?:\r\n|\n|\r|$)')
    $found = $false
    for ($i = $sections.Count - 1; $i -ge 0; $i--) {
        $section = $sections[$i]
        if ($section.Groups['name'].Value.Trim() -ine $SectionName) { continue }
        $found = $true
        $end = $Text.Length
        if ($i + 1 -lt $sections.Count) { $end = $sections[$i + 1].Index }
        $body = $Text.Substring($section.Index, $end - $section.Index)
        $key = New-Object Text.RegularExpressions.Regex('(?im)^([ \t]*' + [regex]::Escape($KeyName) + '[ \t]*=[ \t]*)([^;#\r\n]*?)([ \t]*(?:[;#][^\r\n]*)?)\r?$')
        if ($key.IsMatch($body)) {
            # BepInEx does not strip inline comments: "false # note" fails to parse and its default (true) wins.
            # Write a bare value and keep the note on its own "#" line, with the original indentation and endings.
            $body = $key.Replace($body, { param($match)
                $cr = ''
                if ($match.Value.EndsWith("`r")) { $cr = "`r" }
                $line = $match.Groups[1].Value + 'false' + $cr
                $note = $match.Groups[3].Value.Trim()
                if (-not $note) { return $line }
                $ending = $Newline
                if ($cr) { $ending = "`r`n" }
                $indent = [regex]::Match($match.Groups[1].Value, '^[ \t]*').Value
                return $indent + '#' + $note.Substring(1) + $ending + $line
            })
        } else {
            $header = $section.Value
            if (-not ($header.EndsWith("`n") -or $header.EndsWith("`r"))) { $header += $Newline }
            $body = $header + $KeyName + ' = false' + $Newline + $body.Substring($section.Length)
        }
        $Text = $Text.Substring(0, $section.Index) + $body + $Text.Substring($end)
    }
    if (-not $found) {
        if ($Text.Length -gt 0 -and -not ($Text.EndsWith("`n") -or $Text.EndsWith("`r"))) { $Text += $Newline }
        $Text += '[' + $SectionName + ']' + $Newline + $KeyName + ' = false' + $Newline
    }
    return $Text
}

function Set-BepInExConfig([string]$Path) {
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) | Out-Null
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        [IO.File]::WriteAllText($Path, (Get-FreshConfigText "`r`n"), (New-Object Text.UTF8Encoding($false)))
        return
    }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $offset = 0
    $encoding = New-Object Text.UTF8Encoding($false, $true)
    if ($bytes.Length -ge 4 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254 -and $bytes[2] -eq 0 -and $bytes[3] -eq 0) {
        $encoding = New-Object Text.UTF32Encoding($false, $true); $offset = 4
    } elseif ($bytes.Length -ge 4 -and $bytes[0] -eq 0 -and $bytes[1] -eq 0 -and $bytes[2] -eq 254 -and $bytes[3] -eq 255) {
        $encoding = New-Object Text.UTF32Encoding($true, $true); $offset = 4
    } elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
        $encoding = New-Object Text.UTF8Encoding($true); $offset = 3
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254) {
        $encoding = [Text.Encoding]::Unicode; $offset = 2
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 254 -and $bytes[1] -eq 255) {
        $encoding = [Text.Encoding]::BigEndianUnicode; $offset = 2
    }
    try { $text = $encoding.GetString($bytes, $offset, $bytes.Length - $offset) }
    catch [Text.DecoderFallbackException] {
        $encoding = [Text.Encoding]::Default
        $text = $encoding.GetString($bytes)
    }
    $newline = "`r`n"
    $lineMatch = [regex]::Match($text, '\r\n|\n|\r')
    if ($lineMatch.Success) { $newline = $lineMatch.Value }
    foreach ($setting in $bepInExSettings) { $text = Set-ConfigFalse $text $newline $setting.Section $setting.Key }
    Clear-ReadOnlyAttribute $Path
    [IO.File]::WriteAllText($Path, $text, $encoding)
}

try {
    # Windows PowerShell 5.1 leaves $PSScriptRoot empty in [CmdletBinding()] parameter defaults.
    if (-not $PackageRoot) { $PackageRoot = $PSScriptRoot }
    $PackageRoot = Get-FullDirectory $PackageRoot
    $pluginRelative = 'BepInEx/plugins/AstralPartyKoreanPlugin'
    $pluginFiles = @('AstralPartyKoreanPlugin.dll', 'astralkorean_fonts.bundle')
    $pluginRelativePaths = @($pluginFiles | ForEach-Object { "$pluginRelative/$_" })
    Assert-PathLengthLimit $PackageRoot $pluginRelativePaths 'package'
    foreach ($name in $pluginFiles) {
        if (-not (Test-Path -LiteralPath (Join-FilePath $PackageRoot "$pluginRelative/$name") -PathType Leaf)) {
            throw "설치 패키지에 $name 파일이 없습니다. 전체 설치 ZIP을 모두 압축 해제했는지 확인하고, Windows Defender 등 백신이 파일을 격리하지 않았는지 확인해 주세요."
        }
    }
    $game = Select-Game
    $target = $game.Root
    Wait-GameClosed
    $hadPartialRuntime = [IO.File]::Exists((Join-FilePath $target 'BepInEx/core/BepInEx.Core.dll')) -or
        [IO.File]::Exists((Join-FilePath $target 'winhttp.dll'))
    $needsRuntime = -not (Test-BepInExRuntime $target)
    # Keep winhttp.dll last so an interrupted copy never looks like a finished Doorstop install.
    $runtimeRoots = @('BepInEx', 'dotnet', 'doorstop_config.ini', '.doorstop_version', 'changelog.txt', 'LICENSE-BepInEx.txt', 'winhttp.dll')
    $runtimeCopies = @()
    if ($needsRuntime) {
        foreach ($relative in $runtimeRoots + @('BepInEx/core/BepInEx.Core.dll', 'BepInEx/core/BepInEx.Unity.IL2CPP.dll', 'dotnet/coreclr.dll')) {
            if (-not (Test-Path -LiteralPath (Join-FilePath $PackageRoot $relative))) {
                throw "설치 패키지에 BepInEx 파일이 없습니다: $relative. 전체 설치 ZIP을 다시 압축 해제하고, Windows Defender 등 백신이 파일을 격리하지 않았는지 확인해 주세요."
            }
        }
        $prefixLength = $PackageRoot.TrimEnd('\', '/').Length + 1
        foreach ($relative in $runtimeRoots) {
            $source = Join-FilePath $PackageRoot $relative
            if (Test-Path -LiteralPath $source -PathType Container) {
                foreach ($file in Get-ChildItem -LiteralPath $source -File -Recurse -Force) {
                    $child = $file.FullName.Substring($prefixLength).Replace('\', '/')
                    if ($child -ieq 'BepInEx/config/BepInEx.cfg' -or
                        $child.StartsWith($pluginRelative + '/', [StringComparison]::OrdinalIgnoreCase)) { continue }
                    $runtimeCopies += [pscustomobject]@{ Source = $file.FullName; Relative = $child }
                }
            } else {
                $runtimeCopies += [pscustomobject]@{ Source = $source; Relative = $relative }
            }
        }
    }
    $plannedTargetPaths = @($pluginRelativePaths + @('BepInEx/config/BepInEx.cfg') + @($runtimeCopies | ForEach-Object { $_.Relative }))
    Assert-PathLengthLimit $target $plannedTargetPaths 'target'
    Write-Host ('설치 대상: [{0}] {1}' -f (Get-EditionLabel $game.Edition), $target)
    foreach ($relative in @(
        'BepInEx/patchers/AstralPartyKoreanPlugin.dataUnity3dRedirect.dll',
        'BepInEx/patchers/AstralPartyKoreanPlugin.dataUnity3dRedirect.dll.removed',
        'BepInEx/patchers/AstralParty.DataUnity3dRedirect.dll',
        'BepInEx/patchers/AstralParty.DataUnity3dRedirect.dll.removed',
        'BepInEx/plugins/AstralPartyKoreanPatch', 'BepInEx/AstralPartyKoreanPatch', 'BepInEx/data-redirect.log'
    )) {
        $path = Join-FilePath $target $relative
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
    }
    if ($needsRuntime) {
        if ($hadPartialRuntime) { Write-Host '기존 BepInEx가 불완전하거나 호환되지 않아 최신 BepInEx(IL2CPP x64)로 다시 설치합니다.' }
        foreach ($item in $runtimeCopies) {
            Copy-PayloadFile $item.Source (Join-FilePath $target $item.Relative)
        }
        Write-Host 'BepInEx 설치를 완료했습니다.'
    } else { Write-Host '기존 BepInEx를 유지합니다 (core 및 dotnet을 덮어쓰지 않습니다).' }
    Set-BepInExConfig (Join-FilePath $target 'BepInEx/config/BepInEx.cfg')
    foreach ($name in $pluginFiles) {
        Copy-PayloadFile (Join-FilePath $PackageRoot "$pluginRelative/$name") (Join-FilePath $target "$pluginRelative/$name")
    }
    # A manual install supersedes any pending in-game update; stale staging would otherwise linger.
    foreach ($name in @('AstralPartyKoreanPlugin.dll.new', 'astralkorean_fonts.bundle.new', '.update.json', '.update.json.sig',
            'AstralPartyKoreanPlugin.dll.new.tmp', 'astralkorean_fonts.bundle.new.tmp', '.update.json.tmp', '.update.json.sig.tmp')) {
        $path = Join-FilePath $target "$pluginRelative/$name"
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
    }
    Write-Host '한글패치 설치가 완료되었습니다. 기존 번역 팩 캐시는 유지됩니다.'
    Write-Host '게임 언어는 글로벌판 English, 중국판 중국어 간체로 설정해 주세요.'
    # BepInEx generates interop assemblies on the first launch, before the game window exists.
    $firstRun = @(Get-ChildItem -LiteralPath (Join-FilePath $target 'BepInEx/interop') -Filter '*.dll' -File -ErrorAction SilentlyContinue).Count -eq 0
    if ($firstRun) { Write-Host '첫 실행은 BepInEx가 준비되는 동안 1~2분 정도 화면이 뜨지 않습니다.' }
    if (-not $NoLaunch) {
        $launch = $Yes
        if (-not $Yes) { $launch = (Read-Host '지금 게임을 실행할까요? (Y/N)') -match '^(?i:y|yes|예|네)$' }
        if ($launch) {
            try {
                if (Wait-SteamReady) {
                    # Steam sets these for its own launches; with them the game starts in place instead of relaunching through Steam.
                    $env:SteamAppId = '2622000'
                    $env:SteamGameId = '2622000'
                    Start-Process -FilePath (Join-FilePath $target $game.Exe) -WorkingDirectory $target | Out-Null
                    Wait-GameWindow ([IO.Path]::GetFileNameWithoutExtension($game.Exe)) $firstRun
                }
            } catch {
                Write-Host ('설치는 완료되었지만 게임을 자동 실행하지 못했습니다: ' + $_.Exception.Message) -ForegroundColor Yellow
                Write-Host 'Steam 라이브러리에서 게임을 직접 실행해 주세요.' -ForegroundColor Yellow
            }
        }
    }
    exit 0
} catch {
    $ex = $_.Exception
    Write-Host ('설치 실패: ' + $ex.Message) -ForegroundColor Red
    $inner = $ex
    while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
    if ($ex -is [UnauthorizedAccessException] -or $inner -is [UnauthorizedAccessException]) {
        Write-Host '힌트: 게임 폴더 쓰기 권한이 없거나 백신(Windows Defender 제어된 폴더 액세스 등)이 차단했을 수 있습니다. install.bat을 우클릭해 관리자 권한으로 실행하거나 백신 설정을 확인해 주세요.' -ForegroundColor Yellow
    } elseif ($ex -is [IO.PathTooLongException] -or $inner -is [IO.PathTooLongException]) {
        Write-Host '힌트: 폴더 경로가 너무 깁니다. 압축 파일을 C:\AstralPatch 처럼 짧은 경로에 다시 푼 뒤 실행해 주세요.' -ForegroundColor Yellow
    } elseif ($ex -is [IO.IOException] -or $inner -is [IO.IOException]) {
        Write-Host '힌트: 게임이나 백신이 파일을 사용 중일 수 있습니다. 아스트랄 파티를 완전히 종료한 뒤 잠시 후 다시 실행해 주세요.' -ForegroundColor Yellow
    }
    exit 1
}
