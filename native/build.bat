@echo off
rem Builds bin\ml_upscaler.dll. Needs Visual Studio 2022 (C++ workload or Build Tools) and the Vulkan SDK.
setlocal
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -products * -latest -property installationPath`) do set VS=%%i
if "%VS%"=="" echo Visual Studio not found& exit /b 1
if "%VULKAN_SDK%"=="" echo Vulkan SDK not found& exit /b 1
call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul 2>nul || exit /b 1
set OUT=%TEMP%\ml_upscaler_build
if not exist "%OUT%" mkdir "%OUT%"
cl /nologo /std:c++17 /O2 /MT /W3 /EHsc /utf-8 /LD /I"%VULKAN_SDK%\Include" /Fo"%OUT%\\" /Fe"%OUT%\ml_upscaler.dll" "%~dp0vulkan_layer.cpp" "%~dp0d3d12_hooks.cpp" "%~dp0contexts.cpp" "%~dp0xess_backend.cpp" "%~dp0fsr_backend.cpp" "%~dp0fsr_force.cpp" "%~dp0dlss_backend.cpp" "%~dp0extension.cpp" /link /INCREMENTAL:NO version.lib advapi32.lib || exit /b 1
copy /y "%OUT%\ml_upscaler.dll" "%~dp0..\bin\ml_upscaler.dll" >nul
