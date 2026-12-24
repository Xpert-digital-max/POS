@echo off
chcp 65001 >nul
cd /d "%~dp0"
where node >nul 2>nul
if errorlevel 1 (
  echo Please install Node.js LTS for Windows from https://nodejs.org/ and open this file again.
  pause
  exit /b 1
)
node bridge.cjs
pause
