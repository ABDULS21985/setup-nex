#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$NexVersion = if ($env:NEX_VERSION) { $env:NEX_VERSION } else { "latest" }
$BaseUrl = if ($env:BASE_URL) { $env:BASE_URL.TrimEnd("/") } else { "https://veyndnex.com/downloads" }
$VerifyChecksum = if ($env:VERIFY_CHECKSUM) { $env:VERIFY_CHECKSUM.ToLowerInvariant() } else { "true" }
$AddToPath = if ($env:ADD_TO_PATH) { $env:ADD_TO_PATH.ToLowerInvariant() } else { "true" }
$FallbackVersion = "0.9.0-beta.1"

function Write-Log {
    param([string]$Message)
    Write-Host "[setup-nex] $Message"
}

$TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("setup-nex-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $TmpDir -Force | Out-Null

try {
    $ResolvedVersion = ""
    $ReleaseUrl = ""

    if ([string]::IsNullOrWhiteSpace($NexVersion) -or $NexVersion -eq "latest") {
        $ReleaseUrl = "$BaseUrl/latest"
        $LatestUrl = "$ReleaseUrl/latest.json"
        Write-Log "Resolving latest version from $LatestUrl..."
        try {
            $LatestMeta = Invoke-RestMethod -Uri $LatestUrl -UseBasicParsing
            if ($LatestMeta -and $LatestMeta.version) {
                $ResolvedVersion = ([string]$LatestMeta.version).Trim().TrimStart("v")
            }
        } catch {
            Write-Log "Warning: could not fetch or parse latest.json; falling back to $FallbackVersion."
        }
        if ([string]::IsNullOrWhiteSpace($ResolvedVersion)) {
            $ResolvedVersion = $FallbackVersion
        }
    } else {
        $ResolvedVersion = $NexVersion.Trim().TrimStart("v")
        if ([string]::IsNullOrWhiteSpace($ResolvedVersion)) {
            throw "Invalid NEX_VERSION='$NexVersion'."
        }
        $ReleaseUrl = "$BaseUrl/v$ResolvedVersion"
    }

    $CandidateNames = @(
        "nex-engine_windows_amd64.zip",
        "nex-$ResolvedVersion-windows-amd64.zip"
    )
    $CandidateBases = @($ReleaseUrl)
    if ($ReleaseUrl -eq "$BaseUrl/latest") {
        $CandidateBases += "$BaseUrl/v$ResolvedVersion"
        $CandidateBases += "$BaseUrl/$ResolvedVersion"
    } else {
        $CandidateBases += "$BaseUrl/$ResolvedVersion"
    }

    $ArchiveName = $null
    $ArchivePath = $null
    $TriedUrls = @()
    foreach ($Base in $CandidateBases) {
        foreach ($Candidate in $CandidateNames) {
            $CandidateUrl = "$Base/$Candidate"
            $CandidatePath = Join-Path $TmpDir $Candidate
            $TriedUrls += $CandidateUrl
            Write-Log "Downloading $CandidateUrl..."
            try {
                Invoke-WebRequest -Uri $CandidateUrl -OutFile $CandidatePath -UseBasicParsing
                $ArchiveName = $Candidate
                $ArchivePath = $CandidatePath
                $ReleaseUrl = $Base
                break
            } catch {
                continue
            }
        }
        if ($ArchiveName) { break }
    }
    if (-not $ArchiveName) {
        throw "Failed to download Nex Engine Windows archive (tried: $($TriedUrls -join ', '))."
    }

    if ($VerifyChecksum -eq "true") {
        $ChecksumsUrl = "$ReleaseUrl/checksums.txt"
        $ChecksumsPath = Join-Path $TmpDir "checksums.txt"
        Write-Log "Downloading checksums from $ChecksumsUrl..."
        Invoke-WebRequest -Uri $ChecksumsUrl -OutFile $ChecksumsPath -UseBasicParsing

        $ExpectedHash = $null
        foreach ($Line in Get-Content -Path $ChecksumsPath) {
            if ($Line -match '^\s*([0-9a-fA-F]{64})\s+\*?(\./)?(.+?)\s*$') {
                if ($Matches[3] -eq $ArchiveName) {
                    $ExpectedHash = $Matches[1].ToLowerInvariant()
                    break
                }
            }
        }

        if (-not $ExpectedHash) {
            throw "No checksum entry found for '$ArchiveName' in checksums.txt."
        }

        $ActualHash = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($ActualHash -ne $ExpectedHash) {
            throw "SHA-256 checksum mismatch for $ArchiveName! Expected: $ExpectedHash, Actual: $ActualHash"
        }
        Write-Log "SHA-256 checksum verified ($ActualHash)."
    } else {
        Write-Log "Skipping SHA-256 checksum verification (verify-checksum=$VerifyChecksum)."
    }

    $ExtractDir = Join-Path $TmpDir "extract"
    Expand-Archive -Path $ArchivePath -DestinationPath $ExtractDir -Force

    $InstallBase = if ($env:RUNNER_TOOL_CACHE) { $env:RUNNER_TOOL_CACHE } else { Join-Path $HOME ".nex" }
    $InstallDir = Join-Path $InstallBase (Join-Path "nex" (Join-Path $ResolvedVersion "bin"))
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

    $FoundNex = Get-ChildItem -Path $ExtractDir -Filter "nex.exe" -Recurse -File | Select-Object -First 1
    if (-not $FoundNex) {
        throw "Archive $ArchiveName did not contain a 'nex.exe' binary."
    }

    $NexPath = Join-Path $InstallDir "nex.exe"
    Copy-Item -Path $FoundNex.FullName -Destination $NexPath -Force

    $NexdPath = ""
    $FoundNexd = Get-ChildItem -Path $ExtractDir -Filter "nexd.exe" -Recurse -File | Select-Object -First 1
    if ($FoundNexd) {
        $NexdPath = Join-Path $InstallDir "nexd.exe"
        Copy-Item -Path $FoundNexd.FullName -Destination $NexdPath -Force
    }

    if ($AddToPath -eq "true" -and $env:GITHUB_PATH) {
        Add-Content -Path $env:GITHUB_PATH -Value $InstallDir
        Write-Log "Added $InstallDir to GITHUB_PATH."
    }

    if ($env:GITHUB_OUTPUT) {
        Add-Content -Path $env:GITHUB_OUTPUT -Value "version=$ResolvedVersion"
        Add-Content -Path $env:GITHUB_OUTPUT -Value "nex-path=$NexPath"
        Add-Content -Path $env:GITHUB_OUTPUT -Value "nexd-path=$NexdPath"
    }

    Write-Log "Installed Nex Engine $ResolvedVersion to $InstallDir."
} finally {
    if (Test-Path -Path $TmpDir) {
        Remove-Item -Path $TmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
