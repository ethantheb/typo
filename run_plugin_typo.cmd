@echo off
rem Runs run_plugin_typo.ps1 past the execution policy, for this run only
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0run_plugin_typo.ps1" %*
