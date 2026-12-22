@echo off
setlocal
cd /d "%~dp0"
set "QS_TEST_WINDOWS_PLAYER=1"
set "QS_TEST_AIRPLAY_PIPE=1"
set "failed=0"
if not defined QS_AIRPLAY_TEST_HOST echo AirPlay LAN tests skipped. Set QS_AIRPLAY_TEST_HOST to a private local IPv4 address to enable.
for %%t in (window player receiver direct dlna remote app airplay) do (
  echo Testing %%t
  test-%%t.exe -test.v -test.timeout 90s > "test-%%t.log" 2>&1
  if errorlevel 1 (
    echo FAILED - see test-%%t.log
    set "failed=1"
  ) else (
    findstr /C:"--- SKIP" /C:"decoded 1280" /C:"PASS" test-%%t.log
  )
)
echo Tests finished. Results are in test-*.log beside this file.
if not "%~1"=="--ci" pause
exit /b %failed%
