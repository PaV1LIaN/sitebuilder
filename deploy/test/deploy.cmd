@echo off
setlocal
rem Exit 10 only for the Windows client default. Respect every configured scope.
set "SB_PS_POLICY="
powershell.exe -NoLogo -NoProfile -NonInteractive -Command "$ErrorActionPreference = 'Stop'; if ((Get-ExecutionPolicy) -ne 'Restricted') { exit 0 }; $rules = @(Get-ExecutionPolicy -List); if ($rules.Count -eq 5 -and @($rules | Where-Object { $_.ExecutionPolicy -ne 'Undefined' }).Count -eq 0) { exit 10 }; $rules | Out-Host; Write-Warning 'Script execution is explicitly restricted. Check Get-ExecutionPolicy -List with your administrator.'; exit 1"
if "%errorlevel%"=="10" (
    set "SB_PS_POLICY=-ExecutionPolicy RemoteSigned"
) else if errorlevel 1 exit /b %errorlevel%
powershell.exe -NoLogo -NoProfile %SB_PS_POLICY% -File "%~dp0deploy.ps1" %*
exit /b %errorlevel%
