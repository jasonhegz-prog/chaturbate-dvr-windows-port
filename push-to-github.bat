@echo off
REM Pushes the Windows port to jasonhegz-prog/chaturbate-dvr-windows-port.
cd /d "%~dp0"
where git >nul 2>nul || (echo Git is not installed. Get it from https://git-scm.com/download/win then run this again. & pause & exit /b 1)
REM Forget any saved GitHub login (it may belong to a different account), so you get asked to sign in.
cmdkey /delete:git:https://github.com >nul 2>nul
git init -b windows-port
git add .
git commit -m "Windows port"
git branch -M windows-port
git remote remove origin 2>nul
git remote add origin https://jasonhegz-prog@github.com/jasonhegz-prog/chaturbate-dvr-windows-port.git
echo.
echo A GitHub sign-in window will appear. Sign in as jasonhegz-prog.
git push -u origin windows-port --force
echo.
git ls-remote --heads origin windows-port | findstr windows-port >nul && (echo SUCCESS: pushed. Open https://github.com/jasonhegz-prog/chaturbate-dvr-windows-port/actions) || echo FAILED: the push did not reach GitHub. See the messages above.
pause
