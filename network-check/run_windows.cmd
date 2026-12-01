@echo off
REM Double-click to run the read-only WiFi / network diagnostic.
REM The script is read as UTF-8 explicitly, so Chinese text works on any Windows locale.
title WiFi Network Diagnostic
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s=[IO.File]::ReadAllText('%~dp0wifi_diag.ps1',[Text.Encoding]::UTF8); & ([scriptblock]::Create($s))"
echo.
pause
