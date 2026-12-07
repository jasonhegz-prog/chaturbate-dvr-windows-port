@echo off
REM Double-click this file from inside the unzipped "src" folder. It pushes the port to your repo;
REM GitHub then builds the Windows exe automatically (see the Actions tab).
cd /d "%~dp0"
where git >nul 2>nul || (echo Git is not installed. Get it from https://git-scm.com/download/win then run this again. & pause & exit /b 1)
git init -b windows-port
git add .
git commit -m "Windows port"
git remote remove origin 2>nul
git remote add origin https://github.com/jasonhegz-prog/chaturbate-dvr-windows-port.git
git push -u origin windows-port --force
echo.
echo Done. Open https://github.com/jasonhegz-prog/chaturbate-dvr-windows-port/actions
pause
