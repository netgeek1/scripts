<#
.SYNOPSIS
  Google Photos Restore - test bench for Windows.

.DESCRIPTION
  Author:  netgeek1 & Claude (Anthropic)
  License: MIT
  Works with Windows PowerShell 5.1 and later. No administrator rights needed.

  Installs what the scripts need (Python, Pillow, ExifTool), then runs the
  scripts that sit NEXT TO this file. To test a new version, replace the .py
  files and run this again; nothing has to be rebuilt.

  Everything it adds goes in the "_test" folder beside it, except Python
  itself, which is installed for your user only if you do not have it.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\build.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\build.ps1 -Action DryRun -Takeout D:\Takeout -Own D:\Photos -Out E:\Merged
#>
param(
    [ValidateSet('Menu', 'Setup', 'Test', 'DryRun', 'Run', 'Results', 'Clean')]
    [string]$Action = 'Menu',
    [string]$Takeout,
    [string[]]$Own,
    [string]$Out,
    [string]$TimeZone,
    [switch]$AllowMissing,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'     # the progress bar makes 5.1 downloads very slow
$BuildVersion = '2.2.0'

$PythonVersion = '3.13.17'
$PythonUrl = "https://www.python.org/ftp/python/$PythonVersion/python-$PythonVersion-amd64.exe"
$PythonMinor = 10..14                        # 3.10 to 3.14 are accepted if already installed

$Root = $PSScriptRoot
$Engine = Join-Path $Root 'google_photos_engine.py'
$Tests = Join-Path $Root 'test_engine.py'
$Bench = Join-Path $Root '_test'
$Venv = Join-Path $Bench 'venv'
$VenvPython = Join-Path (Join-Path $Venv 'Scripts') 'python.exe'
$ExifDir = Join-Path $Bench 'exiftool'
$Downloads = Join-Path $Bench 'downloads'
$Logs = Join-Path $Bench 'logs'
$SettingsFile = Join-Path $Bench 'settings.json'

# Portable edition: everything is already in the "runtime" folder, so nothing is installed.
$Runtime = Join-Path $Root 'runtime'
$Portable = Test-Path -LiteralPath (Join-Path $Runtime 'python.exe')
if ($Portable) {
    $VenvPython = Join-Path $Runtime 'python.exe'
    $ExifDir = Join-Path $Runtime 'exiftool'
}

# ----------------------------------------------------------------- helpers --
function Write-Step([string]$Text) { Write-Host "[*] $Text" -ForegroundColor Cyan }
function Write-Good([string]$Text) { Write-Host "[+] $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "[!] $Text" -ForegroundColor Yellow }
function Write-Bad([string]$Text) { Write-Host "[x] $Text" -ForegroundColor Red }

function New-Folder([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
}

function Remove-Tree {
    # Deletes a folder. Antivirus, search indexing or an open window can hold a file for
    # a moment, and 5.1 then says "The directory is not empty", so try a few times.
    param([string]$Path, [switch]$Optional)
    for ($try = 1; $try -le 8; $try++) {
        if (-not (Test-Path -LiteralPath $Path)) { return }
        try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop } catch { $reason = $_.Exception.Message }
        if (-not (Test-Path -LiteralPath $Path)) { return }
        Start-Sleep -Milliseconds (250 * $try)
    }
    if ($Optional) { Write-Note "Left behind for now, harmless: $Path"; return }
    throw "Could not delete $Path ($reason). Close any window or program using it, then try again."
}

function Move-Tree([string]$From, [string]$To) {
    for ($try = 1; $true; $try++) {
        try { Move-Item -LiteralPath $From -Destination $To -ErrorAction Stop; return }
        catch {
            if ($try -ge 8 -or (Test-Path -LiteralPath $To)) { throw "Could not move $From ($($_.Exception.Message)). Try again." }
            Start-Sleep -Milliseconds (250 * $try)
        }
    }
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:N1} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    return '{0:N0} MB' -f ($Bytes / 1MB)
}

function Show-DiskBanner([string[]]$Paths) {
    $seen = @{}
    foreach ($p in $Paths) {
        if (-not $p) { continue }
        try {
            $drive = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($p))
            if ($seen.ContainsKey($drive.Name) -or $drive.TotalSize -le 0) { continue }
            $seen[$drive.Name] = $true
            $free = $drive.AvailableFreeSpace
            if (($free / $drive.TotalSize) -le 0.10) {
                Write-Host ('!' * 70) -ForegroundColor Red
                Write-Host ("!!  LOW DISK SPACE on {0} {1} free of {2} ({3:P0})" -f $drive.Name, (Format-Size $free), (Format-Size $drive.TotalSize), ($free / $drive.TotalSize)) -ForegroundColor Red
                Write-Host '!!  Use Clean up in the menu to free space.' -ForegroundColor Red
                Write-Host ('!' * 70) -ForegroundColor Red
            }
        } catch { }     # network paths have no drive letter; the engine checks those itself
    }
}

function Invoke-Logged {
    # Runs a program, shows its output live and keeps a copy. Returns its exit code.
    param([string]$Program, [string[]]$Arguments, [string]$LogFile)
    # In 5.1, error text from a program would stop the script while this is 'Stop'.
    $ErrorActionPreference = 'Continue'
    & $Program @Arguments 2>&1 | ForEach-Object {
        $line = "$_"
        # 5.1 turns an empty line of error output into this text.
        if ($line -eq 'System.Management.Automation.RemoteException') { $line = '' }
        Write-Host $line
        if ($LogFile) { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 }
    }
    return $LASTEXITCODE
}

function Get-Output {
    # Runs a program quietly. Returns its output, or $null if it failed.
    param([string]$Program, [string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    try {
        $text = & $Program @Arguments 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return ($text -join "`n").Trim()
    } catch { return $null }
}

function Get-Download {
    param([string[]]$Urls, [string]$Path)
    # SourceForge sends browsers a web page instead of the file, so do not look like one.
    foreach ($u in $Urls) {
        try {
            Write-Step "Downloading $u"
            Invoke-WebRequest -Uri $u -OutFile $Path -UseBasicParsing -UserAgent 'Wget/1.21'
            return
        } catch { Write-Note "That did not work: $($_.Exception.Message)" }
    }
    throw "Could not download $(Split-Path -Leaf $Path). Check the internet connection and try again."
}

function Get-WebText([string]$Url) {
    $c = (Invoke-WebRequest -Uri $Url -UseBasicParsing -UserAgent 'Wget/1.21').Content
    if ($c -is [byte[]]) { $c = [System.Text.Encoding]::UTF8.GetString($c) }
    return [string]$c
}

# ------------------------------------------------------------------- setup --
function Find-Python {
    $check = "import sys,struct;print('%d.%d|%d|%s'%(sys.version_info[0],sys.version_info[1],struct.calcsize('P')*8,sys.executable))"
    $candidates = @()
    if ($env:LOCALAPPDATA) { $candidates += , @((Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313\python.exe')) }
    $candidates += , @('py.exe', '-3.13')
    $candidates += , @('py.exe', '-3')
    $candidates += , @('python.exe')
    foreach ($c in $candidates) {
        $command = Get-Command $c[0] -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $command) { continue }
        # This one is only a shortcut to the Microsoft Store.
        if ($command.Source -like '*\WindowsApps\python*') { continue }
        $arguments = @()
        if ($c.Count -gt 1) { $arguments += $c[1] }
        $arguments += @('-c', $check)
        $answer = Get-Output $command.Source $arguments
        if ($answer -match '^3\.(\d+)\|64\|(.+)$') {
            if ($PythonMinor -contains [int]$Matches[1]) { return $Matches[2].Trim() }
        }
    }
    return $null
}

function Install-Python {
    New-Folder $Downloads
    $setup = Join-Path $Downloads "python-$PythonVersion-amd64.exe"
    Get-Download @($PythonUrl) $setup
    $sig = Get-AuthenticodeSignature -LiteralPath $setup
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notlike '*Python Software Foundation*') {
        Remove-Item -LiteralPath $setup -Force
        throw 'The Python installer is not signed by the Python Software Foundation, so it was deleted.'
    }
    Write-Step "Installing Python $PythonVersion for your user (about a minute)"
    $p = Start-Process -FilePath $setup -ArgumentList '/quiet', 'InstallAllUsers=0', 'PrependPath=0', 'Include_launcher=0', 'Include_test=0', 'Shortcuts=0' -Wait -PassThru
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "The Python installer stopped with code $($p.ExitCode)." }
    Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue
}

function Install-ExifTool {
    New-Folder $Downloads
    $version = (Get-WebText 'https://exiftool.org/ver.txt').Trim()
    if ($version -notmatch '^\d+\.\d+$') { throw "exiftool.org gave an unexpected version: $version" }
    $name = "exiftool-${version}_64.zip"
    $sums = Get-WebText 'https://exiftool.org/checksums.txt'
    if ($sums -notmatch ('SHA2?-?256\s*\(' + [regex]::Escape($name) + '\)\s*=\s*([0-9a-fA-F]{64})')) {
        throw "exiftool.org lists no checksum for $name."
    }
    $expected = $Matches[1]
    $zip = Join-Path $Downloads $name
    Get-Download @("https://sourceforge.net/projects/exiftool/files/$name/download",
        "https://downloads.sourceforge.net/project/exiftool/$name") $zip
    $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if ($actual -ne $expected) {
        Remove-Item -LiteralPath $zip -Force
        throw "The ExifTool download does not match its published checksum, so it was deleted. Try again."
    }
    # A new name each time, so leftovers from an earlier try cannot get in the way.
    $temp = Join-Path $Bench ('exiftool-new-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $temp)
    $files = Get-ChildItem -LiteralPath $temp -Recurse -Directory | Where-Object { $_.Name -eq 'exiftool_files' } | Select-Object -First 1
    if (-not $files) { throw 'The ExifTool zip does not contain the expected files.' }
    Remove-Tree $ExifDir
    New-Folder $ExifDir
    Move-Tree $files.FullName (Join-Path $ExifDir 'exiftool_files')
    Remove-Tree $temp -Optional
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
}

function Get-ExifToolVersion {
    $files = Join-Path $ExifDir 'exiftool_files'
    $perl = Join-Path $files 'perl.exe'
    if (-not (Test-Path -LiteralPath $perl)) { return $null }
    return Get-Output $perl @('-I', (Join-Path $files 'lib'), (Join-Path $files 'exiftool.pl'), '-ver')
}

function Get-VenvInfo {
    if (-not (Test-Path -LiteralPath $VenvPython)) { return $null }
    return Get-Output $VenvPython @('-c', "import sys,PIL,tzdata;print('Python '+sys.version.split()[0]+', Pillow '+PIL.__version__)")
}

function Test-Ready { return [bool]((Get-VenvInfo) -and (Get-ExifToolVersion)) }

function Invoke-Setup {
    foreach ($f in @($Engine, $Tests)) {
        if (-not (Test-Path -LiteralPath $f)) { throw "$(Split-Path -Leaf $f) must be in the same folder as build.ps1 ($Root)." }
    }
    New-Folder $Bench
    if ($Portable) {
        if (-not (Get-VenvInfo)) { throw 'The included Python does not start. Extract the whole zip again, and check that antivirus software is not blocking it.' }
        if (-not (Get-ExifToolVersion)) { throw 'The included ExifTool does not start. Extract the whole zip again, and check that antivirus software is not blocking perl.exe.' }
        Write-Good "Portable: $(Get-VenvInfo), ExifTool $(Get-ExifToolVersion)"
        return
    }
    Get-ChildItem -LiteralPath $Bench -Filter 'exiftool-new*' | ForEach-Object { Remove-Tree $_.FullName -Optional }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    if (-not (Get-VenvInfo)) {
        $python = Find-Python
        if (-not $python) {
            Install-Python
            $python = Find-Python
            if (-not $python) { throw 'Python was installed but cannot be found. Close this window, open a new one and try again.' }
        }
        Write-Good "Using Python at $python"
        Remove-Tree $Venv
        Write-Step 'Creating a private Python environment'
        if ((Invoke-Logged $python @('-m', 'venv', $Venv)) -ne 0) { throw 'Could not create the Python environment.' }
        Write-Step 'Installing Pillow and tzdata'
        $pip = @('-m', 'pip', 'install', '--disable-pip-version-check', '--only-binary=:all:')
        if ((Invoke-Logged $VenvPython ($pip + @('pillow', 'tzdata'))) -ne 0) { throw 'Could not install Pillow and tzdata.' }
        if ((Invoke-Logged $VenvPython ($pip + @('pillow-heif'))) -ne 0) {
            Write-Note 'pillow-heif could not be installed. HEIC photos still work, but are left out of the look-alike check.'
        }
        if (-not (Get-VenvInfo)) { throw 'The Python environment was created but does not work.' }
    }
    if (-not (Get-ExifToolVersion)) {
        Install-ExifTool
        if (-not (Get-ExifToolVersion)) { throw 'ExifTool was installed but does not start. Antivirus software may be blocking perl.exe.' }
    }
    Write-Good "$(Get-VenvInfo), ExifTool $(Get-ExifToolVersion)"
}

# --------------------------------------------------------------- settings --
function Get-Settings {
    $s = @{ Takeout = ''; Own = @(); Out = ''; TimeZone = '' }
    if (Test-Path -LiteralPath $SettingsFile) {
        try {
            $j = Get-Content -LiteralPath $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $s.Takeout = [string]$j.Takeout
            $s.Own = @($j.Own | Where-Object { $_ })
            $s.Out = [string]$j.Out
            $s.TimeZone = [string]$j.TimeZone
        } catch { Write-Note 'The saved folders could not be read. Choose them again.' }
    }
    if ($Takeout) { $s.Takeout = Get-CleanPath $Takeout }
    if ($Own) {
        $list = $Own
        # "powershell -File" hands over  a,b  as one piece of text.
        if ($Own.Count -eq 1 -and $Own[0].Contains(',') -and -not (Test-Path -LiteralPath $Own[0])) { $list = $Own[0].Split(',') }
        $s.Own = @($list | ForEach-Object { Get-CleanPath $_ } | Where-Object { $_ })
    }
    if ($Out) { $s.Out = Get-CleanPath $Out }
    if ($TimeZone) { $s.TimeZone = $TimeZone }
    return $s
}

function Save-Settings($s) {
    New-Folder $Bench
    New-Object PSObject -Property $s | ConvertTo-Json | Set-Content -LiteralPath $SettingsFile -Encoding UTF8
}

function Get-CleanPath([string]$Path) {
    $p = $Path.Trim().Trim('"').Trim()
    if (-not $p) { return '' }
    $p = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p)
    # 5.1 passes "C:\My Photos\" wrongly to programs, so drop the last backslash.
    if ($p.Length -gt 3) { $p = $p.TrimEnd('\') }
    return $p
}

function Read-Folder([string]$Prompt, [string]$Current) {
    Write-Host ''
    Write-Host $Prompt -ForegroundColor Cyan
    if ($Current) { Write-Host "  Now: $Current   (Enter keeps it)" }
    $answer = Read-Host '  Paste a path, or type B to browse'
    if ($answer.Trim() -eq 'B') {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            $dialog.Description = $Prompt
            if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.SelectedPath.TrimEnd('\') }
        } catch { Write-Note 'The folder window could not be opened. Paste the path instead.' }
        return $Current
    }
    if (-not $answer.Trim()) { return $Current }
    if ($answer.Trim() -eq '-') { return '' }
    return Get-CleanPath $answer
}

function Set-Folders {
    $s = Get-Settings
    $s.Takeout = Read-Folder 'Folder with your Google Takeout zips (type - if they are mixed in with your own photos)' $s.Takeout
    if ($s.Own.Count) {
        Write-Host ''
        Write-Host 'Your own photo folders:' -ForegroundColor Cyan
        $s.Own | ForEach-Object { Write-Host "  $_" }
        if ((Read-Host '  Keep this list? (Y/n)') -match '^\s*n') { $s.Own = @() }
    }
    if (-not $s.Own.Count) {
        while ($true) {
            $f = Read-Folder 'One of your own photo folders (Enter when done; none is fine)' ''
            if (-not $f) { break }
            $s.Own = @($s.Own) + $f
        }
    }
    $s.Out = Read-Folder 'New, empty output folder' $s.Out
    Save-Settings $s
}

# ------------------------------------------------------------------ running --
function New-Log([string]$Name) {
    New-Folder $Logs
    $log = Join-Path $Logs ('{0}-{1}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $Name)
    $os = [System.Environment]::OSVersion.VersionString
    $lines = @("$Name  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
        "build.ps1 $BuildVersion (portable: $Portable), PowerShell $($PSVersionTable.PSVersion), $os",
        "$(Get-VenvInfo), ExifTool $(Get-ExifToolVersion)")
    foreach ($f in @($Engine, $Tests)) {
        $lines += "$(Split-Path -Leaf $f)  SHA256 $((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.Substring(0, 16))"
    }
    Set-Content -LiteralPath $log -Value ($lines + '') -Encoding UTF8
    return $log
}

function Invoke-SelfTest {
    Write-Step 'Running the self-tests on made-up photos'
    $log = New-Log 'selftest'
    $env:EXIFTOOL = $ExifDir
    Push-Location -LiteralPath $Root
    try { $code = Invoke-Logged $VenvPython @('-u', '-W', 'ignore', $Tests) $log }
    finally { Pop-Location; Remove-Item Env:\EXIFTOOL -ErrorAction SilentlyContinue }
    if ($code -eq 0) { Write-Good 'All self-tests passed.' } else { Write-Bad "Some self-tests failed. Log: $log" }
    return $code
}

function Invoke-Engine([bool]$DryRun) {
    $s = Get-Settings
    if (-not ($s.Takeout -or $s.Own.Count) -or -not $s.Out) {
        if ($Action -ne 'Menu') { throw 'Give -Out, and -Takeout or -Own (or both).' }
        Set-Folders
        $s = Get-Settings
        if (-not ($s.Takeout -or $s.Own.Count) -or -not $s.Out) { Write-Note 'An output folder is needed, and a Takeout folder or one of your own.'; return 2 }
    }
    Save-Settings $s
    Show-DiskBanner @($s.Out)
    Write-Host ''
    if ($s.Takeout) { Write-Host "  Takeout: $($s.Takeout)" }
    foreach ($o in $s.Own) { Write-Host "  Yours:   $o" }
    if (-not $s.Own.Count) { Write-Note 'None of your own photo folders are chosen, so only Takeout will be used.' }
    Write-Host "  Output:  $($s.Out)"
    Write-Host ''
    if (-not $DryRun -and -not $Yes) {
        Write-Host 'This copies every photo to the output folder. Your originals are only read.'
        if ((Read-Host 'Start? (y/N)') -notmatch '^\s*y') { return 0 }
    }
    $list = @('-u', $Engine, '--out', $s.Out, '--exiftool', $ExifDir)
    if ($s.Takeout) { $list += @('--takeout', $s.Takeout) }
    foreach ($o in $s.Own) { $list += @('--own', $o) }
    if ($s.TimeZone) { $list += @('--timezone', $s.TimeZone) }
    if ($AllowMissing) { $list += '--allow-missing' }
    $name = 'run'
    if ($DryRun) { $list += '--dry-run'; $name = 'dryrun' }
    $code = Invoke-Logged $VenvPython $list (New-Log $name)
    if ($code -eq 0) { Write-Good 'Finished.' }
    elseif ($code -eq 1) { Write-Bad 'Finished, but some photos failed. See failed.csv in the _report folder.' }
    else { Write-Bad "Stopped (code $code). The message above says why." }
    return $code
}

function Export-Results {
    # Only what is needed to diagnose a problem. No photos, dates or locations.
    $s = Get-Settings
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $temp = Join-Path $Bench "results-$stamp"
    New-Folder $temp
    if (Test-Path -LiteralPath $Logs) {
        Get-ChildItem -LiteralPath $Logs -Filter '*.log' | Sort-Object LastWriteTime -Descending | Select-Object -First 5 |
            ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $temp }
    }
    if ($s.Out) {
        foreach ($f in 'summary.json', 'warnings.csv', 'no_takeout_details.csv', 'failed.csv', 'sidecars.csv', 'borrowed_details.csv', 'not_copied.csv') {
            $p = Join-Path (Join-Path $s.Out '_report') $f
            if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination $temp }
        }
    }
    if (-not @(Get-ChildItem -LiteralPath $temp).Count) {
        Remove-Tree $temp -Optional
        Write-Note 'There is nothing to collect yet.'
        return
    }
    $zip = "$temp.zip"
    Compress-Archive -Path (Join-Path $temp '*') -DestinationPath $zip -Force
    Remove-Tree $temp -Optional
    Write-Good "Saved $zip"
    Write-Note 'It holds logs and reports, which include your file and folder names, but no photos.'
}

function Invoke-Cleanup {
    $s = Get-Settings
    Write-Host ''
    Write-Host '  1. Unfinished copies in the output folder'
    Write-Host '  2. Old logs, results and downloads'
    if ($Portable) { Write-Host '  3. The whole _test folder (logs, results, saved folders)' }
    else { Write-Host '  3. The whole _test folder (Python environment, ExifTool, logs, saved folders)' }
    Write-Host '  Enter. Back'
    switch ((Read-Host 'Choose').Trim()) {
        '1' {
            if (-not $s.Out) { Write-Note 'No output folder has been chosen.' }
            elseif (-not (Get-VenvInfo)) { Write-Note 'Run setup first.' }
            else { Invoke-Logged $VenvPython @($Engine, '--cleanup', $s.Out) | Out-Null }
        }
        '2' {
            foreach ($d in @($Logs, $Downloads)) { Remove-Tree $d }
            if (Test-Path -LiteralPath $Bench) { Get-ChildItem -LiteralPath $Bench -Filter 'results-*' | ForEach-Object { Remove-Tree $_.FullName } }
            Write-Good 'Removed.'
        }
        '3' {
            if ((Read-Host "Delete $Bench ? (y/N)") -match '^\s*y') {
                Remove-Tree $Bench
                Write-Good 'Removed. Your photos and Python itself were not touched.'
            }
        }
    }
}

function Open-Reports {
    $s = Get-Settings
    $r = ''
    if ($s.Out) { $r = Join-Path $s.Out '_report' }
    if ($r -and (Test-Path -LiteralPath $r)) { Invoke-Item -LiteralPath $r } else { Write-Note 'There are no reports yet. Do a dry run first.' }
}

function Show-Menu {
    while ($true) {
        $s = Get-Settings
        $engineVersion = '?'
        $edition = 'test bench'
        if ($Portable) { $edition = 'portable' }
        if ((Get-Content -LiteralPath $Engine -Raw -Encoding UTF8) -match '__version__\s*=\s*"([^"]+)"') { $engineVersion = $Matches[1] }
        Write-Host ''
        Write-Host "=== Google Photos Restore - $edition $BuildVersion (engine $engineVersion) ===" -ForegroundColor Cyan
        Show-DiskBanner @($Root, $s.Out)
        Write-Host '  1. Self-tests (made-up photos)'
        Write-Host '  2. Choose folders'
        Write-Host '  3. Dry run (copies no photos)'
        Write-Host '  4. Real run'
        Write-Host '  5. Open the reports'
        Write-Host '  6. Collect logs and reports to send'
        Write-Host '  7. Clean up'
        if (-not $Portable) { Write-Host '  8. Repair or update Python packages and ExifTool' }
        Write-Host '  Q. Quit'
        $choice = (Read-Host 'Choose').Trim()
        try {
            switch ($choice) {
                '1' { Invoke-SelfTest | Out-Null }
                '2' { Set-Folders }
                '3' { Invoke-Engine $true | Out-Null }
                '4' { Invoke-Engine $false | Out-Null }
                '5' { Open-Reports }
                '6' { Export-Results }
                '7' { Invoke-Cleanup; if (-not (Test-Ready)) { return } }
                '8' {
                    if ($Portable) { continue }
                    foreach ($d in @($Venv, $ExifDir)) { Remove-Tree $d }
                    Invoke-Setup
                }
                'q' { return }
            }
        } catch { Write-Bad $_.Exception.Message }
    }
}

# --------------------------------------------------------------------- main --
$exitCode = 0
$oldEncoding = $null
try {
    if ($env:OS -eq 'Windows_NT' -and -not [Environment]::Is64BitOperatingSystem) { throw '64-bit Windows is required.' }
    # Keep accented and non-English file names readable.
    try { $oldEncoding = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch { }
    $env:PYTHONIOENCODING = 'utf-8:replace'

    switch ($Action) {
        'Results' { Export-Results }
        'Clean' { Invoke-Cleanup }
        default {
            $first = -not (Test-Ready) -or ($Portable -and -not (Test-Path -LiteralPath $Bench))
            Invoke-Setup
            switch ($Action) {
                'Test' { $exitCode = Invoke-SelfTest }
                'DryRun' { $exitCode = Invoke-Engine $true }
                'Run' { $exitCode = Invoke-Engine $false }
                'Menu' {
                    # Keep folders given on the command line, then let the menu change them.
                    if ($Takeout -or $Own -or $Out -or $TimeZone) {
                        Save-Settings (Get-Settings)
                        $Takeout = ''; $Own = @(); $Out = ''; $TimeZone = ''
                    }
                    if ($first) { Invoke-SelfTest | Out-Null }
                    Show-Menu
                }
            }
        }
    }
} catch {
    Write-Bad $_.Exception.Message
    $exitCode = 3
} finally {
    Remove-Item Env:\PYTHONIOENCODING -ErrorAction SilentlyContinue
    if ($oldEncoding) { try { [Console]::OutputEncoding = $oldEncoding } catch { } }
}
exit $exitCode
