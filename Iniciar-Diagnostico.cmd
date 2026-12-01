@echo off
setlocal EnableExtensions
if not exist "%~dp0Diagnostico-PC.ps1" (
    echo Extraia todos os arquivos do pacote para a mesma pasta e tente novamente.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -File "%~dp0Diagnostico-PC.ps1" -EscolherModo
set "diagnosticoResultado=%ERRORLEVEL%"
echo.
pause
exit /b %diagnosticoResultado%
