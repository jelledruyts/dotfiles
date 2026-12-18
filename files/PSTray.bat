@ECHO OFF
REM Start PSTray.ps1 in a hidden window. This is a workaround for the fact that PowerShell does not have a built-in way to start a script in a hidden window.
REM Note that we use Windows PowerShell 5.1 (powershell.exe, built into Windows), not PowerShell 7+ (pwsh.exe).
REM The empty "" is required: start treats the first quoted argument as a window title.
REM %~dp0 is the folder the .bat is in, so the script is found next to it wherever the folder lives.
REM --headless is an undocumented conhost option, but it has worked on Windows 10 and 11 for years.
REM If it gives you trouble, remove conhost.exe --headless and add -WindowStyle Hidden after powershell.exe. You may then see a window flash briefly at startup.
start "" conhost.exe --headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0PSTray.ps1"