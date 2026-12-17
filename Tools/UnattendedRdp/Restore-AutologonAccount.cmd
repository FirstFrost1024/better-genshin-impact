@echo off
rem Restore the configured Windows automatic sign-in account before shutdown.
setlocal
set "WINLOGON=HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"
set "AUTOLOGON="
set "TARGETUSER=%~1"
if not defined TARGETUSER exit /b 1
for /f "tokens=3" %%A in ('reg.exe query "%WINLOGON%" /v AutoAdminLogon 2^>nul') do set "AUTOLOGON=%%A"
rem Respect the user's choice to disable Autologon.
if not "%AUTOLOGON%"=="1" exit /b 0
reg.exe add "%WINLOGON%" /v DefaultUserName /t REG_SZ /d "%TARGETUSER%" /f >nul || exit /b 1
reg.exe add "%WINLOGON%" /v DefaultDomainName /t REG_SZ /d "%COMPUTERNAME%" /f >nul || exit /b 1
exit /b 0