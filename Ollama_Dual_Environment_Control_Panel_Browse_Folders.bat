@echo off
setlocal
title Ollama Dual-Environment Control Panel

set "OLLAMA_MANAGER_SELF=%~f0"
set "OLLAMA_MANAGER_TEMP=%TEMP%\Ollama_Manager_%RANDOM%%RANDOM%.ps1"

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$p=$env:OLLAMA_MANAGER_SELF; $t=$env:OLLAMA_MANAGER_TEMP; $a=[IO.File]::ReadAllLines($p); $m='#=== POWERSHELL SCRIPT START ==='; $i=[Array]::IndexOf($a, $m); if($i -lt 0){Write-Error 'Embedded PowerShell section not found'; exit 1}; [IO.File]::WriteAllLines($t, $a[($i+1)..($a.Length-1)], (New-Object System.Text.UTF8Encoding($false)))"

if errorlevel 1 (
    echo Could not extract the embedded PowerShell script.
    pause
    exit /b 1
)

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%OLLAMA_MANAGER_TEMP%"
set "MANAGER_EXIT=%ERRORLEVEL%"
del "%OLLAMA_MANAGER_TEMP%" >nul 2>&1

if not "%MANAGER_EXIT%"=="0" (
    echo.
    echo The Ollama control panel exited with an error.
    pause
)
endlocal
exit /b %MANAGER_EXIT%

#=== POWERSHELL SCRIPT START ===

$ErrorActionPreference = 'Continue'
$script:OllamaExe = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
$script:DockerContainer = 'ollama'
$script:WindowsModelFolder = $null
$script:DockerModelFolder = $null

if (-not (Test-Path -LiteralPath $script:OllamaExe)) {
    $found = Get-Command ollama.exe -ErrorAction SilentlyContinue
    if ($found) { $script:OllamaExe = $found.Source }
}

$script:DockerExe = $null
$dockerCommand = Get-Command docker.exe -ErrorAction SilentlyContinue
if ($dockerCommand) { $script:DockerExe = $dockerCommand.Source }
else {
    $dockerCommand = Get-Command docker -ErrorAction SilentlyContinue
    if ($dockerCommand) { $script:DockerExe = $dockerCommand.Source }
}

function Select-ModelFolder {
    param([string]$EnvironmentName, [string]$DefaultPath)

    Add-Type -AssemblyName System.Windows.Forms
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = "Choose the folder containing GGUF model files for $EnvironmentName Ollama."
    $dialog.ShowNewFolderButton = $false

    if ($DefaultPath -and (Test-Path -LiteralPath $DefaultPath -PathType Container)) {
        $dialog.SelectedPath = $DefaultPath
    }

    Write-Host ''
    Write-Host "Select the GGUF source folder for $EnvironmentName Ollama." -ForegroundColor Cyan
    Write-Host 'You can browse to any drive (C:, D:, Z:, network drive, etc.).'
    $result = $dialog.ShowDialog()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK -and (Test-Path -LiteralPath $dialog.SelectedPath -PathType Container)) {
        return $dialog.SelectedPath
    }
    return $null
}

function Set-StartupFolders {
    Write-Host ''
    Write-Host 'Choose separate local GGUF source folders for each Ollama environment.'
    Write-Host 'You may choose the same folder for both, or different drives/folders.'
    $script:WindowsModelFolder = Select-ModelFolder 'Windows' "$env:USERPROFILE"
    $script:DockerModelFolder = Select-ModelFolder 'Docker' 'Z:\AI\Models'

    if (-not $script:WindowsModelFolder) {
        Write-Host 'Windows local-import folder not selected. Windows registry pulls still work.' -ForegroundColor Yellow
    }
    if (-not $script:DockerModelFolder) {
        Write-Host 'Docker local-import folder not selected. Docker registry pulls still work.' -ForegroundColor Yellow
    }
}

function Show-Header {
    Clear-Host
    Write-Host ''
    Write-Host '============================================' -ForegroundColor Green
    Write-Host '     Ollama Dual-Environment Control Panel' -ForegroundColor Green
    Write-Host '============================================' -ForegroundColor Green
    Write-Host ''
}

function Test-WindowsOllama { return (Test-Path -LiteralPath $script:OllamaExe) }

function Test-DockerOllama {
    if (-not $script:DockerExe) {
        Write-Host 'Docker CLI was not found.' -ForegroundColor Red
        return $false
    }
    $running = & $script:DockerExe inspect --format '{{.State.Running}}' $script:DockerContainer 2>&1
    if ($LASTEXITCODE -ne 0 -or (($running | Out-String).Trim() -ne 'true')) {
        Write-Host "Docker container '$script:DockerContainer' is not running or cannot be accessed." -ForegroundColor Red
        Write-Host 'Make sure Docker Desktop is running and the Ollama container is started.' -ForegroundColor Yellow
        return $false
    }
    return $true
}

function Show-Models {
    param([string]$Target)
    Write-Host ''
    Write-Host "Installed $Target models:" -ForegroundColor Cyan
    Write-Host '--------------------------------------------'
    if ($Target -eq 'Windows') {
        if (-not (Test-WindowsOllama)) {
            Write-Host 'Native Windows Ollama is not installed.' -ForegroundColor Red
            return
        }
        & $script:OllamaExe list
        if ($LASTEXITCODE -ne 0) { Write-Host 'Windows Ollama list failed.' -ForegroundColor Red }
    }
    else {
        if (-not (Test-DockerOllama)) { return }
        & $script:DockerExe exec $script:DockerContainer ollama list
        if ($LASTEXITCODE -ne 0) { Write-Host 'Docker Ollama list failed.' -ForegroundColor Red }
    }
}

function Get-ModelNames {
    param([string]$Target)
    if ($Target -eq 'Windows') {
        if (-not (Test-WindowsOllama)) { throw 'Native Windows Ollama is not installed.' }
        $output = & $script:OllamaExe list 2>&1
        $code = $LASTEXITCODE
    }
    else {
        if (-not (Test-DockerOllama)) { throw 'Docker Ollama is not available.' }
        $output = & $script:DockerExe exec $script:DockerContainer ollama list 2>&1
        $code = $LASTEXITCODE
    }
    if ($code -ne 0) { throw (($output | Out-String).Trim()) }
    $names = @()
    foreach ($line in $output) {
        $lineText = "$line".Trim()
        if ($lineText -and $lineText -notmatch '^NAME\s+') {
            $first = ($lineText -split '\s+')[0]
            if ($first -and $first -ne 'NAME') { $names += $first }
        }
    }
    return $names
}

function Invoke-ModelAction {
    param([string]$Target, [string]$Action, [string]$ModelName)
    if ([string]::IsNullOrWhiteSpace($ModelName)) {
        Write-Host 'No model name was supplied.' -ForegroundColor Red
        return
    }
    if ($Target -eq 'Windows') {
        if (-not (Test-WindowsOllama)) {
            Write-Host 'Native Windows Ollama is not installed.' -ForegroundColor Red
            return
        }
        & $script:OllamaExe $Action $ModelName
        $code = $LASTEXITCODE
    }
    else {
        if (-not (Test-DockerOllama)) { return }
        & $script:DockerExe exec $script:DockerContainer ollama $Action $ModelName
        $code = $LASTEXITCODE
    }
    if ($code -eq 0) {
        Write-Host ''
        Write-Host "SUCCESS: $Action $ModelName ($Target)" -ForegroundColor Green
    }
    else {
        Write-Host ''
        Write-Host "FAILED: $Action $ModelName ($Target), exit code $code" -ForegroundColor Red
    }
}

function Import-LocalGguf {
    param([string]$Target)
    if ($Target -eq 'Windows') {
        $folder = $script:WindowsModelFolder
        if (-not (Test-WindowsOllama)) {
            Write-Host 'Native Windows Ollama is not installed.' -ForegroundColor Red
            return
        }
    }
    else {
        $folder = $script:DockerModelFolder
        if (-not (Test-DockerOllama)) { return }
    }

    if (-not $folder -or -not (Test-Path -LiteralPath $folder -PathType Container)) {
        Write-Host "No valid local GGUF folder is selected for $Target." -ForegroundColor Red
        return
    }

    $files = @(Get-ChildItem -LiteralPath $folder -Filter '*.gguf' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName)
    if ($files.Count -eq 0) {
        Write-Host "No .gguf files were found under $folder" -ForegroundColor Yellow
        return
    }

    Write-Host ''
    Write-Host "GGUF files found under $folder" -ForegroundColor Cyan
    Write-Host '--------------------------------------------'
    for ($i = 0; $i -lt $files.Count; $i++) {
        $sizeGB = [math]::Round($files[$i].Length / 1GB, 2)
        Write-Host ("[{0}] {1}  ({2} GB)" -f ($i + 1), $files[$i].FullName, $sizeGB)
    }

    Write-Host ''
    $selection = Read-Host 'Enter file number to import (or A for all, B to cancel)'
    if ($selection -ieq 'B' -or [string]::IsNullOrWhiteSpace($selection)) { return }

    $selectedFiles = @()
    if ($selection -ieq 'A') { $selectedFiles = $files }
    else {
        $number = 0
        if (-not [int]::TryParse($selection, [ref]$number) -or $number -lt 1 -or $number -gt $files.Count) {
            Write-Host 'Invalid file selection.' -ForegroundColor Red
            return
        }
        $selectedFiles = @($files[$number - 1])
    }

    foreach ($file in $selectedFiles) {
        Write-Host ''
        Write-Host "Selected: $($file.FullName)" -ForegroundColor Yellow
        $defaultTag = [IO.Path]::GetFileNameWithoutExtension($file.Name).ToLowerInvariant()
        $defaultTag = ($defaultTag -replace '[^a-z0-9._-]', '-').Trim('-')
        if ([string]::IsNullOrWhiteSpace($defaultTag)) { $defaultTag = 'local-gguf-model' }
        $tag = Read-Host "Ollama model name/tag [$defaultTag]"
        if ([string]::IsNullOrWhiteSpace($tag)) { $tag = $defaultTag }

        $token = [guid]::NewGuid().ToString('N')
        $hostModelfile = Join-Path $env:TEMP "Ollama-Import-$token.Modelfile"

        try {
            if ($Target -eq 'Windows') {
                $escapedPath = $file.FullName.Replace('\', '/')
                [IO.File]::WriteAllText($hostModelfile, "FROM $escapedPath`n", (New-Object System.Text.UTF8Encoding($false)))
                Write-Host "Creating Windows Ollama model '$tag' from local GGUF..." -ForegroundColor Cyan
                & $script:OllamaExe create $tag -f $hostModelfile
                if ($LASTEXITCODE -ne 0) { throw "ollama create failed for '$tag'." }
            }
            else {
                $containerGguf = "/tmp/ollama-import-$token.gguf"
                $containerModelfile = "/tmp/ollama-import-$token.Modelfile"
                Write-Host 'Copying GGUF into the Docker Ollama container. This may take a while...' -ForegroundColor Cyan
                & $script:DockerExe cp $file.FullName "${script:DockerContainer}:$containerGguf"
                if ($LASTEXITCODE -ne 0) { throw 'docker cp failed while copying the GGUF file.' }

                [IO.File]::WriteAllText($hostModelfile, "FROM $containerGguf`n", (New-Object System.Text.UTF8Encoding($false)))
                & $script:DockerExe cp $hostModelfile "${script:DockerContainer}:$containerModelfile"
                if ($LASTEXITCODE -ne 0) { throw 'docker cp failed while copying the temporary Modelfile.' }

                Write-Host "Creating Docker Ollama model '$tag' from local GGUF..." -ForegroundColor Cyan
                & $script:DockerExe exec $script:DockerContainer ollama create $tag -f $containerModelfile
                if ($LASTEXITCODE -ne 0) { throw "ollama create failed for '$tag'." }
            }
            Write-Host "SUCCESS: Imported '$($file.Name)' as '$tag' into $Target Ollama." -ForegroundColor Green
        }
        catch {
            Write-Host "IMPORT FAILED: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "Original file was not changed: $($file.FullName)" -ForegroundColor Yellow
        }
        finally {
            Remove-Item -LiteralPath $hostModelfile -Force -ErrorAction SilentlyContinue
            if ($Target -eq 'Docker' -and $containerGguf) {
                & $script:DockerExe exec $script:DockerContainer sh -c "rm -f '$containerModelfile' '$containerGguf'" 2>$null | Out-Null
            }
        }
    }
}

function Manage-Environment {
    param([string]$Target)
    while ($true) {
        Show-Header
        Write-Host "Environment: $Target" -ForegroundColor Yellow
        if ($Target -eq 'Windows') {
            Write-Host "Executable: $script:OllamaExe"
            Write-Host "Local GGUF folder: $script:WindowsModelFolder" -ForegroundColor DarkGray
        }
        else {
            Write-Host "Docker container: $script:DockerContainer"
            Write-Host "Local GGUF folder: $script:DockerModelFolder" -ForegroundColor DarkGray
        }
        Show-Models $Target

        Write-Host ''
        Write-Host '1. Pull a model from the Ollama registry'
        Write-Host '2. Remove one model'
        Write-Host '3. DELETE ALL models in this environment' -ForegroundColor Red
        Write-Host '4. Refresh model list'
        Write-Host '5. Import local GGUF model(s) from selected folder'
        Write-Host '6. Change selected GGUF folder'
        Write-Host '7. Back'
        Write-Host ''

        $choice = Read-Host 'Choose 1-7'
        if ($choice -eq '7') { return }
        if ($choice -eq '4') { continue }

        if ($choice -eq '6') {
            if ($Target -eq 'Windows') {
                $newFolder = Select-ModelFolder 'Windows' $script:WindowsModelFolder
                if ($newFolder) { $script:WindowsModelFolder = $newFolder }
            }
            else {
                $newFolder = Select-ModelFolder 'Docker' $script:DockerModelFolder
                if ($newFolder) { $script:DockerModelFolder = $newFolder }
            }
            continue
        }
        if ($choice -eq '1') {
            $model = Read-Host 'Enter exact Ollama model name to pull (or B to cancel)'
            if ($model -and $model -ine 'B') {
                Invoke-ModelAction $Target 'pull' $model
                Read-Host 'Press Enter to continue' | Out-Null
            }
            continue
        }
        if ($choice -eq '5') {
            Import-LocalGguf $Target
            Read-Host 'Import process finished. Press Enter to continue' | Out-Null
            continue
        }
        if ($choice -eq '2') {
            $model = Read-Host 'Enter exact model name to remove (or B to cancel)'
            if ($model -and $model -ine 'B') {
                Write-Host ''
                Write-Host "You are about to remove '$model' from $Target." -ForegroundColor Yellow
                $confirm = Read-Host 'Type REMOVE to confirm'
                if ($confirm -ceq 'REMOVE') { Invoke-ModelAction $Target 'rm' $model }
                else { Write-Host 'Cancelled. No model was removed.' -ForegroundColor Yellow }
                Read-Host 'Press Enter to continue' | Out-Null
            }
            continue
        }
        if ($choice -eq '3') {
            Write-Host ''
            Write-Host 'WARNING: THIS WILL REMOVE EVERY MODEL IN THIS ENVIRONMENT.' -ForegroundColor Red
            Write-Host "Target environment: $Target" -ForegroundColor Yellow
            Write-Host 'Docker containers and volumes will NOT be deleted.' -ForegroundColor Cyan
            $confirm = Read-Host 'Type DELETE ALL to confirm'
            if ($confirm -cne 'DELETE ALL') {
                Write-Host 'Cancelled. No models were removed.' -ForegroundColor Yellow
                Read-Host 'Press Enter to continue' | Out-Null
                continue
            }
            try {
                $models = @(Get-ModelNames $Target)
                if ($models.Count -eq 0) { Write-Host 'No models found.' -ForegroundColor Yellow }
                else {
                    Write-Host "Found $($models.Count) model(s)." -ForegroundColor Yellow
                    foreach ($model in $models) {
                        Write-Host ''
                        Write-Host "Removing $model ..." -ForegroundColor Yellow
                        Invoke-ModelAction $Target 'rm' $model
                    }
                }
            }
            catch { Write-Host "PURGE FAILED: $($_.Exception.Message)" -ForegroundColor Red }
            Read-Host 'Purge attempt finished. Press Enter to continue' | Out-Null
            continue
        }
        Write-Host 'Invalid selection.' -ForegroundColor Yellow
        Start-Sleep -Milliseconds 700
    }
}

Set-StartupFolders

while ($true) {
    Show-Header
    Write-Host '1. Native Windows Ollama'
    Write-Host '2. Docker Ollama'
    Write-Host '3. Exit'
    Write-Host ''
    $selection = Read-Host 'Choose 1-3'
    if ($selection -eq '1') {
        if (Test-WindowsOllama) { Manage-Environment 'Windows' }
        else {
            Write-Host ''
            Write-Host 'Native Windows Ollama was not found.' -ForegroundColor Red
            Write-Host 'Docker Ollama is still available through option 2.' -ForegroundColor Yellow
            Read-Host 'Press Enter to continue' | Out-Null
        }
    }
    elseif ($selection -eq '2') { Manage-Environment 'Docker' }
    elseif ($selection -eq '3') { exit 0 }
    else {
        Write-Host 'Invalid selection.' -ForegroundColor Yellow
        Start-Sleep -Milliseconds 700
    }
}
