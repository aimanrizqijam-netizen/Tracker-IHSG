@echo off
title IHSG Stock Tracker - Live API Server
echo Menjalankan server lokal IHSG Tracker di http://localhost:8080 ...
start "" "http://localhost:8080"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1" -Port 8080
pause
