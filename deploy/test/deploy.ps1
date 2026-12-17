#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Position=0)][string]$Source,
    [ValidateSet('Plan','Deploy','Check','History','Rollback','SetupBxWeb')]
    [string]$Action = 'Plan',
    [string]$SshUser,
    [string]$RemotePath,
    [string]$IdentityFile,
    [int]$Port,
    [string]$Php,
    [string]$Release,
    [ValidateNotNullOrEmpty()][string]$Config,
    [switch]$Unattended,
    [switch]$AsBxWeb,
    [ValidateSet('Guest','Disk')][string]$Patch
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Resolve paths after parameter binding; Windows PowerShell can expose an
# empty script root while evaluating default parameter expressions.
$deployDir = [IO.Path]::GetDirectoryName($MyInvocation.MyCommand.Path)
if (!$PSBoundParameters.ContainsKey('Config')) {
    $Config = Join-Path $deployDir 'test.local.json'
}
if (!(Test-Path -LiteralPath $Config -PathType Leaf)) {
    throw "Config not found: $Config"
}
$settings = @{}
$local = Get-Content -Raw -Encoding UTF8 -LiteralPath $Config | ConvertFrom-Json
foreach ($prop in $local.PSObject.Properties) { $settings[$prop.Name] = $prop.Value }
$serverIP = [string]$settings['TestIPv4']
$ip = $null
if ($serverIP -cnotmatch '^(?:10\.|192\.168\.|172\.(?:1[6-9]|2[0-9]|3[01])\.)' -or
    ![Net.IPAddress]::TryParse($serverIP,[ref]$ip) -or $ip.ToString() -cne $serverIP) {
    throw 'Set a private test IPv4 address in test.local.json. See test.example.json.'
}
if (!$SshUser) { $SshUser = $settings['SshUser'] }
if (!$RemotePath) { $RemotePath = $settings['RemotePath'] }
if (!$RemotePath) { throw 'Set RemotePath in test.local.json or use -RemotePath.' }
if (!$Port) { $Port = [int]$settings['Port'] }
if (!$Port) { $Port = 22 }
if (!$IdentityFile) { $IdentityFile = $settings['IdentityFile'] }
if (!$Php) { $Php = $settings['Php'] }
if (!$Php) { $Php = 'php' }
$RemotePath = $RemotePath.TrimEnd('/')
if (!$SshUser -and !$Unattended) { $SshUser = Read-Host "SSH login for $serverIP" }
if ($SshUser -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,62}$') { throw 'Set SshUser in test.local.json or use -SshUser.' }
if ($Port -lt 1 -or $Port -gt 65535) { throw 'Invalid SSH port.' }
if ($RemotePath -cnotmatch '^(/[a-zA-Z0-9_][a-zA-Z0-9._-]*)+/local/sitebuilder$') { throw 'RemotePath must be an absolute path ending in /local/sitebuilder.' }
if ($Php -cnotmatch '^(?:/[A-Za-z0-9_][A-Za-z0-9_.-]*)*/?php(?:[0-9]+(?:\.[0-9]+)*)?$') { throw 'Use php or the absolute path to the PHP CLI binary.' }
if ($Release -and ($Action -ne 'Rollback' -or $Release -cnotmatch '^[0-9]{8}T[0-9]{6}Z-[a-f0-9]{8}$')) { throw 'Use -Release only with Rollback and a release ID from History.' }
if ($Action -eq 'Rollback' -and !$Release) { throw 'First run -Action History. Specify the latest release with -Release ID.' }
if ($Source -and $Action -notin @('Plan','Deploy')) { throw 'Source is only valid for Plan or Deploy.' }
if ($Action -eq 'SetupBxWeb' -and $Unattended) { throw 'SetupBxWeb requires an interactive administrator.' }
if ($settings.ContainsKey('AsBxWeb') -and $settings['AsBxWeb'] -isnot [bool]) { throw 'AsBxWeb must be a JSON boolean.' }
if ($Action -eq 'SetupBxWeb' -or $settings['AsBxWeb'] -eq $true) { $AsBxWeb = $true }
if ($AsBxWeb -and $Php -notin @('php','/usr/bin/php')) { throw 'The bxweb worker uses /usr/bin/php.' }
if ($Patch -and (!$AsBxWeb -or $Action -notin @('Plan','Deploy') -or $PSBoundParameters.ContainsKey('Source'))) {
    throw 'Use -Patch with -AsBxWeb and Plan or Deploy, without -Source.'
}

$ssh = (Get-Command ssh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$sshOptions = @('-T','-p',"$Port",'-o','ConnectTimeout=12','-o','ServerAliveInterval=20','-o','ServerAliveCountMax=3','-o','ClearAllForwardings=yes','-o','ForwardAgent=no','-o',"HostName=$serverIP")
if ($Unattended) {
    $sshOptions += @('-o','BatchMode=yes','-o','StrictHostKeyChecking=yes')
} else {
    $sshOptions += @('-o','StrictHostKeyChecking=ask')
}
if ($IdentityFile) {
    $key = Get-Item -LiteralPath ([Environment]::ExpandEnvironmentVariables($IdentityFile)) -Force
    if ($key.PSIsContainer) { throw 'IdentityFile must be a key file.' }
    $sshOptions += @('-i',$key.FullName,'-o','IdentitiesOnly=yes')
}

# Only code and static assets are sent. Do not copy config, credentials,
# version control data, logs, backups, tests or the deployment tool itself.
$codeDirs = 'api|assets|components|lib|migrations|tools|views'
$ext = 'php|js|css|json|svg|png|jpe?g|gif|webp|ico|woff2?|ttf|webmanifest'
$bundle = [ordered]@{}
$stats = @{ size = 0; ignored = 0 }
$hasher = [Security.Cryptography.SHA256]::Create()
function Assert-Path([string]$Name) {
    if (!$Name -or $Name.Length -gt 400 -or $Name -match '(^[\\/]|:|\\|[\x00-\x1f]|(^|/)\.{1,2}(/|$)|//)') {
        throw 'Invalid, absolute or parent-relative archive entry.'
    }
}
function Is-Code([string]$Name) {
    if ($Name -match '(?:^|/)(?:node_modules|vendor|tests?|uploads?|storage|runtime|data|cache|backups?|logs?|config|deploy|\.git|\.github|\.ssh)(?:/|$)|(?:^|/)(?:\.env|secrets?\.|credentials?\.|auth\.local\.|pg_master\.|phpinfo\.|test_api\.|opcache_reset\.)|\.local\.|(?:^|/)\.(?!section\.php$)') { return $false }
    if ($Name -cmatch '^migrations/[A-Za-z0-9_-]+\.sql$') { return $true }
    if ($Name -cmatch '^[A-Za-z0-9_-]+\.php$') { return $true }
    return $Name -cmatch "^($codeDirs)/[A-Za-z0-9._/-]+\.($ext)$"
}
function Add-ItemData([string]$Name, [IO.Stream]$InputStream, [long]$Length) {
    Assert-Path $Name
    if (!(Is-Code $Name)) { $stats.ignored++; return }
    if ($bundle.Contains($Name)) { throw "Duplicate entry: $Name" }
    if ($Length -gt 16777216 -or ($stats.size + $Length) -gt 33554432 -or $bundle.Count -ge 3000) {
        throw 'Payload limit: 16 MiB per file, 32 MiB total, 3000 files.'
    }
    $bytes = New-Object byte[] ([int]$Length)
    $pos = 0
    while ($pos -lt $Length) {
        $n = $InputStream.Read($bytes, $pos, [int]$Length - $pos)
        if ($n -le 0) { throw "Truncated file: $Name" }
        $pos += $n
    }
    if ($InputStream.ReadByte() -ne -1) { throw "File length changed: $Name" }
    if ($Length -eq 0 -and $Name -match '\.php$') { throw "Empty PHP file: $Name" }
    $stats.size += $Length
    $bundle[$Name] = @{ hash = [BitConverter]::ToString($hasher.ComputeHash($bytes)).Replace('-','').ToLowerInvariant(); data = [Convert]::ToBase64String($bytes) }
}

function Read-Folder([string]$Dir, [string]$Prefix) {
    $dirInfo = Get-Item -LiteralPath $Dir -Force
    if (($dirInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Link not supported: $Dir" }
    foreach ($f in (Get-ChildItem -LiteralPath $Dir -Force)) {
        $name = $Prefix + $f.Name
        if ($f.PSIsContainer) {
            if (!$Prefix -and $f.Name -cnotmatch "^($codeDirs)$") { continue }
            if ($f.Name -match '^(\.|node_modules$|vendor$|config$|tests?$|uploads?$|storage$|runtime$|data$|cache$|backups?$|logs?$)') { continue }
            Read-Folder $f.FullName ($name + '/')
        } else {
            if (!(Is-Code $name)) { $stats.ignored++; continue }
            if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Link not supported: $name" }
            $s = $f.OpenRead()
            try { Add-ItemData $name $s $s.Length } finally { $s.Dispose() }
        }
    }
}

function Read-Zip([string]$Path) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $names = @()
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\','/')
            Assert-Path $name
            if ($entry.PSObject.Properties['ExternalAttributes'] -and ((($entry.ExternalAttributes -shr 16) -band 0xf000) -eq 0xa000)) { throw "ZIP link: $name" }
            if (!$name.EndsWith('/') -and $name -notmatch '^__MACOSX/') { $names += $name }
        }
        $prefix = ''
        # A GitHub ZIP may contain a single sitebuilder-<ref>/ folder.
        # Never flatten components/disk/... in a patch.
        if ($names.Count -and $names[0] -cmatch '^([^/]+)/') {
            $candidate = $Matches[1] + '/'
            if ($candidate -cnotmatch "^($codeDirs|config|deploy|tests|docs)/$" -and
                ($candidate -match '^sitebuilder(?:[-_ .].*)?/$' -or
                ($names -contains ($candidate + 'index.php') -and $names -contains ($candidate + 'lib/auth.php'))) -and
                @($names | Where-Object { !$_.StartsWith($candidate,[StringComparison]::Ordinal) }).Count -eq 0) {
                $prefix = $candidate
            }
        }
        foreach ($entry in $zip.Entries) {
            $full = $entry.FullName.Replace('\','/')
            if ($full.EndsWith('/') -or $full -match '^__MACOSX/') { continue }
            $name = $full.Substring($prefix.Length)
            if (!(Is-Code $name)) { $stats.ignored++; continue }
            $s = $entry.Open()
            try { Add-ItemData $name $s $entry.Length } finally { $s.Dispose() }
        }
    } finally { $zip.Dispose() }
}

$guard = '-'
if ($Patch) {
    # Pin the reviewed hotfix instead of depending on the checked-out branch or Source.
    $manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $deployDir 'patches.json') | ConvertFrom-Json
    $commit = [string]$manifest.commit
    $entries = @($manifest.$Patch)
    if ($commit -cnotmatch '^[a-f0-9]{40}\z' -or !$entries.Count) { throw 'Invalid patch manifest.' }
    $paths = @()
    $rules = @()
    foreach ($entry in $entries) {
        $name = [string]$entry.file
        Assert-Path $name
        if ($name -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_./-]*\z' -or !(Is-Code $name) -or $name -in $paths -or
            $entry.before -cnotmatch '^(-|[0-9a-f]{64})\z' -or $entry.after -cnotmatch '^[0-9a-f]{64}\z') {
            throw "Invalid patch rule: $name"
        }
        $paths += $name
        $rules += "$name $($entry.before) $($entry.after)"
    }
    $repo = [IO.Path]::GetFullPath((Join-Path $deployDir '../..'))
    $git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    & $git -C $repo rev-parse --verify --quiet "$commit^{commit}" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & $git -C $repo fetch --no-tags origin $commit
        if ($LASTEXITCODE -ne 0) { throw 'Cannot fetch the pinned patch commit from origin.' }
    }
    $archive = [IO.Path]::GetTempFileName()
    try {
        & $git -C $repo -c core.autocrlf=false -c core.eol=lf archive --format=zip "--output=$archive" $commit -- @paths
        if ($LASTEXITCODE -ne 0) { throw 'Cannot build the patch from Git.' }
        Read-Zip $archive
    } finally { Remove-Item -LiteralPath $archive -Force }
    if ($bundle.Count -ne $entries.Count) { throw 'Unexpected patch file count.' }
    foreach ($entry in $entries) {
        if (!$bundle.Contains($entry.file) -or $bundle[$entry.file].hash -cne $entry.after) {
            throw "Patch content mismatch: $($entry.file)"
        }
    }
    $guard = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(($rules -join "`n") + "`n"))
    Write-Host ("Patch {0} @ {1}: {2} file(s)." -f $Patch,$commit.Substring(0,7),$bundle.Count)
} elseif ($Action -in @('Deploy','Plan')) {
    if (!$Source) { $Source = $settings['Source'] }
    if (!$Source) {
        $root = [IO.Path]::GetFullPath((Join-Path $deployDir '../..'))
        if ((Test-Path -LiteralPath (Join-Path $root 'lib/auth.php')) -and (Test-Path -LiteralPath (Join-Path $root 'router.php'))) {
            $Source = $root
        } else { throw 'Specify -Source path to a SiteBuilder folder or ZIP.' }
    }
    $srcItem = Get-Item -LiteralPath ([Environment]::ExpandEnvironmentVariables($Source)) -Force
    if ($srcItem.PSIsContainer) {
        Read-Folder $srcItem.FullName ''
    } elseif ($srcItem.Extension -eq '.zip') {
        Read-Zip $srcItem.FullName
    } else { throw 'Source must be a directory or a ZIP file.' }
    if (!$bundle.Count) { throw 'No SiteBuilder code or assets found. Select the project folder or a patch ZIP.' }
    Write-Host ("Sending {0} files ({1:N0} bytes). Server config excluded." -f $bundle.Count,$stats.size)
}
$hasher.Dispose()
$job = @{
    action = $Action.ToLowerInvariant()
    testIP = $serverIP
    target = $RemotePath
    release = [string]$Release
    files = $bundle
    nonce = [guid]::NewGuid().ToString('N')
}
$jobBytes = [Text.Encoding]::UTF8.GetBytes(($job | ConvertTo-Json -Compress -Depth 6))
$helper = [IO.File]::ReadAllText((Join-Path $deployDir 'remote.php.txt'), [Text.Encoding]::UTF8)
if (!$helper.StartsWith('<?php') -or !$helper.Contains('__SB_PAYLOAD__') -or $helper -match '[^\x00-\x7F]') { throw 'Invalid remote.php.txt' }
Write-Host ("{0} -> {1}@{2}:{3} : {4}" -f $Action,$SshUser,$serverIP,$Port,$RemotePath)
$OutputEncoding = [Text.Encoding]::ASCII
if ($AsBxWeb) {
    $phase = 'run'
    if ($Action -eq 'SetupBxWeb') {
        $phase = 'setup'
        $pin = [ordered]@{ ip = $serverIP; root = $RemotePath; login = $SshUser }
        $encodedPin = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($pin | ConvertTo-Json -Compress)))
        $header = "#!/usr/bin/php`n<?php`n// SiteBuilder test worker v1`ndefine('SB_BXWEB', json_decode(base64_decode('$encodedPin'), true, 4, JSON_THROW_ON_ERROR));`n"
        $jobBytes = [Text.Encoding]::ASCII.GetBytes($header + $helper.Substring(5).Replace("`r`n","`n"))
    }
    & (Join-Path $deployDir 'invoke-bxweb.ps1') -SshExe $ssh -Options $sshOptions -Login "$SshUser@$serverIP" -ServerIP $serverIP -Root $RemotePath -Phase $phase -Nonce $job.nonce -Bytes $jobBytes -Batch:$Unattended -Guard $guard
    exit $LASTEXITCODE
}
$payload = [Convert]::ToBase64String($jobBytes)
$program = $helper.Replace('__SB_PAYLOAD__', $payload)
# A single ASCII stdin stream works with Windows PowerShell 5.1 and PowerShell 7.
# The payload is data, never a shell parameter. No temp script is installed on the server.
$expected = 'SB_OK:' + $job.nonce
$seen = $false
$program | & $ssh @sshOptions "$SshUser@$serverIP" "$Php -d display_errors=stderr -d log_errors=0 -d memory_limit=512M" | ForEach-Object {
    if ($_ -ceq $expected) { $seen = $true } else { Write-Host $_ }
}
if ($LASTEXITCODE -ne 0 -or !$seen) {
    if ($Action -in @('Deploy','Rollback')) {
        throw "$Action not confirmed (ssh exit $LASTEXITCODE). Check -Action History before retrying."
    }
    Write-Host "$Action failed (ssh exit $LASTEXITCODE). See the error above." -ForegroundColor Red
    exit 1
}
