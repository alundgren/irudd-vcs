# Copyright 2026 The Gitea Authors. All rights reserved.
# SPDX-License-Identifier: MIT

<#
.SYNOPSIS
Builds irudd-vcs with bindata and updates the Windows service binary with backup,
health check, and automatic rollback on failure.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = 'C:\ProgramData\irudd-vcs',
    [string]$ServiceName = 'irudd-vcs',
    [string]$HealthUrl = 'http://127.0.0.1:3000/api/v1/version',
    [int]$HealthTimeoutSec = 30,
    [int]$StopTimeoutSec = 30,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$targetExe = Join-Path $InstallDir 'gitea.exe'
$backupExe = Join-Path $InstallDir 'gitea.exe.bak'
$stagedExe = Join-Path $env:TEMP ("irudd-vcs-gitea-" + [Guid]::NewGuid().ToString('N') + '.exe')

function Wait-ProcessExit([int]$ProcessId, [int]$TimeoutSec) {
    if ($ProcessId -le 0) { return }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) {
        if ((Get-Date) -gt $deadline) {
            throw "Timed out waiting for process $ProcessId to exit."
        }
        Start-Sleep -Milliseconds 250
    }
}

function Stop-VcsService([string]$Name, [int]$TimeoutSec) {
    $svcCim = Get-CimInstance Win32_Service -Filter "Name='$Name'"
    $procId = if ($svcCim) { [int]$svcCim.ProcessId } else { 0 }
    Stop-Service -Name $Name -ErrorAction Stop
    Wait-ProcessExit -ProcessId $procId -TimeoutSec $TimeoutSec
}

function Wait-HealthCheck([string]$Url, [string]$ExpectedVersion, [int]$TimeoutSec) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $lastError = ''
    while ((Get-Date) -le $deadline) {
        try {
            $resp = Invoke-RestMethod -Uri $Url -TimeoutSec 3 -ErrorAction Stop
            $ver = [string]$resp.version
            if ($ver -and (-not $ExpectedVersion -or $ver -eq $ExpectedVersion)) {
                return $ver
            }
            $lastError = "Unexpected version '$ver' (expected '$ExpectedVersion')."
        } catch {
            $lastError = $_.Exception.Message
        }
        Start-Sleep -Milliseconds 500
    }
    throw "Health check failed at $Url after ${TimeoutSec}s: $lastError"
}

try {
    if (-not (Test-Path -LiteralPath $InstallDir -PathType Container)) {
        throw "Install directory not found: $InstallDir"
    }
    if (-not (Test-Path -LiteralPath $targetExe -PathType Leaf)) {
        throw "Existing binary not found: $targetExe"
    }
    $svc = Get-Service -Name $ServiceName -ErrorAction Stop
    Write-Host "Service '$ServiceName' found (status: $($svc.Status))."

    Push-Location $repoRoot
    try {
        $rawTag = (git describe --tags --always).Trim()
        if ($LASTEXITCODE -ne 0) { throw "git describe failed with exit code $LASTEXITCODE." }
        $version = ($rawTag -replace '^v', '') -replace '^([^-]+)-', '$1+'
        if ($version -notmatch '^\d+\.\d+\.\d+') {
            throw "Refusing to build bare commit version '$version'. Ensure a semver tag (e.g. v1.27.3) is reachable."
        }
        Write-Host "Building irudd-vcs version $version with bindata..."

        Push-Location (Join-Path $repoRoot 'modules\options')
        try {
            go run ../../build/generate-bindata.go ../../options bindata.dat
            if ($LASTEXITCODE -ne 0) { throw "generate-bindata failed with exit code $LASTEXITCODE." }
        } finally {
            Pop-Location
        }

        $prevCgo = $env:CGO_ENABLED
        $env:CGO_ENABLED = '0'
        try {
            go build -trimpath -tags bindata -ldflags "-s -w -X main.Version=$version -X main.Tags=bindata" -o $stagedExe .
            if ($LASTEXITCODE -ne 0) { throw "go build failed with exit code $LASTEXITCODE." }
        } finally {
            $env:CGO_ENABLED = $prevCgo
        }
    } finally {
        Pop-Location
    }

    $verOut = (& $stagedExe --version 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "Staged binary --version failed: $verOut" }
    if ($verOut -notmatch [regex]::Escape($version) -or $verOut -notmatch 'bindata') {
        throw "Staged binary failed smoke check: $verOut"
    }
    Write-Host "Smoke check passed: $($verOut.Trim())"

    if ($DryRun) {
        Write-Host "[DRY RUN] Verified service, install directory, build, and binary smoke check. No service changes made."
        return
    }

    Write-Host "Stopping service '$ServiceName'..."
    Stop-VcsService -Name $ServiceName -TimeoutSec $StopTimeoutSec

    Write-Host "Backing up $targetExe -> $backupExe"
    Copy-Item -LiteralPath $targetExe -Destination $backupExe -Force

    try {
        Copy-Item -LiteralPath $stagedExe -Destination $targetExe -Force
        Write-Host "Starting service '$ServiceName'..."
        Start-Service -Name $ServiceName -ErrorAction Stop
        $liveVer = Wait-HealthCheck -Url $HealthUrl -ExpectedVersion $version -TimeoutSec $HealthTimeoutSec
        Write-Host "Reinstall succeeded. Service '$ServiceName' is healthy at version $liveVer."
    } catch {
        $installErr = $_.Exception.Message
        Write-Warning "Reinstall failed ($installErr). Rolling back to $backupExe..."
        try {
            Stop-VcsService -Name $ServiceName -TimeoutSec $StopTimeoutSec
        } catch {
            Write-Warning "Stop-Service during rollback reported: $($_.Exception.Message)"
        }
        Copy-Item -LiteralPath $backupExe -Destination $targetExe -Force
        Start-Service -Name $ServiceName -ErrorAction Stop
        $rolledVer = Wait-HealthCheck -Url $HealthUrl -ExpectedVersion '' -TimeoutSec $HealthTimeoutSec
        throw "Reinstall failed and was rolled back cleanly (running version: $rolledVer). Original error: $installErr"
    }
} finally {
    if (Test-Path -LiteralPath $stagedExe) {
        Remove-Item -LiteralPath $stagedExe -Force -ErrorAction SilentlyContinue
    }
}
