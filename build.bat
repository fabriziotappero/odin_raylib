@echo off
rem Build without Visual Studio or the Windows SDK: link with Odin's bundled
rem lld-link against MinGW import libraries (copied to libs\ under MSVC names).
rem -no-crt is required because MinGW doesn't provide MSVC's libcmt.lib.
rem raylib and raygui are linked as DLLs because their static .lib files need
rem MSVC's C runtime. raylib.dll carries its own; raygui.dll needs
rem vcruntime140.dll (redistributable, shipped next to the exe) plus the
rem Universal CRT, which is part of Windows 10 and later.
rem libs\raylib.dll and libs\raygui.dll must match Odin's vendor:raylib
rem version; after upgrading Odin, re-copy them from
rem <odin root>\vendor\raylib\windows\.
setlocal
cd /d "%~dp0"
set "LIB=%~dp0libs"
if not exist bin mkdir bin
odin build . -out:bin\raylib_odin.exe -o:speed -linker:lld -ignore-vs-search -no-crt -no-thread-local -define:RAYLIB_SHARED=true -define:RAYGUI_SHARED=true
if errorlevel 1 (
    echo Build failed.
    exit /b 1
)
for %%D in (raylib.dll raygui.dll vcruntime140.dll) do (
    copy /y libs\%%D bin >nul || (
        echo Could not copy %%D.
        exit /b 1
    )
)
for %%F in (bin\raylib_odin.exe) do echo Built %%~fF ^(%%~zF bytes^)
for %%F in (bin\raylib.dll bin\raygui.dll bin\vcruntime140.dll) do echo Copied %%~fF ^(%%~zF bytes^)
