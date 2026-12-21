@echo off
chcp 65001 >nul
cd /d "%~dp0"
"%~dp0..\node-v26.15.1-win-x64\node.exe" dist\sync.js
pause
