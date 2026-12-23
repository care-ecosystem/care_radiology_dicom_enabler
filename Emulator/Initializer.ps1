#Requires -Version 5.0
<#
DICOM Enabler / Modality Emulator - local environment initializer.

Every setting below can be overridden with an environment variable so this
script works across machines without editing it. Defaults match the
historical setup (DB name, table, install folder) but no password is
hardcoded - each machine's MySQL root password differs.

Must be run as Administrator: the backups in C:\ProgramData\CARE DICOM Enabler\Backups\ are
readable by Administrators and SYSTEM only. After connecting to MySQL:
  - plexus_mi2 exists: it is backed up in full (every table and row) to a new
    Backups\<yyyy-MM-dd_HH-mm-ss>\plexus_mi2.sql, then schema.sql / care_tables.sql are run on
    it. If the backup fails nothing is changed. It is dropped and created again only when the CARE
    server URL changes and the user chooses to clean it (see below).
  - plexus_mi2 does not exist and Backups\ has backups (made by Reset.bat or by an earlier run):
    the user can pick one to restore. The database is restored from its plexus_mi2.sql, then
    schema.sql / care_tables.sql are run, then its SCP and FailedSCP folders are copied back
    without overwriting or deleting anything already there.
  - Otherwise: a fresh setup from schema.sql / care_tables.sql.
Nothing in Backups\ is ever deleted.

It then asks for this facility's CARE service-account token (input hidden) and stores it in
care_config (care_service_token), encrypted with Windows DPAPI for this machine: the services and
the app decrypt it on this machine only when they call CARE, and a copy of the database taken to
another machine cannot decrypt it. A token already set is kept unless you choose to replace it, so
re-run this script to rotate the token.

Once connected to MySQL, and before the database is changed, it asks for the CARE server URL
and the CARE API token (static API key) and writes them to the config files next to
CARE_DICOM_Enabler.exe, so one build can be used with any CARE server.
A value already set is kept unless you choose to change it (the URL is shown, the API token never is);
one that is not set must be entered. When the database holds data of another CARE server, the user
chooses, after the backup, to clean it (the MySQL password must be typed), to keep it, or
to stay on the previous server. The URL is saved only after that choice.
care_config care_server_url records which server the data belongs to. When it is not recorded yet
(a database or backup from an older version), the user is asked once, even if the URL is unchanged.

The services are stopped before the backup, and the user is asked to close the app, so nothing is saved
to the database after it. They are not started again: a message at the end reminds the user to do it.

Env vars (all optional):
  DICOM_MYSQL_HOST         MySQL host              (default: localhost)
  DICOM_MYSQL_PORT         MySQL port              (default: 3306)
  DICOM_MYSQL_USER         MySQL user              (default: root)
  DICOM_MYSQL_PWD          MySQL password          (default: 'care' is tried first; if it is not
                            accepted the password is prompted for, masked with *)
  DICOM_MYSQL_BIN          Full path to mysql.exe  (default: auto-detected; mysqldump.exe,
                            needed to back up an existing database, is expected in the
                            same folder or on PATH)
  DICOM_INSTALL_DIR        DICOM Enabler install folder, used for the default SCP / FailedSCP
                            folders when restoring a backup (default: the folder of the
                            installed Care MWL SCP / Store SCP / Store SCU service, else the
                            folder above this script when it contains CARE_DICOM_Enabler.exe)
  DICOM_SKIP_SERVICE_CHECK Set to "1" to skip the Windows-service check
                            (use this if MySQL runs outside a Windows service,
                            e.g. Docker, WSL, XAMPP)
  DICOM_MYSQL_NEW_PWD      Password root@localhost is changed to as the final step,
                            after all SQL files are applied
                            (default: care)
  DICOM_SERVICE_TOKEN      CARE service-account token to store without asking (unattended
                            setup). Replaces a token already set.
  DICOM_CARE_URL           CARE server URL to set without asking, e.g. https://care.example.org
  DICOM_STATIC_API_KEY     Static API key (CARE_RADIOLOGY_WEBHOOK_SECRET on the CARE server) to
                            set without asking
#>

$MySqlHost   = if ($env:DICOM_MYSQL_HOST) { $env:DICOM_MYSQL_HOST } else { 'localhost' }
$MySqlPort   = if ($env:DICOM_MYSQL_PORT) { $env:DICOM_MYSQL_PORT } else { '3306' }
$MySqlUser   = if ($env:DICOM_MYSQL_USER) { $env:DICOM_MYSQL_USER } else { 'root' }
$DbName      = 'plexus_mi2' # matches the database/tables baked into schema.sql - not independently configurable
$SkipService = $env:DICOM_SKIP_SERVICE_CHECK -eq '1'
$DefaultPwd  = 'care'
$MaxPasswordAttempts = 3
$NewPwd      = if ($env:DICOM_MYSQL_NEW_PWD) { $env:DICOM_MYSQL_NEW_PWD } else { 'care' }

# Same folder Reset.bat backs up to
$BackupRoot  = Join-Path $env:ProgramData 'CARE DICOM Enabler\Backups'
$BackupDir   = Join-Path $BackupRoot (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss')
# care_config key: the CARE server URL the data in the database belongs to
$ServerUrlKey = 'care_server_url'
# The app's exe names (as in Reset.ps1)
$AppProcessNames = @('CARE_DICOM_Enabler', 'Plexus_DICOM_Enabler')
# Names the app installs the services under (uctrl_ServerManager.cs)
$ServiceNames = @('Care MWL SCP Service', 'Care Store SCP Service', 'Care Store SCU Service')
# The services' exe names (AssemblyName). Their ProjectInstaller registers other service names
# (CARE_MWL_Service, ...), so installed services are found by the exe they run: Get-EnablerServices
$ServiceProcessNames = @('CARE_MWL_Service', 'CARE_StoreSCP_Service', 'CARE_SCU_Service', 'Plexus_Auth_Service')

$script:HadFailure = $false
$careTablesOk = $false

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "== $Message ==" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "  [OK] $Message" -ForegroundColor Green
}

function Write-Fail {
    param([string]$Message, [string]$Fix)
    Write-Host "  [FAIL] $Message" -ForegroundColor Red
    if ($Fix) { Write-Host "         Fix: $Fix" -ForegroundColor Yellow }
    $script:HadFailure = $true
}

function Write-Info {
    param([string]$Message)
    Write-Host "  [INFO] $Message"
}

function Write-Warn {
    param([string]$Message)
    Write-Host "  [WARN] $Message" -ForegroundColor Yellow
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    return "$Bytes bytes"
}

# Runs one SQL statement; returns @{ ExitCode; Output } with tab-separated rows and no header.
function Invoke-MySql {
    param([string]$Sql)
    $allArgs = $mysqlArgs + @('-N', '-B', '-e', $Sql)
    $output = & $mysqlExe @allArgs 2>&1 | ForEach-Object { "$_" } |
        Where-Object { $_ -notmatch '^mysql(\.exe)?: \[Warning\] Using a password on the command line' }
    return @{ ExitCode = $LASTEXITCODE; Output = @($output) }
}

# Backup folders that can be restored (they contain plexus_mi2.sql), newest first
function Get-Backups {
    if (-not (Test-Path -LiteralPath $BackupRoot -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$' -and (Test-Path -LiteralPath (Join-Path $_.FullName "$DbName.sql") -PathType Leaf) } |
        Sort-Object Name -Descending)
}

# Lists the backups and asks which one to restore. Returns the chosen folder, or $null for a fresh setup.
function Select-Backup {
    param([object[]]$Backups)
    Write-Host "  Backups found in $BackupRoot :"
    for ($i = 0; $i -lt $Backups.Count; $i++) {
        $contents = @('database') + @('SCP', 'FailedSCP' | Where-Object { Test-Path -LiteralPath (Join-Path $Backups[$i].FullName $_) -PathType Container })
        Write-Host ("    {0}) {1}  [{2}]" -f ($i + 1), $Backups[$i].Name, ($contents -join ', ')) -NoNewline
        if ($i -eq 0) { Write-Host "  (latest)" -ForegroundColor Green } else { Write-Host "" }
    }
    Write-Host ""
    while ($true) {
        if ($Backups.Count -eq 1) {
            $answer = (Read-Host "  Restore the database and SCP / FailedSCP folders from this backup? [Y/n]").Trim()
            if ($answer -eq '' -or $answer -ieq 'y' -or $answer -ieq 'yes') { return $Backups[0] }
            if ($answer -ieq 'n' -or $answer -ieq 'no') { return $null }
        } else {
            $answer = (Read-Host "  Restore the database and SCP / FailedSCP folders from a backup? Enter a number (Enter = 1), or N for a fresh setup").Trim()
            if ($answer -eq '') { return $Backups[0] }
            if ($answer -ieq 'n' -or $answer -ieq 'no') { return $null }
            $number = 0
            if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Backups.Count) { return $Backups[$number - 1] }
        }
        Write-Host "  Please answer with one of the options shown." -ForegroundColor Yellow
    }
}

# Creates this run's backup folder. Like Reset.bat, the Backups root is set to Full Control for
# Administrators and SYSTEM only, with no inherited entries, so every backup folder inherits that.
function New-BackupDir {
    New-Item -ItemType Directory -Path $BackupRoot -Force -ErrorAction Stop | Out-Null
    $admins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($admins)
    foreach ($sid in @($admins, $system)) {
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    Set-Acl -LiteralPath $BackupRoot -AclObject $acl -ErrorAction Stop
    New-Item -ItemType Directory -Path $BackupDir -ErrorAction Stop | Out-Null
}

# Full dump of the existing database (every table and row, routines, triggers), taken before
# schema.sql / care_tables.sql run on it. Returns $true on success.
function Backup-Database {
    if (-not $mysqlDumpExe) {
        Write-Fail "mysqldump.exe was not found next to $mysqlExe or on PATH, so '$DbName' cannot be backed up. Nothing was changed." `
            "Install the MySQL client tools, or add the folder containing mysqldump.exe to PATH, then re-run Initializer.bat."
        return $false
    }
    try {
        New-BackupDir
    } catch {
        Write-Fail "Could not create the backup folder: $($_.Exception.Message). Nothing was changed." `
            "Check that $env:ProgramData is writable by Administrators, then re-run Initializer.bat."
        return $false
    }
    $dumpFile = Join-Path $BackupDir "$DbName.sql"
    # Written as .partial and renamed once complete, so a failed dump is never offered for restore.
    # --databases adds CREATE DATABASE / USE so the dump restores after the database is dropped;
    # --result-file avoids PowerShell 5.1's '>' redirect, which writes UTF-16 that mysql cannot import;
    # --set-gtid-purged=OFF leaves out SET @@GLOBAL.GTID_PURGED, which fails the restore on a server that already has GTIDs.
    $partialFile = "$dumpFile.partial"
    $dumpArgs = $mysqlArgs + @('--single-transaction', '--routines', '--triggers', '--set-gtid-purged=OFF', "--result-file=$partialFile", '--databases', $DbName)
    $dumpOutput = & $mysqlDumpExe @dumpArgs 2>&1 | ForEach-Object { "$_" }
    $dumpCode = $LASTEXITCODE
    $tail = if (Test-Path -LiteralPath $partialFile) { (Get-Content -LiteralPath $partialFile -Tail 3 -ErrorAction SilentlyContinue) -join ' ' } else { '' }
    if ($dumpCode -eq 0 -and $tail -match 'Dump completed') {
        try {
            Move-Item -LiteralPath $partialFile -Destination $dumpFile -ErrorAction Stop
        } catch {
            Write-Fail "The backup was taken but could not be renamed to $dumpFile : $($_.Exception.Message). Nothing was changed." `
                "Rename $partialFile to $DbName.sql by hand if you need it, then re-run Initializer.bat."
            return $false
        }
        Write-Ok "Saved a full backup of '$DbName' ($(Format-Size (Get-Item -LiteralPath $dumpFile).Length)) to $dumpFile"
        Write-Info "If the update goes wrong, restore it from an elevated Command Prompt: mysql -u root -p < `"$dumpFile`""
        return $true
    }
    Write-Fail "mysqldump failed (exit code $dumpCode) or the backup is incomplete. Nothing was changed." `
        "Check the message below, fix it and re-run Initializer.bat."
    $dumpOutput | Select-Object -First 10 | ForEach-Object { Write-Host "         $_" -ForegroundColor DarkYellow }
    return $false
}

# Restores a backup's plexus_mi2.sql. On failure the partly restored database is dropped so
# Initializer.bat can be re-run. The backup itself is only read. Returns $true on success.
function Restore-Database {
    param([System.IO.DirectoryInfo]$Backup)
    $dumpFile = Join-Path $Backup.FullName "$DbName.sql"
    # mysql reads the file itself with source, so nothing is re-encoded by PowerShell on the way.
    # Forward slashes: '\' would start a client command (e.g. \P). No quotes: source takes the rest
    # of the line as the file name, spaces included, and keeps quotes as part of the name.
    $restoreArgs = $mysqlArgs + @('-e', "source $($dumpFile.Replace('\', '/'))")
    # From MySQL 9.4 the client's --commands option, which allows client commands such as source, is
    # off by default, and source is then sent to the server as SQL (ERROR 1064). Older clients do not
    # know the option and refuse to start with it, so it is only passed when the client lists it.
    $helpText = (& $mysqlExe --help 2>$null) -join "`n"
    if ($helpText -match '--commands\b') { $restoreArgs = @('--commands') + $restoreArgs }
    $restoreOutput = @(& $mysqlExe @restoreArgs 2>&1 | ForEach-Object { "$_" })
    $restoreCode = $LASTEXITCODE
    $errors = @($restoreOutput | Where-Object { $_ -match '^ERROR' })
    if ($restoreCode -eq 0 -and $errors.Count -eq 0) {
        Write-Ok "Database '$DbName' restored from $dumpFile"
        return $true
    }
    Write-Fail "Restoring $dumpFile failed (exit code $restoreCode)." `
        "Check the message below, fix it and re-run Initializer.bat. The backup was not changed."
    @($errors + $restoreOutput) | Select-Object -Unique -First 10 | ForEach-Object { Write-Host "         $_" -ForegroundColor DarkYellow }
    $drop = Invoke-MySql "DROP DATABASE IF EXISTS $DbName;"
    if ($drop.ExitCode -eq 0) {
        Write-Info "The partly restored database '$DbName' was dropped, so Initializer.bat can be re-run."
    } else {
        Write-Fail "Could not drop the partly restored database '$DbName': $($drop.Output | Select-Object -First 1)" `
            "Run 'DROP DATABASE $DbName;' in a mysql shell before re-running Initializer.bat, or it will be treated as an existing database."
    }
    return $false
}

# The installed DICOM Enabler services (Win32_Service), under whatever name they were registered:
# those running one of the service exes, or named as the app names them
function Get-EnablerServices {
    $exePattern = '(^|[\\/"])(' + ($ServiceProcessNames -join '|') + ')\.exe'
    Get-CimInstance -ClassName Win32_Service -ErrorAction Stop |
        Where-Object { $_.PathName -match $exePattern -or $ServiceNames -contains $_.Name }
}

# Install folder, for the default SCP / FailedSCP folders: DICOM_INSTALL_DIR, then the installed
# services, then the folder above this script (bin\<Config>\scripts\..) when it holds the exe.
function Get-InstallDir {
    if ($env:DICOM_INSTALL_DIR) { return $env:DICOM_INSTALL_DIR }
    foreach ($svcInfo in @(try { Get-EnablerServices } catch { })) {
        if ($svcInfo.PathName -match '^\s*"?(.+?\.exe)') { return (Split-Path $Matches[1] -Parent) }
    }
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path -LiteralPath (Join-Path $parent 'CARE_DICOM_Enabler.exe'))) { return $parent }
    return $null
}

# Copies every file from a backup folder into $Target, keeping its sub-folders. Nothing in $Target
# is overwritten or deleted: a restored file whose name is taken is saved as <name>_restored<.ext>
# (then _restored_2, _restored_3, ...).
function Restore-Folder {
    param([string]$Name, [string]$Source, [string]$Target)
    $sourceFull = [IO.Path]::GetFullPath($Source).TrimEnd('\')
    $files = @(Get-ChildItem -LiteralPath $sourceFull -Recurse -File -Force -ErrorAction SilentlyContinue)
    $copied = 0
    $renamed = 0
    $failed = New-Object System.Collections.Generic.List[string]
    foreach ($file in $files) {
        $relative = $file.FullName.Substring($sourceFull.Length + 1)
        $dest = Join-Path $Target $relative
        $destDir = Split-Path $dest -Parent
        try {
            New-Item -ItemType Directory -Path $destDir -Force -ErrorAction Stop | Out-Null
            if (Test-Path -LiteralPath $dest) {
                $base = [IO.Path]::GetFileNameWithoutExtension($file.Name)
                $ext = [IO.Path]::GetExtension($file.Name)
                $n = 1
                do {
                    $suffix = if ($n -eq 1) { '_restored' } else { "_restored_$n" }
                    $dest = Join-Path $destDir "$base$suffix$ext"
                    $n++
                } while (Test-Path -LiteralPath $dest)
                $renamed++
            }
            # overwrite = false: throws rather than replace a file that appeared since the check above
            [IO.File]::Copy($file.FullName, $dest, $false)
            $copied++
        } catch {
            $failed.Add("$relative ($($_.Exception.Message))")
        }
    }
    if ($failed.Count -gt 0) {
        Write-Fail "$Name : $($failed.Count) of $($files.Count) file(s) could not be copied to $Target." `
            "Copy them by hand from $sourceFull - they are still in the backup."
        $failed | Select-Object -First 10 | ForEach-Object { Write-Host "         $_" -ForegroundColor DarkYellow }
    }
    $renamedNote = if ($renamed -gt 0) { " ($renamed saved with a _restored name because the name was already taken)" } else { '' }
    Write-Ok "$Name : copied $copied file(s) to $Target$renamedNote"
}

function Read-MaskedInput {
    param([string]$Prompt)

    Write-Host $Prompt -NoNewline

    if ([Console]::IsInputRedirected -or -not [Environment]::UserInteractive) {
        $line = [Console]::ReadLine()
        Write-Host ""
        return $line
    }

    $buffer = New-Object System.Text.StringBuilder

    try {
        while ($true) {
            $key = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')

            if ($key.VirtualKeyCode -eq 13) { Write-Host ""; break }          # Enter

            if ($key.VirtualKeyCode -eq 8) {                                   # Backspace
                if ($buffer.Length -gt 0) {
                    [void]$buffer.Remove($buffer.Length - 1, 1)
                    Write-Host "`b `b" -NoNewline
                }
                continue
            }

            $ctrl  = ($key.ControlKeyState -band 0x0C) -ne 0                    # Left/Right Ctrl
            $shift = ($key.ControlKeyState -band 0x10) -ne 0                    # Shift
            if (($ctrl -and $key.VirtualKeyCode -eq 86) -or ($shift -and $key.VirtualKeyCode -eq 45)) {
                $clip = $null
                try { $clip = Get-Clipboard -Raw -ErrorAction Stop } catch {
                    try {
                        Add-Type -AssemblyName System.Windows.Forms
                        $clip = [System.Windows.Forms.Clipboard]::GetText()
                    } catch { $clip = $null }
                }
                if ($clip) {
                    $clip = $clip.Trim("`r", "`n")
                    foreach ($ch in $clip.ToCharArray()) {
                        if ([int]$ch -ge 32) {
                            [void]$buffer.Append($ch)
                            Write-Host "*" -NoNewline
                        }
                    }
                }
                continue
            }

            # Ignore keys with no printable character (arrows, function keys, ...)
            if ($key.Character -and [int]$key.Character -ge 32) {
                [void]$buffer.Append($key.Character)
                Write-Host "*" -NoNewline
            }
        }
    } catch {
        # Host does not implement ReadKey: fall back to a plain line read.
        Write-Host ""
        return [Console]::ReadLine()
    }

    return $buffer.ToString()
}

# The CARE service token is stored as "dpapi:<base64>", encrypted with DPAPI for this machine.
# Keep in step with CARE.DAL\ucls_ServiceToken.cs, which decrypts it.
$ServiceTokenKey     = 'care_service_token'
$ServiceTokenPrefix  = 'dpapi:'
$ServiceTokenEntropy = [Text.Encoding]::UTF8.GetBytes('CARE DICOM Enabler service token v1')
try { Add-Type -AssemblyName System.Security.Cryptography.ProtectedData -ErrorAction Stop } catch { Add-Type -AssemblyName System.Security }

function Protect-ServiceToken {
    param([string]$Token)
    $cipher = [Security.Cryptography.ProtectedData]::Protect(
        [Text.Encoding]::UTF8.GetBytes($Token), $ServiceTokenEntropy,
        [Security.Cryptography.DataProtectionScope]::LocalMachine)
    return $ServiceTokenPrefix + [Convert]::ToBase64String($cipher)
}

# The token, or $null when the stored value is not one this machine can decrypt
function Unprotect-ServiceToken {
    param([string]$Stored)
    if (-not $Stored -or -not $Stored.StartsWith($ServiceTokenPrefix)) { return $null }
    try {
        $plain = [Security.Cryptography.ProtectedData]::Unprotect(
            [Convert]::FromBase64String($Stored.Substring($ServiceTokenPrefix.Length)), $ServiceTokenEntropy,
            [Security.Cryptography.DataProtectionScope]::LocalMachine)
        return [Text.Encoding]::UTF8.GetString($plain).Trim()
    } catch {
        return $null
    }
}

# Length and short SHA-256 fingerprint, never the token itself. Matches what the services log
# when CARE rejects the token (ucls_CareWorklist.DescribeToken), so the two can be compared.
function Get-TokenDescription {
    param([string]$Token)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hex = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Token))).Replace('-', '').ToLower()
    } finally {
        $sha.Dispose()
    }
    return "$($Token.Length) chars, sha256:$($hex.Substring(0, 16))"
}

# Trims the token and drops a pasted "Token " scheme. Returns $null (with a message) when it is not usable.
function ConvertTo-ServiceToken {
    param([string]$Text)
    $token = "$Text".Trim()
    if ($token -match '^(?i)Token\s+') { $token = $token -replace '^(?i)Token\s+', '' }
    if (-not $token) { return $null }
    if ($token -match '\s' -or $token -match '[^\x21-\x7E]') {
        Write-Host "  The token must be one word of printable characters, without spaces." -ForegroundColor Yellow
        return $null
    }
    return $token
}

# The CARE server URL and static API key are kept in the config files next to CARE_DICOM_Enabler.exe,
# under a different name in each. ApiKey is the static API key (CARE_RADIOLOGY_WEBHOOK_SECRET on the server).
$CareConfigFiles = @(
    @{ File = 'CARE_DICOM_Enabler.exe.config'; Url = 'careBackendURL'; ApiKey = 'staticAPIKey'; AuthUrl = 'authURL' }
    @{ File = 'CARE_MWL_Service.exe.config';   Url = 'careBaseUrl';    ApiKey = 'careToken' }
    @{ File = 'CARE_SCU_Service.exe.config';   Url = 'careBackendURL'; ApiKey = 'staticAPIKey' }
)

# Folder whose config files are changed: DICOM_INSTALL_DIR, then the build this script ships in, then
# the installed services' folder.
function Get-ConfigDir {
    if ($env:DICOM_INSTALL_DIR) { return $env:DICOM_INSTALL_DIR }
    $parent = Split-Path $PSScriptRoot -Parent
    if ($parent -and (Test-Path -LiteralPath (Join-Path $parent 'CARE_DICOM_Enabler.exe'))) { return $parent }
    return Get-InstallDir
}

function Read-XmlFile {
    param([string]$Path)
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($Path)
    return ,$xml
}

function Get-AppSetting {
    param([System.Xml.XmlDocument]$Xml, [string]$Key)
    $node = $Xml.SelectSingleNode("/configuration/appSettings/add[@key='$Key']")
    if ($node) { return $node.GetAttribute('value').Trim() }
    return ''
}

# Returns $true when the value was changed. A missing key is added.
function Set-AppSetting {
    param([System.Xml.XmlDocument]$Xml, [string]$Key, [string]$Value)
    $node = $Xml.SelectSingleNode("/configuration/appSettings/add[@key='$Key']")
    if (-not $node) {
        $parent = $Xml.SelectSingleNode('/configuration/appSettings')
        if (-not $parent) { throw 'the file has no appSettings section' }
        $node = $Xml.CreateElement('add')
        $node.SetAttribute('key', $Key)
        [void]$parent.AppendChild($node)
    } elseif ($node.GetAttribute('value') -ceq $Value) {
        return $false
    }
    $node.SetAttribute('value', $Value)
    return $true
}

# Enter = no
function Read-YesNo {
    param([string]$Prompt)
    while ($true) {
        $answer = "$(Read-Host $Prompt)".Trim()
        if ($answer -ieq 'y' -or $answer -ieq 'yes') { return $true }
        if ($answer -eq '' -or $answer -ieq 'n' -or $answer -ieq 'no') { return $false }
        Write-Host "  Please answer Y or N." -ForegroundColor Yellow
    }
}

# The URL without a trailing slash, or $null (with the reason) when it is not usable
function ConvertTo-CareUrl {
    param([string]$Text)
    $url = "$Text".Trim().TrimEnd('/')
    if (-not $url) { return $null }
    $uri = $null
    $reason = $null
    if ($url -notmatch '^(?i)https?://') {
        $reason = 'it must start with https:// or http://'
        # Only suggest a correction for a plain host name, not for ftp://..., https:/... etc.
        if ($url -match '^[A-Za-z0-9.-]+(:\d+)?(/\S*)?$') { $reason += ". Did you mean https://$url ?" }
    } elseif ($url -match '\s') {
        $reason = 'it must not contain spaces.'
    } elseif (-not [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -or -not $uri.Host) {
        $reason = 'the server name or port is not valid.'
    } elseif ($uri.UserInfo -or $uri.Query -or $uri.Fragment) {
        $reason = "it must be the server address only, without a user name, '?' or '#'."
    }
    if ($reason) {
        Write-Host "  Not accepted: $reason" -ForegroundColor Yellow
        Write-Host "  Example: https://care.example.org or http://192.168.1.10:9000" -ForegroundColor Yellow
        return $null
    }
    return $url
}

# Puts back the files Save-CareSettings wrote. $Written: @{ Path; Name; Original (bytes) }
function Undo-CareSettings {
    param([object[]]$Written)
    foreach ($w in $Written) {
        try {
            [IO.File]::WriteAllBytes($w.Path, $w.Original)
            Write-Info "Put back the previous $($w.Name)"
        } catch {
            Write-Fail "Could not put back the previous $($w.Name): $($_.Exception.Message). The services may now use different CARE servers." "Do not start the services. Make $($w.Path) writable and re-run Initializer.bat."
        }
    }
}

# Writes the URL / API key ($null = leave as is) to every config file, or to none: every file is read
# and changed in memory first, and when one cannot be saved those already written are put back, so the
# app and the services never use different servers. Returns @{ Ok; Written }; Written lists the files
# changed, for Undo-CareSettings. The app and the services read them only when they start.
function Save-CareSettings {
    param([string]$Dir, [string]$Url, [string]$ApiKey)
    $written = @()
    $path = $Dir
    try {
        $pending = @()
        foreach ($c in $CareConfigFiles) {
            $path = Join-Path $Dir $c.File
            $original = [IO.File]::ReadAllBytes($path)
            $xml = Read-XmlFile $path
            $changed = $false
            if ($Url) {
                if (Set-AppSetting $xml $c.Url $Url) { $changed = $true }
                if ($c.AuthUrl -and (Set-AppSetting $xml $c.AuthUrl "$Url/api/token/")) { $changed = $true }
            }
            if ($ApiKey -and (Set-AppSetting $xml $c.ApiKey $ApiKey)) { $changed = $true }
            if ($changed) { $pending += @{ Path = $path; Name = $c.File; Original = $original; Xml = $xml } }
        }
        if ($Url) {
            $path = Join-Path $Dir 'cfg\common.cfg'
            $original = [IO.File]::ReadAllBytes($path)
            $xml = Read-XmlFile $path
            $node = $xml.SelectSingleNode('/configurations/authURL')
            if ($node -and $node.InnerText -cne "$Url/api/token/") {
                $node.InnerText = "$Url/api/token/"
                $pending += @{ Path = $path; Name = 'cfg\common.cfg'; Original = $original; Xml = $xml }
            }
        }
        foreach ($file in $pending) {
            $path = $file.Path
            # Opened first, so a file that cannot be written is left untouched and needs no undo
            [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite).Dispose()
            # Listed before saving: a save that fails half-way is put back too
            $written += $file
            $file.Xml.Save($path)
        }
    } catch {
        Write-Fail "Could not update ${path}: $($_.Exception.Message)" "Check the file exists and is writable, then re-run Initializer.bat."
        Undo-CareSettings $written
        return @{ Ok = $false; Written = @() }
    }
    foreach ($file in $written) { Write-Ok "Updated $($file.Name)" }
    return @{ Ok = $true; Written = $written }
}

# ---------------------------------------------------------------------------
# Changing the CARE server: the database holds the previous server's patients and worklist
# ---------------------------------------------------------------------------
# First value of a query, or '' when it fails (e.g. a table an older database does not have) or is NULL
function Get-DbValue {
    param([string]$Sql)
    $result = Invoke-MySql $Sql
    if ($result.ExitCode -ne 0) { return '' }
    $value = "$($result.Output | Select-Object -First 1)".Trim()
    if ($value -eq 'NULL') { return '' }
    return $value
}

# "12 worklist item(s)", ... for each kind of server data in the database; nothing when there is none
function Get-ServerDataSummary {
    $tables = [ordered]@{
        care_patient = 'patient(s)'; care_worklist = 'worklist item(s)'; care_service_request = 'service request(s)'
        care_sync_upload = 'upload record(s)'; care_devices = 'device(s)'; patient = 'patient(s) (older tables)'; study = 'study(ies) (older tables)'
    }
    foreach ($table in $tables.Keys) {
        $count = Get-DbValue "SELECT COUNT(*) FROM $DbName.$table;"
        if ($count -match '^\d+$' -and [long]$count -gt 0) { "$count $($tables[$table])" }
    }
    if (Get-DbValue "SELECT config_value FROM $DbName.care_config WHERE config_key = 'facility_id';") { 'the selected facility' }
}

# Received DICOM files not uploaded yet: they belong to the previous server too
function Get-PendingScpFiles {
    $folder = Get-DbValue "SELECT REPLACE(config_value, '\\', '/') FROM $DbName.care_config WHERE config_key = 'scp_folder';"
    if (-not $folder) { $folder = 'SCP' }
    try {
        if (-not [IO.Path]::IsPathRooted($folder)) { $folder = Join-Path $configDir $folder }
        $folder = [IO.Path]::GetFullPath($folder)
        return @{ Folder = $folder; Count = @(Get-ChildItem -LiteralPath $folder -Recurse -File -Force -ErrorAction SilentlyContinue).Count }
    } catch {
        return @{ Folder = $folder; Count = 0 }
    }
}

# What is running: services by name, and the app's and services' processes (a service exe can also run
# on its own, or outlive its service for a moment)
function Get-RunningEnabler {
    Get-EnablerServices | Where-Object { $_.State -ne 'Stopped' } | ForEach-Object { $_.Name }
    Get-Process -Name ($AppProcessNames + $ServiceProcessNames) -ErrorAction SilentlyContinue |
        ForEach-Object { "$($_.ProcessName).exe" } | Select-Object -Unique
}

# Stops the services and has the user close the app before the database is backed up, so nothing is
# saved to it after the backup. They stay stopped: the user starts them at the end. Returns $false when
# something is still running, or that cannot be checked; the database is then left as it is.
function Stop-Enabler {
    try {
        foreach ($name in @(Get-EnablerServices | Where-Object { $_.State -ne 'Stopped' } | ForEach-Object { $_.Name })) {
            Write-Host "  Stopping '$name'..."
            try {
                Stop-Service -Name $name -Force -ErrorAction Stop
                (Get-Service -Name $name -ErrorAction Stop).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
                Write-Ok "'$name' stopped."
                $script:StoppedServices += $name
            } catch {
                Write-Fail "Could not stop '$name': $($_.Exception.Message). The database was not changed." "Stop it from services.msc, then re-run Initializer.bat."
                return $false
            }
        }
        # A stopped service's process can take a moment to exit
        for ($i = 0; $i -lt 10 -and (Get-Process -Name $ServiceProcessNames -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
        while ($true) {
            $running = @(Get-RunningEnabler)
            if ($running.Count -eq 0) { return $true }
            Write-Warn "Still running: $($running -join ', '). Close the DICOM Enabler app, and end any other program listed from Task Manager, to continue."
            $answer = "$(Read-Host '  Press Enter when done, or type C to cancel')".Trim()
            if ($answer -ieq 'c' -or [Console]::IsInputRedirected) {
                Write-Fail "The DICOM Enabler is still running. The database was not changed." "Close the app and stop the services, then re-run Initializer.bat."
                return $false
            }
        }
    } catch {
        Write-Fail "Could not check whether the DICOM Enabler services are running: $($_.Exception.Message). The database was not changed." "Fix the problem above and re-run Initializer.bat."
        return $false
    }
}

# The user types the MySQL password to confirm the clean-up. $MySqlPwd was accepted by MySQL in step 3.
function Confirm-MySqlPassword {
    for ($attempt = 1; $attempt -le $MaxPasswordAttempts; $attempt++) {
        $entered = Read-MaskedInput "  Enter the MySQL password for '$MySqlUser' to confirm (attempt $attempt of $MaxPasswordAttempts): "
        if ("$entered" -ceq "$MySqlPwd") { return $true }
        Write-Host "  Password not accepted." -ForegroundColor Yellow
    }
    return $false
}

# Asks what to do with the previous server's data. Returns 'clean', 'keep' or 'cancel'.
function Select-HostChangeAction {
    param([string]$PreviousUrl, [string]$NewUrl, [string[]]$Data, [string]$BackupPath)
    $from = if ($PreviousUrl) { $PreviousUrl } else { 'an earlier setup (its CARE server was not recorded)' }
    Write-Host ""
    if ($PreviousUrl) {
        Write-Warn "The database holds data from another CARE server."
    } else {
        Write-Warn "The database already holds data. If this machine already used $NewUrl (e.g. you are updating the DICOM Enabler), choose 2 to keep it."
    }
    Write-Host "    Data from  : $from"
    Write-Host "    New server : $NewUrl"
    Write-Host "    Contains   : $($Data -join ', ')"
    Write-Host "    Backup     : $BackupPath" -ForegroundColor Green
    $pending = Get-PendingScpFiles
    if ($pending.Count -gt 0) {
        Write-Warn "$($pending.Count) received DICOM file(s) in $($pending.Folder) are not uploaded yet. If they are from another CARE server, move them out before starting the services, or they may be sent to $NewUrl."
    }
    Write-Host ""
    Write-Host "    1) Clean - delete ALL data and settings in '$DbName' and create new, empty tables$(if ($PreviousUrl) { ' (recommended)' })"
    Write-Host "               The facility, DICOM Enabler and service token must be set again."
    Write-Host "    2) Keep  - use the existing data with the new server $(if ($PreviousUrl) { '(only if it is the same CARE server at a new address)' } else { '(same CARE server as before)' })"
    Write-Host "    3) $(if ($PreviousUrl) { "Cancel the server change - stay on $PreviousUrl" } else { 'Cancel - leave the data and the CARE server URL as they are, and ask again next time' })"
    while ($true) {
        $answer = "$(Read-Host '  Enter 1, 2 or 3')".Trim()
        if ($answer -eq '3' -or (-not $answer -and [Console]::IsInputRedirected)) { return 'cancel' }
        if ($answer -eq '2') { return 'keep' }
        if ($answer -eq '1') {
            if (Confirm-MySqlPassword) { return 'clean' }
            Write-Fail "The MySQL password was not confirmed. Nothing was deleted and the CARE server URL was not changed." "Re-run Initializer.bat with the correct MySQL password."
            return 'cancel'
        }
        Write-Host "  Please enter 1, 2 or 3." -ForegroundColor Yellow
    }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    # The backups are Administrators-only: without admin rights they would be silently ignored
    Write-Host " This script must be run as Administrator." -ForegroundColor Red
    Write-Host " Right-click Initializer.bat and choose 'Run as administrator'. Nothing was changed." -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------------------
# Step 1: MySQL client available
# ---------------------------------------------------------------------------
Write-Step "1/9 Checking for the MySQL client (mysql.exe)"

$mysqlExe = $null
if ($env:DICOM_MYSQL_BIN -and (Test-Path $env:DICOM_MYSQL_BIN)) {
    $mysqlExe = $env:DICOM_MYSQL_BIN
} else {
    $onPath = Get-Command mysql.exe -ErrorAction SilentlyContinue
    if ($onPath) {
        $mysqlExe = $onPath.Source
    } else {
        $candidate = Get-ChildItem -Path "$env:ProgramFiles\MySQL","${env:ProgramFiles(x86)}\MySQL" `
            -Filter mysql.exe -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
        if ($candidate) { $mysqlExe = $candidate }
    }
}

# mysqldump.exe is only needed to back up an existing database (step 5), so it is not checked here
$mysqlDumpExe = $null
if ($mysqlExe) {
    $besideMysql = Join-Path (Split-Path $mysqlExe -Parent) 'mysqldump.exe'
    if (Test-Path $besideMysql) {
        $mysqlDumpExe = $besideMysql
    } else {
        $dumpOnPath = Get-Command mysqldump.exe -ErrorAction SilentlyContinue
        if ($dumpOnPath) { $mysqlDumpExe = $dumpOnPath.Source }
    }
}

if ($mysqlExe) {
    Write-Ok "Found mysql.exe at $mysqlExe"
} else {
    Write-Fail "mysql.exe was not found on PATH or in the default MySQL install folders." `
        "Install MySQL Server (https://dev.mysql.com/downloads/mysql/), or add its 'bin' folder to PATH, or set the DICOM_MYSQL_BIN environment variable to the full path of mysql.exe."
}

# ---------------------------------------------------------------------------
# Step 2: MySQL Windows service running
# ---------------------------------------------------------------------------
if ($SkipService) {
    Write-Step "2/9 Checking MySQL service (skipped - DICOM_SKIP_SERVICE_CHECK=1)"
} else {
    Write-Step "2/9 Checking MySQL Windows service"
    $svc = Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*mysql*' -or $_.DisplayName -like '*mysql*' } | Select-Object -First 1

    if (-not $svc) {
        Write-Fail "No Windows service with 'mysql' in its name was found." `
            "If MySQL runs as a Windows service, verify it installed correctly. If you run MySQL another way (Docker, WSL, XAMPP), set DICOM_SKIP_SERVICE_CHECK=1 to skip this check."
    } elseif ($svc.Status -eq 'Running') {
        Write-Ok "Service '$($svc.Name)' is running."
    } else {
        Write-Host "  Service '$($svc.Name)' is $($svc.Status). Attempting to start it..."
        try {
            Start-Service -Name $svc.Name
            Write-Ok "Service '$($svc.Name)' started."
        } catch {
            Write-Fail "Could not start service '$($svc.Name)': $($_.Exception.Message)" `
                "Start it manually (services.msc or 'net start $($svc.Name)') - this usually requires an elevated (Run as Administrator) prompt."
        }
    }
}

# ---------------------------------------------------------------------------
# Step 3: MySQL connectivity, existing database and backups
# ---------------------------------------------------------------------------
Write-Step "3/9 Checking MySQL connectivity, existing database and backups"

$connected = $false
$dbExists = $false
$restoreFrom = $null
if (-not $mysqlExe) {
    Write-Fail "Skipped - mysql.exe not available (see step 1)." $null
} else {
    # MySQL password: DICOM_MYSQL_PWD, or 'care', first; asked for only when that is not accepted
    $passwordOk = $false
    $serverUnreachable = $false
    $attempt = 0
    $MySqlPwd = if ($env:DICOM_MYSQL_PWD) { $env:DICOM_MYSQL_PWD } else { $DefaultPwd }
    while ($true) {
        $mysqlArgs = @('-h', $MySqlHost, '-P', $MySqlPort, '-u', $MySqlUser)
        if ($MySqlPwd) { $mysqlArgs += "-p$MySqlPwd" }
        $ping = Invoke-MySql 'SELECT 1;'
        if ($ping.ExitCode -eq 0) { $passwordOk = $true; break }
        if (($ping.Output -join ' ') -notmatch 'ERROR 1045') {
            $serverUnreachable = $true
            break
        }
        if ($attempt -eq 0) {
            $which = if ($env:DICOM_MYSQL_PWD) { 'The password in DICOM_MYSQL_PWD' } else { "The default password '$DefaultPwd'" }
            Write-Info "$which was not accepted - please enter the MySQL password."
        } else {
            Write-Host "  Password not accepted." -ForegroundColor Yellow
        }
        if ($attempt -ge $MaxPasswordAttempts) { break }
        $attempt++
        $MySqlPwd = Read-MaskedInput "  Enter MySQL password for '$MySqlUser' (attempt $attempt of $MaxPasswordAttempts): "
    }

    if ($serverUnreachable) {
        Write-Fail "Could not connect to MySQL at ${MySqlHost}:${MySqlPort}: $($ping.Output | Where-Object { $_ -match 'ERROR' } | Select-Object -First 1)" `
            "Verify MySQL is running, then set DICOM_MYSQL_HOST / DICOM_MYSQL_PORT / DICOM_MYSQL_USER as needed."
    } elseif (-not $passwordOk) {
        Write-Fail "MySQL did not accept the password for '$MySqlUser' after $MaxPasswordAttempts attempt(s)." `
            "Find the current MySQL password for '$MySqlUser' and re-run Initializer.bat, or set DICOM_MYSQL_PWD."
    } else {
        Write-Ok "Connected to MySQL at ${MySqlHost}:${MySqlPort} as '$MySqlUser'."

        $dbCheck = Invoke-MySql "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name = '$DbName';"
        if ($dbCheck.ExitCode -ne 0) {
            Write-Fail "Could not check whether database '$DbName' exists: $($dbCheck.Output | Select-Object -First 1)" `
                "Ensure user '$MySqlUser' can read information_schema, then re-run this script."
        } else {
            $connected = $true
            # The COUNT(*) row, skipping any other line mysql.exe writes (warnings go to the same output)
            $dbExists = "$($dbCheck.Output | Where-Object { $_ -match '^\s*\d+\s*$' } | Select-Object -First 1)".Trim() -eq '1'
            if ($dbExists) {
                Write-Warn "Database '$DbName' already exists. It will be backed up in full and then updated."
            } else {
                Write-Ok "Database '$DbName' does not exist yet."
                $backups = Get-Backups
                if ($backups.Count -eq 0) {
                    Write-Info "No backups in $BackupRoot - doing a fresh setup."
                } else {
                    $restoreFrom = Select-Backup $backups
                    if (-not $restoreFrom) { Write-Info "No backup chosen - doing a fresh setup." }
                }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Step 4: CARE server URL, then the CARE API token, in the config files next to the exe. Asked only
# once MySQL accepted the password, as the later steps need it, and saved in step 5 once it is settled
# what happens to the previous server's data.
# ---------------------------------------------------------------------------
$settingsChanged = $false
$currentUrl = $null
$newUrl = $null
$newApiKey = $null
$urlSaved = $false
$configDir = Get-ConfigDir
$configFound = @($CareConfigFiles | Where-Object { $configDir -and (Test-Path -LiteralPath (Join-Path $configDir $_.File) -PathType Leaf) })
Write-Step "4/9 Setting the CARE server URL and API token$(if (-not $connected) { ' (skipped - not connected to MySQL, see step 3)' })"
if (-not $connected) {
    Write-Info "The CARE server URL and API token were not changed. Fix the MySQL connection and re-run Initializer.bat."
} elseif ($configFound.Count -eq 0) {
    Write-Fail "The DICOM Enabler config files were not found$(if ($configDir) { " in $configDir" })." `
        "Run Initializer.bat from the scripts folder of the extracted build, or set DICOM_INSTALL_DIR to the folder containing CARE_DICOM_Enabler.exe."
} else {
    $urls = @()
    $apiKeys = @()
    foreach ($c in $configFound) {
        try {
            $xml = Read-XmlFile (Join-Path $configDir $c.File)
            $urls += Get-AppSetting $xml $c.Url
            $apiKeys += Get-AppSetting $xml $c.ApiKey
        } catch {
            Write-Warn "Could not read $($c.File): $($_.Exception.Message)"
        }
    }
    $urls = @($urls | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('/') } | Select-Object -Unique)
    $apiKeys = @($apiKeys | Where-Object { $_ } | Select-Object -Unique)
    $currentUrl = if ($urls.Count -gt 0) { $urls[0] } else { $null }
    $currentApiKey = if ($apiKeys.Count -gt 0) { $apiKeys[0] } else { $null }
    if ($urls.Count -gt 1) { Write-Warn "The config files have different server URLs: $($urls -join ', '). All of them will be set to the one chosen here." }
    if ($apiKeys.Count -gt 1) { Write-Warn "The config files have different API tokens. All of them will be set to the same one." }

    # Server URL: mandatory. One already set is shown and kept unless the user chooses to change it.
    $newUrl = $null
    if ($env:DICOM_CARE_URL) {
        $newUrl = ConvertTo-CareUrl $env:DICOM_CARE_URL
        if (-not $newUrl) {
            Write-Fail "DICOM_CARE_URL is not a usable URL. Nothing was changed." "Set it to the CARE server URL, e.g. https://care.example.org, or clear it to be asked."
            exit 1
        }
        Write-Info "Using the server URL in DICOM_CARE_URL."
    } else {
        if ($currentUrl) {
            Write-Info "Current CARE server URL: $currentUrl"
            if (-not (Read-YesNo "  Change it? [y/N]")) { $newUrl = $currentUrl }
        } else {
            Write-Info "No CARE server URL is set. It is required."
        }
        while (-not $newUrl) {
            $entered = "$(Read-Host '  CARE server URL (e.g. https://care.example.org)')".Trim()
            if ($entered) {
                $newUrl = ConvertTo-CareUrl $entered
            } elseif ([Console]::IsInputRedirected) {
                # Nobody to ask again
                Write-Fail "No CARE server URL was given. Nothing was changed." "Set DICOM_CARE_URL, or run Initializer.bat in a console window."
                exit 1
            } else {
                Write-Host "  The CARE server URL is required." -ForegroundColor Yellow
            }
        }
    }
    if ($newUrl -like 'http://*') { Write-Warn "$newUrl is not https: the service token and patient data are sent unencrypted." }

    # API token (static API key): mandatory too, but one already set is never shown
    $newApiKey = $null
    if ($env:DICOM_STATIC_API_KEY) {
        $newApiKey = ConvertTo-ServiceToken $env:DICOM_STATIC_API_KEY
        if (-not $newApiKey) {
            Write-Fail "DICOM_STATIC_API_KEY is not a usable token. Nothing was changed." "Set it to the server's CARE_RADIOLOGY_WEBHOOK_SECRET, or clear it to be asked."
            exit 1
        }
        Write-Info "Using the API token in DICOM_STATIC_API_KEY."
    } else {
        if ($currentApiKey) {
            Write-Info "A CARE API token is already set (not shown)."
            if (-not (Read-YesNo "  Replace it? [y/N]")) { $newApiKey = $currentApiKey }
        } else {
            Write-Info "No CARE API token (CARE_RADIOLOGY_WEBHOOK_SECRET on the CARE server) is set. It is required."
        }
        while (-not $newApiKey) {
            $entered = "$(Read-MaskedInput '  New CARE API token (hidden): ')".Trim()
            if ($entered) {
                $newApiKey = ConvertTo-ServiceToken $entered
            } elseif ([Console]::IsInputRedirected) {
                Write-Fail "No CARE API token was given. Nothing was changed." "Set DICOM_STATIC_API_KEY, or run Initializer.bat in a console window."
                exit 1
            } else {
                Write-Host "  The CARE API token is required." -ForegroundColor Yellow
            }
        }
    }
    $serviceDir = if ($env:DICOM_INSTALL_DIR) { $null } else { Get-InstallDir }
    if ($serviceDir -and [IO.Path]::GetFullPath($serviceDir).TrimEnd('\') -ine [IO.Path]::GetFullPath($configDir).TrimEnd('\')) {
        Write-Warn "The installed services run from another folder ($serviceDir), whose settings were not changed. Reinstall the services from the app in $configDir, or run Initializer.bat from that folder."
    }
}

# ---------------------------------------------------------------------------
# Step 5: Back up the existing database, or restore the chosen backup
# ---------------------------------------------------------------------------
# $dbReady: schema.sql / care_tables.sql may run. False when the services could not be stopped,
# or the backup or the restore failed,
# so nothing more is changed (the root password included, so a re-run uses the same one).
$dbReady = $false
$restoreOk = $false
$script:StoppedServices = @()
if (-not $connected) {
    Write-Step "5/9 Backing up or restoring the database (skipped - not connected, see step 3)"
} else {
    if ($dbExists) {
        Write-Step "5/9 Stopping the services and backing up the existing database $DbName"
    } elseif ($restoreFrom) {
        Write-Step "5/9 Stopping the services and restoring database $DbName from backup $($restoreFrom.Name)"
    } else {
        Write-Step "5/9 Stopping the services (no database to back up or restore - fresh setup)"
    }
    if (Stop-Enabler) {
        if ($dbExists) {
            $dbReady = Backup-Database
        } elseif ($restoreFrom) {
            $restoreOk = Restore-Database $restoreFrom
            $dbReady = $restoreOk
        } else {
            $dbReady = $true
        }
    }
}

# The CARE server chosen in step 4: settle what happens to another server's data, then save
if ($newUrl) {
    $saveUrl = $newUrl
    $action = $null
    $ownerKnown = $true
    if ($dbReady -and ($dbExists -or $restoreOk)) {
        # Only the recorded URL says whose data this is. The build's own URL does not: the database may
        # come from an older install or backup of another server. Not recorded = unknown, so ask.
        $previousUrl = (Get-DbValue "SELECT config_value FROM $DbName.care_config WHERE config_key = '$ServerUrlKey';").TrimEnd('/')
        $stayUrl = if ($previousUrl) { $previousUrl } else { $currentUrl }
        $serverData = @(Get-ServerDataSummary)
        if ($newUrl -ine $previousUrl -and $serverData.Count -gt 0) {
            $backupPath = if ($restoreOk) { $restoreFrom.FullName } else { $BackupDir }
            $action = Select-HostChangeAction $previousUrl $newUrl $serverData $backupPath
            if ($action -eq 'cancel') {
                Write-Warn "The CARE server was not changed and no data was deleted."
                $saveUrl = $stayUrl
                $ownerKnown = [bool]$previousUrl
            }
        }
    } elseif (-not $dbReady -and $newUrl -ine $currentUrl) {
        # The database could not be checked for another server's data
        Write-Fail "The new CARE server URL was not saved, because the database is not ready (see the messages above)." "Fix the database problem and re-run Initializer.bat."
        $saveUrl = $currentUrl
    }
    # Kept values are written too, so every file ends up with the same ones
    $saved = Save-CareSettings $configDir $saveUrl $newApiKey
    if ($saved.Ok -and $action -eq 'clean') {
        # Only once the new server is saved: a failed save must not cost the data
        $running = @(try { Get-RunningEnabler } catch { "unknown ($($_.Exception.Message))" })
        $drop = if ($running.Count -gt 0) {
            # Started again by someone since the backup, so it may be missing their latest records
            @{ ExitCode = 1; Output = @("started again after the backup: $($running -join ', ')") }
        } else {
            Invoke-MySql "DROP DATABASE $DbName;"
        }
        if ($drop.ExitCode -eq 0) {
            Write-Ok "Database '$DbName' cleaned. New tables are created in the next step."
            # The restored backup's SCP / FailedSCP files are the previous server's as well
            $restoreFrom = $null
        } else {
            Write-Fail "Could not clean '$DbName': $($drop.Output | Select-Object -First 1). The CARE server URL was not changed." "Make sure the app and services are stopped and nothing else is connected to the database, then re-run Initializer.bat."
            Undo-CareSettings $saved.Written
            $saveUrl = $stayUrl
            $ownerKnown = [bool]$previousUrl
            $saved = Save-CareSettings $configDir $saveUrl $newApiKey
        }
    } elseif ($saved.Ok -and $action -eq 'keep') {
        Write-Warn "Kept the existing data. It will be used with $saveUrl."
    }
    $settingsChanged = $saved.Written.Count -gt 0
    $newUrl = $saveUrl
    # The URL is recorded in care_config (step 6) only when every config file has it, and never for
    # data whose server the user has not confirmed: the next run then asks again
    $urlSaved = $saved.Ok -and $newUrl -and $ownerKnown
    if (-not $saved.Ok) {
        Write-Warn "The CARE server URL and API token were not changed, and no data was deleted."
    } elseif ($newUrl) {
        Write-Info "CARE server URL in use: $newUrl"
    } else {
        Write-Warn "No CARE server URL is set: re-run Initializer.bat to set it."
    }
}

# ---------------------------------------------------------------------------
# Step 6: Create / update tables. Both files only add what is missing (IF NOT EXISTS,
# INSERT IGNORE), so an existing or restored database keeps its tables and rows.
# ---------------------------------------------------------------------------
if (-not $dbReady) {
    Write-Step "6/9 Creating/updating database tables (skipped - see step $(if ($connected) { 5 } else { 3 }))"
} else {
    Write-Step "6/9 Creating/updating database tables"
    $schemaPath = Join-Path $PSScriptRoot 'schema.sql'
    if (-not (Test-Path $schemaPath)) {
        Write-Fail "schema.sql was not found next to Initializer.ps1 ($schemaPath)." "Restore Emulator\schema.sql from source control."
    } else {
        Get-Content -Path $schemaPath -Raw | & $mysqlExe @mysqlArgs
        if ($LASTEXITCODE -ne 0) {
            Write-Fail "Failed applying schema.sql (database/tables/stored procedures) to '$DbName'." "Ensure user '$MySqlUser' has CREATE/DROP privileges on '$DbName', then re-run this script."
        } else {
            Write-Ok "Database '$DbName' is ready: dcm_servers, patient, study, series, instance, userdetails tables and the push_pat_data / push_patdicom_details / updatestatus / updatestatus_ascno procedures."

            $careTablesPath = Join-Path $PSScriptRoot 'care_tables.sql'
            if (-not (Test-Path $careTablesPath)) {
                Write-Fail "care_tables.sql was not found next to Initializer.ps1 ($careTablesPath)." "Restore Emulator\care_tables.sql from source control."
            } else {
                Get-Content -Path $careTablesPath -Raw | & $mysqlExe @mysqlArgs
                if ($LASTEXITCODE -ne 0) {
                    Write-Fail "Failed applying care_tables.sql (care_service_request / care_patient / care_worklist / care_sync_upload / care_config / care_devices) to '$DbName'." "Ensure user '$MySqlUser' has CREATE and REFERENCES privileges on '$DbName', then re-run this script."
                } else {
                    Write-Ok "CARE tables are ready: care_service_request, care_patient, care_worklist, care_sync_upload, care_config, care_devices."
                    $careTablesOk = $true
                    if ($urlSaved) {
                        # Which server the data belongs to, for the check in step 5 of a later run
                        $urlSql = $newUrl.Replace('\', '\\').Replace("'", "''")
                        $recordUrl = Invoke-MySql "UPDATE $DbName.care_config SET config_value = '$urlSql' WHERE config_key = '$ServerUrlKey';"
                        if ($recordUrl.ExitCode -ne 0) {
                            Write-Fail "Could not record the CARE server URL in care_config: $($recordUrl.Output | Select-Object -First 1)" "Re-run Initializer.bat."
                        }
                    }
                }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Step 7: Restore the SCP / FailedSCP folders of the chosen backup, merged into what is there
# ---------------------------------------------------------------------------
if (-not $restoreFrom) {
    Write-Step "7/9 Restoring SCP / FailedSCP folders (skipped - no backup restored)"
} elseif (-not $restoreOk) {
    Write-Step "7/9 Restoring SCP / FailedSCP folders (skipped - the database restore failed, see step 5)"
} else {
    Write-Step "7/9 Restoring SCP / FailedSCP folders from backup $($restoreFrom.Name)"
    # Target folders: as configured in the restored care_config, else the defaults under the install folder
    $configuredFolders = @{}
    $configQuery = Invoke-MySql "SELECT config_key, config_value FROM $DbName.care_config WHERE config_key IN ('scp_folder', 'failed_scp_folder');"
    if ($configQuery.ExitCode -eq 0) {
        foreach ($row in $configQuery.Output) {
            $parts = $row -split "`t", 2
            if ($parts.Count -eq 2 -and $parts[1] -and $parts[1] -ne 'NULL' -and $parts[1].Trim()) {
                $configuredFolders[$parts[0]] = $parts[1].Trim()
            }
        }
    } else {
        Write-Info "Could not read care_config ($($configQuery.Output | Select-Object -First 1)) - using the default SCP folders."
    }
    $installDir = Get-InstallDir
    foreach ($f in @(@{ Name = 'SCP'; Key = 'scp_folder' }, @{ Name = 'FailedSCP'; Key = 'failed_scp_folder' })) {
        $source = Join-Path $restoreFrom.FullName $f.Name
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            Write-Info "$($f.Name) is not in this backup - nothing to restore."
            continue
        }
        $target = $configuredFolders[$f.Key]
        if (-not $target) { $target = $f.Name }
        if (-not [IO.Path]::IsPathRooted($target)) {
            if (-not $installDir) {
                Write-Fail "$($f.Name) was not restored: could not find the DICOM Enabler install folder for the default $($f.Name) folder." `
                    "Copy the files in $source by hand into the $($f.Name) folder under the install folder, without overwriting files already there. Next time, set DICOM_INSTALL_DIR to the folder containing CARE_DICOM_Enabler.exe before running Initializer.bat."
                continue
            }
            $target = Join-Path $installDir $target
        }
        Restore-Folder $f.Name $source ([IO.Path]::GetFullPath($target).TrimEnd('\'))
    }
    Write-Info "The backup in $($restoreFrom.FullName) was not changed."
}

# ---------------------------------------------------------------------------
# Step 8: this facility's CARE service-account token, stored encrypted for this machine. Before the
# password change in step 9, which would lock out the mysql calls made here.
# ---------------------------------------------------------------------------
if (-not $careTablesOk) {
    Write-Step "8/9 Setting the CARE service token (skipped - the CARE tables are not ready, see step 6)"
} else {
    Write-Step "8/9 Setting the CARE service token"
    $tokenQuery = Invoke-MySql "SELECT IFNULL(config_value, '') FROM $DbName.care_config WHERE config_key = '$ServiceTokenKey';"
    if ($tokenQuery.ExitCode -ne 0) {
        Write-Fail "Could not read $ServiceTokenKey from care_config: $($tokenQuery.Output | Select-Object -First 1)" "Re-run Initializer.bat."
    } else {
        $stored = "$($tokenQuery.Output | Select-Object -First 1)".Trim()
        $existing = Unprotect-ServiceToken $stored
        $newToken = $null
        $askForToken = $true

        if ($env:DICOM_SERVICE_TOKEN) {
            $newToken = ConvertTo-ServiceToken $env:DICOM_SERVICE_TOKEN
            $askForToken = $false
            if (-not $newToken) {
                Write-Fail "DICOM_SERVICE_TOKEN is not a usable token." "Set DICOM_SERVICE_TOKEN to the facility's service-account token, or clear it to be asked."
            } else {
                Write-Info "Using the token in DICOM_SERVICE_TOKEN."
            }
        } elseif ($existing) {
            Write-Info "A service token is already set ($(Get-TokenDescription $existing))."
            while ($true) {
                $answer = (Read-Host "  Keep it? [Y/n] (n = enter a new token)").Trim()
                if ($answer -eq '' -or $answer -ieq 'y' -or $answer -ieq 'yes') { $askForToken = $false; break }
                if ($answer -ieq 'n' -or $answer -ieq 'no') { break }
                Write-Host "  Please answer Y or N." -ForegroundColor Yellow
            }
            if (-not $askForToken) { Write-Ok "Kept the service token already set." }
        } elseif ($stored) {
            # Most often a database restored from another machine: DPAPI ties the value to the machine that stored it
            Write-Warn "A service token is stored but cannot be decrypted on this machine (database restored or copied from another machine?). Enter it again."
        }

        if ($askForToken) {
            Write-Info "Paste this facility's CARE service-account token. Input is hidden; press Enter on an empty line to skip."
            for ($attempt = 1; $attempt -le 3 -and -not $newToken; $attempt++) {
                $entered = Read-MaskedInput "  Service token: "
                if (-not "$entered".Trim()) { break }
                $newToken = ConvertTo-ServiceToken $entered
            }
            if (-not $newToken) {
                if ($existing) {
                    Write-Info "No new token entered - the service token already set is kept."
                } else {
                    Write-Fail "No service token was set: the services cannot call CARE (worklist, DICOM upload, scan status) until it is." "Re-run Initializer.bat as administrator and paste the facility's service-account token."
                }
            }
        }

        if ($newToken) {
            $protected = Protect-ServiceToken $newToken
            # Base64 with a fixed prefix: no quotes to escape in the SQL literal
            $saveQuery = Invoke-MySql "UPDATE $DbName.care_config SET config_value = '$protected' WHERE config_key = '$ServiceTokenKey';"
            if ($saveQuery.ExitCode -ne 0) {
                Write-Fail "Saving the service token failed: $($saveQuery.Output | Select-Object -First 1)" "Re-run Initializer.bat."
            } else {
                Write-Ok "Service token saved, encrypted for this machine ($(Get-TokenDescription $newToken)). The services use it from their next CARE call."
            }
        }
        $existing = $null
        $newToken = $null
    }
}

# ---------------------------------------------------------------------------
# Step 9: root password, set to 'care' (DICOM_MYSQL_NEW_PWD) whatever it was. Runs last: every
# mysql call above authenticates with the password accepted in step 3, so changing it any earlier
# would lock out the remaining steps.
# ---------------------------------------------------------------------------
if (-not $dbReady) {
    Write-Step "9/9 Setting the MySQL root password (skipped - see step $(if ($connected) { 5 } else { 3 }))"
} else {
    Write-Step "9/9 Setting the MySQL root password"
    $alterSql = "ALTER USER 'root'@'localhost' IDENTIFIED BY '$NewPwd'; FLUSH PRIVILEGES;"
    & $mysqlExe @mysqlArgs -e $alterSql
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Failed to set the root@localhost password." "Run manually in a mysql shell: ALTER USER 'root'@'localhost' IDENTIFIED BY '<password>'; FLUSH PRIVILEGES;"
    } else {
        Write-Ok "root@localhost password set to '$NewPwd'. Future runs use it without asking."
    }
}

Write-Host ""
if ($script:HadFailure) {
    Write-Host "======================================================" -ForegroundColor Yellow
    Write-Host " Setup finished with failures - see [FAIL] lines above" -ForegroundColor Yellow
    Write-Host "======================================================" -ForegroundColor Yellow
} else {
    Write-Host "========================" -ForegroundColor Green
    Write-Host " Setup complete!" -ForegroundColor Green
    Write-Host "========================" -ForegroundColor Green
}
if ($settingsChanged -or $script:StoppedServices.Count -gt 0) {
    Write-Host ""
    if ($script:StoppedServices.Count -gt 0) { Write-Host " ACTION NEEDED: the services were stopped and must be started again." -ForegroundColor Yellow }
    else { Write-Host " ACTION NEEDED: the CARE server URL or API token was changed." -ForegroundColor Yellow }
    Write-Host "   1. Open the DICOM Enabler app as administrator (close it first if it is open)." -ForegroundColor Yellow
    Write-Host "   2. Click Start Services (Stop Services first if any is still running)." -ForegroundColor Yellow
    # The app starts only services with its own names
    $otherServices = @($script:StoppedServices | Where-Object { $ServiceNames -notcontains $_ })
    if ($otherServices.Count -gt 0) { Write-Host "   3. Start these from services.msc, the app does not: $($otherServices -join ', ')" -ForegroundColor Yellow }
    Write-Host " Until then no scans are received or uploaded." -ForegroundColor Yellow
}
if ($script:HadFailure) { exit 1 } else { exit 0 }
