#Requires -Version 7.0

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false
. (Join-Path $PSScriptRoot "../scripts/Studio-PinnedDependencies.ps1")

function Invoke-TestGit {
    param([string]$Repository, [string[]]$Arguments)
    $output = & git -C $Repository @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Test Git command failed in ${Repository}: $Arguments" }
    $output
}

function Add-TestCommit {
    param([string]$Repository, [string]$Contents)
    Set-Content -LiteralPath (Join-Path $Repository "source.txt") -Value $Contents
    Invoke-TestGit $Repository @("add", ".")
    Invoke-TestGit $Repository @("-c", "user.name=Studio Test", "-c", "user.email=studio@example.test",
        "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", $Contents)
    Invoke-TestGit $Repository @("rev-parse", "HEAD")
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$ExpectedMessage)
    try { & $Action | Out-Null }
    catch {
        if ($_.Exception.Message.Contains($ExpectedMessage)) { return }
        throw
    }
    throw "Expected failure: $ExpectedMessage"
}

function Get-PinnedTemporaryRoots {
    Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter "studio-pinned-common-*" |
        Select-Object -ExpandProperty FullName
}

function Assert-NoPinnedWorktrees {
    foreach ($library in $repositories.Keys) {
        $registered = @(Invoke-TestGit $repositories[$library] @("worktree", "list", "--porcelain") |
            Where-Object { $_.StartsWith("worktree ") })
        if ($registered.Count -ne 1) { throw "Temporary worktree still registered for $library." }
        if ((Invoke-TestGit $repositories[$library] @("rev-parse", "HEAD")) -cne $heads[$library] -or
            (Invoke-TestGit $repositories[$library] @("branch", "--show-current")) -cne "main" -or
            @(Invoke-TestGit $repositories[$library] @("status", "--porcelain")).Count -ne 0) {
            throw "The original checkout changed for $library."
        }
    }
    $leftovers = @(Get-PinnedTemporaryRoots | Where-Object { $_ -notin $initialTemporaryRoots })
    if ($leftovers.Count -gt 0) { throw "Temporary directories still exist: $leftovers" }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("studio deployment test " + [guid]::NewGuid().ToString("N"))
$initialTemporaryRoots = @(Get-PinnedTemporaryRoots)
New-Item -ItemType Directory -Path $root | Out-Null
try {
    $repositories = [ordered]@{}
    $heads = @{}
    $pins = [ordered]@{}
    foreach ($library in @("Common.Diagnostics", "Common.Messaging", "Common.Registration", "Common.Secrets", "Common.Storage", "Common.Security")) {
        $repository = Join-Path $root "Common/$library"
        New-Item -ItemType Directory -Path $repository | Out-Null
        Invoke-TestGit $repository @("init", "--quiet", "-b", "main")
        Invoke-TestGit $repository @("config", "core.longpaths", "false")
        $repositories[$library] = $repository
        $pins[$library] = Add-TestCommit $repository "reviewed source"
        $heads[$library] = Add-TestCommit $repository "later main source"
    }

    $studio = Join-Path $root "Aegis.Studio"
    New-Item -ItemType Directory -Path $studio | Out-Null
    $manifest = Join-Path $studio "security-baseline.json"
    @{ commonLibraries = $pins } | ConvertTo-Json | Set-Content -LiteralPath $manifest
    Set-Content -LiteralPath (Join-Path $studio "Aegis.Studio.slnx") -Value (
        '<Solution><Project Path="Studio.csproj"/><Project Path="../Common/Common.Security/Common.Security.csproj"/></Solution>'
    )

    $dependencies = New-StudioPinnedDependencies -ProjectsRoot $root -StudioPath $studio
    try {
        Assert-StudioSourceBaseline -ManifestPath $manifest -CommonRoot $dependencies.CommonRoot
        [xml]$solution = Get-Content -LiteralPath $dependencies.Solution -Raw
        $projectPaths = @($solution.SelectNodes("//Project") | ForEach-Object { $_.GetAttribute("Path") })
        if ((Join-Path $studio "Studio.csproj") -cnotin $projectPaths -or
            (Join-Path $dependencies.CommonRoot "Common.Security/Common.Security.csproj") -cnotin $projectPaths) {
            throw "The generated solution does not reference the Studio source and the pinned Common source."
        }

        $securityCheckout = Join-Path $dependencies.CommonRoot "Common.Security"
        $wrongPins = Read-StudioSourceBaseline -ManifestPath $manifest
        $wrongPins["Common.Security"] = $heads["Common.Security"]
        $wrongManifest = Join-Path $root "wrong-revision.json"
        @{ commonLibraries = $wrongPins } | ConvertTo-Json | Set-Content -LiteralPath $wrongManifest
        Assert-Throws { Assert-StudioSourceBaseline $wrongManifest $dependencies.CommonRoot } "Common.Security: source revision does not match"

        Set-Content -LiteralPath (Join-Path $securityCheckout "untracked.txt") -Value "untracked source"
        Assert-StudioSourceBaseline -ManifestPath $manifest -CommonRoot $dependencies.CommonRoot
        Set-Content -LiteralPath (Join-Path $securityCheckout "source.txt") -Value "modified tracked source"
        Assert-Throws { Assert-StudioSourceBaseline $manifest $dependencies.CommonRoot } "Common.Security: tracked source changes"
        Invoke-TestGit $securityCheckout @("add", "source.txt")
        Assert-Throws { Assert-StudioSourceBaseline $manifest $dependencies.CommonRoot } "Common.Security: tracked source changes"
        Invoke-TestGit $securityCheckout @("reset", "--hard", "--quiet")

        Rename-Item -LiteralPath (Join-Path $securityCheckout ".git") -NewName "disabled-git"
        try {
            Assert-Throws { Assert-StudioSourceBaseline $manifest $dependencies.CommonRoot } "Common.Security: required source checkout is unavailable"
        }
        finally { Rename-Item -LiteralPath (Join-Path $securityCheckout "disabled-git") -NewName ".git" }
    }
    finally { Remove-StudioPinnedDependencies -Dependencies $dependencies }
    Assert-NoPinnedWorktrees

    $incompletePins = Read-StudioSourceBaseline -ManifestPath $manifest
    $incompletePins.Remove("Common.Security")
    @{ commonLibraries = $incompletePins } | ConvertTo-Json | Set-Content -LiteralPath $manifest
    Assert-Throws { New-StudioPinnedDependencies $root $studio } "dependency manifest is incomplete"
    $wrongPins["Common.Security"] = "f" * 40
    @{ commonLibraries = $wrongPins } | ConvertTo-Json | Set-Content -LiteralPath $manifest
    Assert-Throws { New-StudioPinnedDependencies $root $studio } "approved pin is not merged in authoritative main: Common.Security"
    Assert-NoPinnedWorktrees
    @{ commonLibraries = $pins } | ConvertTo-Json | Set-Content -LiteralPath $manifest

    Invoke-TestGit $studio @("init", "--quiet", "-b", "main")
    $studioHead = Add-TestCommit $studio "Studio main source"
    foreach ($repository in @($repositories.Values) + @($studio)) {
        $bare = "$repository.git"
        Invoke-TestGit $root @("clone", "--quiet", "--bare", $repository, $bare)
        Invoke-TestGit $repository @("remote", "add", "origin", $bare)
    }

    # Run the real Studio entry point with local Git and controlled build/deploy commands.
    $entryDirectory = Join-Path $root "scripts"
    New-Item -ItemType Directory -Path $entryDirectory | Out-Null
    foreach ($file in @("Build-Deploy-Studio-Kratos.ps1", "Studio-PinnedDependencies.ps1", "Deploy-Kratos-Server.sh")) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot "../scripts/$file") -Destination $entryDirectory
    }
    Set-Content -LiteralPath (Join-Path $entryDirectory "Deploy-Kratos.ps1") -Value @'
param($Applications, $ProjectsRoot, $CommonRoot, $StudioDemoCutoverDirectory, $HostName, $UserName,
    $SkipAuthoritativeBuild, $SkipPublishBuild, $KeepLocalBundle, $KeepRemoteBundle)
$DeployAttempts.Add($CommonRoot)
if ($Applications -ne "studio" -or -not (Test-Path -LiteralPath (Join-Path $CommonRoot "Common.Security/.git"))) {
    throw "Stub deployment did not receive verified worktrees."
}
# Reproduce deep publish outputs that Git for Windows cannot delete by default.
$securityCheckout = Join-Path $CommonRoot "Common.Security"
$publishOutput = [IO.Path]::Combine($securityCheckout, "bin", ("a" * 100), ("b" * 100))
[IO.Directory]::CreateDirectory($publishOutput) | Out-Null
[IO.File]::WriteAllText([IO.Path]::Combine($publishOutput, "published.txt"), "Generated Studio publish output")
if ($FailDeployment) { throw "Simulated deployment failure" }
'@
    function dotnet {
        $global:LASTEXITCODE = 0
        if ($args[0] -eq "--version") { return "10.0.100" }
        if ($args[0] -in @("restore", "build", "test") -and -not ($args -like "-p:CommonRoot=*")) {
            throw "Studio build did not receive verified worktrees."
        }
    }
    $entryPoint = Join-Path $entryDirectory "Build-Deploy-Studio-Kratos.ps1"
    $script:DeployAttempts = [Collections.Generic.List[string]]::new()
    $script:FailDeployment = $false
    & $entryPoint -Root $root -ExpectedStudioCommit $studioHead
    Assert-NoPinnedWorktrees
    $script:FailDeployment = $true
    Assert-Throws { & $entryPoint -Root $root -ExpectedStudioCommit $studioHead } "Simulated deployment failure"
    Assert-NoPinnedWorktrees
    if ($script:DeployAttempts.Count -ne 2) { throw "Expected two simulated deployment attempts." }
    foreach ($path in $script:DeployAttempts) {
        if (Test-Path -LiteralPath $path) { throw "Deployment left temporary worktrees at $path." }
    }
    Write-Host "Studio baseline verification and worktree cleanup tests passed."
}
finally {
    # Remove only this test's uniquely named fixture directory.
    $resolved = (Resolve-Path -LiteralPath $root).ProviderPath
    $tempPath = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ((Split-Path -Parent $resolved) -eq [IO.Path]::TrimEndingDirectorySeparator($tempPath) -and
        (Split-Path -Leaf $resolved) -match '^studio deployment test [a-f0-9]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
