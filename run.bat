@echo off
setlocal
cd /d "%~dp0"
call build.bat || exit /b 1
bin\raylib_odin.exe
