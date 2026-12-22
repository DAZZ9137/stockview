@echo off
chcp 65001 >nul
title DAZZ 시세판 수집기
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0collector.ps1" %*
pause
