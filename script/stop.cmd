@echo off
cd /d "%~dp0.."
set "NODE=%~dp0..\..\node-v26.15.1-win-x64\node.exe"
if not exist "%NODE%" set "NODE=node"
"%NODE%" dist\control.js stop
if errorlevel 1 pause
