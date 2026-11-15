@echo off
(
  del /F /Q "%TEMP%\podman\podman-machine-default-api.sock" 2>nul
  call podman machine start podman-machine-default
  cd /d "L:\Documents\Scripts\Github\hermes-podman" || exit /b 1
  call podman compose up -d
) >> "%TEMP%\hermes-start.log" 2>&1
