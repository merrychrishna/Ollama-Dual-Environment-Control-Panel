#requires -Version 5.1
<#
AI MODEL ALL-IN-ONE DOWNLOADER + DOCKER / OLLAMA IMPORTER v5
Windows PowerShell 5.1
Model storage: user-selected drive and folder (default: <drive>:\OllamaModels)
SwarmUI: host bind mount C:\SwarmUI-H3\Models -> /SwarmUI/Models; embedded backend is a Docker volume
Docker: imports downloaded chat GGUFs into a persistent Ollama volume; no Compose YAML required

Safety:
- Does not delete Docker containers, volumes, model files, or source files.
- Does not overwrite existing downloads or Ollama models.
- Resumable downloads are kept as .part files if interrupted.
- Downloads only models explicitly identified as abliterated, uncensored, or unhinged.
- Includes Qwen3.5 27B and 35B-A3B abliterated GGUFs, plus the explicitly
  abliterated MiniMax H3 text encoder; standard H3 workflow files are excluded.
- Imports downloaded abliterated/uncensored/unhinged chat GGUFs into Docker Ollama.
- Verifies that Ollama's /root/.ollama path is backed by a Docker mount before writing.
- Keeps the MiniMax H3 text encoder in the SwarmUI host folder (not Ollama).
- Pulls the additional approved Llama3 uncensored model directly into Docker Ollama.
#>

$ErrorActionPreference = "Continue"

# Select a destination drive at runtime so this script works on different PCs.
# The script itself can remain in the user's Downloads folder on C:.
Write-Host "`nAvailable destination drives:" -ForegroundColor Cyan
$AvailableDrives = @(Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -match '^[A-Za-z]:\\$' } | Sort-Object Name)
if ($AvailableDrives.Count -eq 0) {
    Write-Host "No filesystem drives were found." -ForegroundColor Red
    exit 1
}
for ($i = 0; $i -lt $AvailableDrives.Count; $i++) {
    $drive = $AvailableDrives[$i]
    $freeText = ""
    try {
        $logicalDisk = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $drive.Name) -ErrorAction Stop
        if ($logicalDisk) { $freeText = "  (free: {0:N1} GB)" -f ($logicalDisk.FreeSpace / 1GB) }
    } catch { }
    Write-Host ("  [{0}] {1} {2}{3}" -f ($i + 1), $drive.Name, $drive.Root, $freeText)
}
$DriveChoice = Read-Host "Select destination drive number"
$DriveIndex = 0
if (-not [int]::TryParse($DriveChoice, [ref]$DriveIndex) -or $DriveIndex -lt 1 -or $DriveIndex -gt $AvailableDrives.Count) {
    Write-Host "Invalid drive selection. Nothing was changed." -ForegroundColor Red
    exit 1
}
$SelectedDrive = $AvailableDrives[$DriveIndex - 1]
$RootFolderName = Read-Host "Model storage folder name on $($SelectedDrive.Name): [OllamaModels]"
if ([string]::IsNullOrWhiteSpace($RootFolderName)) { $RootFolderName = "OllamaModels" }
if ([System.IO.Path]::IsPathRooted($RootFolderName) -or $RootFolderName -match '[\\/:*?"<>|]') {
    Write-Host "Enter a folder name only (for example OllamaModels), not a full path." -ForegroundColor Red
    exit 1
}
$Root = Join-Path $SelectedDrive.Root $RootFolderName
$DownloadRoot = Join-Path $Root "Models"
$OrnithDir = Join-Path $DownloadRoot "Ornith"
$HuihuiDir = Join-Path $DownloadRoot "Huihui"
$OllamaContainer = $null
$SwarmUIContainer = $null
$SwarmUIContainerStatus = 'Not found'

# SwarmUI lives in a Docker container, but its Windows bind-mounted model
# directory is selected independently from the GGUF/model storage drive.
$SwarmRootChoice = Read-Host "SwarmUI Windows host folder [C:\SwarmUI-H3]"
if ([string]::IsNullOrWhiteSpace($SwarmRootChoice)) { $SwarmRoot = "C:\SwarmUI-H3" } else { $SwarmRoot = $SwarmRootChoice.Trim('"') }
$H3TextEncoderDir = Join-Path $SwarmRoot "Models\text_encoders"

$DownloadResults = New-Object System.Collections.Generic.List[object]
$OllamaResults = New-Object System.Collections.Generic.List[object]
$OllamaMountSource = $null
$OllamaMountDestination = $null

function Write-Section {
    param([string]$Title)
    Write-Host ""
    Write-Host ("=" * 72) -ForegroundColor DarkCyan
    Write-Host $Title -ForegroundColor Cyan
    Write-Host ("=" * 72) -ForegroundColor DarkCyan
}

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Get-FileSizeText {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N2} MB" -f ($Bytes / 1MB)) }
    return ("{0:N0} bytes" -f $Bytes)
}

function Download-ModelFile {
    param(
        [string]$Name,
        [string]$Url,
        [string]$Destination,
        [string]$ExpectedSHA256 = ""
    )

    if (Test-Path -LiteralPath $Destination) {
        $existing = Get-Item -LiteralPath $Destination
        if (-not [string]::IsNullOrWhiteSpace($ExpectedSHA256)) {
            $existingHash = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($existingHash -ne $ExpectedSHA256.ToLowerInvariant()) {
                Write-Host "[WARNING] Existing file failed SHA256 verification; it was NOT overwritten: $Destination" -ForegroundColor Red
                $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Existing file failed SHA256; left untouched"; Path=$Destination; Size=(Get-FileSizeText $existing.Length) })
                return
            }
        }
        Write-Host "[SKIP] Already exists and passed checks: $Name ($(Get-FileSizeText $existing.Length))" -ForegroundColor Yellow
        $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Already present"; Path=$Destination; Size=(Get-FileSizeText $existing.Length) })
        return
    }

    $part = "$Destination.part"
    Write-Host "[DOWNLOAD] $Name" -ForegroundColor Cyan
    Write-Host "           $Url"

    if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
        Write-Host "[ERROR] curl.exe is unavailable. Keeping any existing partial file." -ForegroundColor Red
        $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Failed: curl.exe missing"; Path=$part; Size="" })
        return
    }

    # -C - resumes an existing .part file. Failed downloads remain available
    # for a later rerun; the final filename is only created after success.
    & curl.exe --location --fail --show-error --retry 5 --retry-delay 3 --retry-all-errors -C - --output $part $Url
    $curlExit = $LASTEXITCODE

    if ($curlExit -ne 0 -or -not (Test-Path -LiteralPath $part)) {
        Write-Host "[FAILED] $Name (curl exit $curlExit). Partial data, if any, was retained." -ForegroundColor Red
        $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Failed / partial retained"; Path=$part; Size="" })
        return
    }

    $downloaded = Get-Item -LiteralPath $part
    if ($downloaded.Length -lt 1MB) {
        Write-Host "[FAILED] Download is unexpectedly small; retained .part for inspection." -ForegroundColor Red
        $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Failed: file under 1 MB"; Path=$part; Size=(Get-FileSizeText $downloaded.Length) })
        return
    }

    # Verify checksum when a trusted SHA256 is supplied for this asset.
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSHA256)) {
        Write-Host "[VERIFY] SHA256: $Name" -ForegroundColor Cyan
        $actualHash = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $ExpectedSHA256.ToLowerInvariant()) {
            Write-Host "[FAILED] SHA256 mismatch for $Name. Partial file retained: $part" -ForegroundColor Red
            $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Failed: SHA256 mismatch; partial retained"; Path=$part; Size=(Get-FileSizeText $downloaded.Length) })
            return
        }
    }

    # Never replace a file that appeared while the download was running.
    if (Test-Path -LiteralPath $Destination) {
        Write-Host "[SKIP] Destination appeared during download; keeping both files." -ForegroundColor Yellow
        $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Destination appeared; partial retained"; Path=$part; Size=(Get-FileSizeText $downloaded.Length) })
        return
    }

    Move-Item -LiteralPath $part -Destination $Destination
    Write-Host "[OK] $Name ($(Get-FileSizeText $downloaded.Length))" -ForegroundColor Green
    $DownloadResults.Add([pscustomobject]@{ Name=$Name; Status="Downloaded"; Path=$Destination; Size=(Get-FileSizeText $downloaded.Length) })
}

function Invoke-OllamaPull {
    param([string]$Model)

    if (-not $script:OllamaAvailable -or -not $script:OllamaContainer) {
        $OllamaResults.Add([pscustomobject]@{ Model=$Model; Status="FAILED: persistent Docker Ollama target unavailable" })
        return
    }

    $listed = & docker exec $script:OllamaContainer ollama list 2>$null
    $listExit = $LASTEXITCODE
    if ($listExit -eq 0 -and (($listed -join "`n") -match [regex]::Escape($Model))) {
        Write-Host "[SKIP] Ollama model already present: $Model" -ForegroundColor Yellow
        $OllamaResults.Add([pscustomobject]@{ Model=$Model; Status="Already present" })
        return
    }

    Write-Host "[OLLAMA PULL] $Model" -ForegroundColor Cyan
    & docker exec $script:OllamaContainer ollama pull $Model
    $pullExit = $LASTEXITCODE
    if ($pullExit -eq 0) {
        Write-Host "[OK] Ollama model ready: $Model" -ForegroundColor Green
        $OllamaResults.Add([pscustomobject]@{ Model=$Model; Status="Pulled successfully into Docker Ollama" })
    } else {
        Write-Host "[FAILED] Ollama pull failed (exit $pullExit): $Model" -ForegroundColor Red
        $OllamaResults.Add([pscustomobject]@{ Model=$Model; Status="Failed; rerun script to retry" })
    }
}

function Import-GgufToOllama {
    param([string]$Name,[string]$SourcePath,[string]$ModelTag)

    if (-not $script:OllamaAvailable -or -not $script:OllamaContainer) {
        $OllamaResults.Add([pscustomobject]@{ Model=$ModelTag; Status="FAILED: persistent Docker Ollama target unavailable" })
        return
    }
    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        $OllamaResults.Add([pscustomobject]@{ Model=$ModelTag; Status="FAILED: source GGUF not found: $SourcePath" })
        Write-Host "[IMPORT FAILED] Missing GGUF: $SourcePath" -ForegroundColor Red
        return
    }

    $listed = & docker exec $script:OllamaContainer ollama list 2>$null
    if ($LASTEXITCODE -eq 0 -and (($listed -join "`n") -match [regex]::Escape($ModelTag))) {
        Write-Host "[SKIP] Ollama model already present: $ModelTag" -ForegroundColor Yellow
        $OllamaResults.Add([pscustomobject]@{ Model=$ModelTag; Status="Already present; local GGUF not recopied" })
        return
    }

    $sourceBytes = (Get-Item -LiteralPath $SourcePath).Length
    $freeLine = & docker exec $script:OllamaContainer sh -lc "df -Pk /tmp | tail -n 1" 2>$null
    $freeKb = 0L
    if ($LASTEXITCODE -eq 0 -and $freeLine) {
        $freeParts = ($freeLine -join ' ').Trim() -split '\s+'
        if ($freeParts.Count -ge 4) { [void][long]::TryParse($freeParts[3], [ref]$freeKb) }
    }
    if ($freeKb -gt 0 -and ($freeKb * 1KB) -lt ($sourceBytes * 1.10)) {
        $status = "FAILED: insufficient temporary Docker space; needs about {0:N1} GB free" -f (($sourceBytes * 1.10) / 1GB)
        Write-Host "[IMPORT FAILED] $ModelTag - $status" -ForegroundColor Red
        $OllamaResults.Add([pscustomobject]@{ Model=$ModelTag; Status=$status })
        return
    }

    $safeName = ($ModelTag -replace '[^a-zA-Z0-9._-]','_')
    $containerGguf = "/tmp/$safeName.gguf"
    $containerModelfile = "/tmp/Modelfile.$safeName"
    $hostModelfile = Join-Path $env:TEMP ("Modelfile." + $safeName)
    Write-Host "[IMPORT] $Name -> Docker Ollama model $ModelTag" -ForegroundColor Cyan
    Write-Host "         Copying GGUF into container temporarily; Ollama will store its model in the persistent volume." -ForegroundColor DarkGray

    & docker cp $SourcePath ("{0}:{1}" -f $script:OllamaContainer,$containerGguf)
    if ($LASTEXITCODE -ne 0) {
        $OllamaResults.Add([pscustomobject]@{ Model=$ModelTag; Status="FAILED: docker cp of GGUF" })
        Write-Host "[IMPORT FAILED] docker cp failed for $Name" -ForegroundColor Red
        return
    }

    try {
        Set-Content -LiteralPath $hostModelfile -Value ("FROM {0}" -f $containerGguf) -Encoding ASCII
        & docker cp $hostModelfile ("{0}:{1}" -f $script:OllamaContainer,$containerModelfile)
        if ($LASTEXITCODE -ne 0) { throw "Could not copy Modelfile into container." }
        & docker exec $script:OllamaContainer ollama create $ModelTag -f $containerModelfile
        if ($LASTEXITCODE -ne 0) { throw "ollama create returned exit code $LASTEXITCODE." }
        Write-Host "[OK] Imported into persistent Docker Ollama: $ModelTag" -ForegroundColor Green
        $OllamaResults.Add([pscustomobject]@{ Model=$ModelTag; Status="Imported from local GGUF into Docker Ollama" })
    } catch {
        Write-Host "[IMPORT FAILED] $ModelTag : $($_.Exception.Message)" -ForegroundColor Red
        $OllamaResults.Add([pscustomobject]@{ Model=$ModelTag; Status=("FAILED: " + $_.Exception.Message) })
    } finally {
        # The GGUF is removed from /tmp only after create attempt; Ollama's own model blobs remain in its volume.
        & docker exec $script:OllamaContainer sh -lc ("rm -f '{0}' '{1}'" -f $containerGguf,$containerModelfile) 2>$null | Out-Null
        Remove-Item -LiteralPath $hostModelfile -Force -ErrorAction SilentlyContinue
    }
}

Write-Section "PRE-FLIGHT"
Write-Host "Model storage destination: $Root" -ForegroundColor Green
Write-Host "SwarmUI Windows host folder: $SwarmRoot" -ForegroundColor Green
Ensure-Directory $Root
Ensure-Directory $DownloadRoot
Ensure-Directory $OrnithDir
Ensure-Directory $HuihuiDir
Ensure-Directory $H3TextEncoderDir

if (-not (Get-Command docker.exe -ErrorAction SilentlyContinue)) {
    Write-Host "docker.exe was not found. Downloads will continue; Docker container operations will be skipped." -ForegroundColor Yellow
    $script:OllamaAvailable = $false
} else {
    $dockerInfo = & docker info --format '{{.ServerVersion}}' 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Docker Engine is not reachable. Host downloads can continue, but Docker imports will be marked FAILED." -ForegroundColor Red
        $script:OllamaAvailable = $false
    } else {
        $allContainers = @(& docker ps -a --format '{{.Names}}|{{.Image}}' 2>$null)
        $ollamaCandidates = @()
        foreach ($entry in $allContainers) {
            $parts = $entry -split '\|', 2
            if ($parts.Count -lt 2) { continue }
            $containerName = $parts[0].Trim()
            $containerImage = $parts[1].Trim()
            if (($containerName + ' ' + $containerImage) -match '(?i)ollama') {
                $state = & docker inspect $containerName --format '{{.State.Status}}' 2>$null
                if ($LASTEXITCODE -eq 0) {
                    $ollamaCandidates += [pscustomobject]@{ Name=$containerName; Image=$containerImage; State=($state -join '').Trim() }
                }
            }
            if (-not $script:SwarmUIContainer -and (($containerName + ' ' + $containerImage) -match '(?i)swarmui|swarm-ui')) {
                $script:SwarmUIContainer = $containerName
                $stateCheck = & docker inspect $containerName --format '{{.State.Status}}' 2>$null
                if ($LASTEXITCODE -eq 0) { $script:SwarmUIContainerStatus = ($stateCheck -join '').Trim() }
            }
        }

        $chosen = $ollamaCandidates | Where-Object { $_.State -eq 'running' } | Select-Object -First 1
        if (-not $chosen) {
            $stopped = $ollamaCandidates | Select-Object -First 1
            if ($stopped) {
                Write-Host "Found stopped Ollama container: $($stopped.Name)" -ForegroundColor Yellow
                $startChoice = Read-Host "Start this existing container so models can be imported into Docker? (Y/N)"
                if ($startChoice -match '(?i)^y(es)?$') {
                    & docker start $stopped.Name | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        Start-Sleep -Seconds 4
                        $chosen = [pscustomobject]@{ Name=$stopped.Name; Image=$stopped.Image; State='running' }
                    } else { Write-Host "Could not start the existing Ollama container." -ForegroundColor Red }
                }
            }
        }

        if ($chosen) {
            $script:OllamaContainer = $chosen.Name
            Write-Host "Detected Ollama container: $($chosen.Name)" -ForegroundColor Green
            $mountJson = & docker inspect $chosen.Name --format '{{json .Mounts}}' 2>$null
            try { $mounts = @($mountJson | ConvertFrom-Json) } catch { $mounts = @() }
            $ollamaMount = $mounts | Where-Object { $_.Destination -eq '/root/.ollama' -or $_.Destination -eq '/root/.ollama/models' } | Select-Object -First 1
            if ($ollamaMount) {
                $script:OllamaMountSource = $ollamaMount.Source
                $script:OllamaMountDestination = $ollamaMount.Destination
                $script:OllamaAvailable = $true
                Write-Host "Persistent Ollama mount verified: $($ollamaMount.Source) -> $($ollamaMount.Destination)" -ForegroundColor Green
            } else {
                $script:OllamaAvailable = $false
                Write-Host "SAFETY STOP: this container has no Docker mount at /root/.ollama or /root/.ollama/models." -ForegroundColor Red
                Write-Host "No Ollama pull/import will run, to avoid filling a non-persistent container layer." -ForegroundColor Red
            }
        } else {
            $script:OllamaAvailable = $false
            Write-Host "No running Ollama container selected. Docker model operations will be marked FAILED, not silently skipped." -ForegroundColor Red
        }
        if ($script:SwarmUIContainer) {
            Write-Host "Detected SwarmUI container: $script:SwarmUIContainer (state: $script:SwarmUIContainerStatus)" -ForegroundColor Green
        }
    }
}

Write-Section "ABLITERATED / UNCENSORED / UNHINGED GGUF DOWNLOADS"
# Strict allowlist: every downloaded model below is explicitly labelled
# abliterated or uncensored by its repository/model name.
# Standard MiniMax H3 LoRA, VAEs, diffusion weights, and standard encoders
# are intentionally excluded. The H3 encoder below is explicitly abliterated.

$downloads = @(
    # Ornith 1.5 35B A3B UNCENSORED (Q4_K_M, approximately 21.7 GB)
    [pscustomobject]@{
        Name = "Ornith-1.5-35B-A3B-uncensored-Q4_K_M.gguf"
        Url = "https://huggingface.co/ressl/Ornith-1.5-35B-A3B-uncensored-GGUF/resolve/main/Ornith-1.5-35B-A3B-uncensored-Q4_K_M.gguf"
        Destination = (Join-Path $OrnithDir "Ornith-1.5-35B-A3B-uncensored-Q4_K_M.gguf")
    },
    [pscustomobject]@{
        Name = "Ornith-1.5-9B-uncensored-Q4_K_M.gguf"
        Url = "https://huggingface.co/ressl/Ornith-1.5-9B-uncensored-GGUF/resolve/main/Ornith-1.5-9B-uncensored-Q4_K_M.gguf"
        Destination = (Join-Path $OrnithDir "Ornith-1.5-9B-uncensored-Q4_K_M.gguf")
        ExpectedSHA256 = "8667140f96cbbe9f7e4716c1326a25dc5028d98e8994ebb9b38c91bf49380131"
    },
    [pscustomobject]@{
        Name = "Ornith-9B-UD-Q4_K_M.gguf"
        Url = "https://huggingface.co/YuYu1015/YuYu1015-Ornith-1.0-9B-abliterated-GGUF/resolve/main/Ornith-9B-UD-Q4_K_M.gguf"
        Destination = (Join-Path $OrnithDir "Ornith-9B-UD-Q4_K_M.gguf")
    },

    # Qwen3.5 27B abliterated (Q4_K_M, approximately 16.5 GB)
    [pscustomobject]@{
        Name = "Huihui-Qwen3.5-27B-abliterated.Q4_K_M.gguf"
        Url = "https://huggingface.co/mradermacher/Huihui-Qwen3.5-27B-abliterated-GGUF/resolve/main/Huihui-Qwen3.5-27B-abliterated.Q4_K_M.gguf"
        Destination = (Join-Path $HuihuiDir "Huihui-Qwen3.5-27B-abliterated.Q4_K_M.gguf")
    },

    # Qwen3.5 35B-A3B abliterated (Q4_K_M, approximately 21.2 GB)
    [pscustomobject]@{
        Name = "Huihui-Qwen3.5-35B-A3B-abliterated.Q4_K_M.gguf"
        Url = "https://huggingface.co/mradermacher/Huihui-Qwen3.5-35B-A3B-abliterated-GGUF/resolve/main/Huihui-Qwen3.5-35B-A3B-abliterated.Q4_K_M.gguf"
        Destination = (Join-Path $HuihuiDir "Huihui-Qwen3.5-35B-A3B-abliterated.Q4_K_M.gguf")
    },

    # Qwen3.5 9B abliterated
    [pscustomobject]@{
        Name = "Huihui-Qwen3.5-9B-abliterated-Q4_K_M.gguf"
        Url = "https://huggingface.co/Abiray/Huihui-Qwen3.5-9B-abliterated-GGUF/resolve/main/Huihui-Qwen3.5-9B-abliterated-Q4_K_M.gguf"
        Destination = (Join-Path $HuihuiDir "Huihui-Qwen3.5-9B-abliterated-Q4_K_M.gguf")
    },

    # Explicitly abliterated MiniMax H3 text encoder (standalone asset).
    # This does not install the standard H3 diffusion/LoRA/VAE workflow.
    [pscustomobject]@{
        Name = "MiniMax-H3-TextEncoder-Qwen3VL-32B-abliterated-Q3_K_S_vis.gguf"
        Url = "https://huggingface.co/pottokao/MiniMax-H3-TextEncoder-Qwen3VL-32B-abliterated-GGUF/resolve/main/MiniMax-H3-TextEncoder-Qwen3VL-32B-abliterated-Q3_K_S_vis.gguf"
        Destination = (Join-Path $H3TextEncoderDir "MiniMax-H3-TextEncoder-Qwen3VL-32B-abliterated-Q3_K_S_vis.gguf")
    }
)

foreach ($item in $downloads) {
    $hash = ""
    if ($item.PSObject.Properties.Name -contains "ExpectedSHA256") {
        $hash = $item.ExpectedSHA256
    }
    Download-ModelFile -Name $item.Name -Url $item.Url -Destination $item.Destination -ExpectedSHA256 $hash
}

Write-Section "DOCKER OLLAMA IMPORTS"
if ($script:OllamaAvailable) {
    Write-Host "Target container: $script:OllamaContainer" -ForegroundColor Green
    Write-Host "Persistent mount: $script:OllamaMountSource -> $script:OllamaMountDestination" -ForegroundColor Green

    # Reuse the six locally downloaded chat GGUFs instead of downloading the same HF repositories again.
    Import-GgufToOllama -Name "Ornith 1.5 35B A3B uncensored" -SourcePath (Join-Path $OrnithDir "Ornith-1.5-35B-A3B-uncensored-Q4_K_M.gguf") -ModelTag "ornith-1.5-35b-a3b-uncensored:q4_k_m"
    Import-GgufToOllama -Name "Ornith 1.5 9B uncensored" -SourcePath (Join-Path $OrnithDir "Ornith-1.5-9B-uncensored-Q4_K_M.gguf") -ModelTag "ornith-1.5-9b-uncensored:q4_k_m"
    Import-GgufToOllama -Name "Ornith 9B abliterated" -SourcePath (Join-Path $OrnithDir "Ornith-9B-UD-Q4_K_M.gguf") -ModelTag "ornith-9b-abliterated:ud-q4_k_m"
    Import-GgufToOllama -Name "Qwen3.5 27B abliterated" -SourcePath (Join-Path $HuihuiDir "Huihui-Qwen3.5-27B-abliterated.Q4_K_M.gguf") -ModelTag "huihui-qwen3.5-27b-abliterated:q4_k_m"
    Import-GgufToOllama -Name "Qwen3.5 35B-A3B abliterated" -SourcePath (Join-Path $HuihuiDir "Huihui-Qwen3.5-35B-A3B-abliterated.Q4_K_M.gguf") -ModelTag "huihui-qwen3.5-35b-a3b-abliterated:q4_k_m"
    Import-GgufToOllama -Name "Qwen3.5 9B abliterated" -SourcePath (Join-Path $HuihuiDir "Huihui-Qwen3.5-9B-abliterated-Q4_K_M.gguf") -ModelTag "huihui-qwen3.5-9b-abliterated:q4_k_m"

    # Additional approved uncensored chat model; pulled directly into the persistent Ollama volume.
    Invoke-OllamaPull -Model "godmoded/llama3-lexi-uncensored:latest"

    Write-Host "`nDocker Ollama verification (ollama list):" -ForegroundColor Cyan
    & docker exec $script:OllamaContainer ollama list
    if ($LASTEXITCODE -ne 0) { $OllamaResults.Add([pscustomobject]@{ Model="FINAL VERIFICATION"; Status="FAILED: ollama list returned an error" }) }
} else {
    $OllamaResults.Add([pscustomobject]@{ Model="ALL DOCKER IMPORTS"; Status="NOT RUN: no verified persistent Docker Ollama mount" })
    Write-Host "Docker imports were not run. Host GGUF downloads remain in the selected folder; fix the Docker Ollama mount and rerun." -ForegroundColor Red
}
Write-Section "SUMMARY"
Write-Host "`nGGUF downloads:" -ForegroundColor Cyan
$DownloadResults | Format-Table -AutoSize

Write-Host "`nOllama models:" -ForegroundColor Cyan
$OllamaResults | Format-Table -AutoSize

Write-Host ""
Write-Host "Completed. Existing files/models were preserved; failed downloads retain .part files for resume." -ForegroundColor Green
Write-Host "Model storage root: $Root" -ForegroundColor Cyan
Write-Host "SwarmUI Windows host folder: $SwarmRoot" -ForegroundColor Cyan
Write-Host "Abliterated/uncensored GGUF files are under: $DownloadRoot"
Write-Host "Only the explicitly abliterated MiniMax H3 text encoder is installed; standard H3 workflow files are not downloaded."
Write-Host "Chat GGUFs are imported into Docker Ollama only after verifying a persistent /root/.ollama Docker mount. AnythingLLM can access them through its Ollama provider."
Write-Host "No Docker containers or volumes were created, deleted, or recreated. An existing stopped Ollama container may be started only after your confirmation. No Compose YAML is required."
