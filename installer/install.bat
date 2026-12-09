@echo off
if not exist "%~dp0install.ps1" goto :missing_script
if not exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" goto :fallback_ps
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
goto :after_install
:fallback_ps
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
:after_install
set "INSTALL_EXIT_CODE=%ERRORLEVEL%"
goto :done
:missing_script
echo [ERROR] install.ps1 was not found next to install.bat.
echo Please extract the entire ZIP archive to a folder first, then run install.bat again.
set "INSTALL_EXIT_CODE=1"
:done
echo.
pause
exit /b %INSTALL_EXIT_CODE%
