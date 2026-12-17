# Invoked from deploy.ps1 after target and source validation.
[CmdletBinding()]
param(
    [string]$SshExe, [string[]]$Options, [string]$Login,
    [string]$ServerIP, [string]$Root,
    [ValidateSet('setup','run')][string]$Phase,
    [string]$Nonce, [byte[]]$Bytes, [switch]$Batch,
    [string]$Guard = '-'
)
$ErrorActionPreference = 'Stop'
$here = [IO.Path]::GetDirectoryName($MyInvocation.MyCommand.Path)
$launcher = [IO.File]::ReadAllText((Join-Path $here 'bxweb.sh')).Replace("`r`n","`n")
if ($launcher -match '[^\x00-\x7F]') { throw 'Invalid bxweb.sh' }
$cmd64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($launcher))
# Unquoted tokens are validated by the caller and checked again at the SSH boundary.
if ($Root -cnotmatch '^(/[a-zA-Z0-9_][a-zA-Z0-9._-]*)+/local/sitebuilder\z' -or
    $ServerIP -cnotmatch '^[0-9.]+\z' -or $Nonce -cnotmatch '^[0-9a-f]{32}\z' -or
    $Guard -cnotmatch '^(-|[a-zA-Z0-9+/]+={0,2})\z') { throw 'Invalid SSH arguments.' }
$sha = [Security.Cryptography.SHA256]::Create()
try { $digest = [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-','').ToLowerInvariant() }
finally { $sha.Dispose() }
$payload = [Convert]::ToBase64String($Bytes)
# No double quotes inside the SSH argument: keep Windows PowerShell 5.1 quoting intact.
$cmd = "bash -c 'source <(printf %s $cmd64 | base64 -d)' sb"
$common = "$ServerIP $Root $Nonce $digest"
$mode = 'tty'
if ($Batch) { $mode = 'batch' }
if ($payload.Length -gt 2048) {
    Write-Host 'Staging private upload via SSH...'
    $stage = "$cmd stage $common - batch"
    $receipt = $payload | & $SshExe @Options $Login $stage
    if ($LASTEXITCODE -ne 0 -or $receipt -cnotcontains "STAGED:$Nonce") {
        $receipt | ForEach-Object { Write-Host $_ }
        throw 'Upload not confirmed. No installer or deployment was started.'
    }
    $payload = '-'
}
$run = "$cmd $Phase $common $payload $mode $Guard"
if (!$Batch) {
    $Options = @('-tt') + @($Options | Where-Object { $_ -cne '-T' })
    Write-Host 'Interactive SSH: if sudo asks, enter your own password in the terminal.'
}
& $SshExe @Options $Login $run
if ($LASTEXITCODE -ne 0) {
    Write-Host 'bxweb operation not confirmed. See the error above.' -ForegroundColor Red
    if ($payload -eq '-') { Write-Host "If SSH was interrupted, check ~/.sitebuilder-upload-$Nonce on the server." }
}
