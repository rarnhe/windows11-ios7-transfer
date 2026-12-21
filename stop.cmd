@echo off
cd /d "%~dp0"
"%~dp0..\node-v26.15.1-win-x64\node.exe" dist\control.js stop
if errorlevel 1 pause
