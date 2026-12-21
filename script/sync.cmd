@echo off
chcp 65001 >nul
cd /d "%~dp0.."
set "PATH=C:\Users\User\Projects\smallTools\node-v26.15.1-win-x64;%~dp0..\..\smallTools\node-v26.15.1-win-x64;%~dp0..\..\node-v26.15.1-win-x64;%PATH%"
node src\host\node.ts sync
pause
