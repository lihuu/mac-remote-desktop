@echo off
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\lihu1\mrd-src\lock2.ps1 > C:\Users\lihu1\mrd-src\lock2.txt 2>&1
