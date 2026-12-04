@echo off
setlocal
set "worker_dir=%USERPROFILE%\PhotoReviewWorker"
if not exist "%worker_dir%" mkdir "%worker_dir%" || goto failed
for %%F in (worker.py requirements.txt) do (
    if /I not "%~dp0%%F"=="%worker_dir%\%%F" (
        copy /Y "%~dp0%%F" "%worker_dir%\%%F" >nul || goto failed
    )
)
cd /d "%worker_dir%" || goto failed
py -3.11 -m venv .venv || goto failed
".venv\Scripts\python.exe" -m pip install torch==2.9.1 torchvision==0.24.1 --index-url https://download.pytorch.org/whl/cu128 || goto failed
".venv\Scripts\python.exe" -m pip install -r requirements.txt || goto failed
".venv\Scripts\python.exe" -c "from worker import Models; print(Models().device())" || goto failed
echo GPU worker ready. The Mac starts it through OpenSSH when you click Connect.
pause
exit /b 0
:failed
echo Setup failed. Check the message above, Python 3.11, and the NVIDIA driver.
pause
exit /b 1
