# Build complete Studio bundles from the reviewed manifest without changing shared checkouts.
Set-StrictMode -Version Latest

function Read-StudioSourceBaseline {
    param([Parameter(Mandatory)][string]$ManifestPath)

    $json = Get-Content -LiteralPath $ManifestPath -Raw -ErrorAction Stop
    $manifest = [System.Text.Json.JsonDocument]::Parse([string]$json, [System.Text.Json.JsonDocumentOptions]::new())
    try {
        $required = @("Common.Diagnostics", "Common.Messaging", "Common.Registration", "Common.Secrets", "Common.Security", "Common.Storage")
        $libraries = [System.Text.Json.JsonElement]::new()
        if ($manifest.RootElement.ValueKind -ne "Object" -or
            -not $manifest.RootElement.TryGetProperty("commonLibraries", [ref]$libraries) -or
            $libraries.ValueKind -ne "Object") {
            throw "Studio dependency manifest is incomplete."
        }

        $pins = [ordered]@{}
        foreach ($entry in $libraries.EnumerateObject()) {
            if ($entry.Name -cnotin $required -or $pins.Contains($entry.Name) -or
                $entry.Value.ValueKind -ne "String" -or $entry.Value.GetString() -cnotmatch '\A[a-f0-9]{40}\z') {
                throw "Invalid pinned dependency: $($entry.Name)"
            }
            $pins.Add($entry.Name, $entry.Value.GetString())
        }
        if ($pins.Count -ne $required.Count) { throw "Studio dependency manifest is incomplete." }
        return $pins
    }
    finally { $manifest.Dispose() }
}

function Assert-StudioSourceBaseline {
    param(
        [Parameter(Mandatory)][string]$ManifestPath,
        [Parameter(Mandatory)][string]$CommonRoot
    )

    $ErrorActionPreference = "Stop"
    $PSNativeCommandUseErrorActionPreference = $false
    $pins = Read-StudioSourceBaseline -ManifestPath $ManifestPath
    $failures = [Collections.Generic.List[string]]::new()
    foreach ($entry in $Pins.GetEnumerator()) {
        $repository = Join-Path $CommonRoot $entry.Key
        if (-not (Test-Path -LiteralPath (Join-Path $repository ".git"))) {
            $failures.Add("$($entry.Key): required source checkout is unavailable")
            continue
        }

        $actual = (& git -C $repository rev-parse HEAD) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            $failures.Add("$($entry.Key): required source checkout is unavailable")
            continue
        }
        $dirty = (& git -c core.longpaths=true -C $repository status --porcelain --untracked-files=no) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            $failures.Add("$($entry.Key): required source checkout is unavailable")
            continue
        }
        if ($actual.Trim() -cne $entry.Value) {
            $failures.Add("$($entry.Key): source revision does not match the release manifest")
        }
        if ($dirty.Trim()) {
            $failures.Add("$($entry.Key): tracked source changes have not been committed")
        }
    }

    if ($failures.Count -gt 0) {
        throw "Studio source pins failed verification.`n$($failures -join "`n")"
    }
    Write-Host "Shared source revisions match the candidate release manifest."
}

function New-StudioPinnedSolution {
    param([Parameter(Mandatory)][string]$StudioPath, [Parameter(Mandatory)][string]$CommonRoot, [Parameter(Mandatory)][string]$Output)
    [xml]$solution = Get-Content -LiteralPath (Join-Path $StudioPath "Aegis.Studio.slnx") -Raw
    foreach ($project in $solution.SelectNodes("//Project")) {
        $relative = $project.GetAttribute("Path").Replace('\', '/')
        $resolved = if ($relative.StartsWith("../Common/", [StringComparison]::Ordinal)) {
            Join-Path $CommonRoot $relative.Substring(10)
        } else { Join-Path $StudioPath $relative }
        $project.SetAttribute("Path", [IO.Path]::GetFullPath($resolved))
    }
    $solution.Save($Output)
}

function Remove-StudioPinnedDependencies {
    param([Parameter(Mandatory)]$Dependencies)
    $PSNativeCommandUseErrorActionPreference = $false
    foreach ($entry in $Dependencies.Worktrees) {
        # Windows publish outputs can exceed the default Git for Windows path limit.
        & git -c core.longpaths=true -C $entry.Repository worktree remove --force $entry.Path | Out-Host
        if ($LASTEXITCODE -ne 0) { Write-Warning "Could not clean generated pinned worktree: $($entry.Path)" }
    }
    if (Test-Path -LiteralPath $Dependencies.Solution) { Remove-Item -LiteralPath $Dependencies.Solution }
    if (Test-Path -LiteralPath $Dependencies.CommonRoot) {
        if (@(Get-ChildItem -LiteralPath $Dependencies.CommonRoot -Force).Count -eq 0) {
            Remove-Item -LiteralPath $Dependencies.CommonRoot
        }
    }
}

function New-StudioPinnedDependencies {
    param([Parameter(Mandatory)][string]$ProjectsRoot, [Parameter(Mandatory)][string]$StudioPath)
    $ErrorActionPreference = "Stop"
    $PSNativeCommandUseErrorActionPreference = $false
    $manifestPath = Join-Path $StudioPath "security-baseline.json"
    $pins = Read-StudioSourceBaseline -ManifestPath $manifestPath
    $commonRoot = Join-Path ([IO.Path]::GetTempPath()) ("studio-pinned-common-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $commonRoot | Out-Null
    $worktrees = [Collections.Generic.List[object]]::new()
    $result = [pscustomobject]@{ CommonRoot = $commonRoot; Worktrees = $worktrees; Solution = (Join-Path $commonRoot "Studio.Verified.slnx") }
    try {
        foreach ($entry in $pins.GetEnumerator()) {
            $repository = Join-Path (Join-Path $ProjectsRoot "Common") $entry.Key
            # The outer deployer has already synchronized clean authoritative main.
            # Unmerged coordinated source is never a deployable dependency.
            & git -C $repository merge-base --is-ancestor $entry.Value HEAD
            if ($LASTEXITCODE -ne 0) { throw "The approved pin is not merged in authoritative main: $($entry.Key)" }
            $path = Join-Path $commonRoot $entry.Key
            & git -c core.longpaths=true -C $repository worktree add --detach $path $entry.Value | Out-Host
            $addExitCode = $LASTEXITCODE
            # A failed checkout hook can leave the new worktree registered.
            if ($addExitCode -eq 0 -or (Test-Path -LiteralPath (Join-Path $path ".git"))) {
                $worktrees.Add([pscustomobject]@{ Repository = $repository; Path = $path })
            }
            if ($addExitCode -ne 0) { throw "Could not prepare pinned dependency: $($entry.Key)" }
        }
        Assert-StudioSourceBaseline -ManifestPath $manifestPath -CommonRoot $commonRoot
        New-StudioPinnedSolution -StudioPath $StudioPath -CommonRoot $commonRoot -Output $result.Solution
        return $result
    }
    catch {
        Remove-StudioPinnedDependencies -Dependencies $result
        throw
    }
}
