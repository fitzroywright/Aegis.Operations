#Requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('Windows', 'macOS', 'Linux')][string]$ExpectedPlatform)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$scripts = Join-Path $repo 'scripts'
. (Join-Path $scripts 'PowerShell-Compatibility.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

if (-not $ExpectedPlatform) {
    $ExpectedPlatform = if ([IO.Path]::DirectorySeparatorChar -eq '\') { 'Windows' }
        elseif ((& uname -s) -eq 'Darwin') { 'macOS' }
        else { 'Linux' }
}
Assert-True ((Get-AegisPlatform) -ceq $ExpectedPlatform) "Expected platform $ExpectedPlatform."
$defaultRoot = if ($ExpectedPlatform -eq 'Windows') { 'D:\Projects' } else { Join-Path $HOME 'Projects' }
Assert-True ((Get-AegisDefaultProjectsRoot) -eq $defaultRoot) "Expected default projects root $defaultRoot."

$files = & git -C $repo ls-files --cached --others --exclude-standard
Assert-True ($LASTEXITCODE -eq 0) 'Could not enumerate repository PowerShell files.'
foreach ($file in $files | Where-Object { $_ -match '\.(ps1|psm1|psd1)$' }) {
    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo $file), [ref]$tokens, [ref]$parseErrors)
    Assert-True ($parseErrors.Count -eq 0) "${file}: $($parseErrors -join ', ')"
    $platformVariables = $ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.VariableExpressionAst] -and
            $node.VariablePath.UserPath -match '(?:^|:)(IsWindows|IsLinux|IsMacOS)$'
    }, $true)
    Assert-True ($platformVariables.Count -eq 0) "${file}: use Get-AegisPlatform under StrictMode."
}

# Replace build and network commands. Use the real tar to exercise bundle creation.
function dotnet {
    if ($args[0] -eq 'publish') {
        $output = $args[([array]::IndexOf($args, '--output') + 1)]
        Set-Content -LiteralPath (Join-Path $output 'published.txt') -Value 'test fixture'
    }
    $global:LASTEXITCODE = 0
}

function scp {
    $archive = $args[-2]
    $capture.ArchiveEntries = @(& tar -tzf $archive)
    if ($LASTEXITCODE -ne 0) { throw 'Could not list test archive.' }
    if ($capture.ArchiveEntries -contains './payload/studio-demo-cutover/plan.json') {
        & tar -xzf $archive -C $fixture './payload/studio-demo-cutover/plan.json'
        if ($LASTEXITCODE -ne 0) { throw 'Could not extract test cutover plan.' }
        $capture.PlanBytes = [IO.File]::ReadAllBytes((Join-Path $fixture 'payload/studio-demo-cutover/plan.json'))
    }
    $global:LASTEXITCODE = 0
}

function ssh {
    Assert-True ($args[-2] -eq 'offline.invalid') 'Unexpected SSH target.'
    $capture.RemoteCommand = $args[-1]
    $global:LASTEXITCODE = 0
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('aegis-ps-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixture | Out-Null
try {
    foreach ($relative in @(
        'RequestPortal/RequestPortal.Web/RequestPortal.Web.csproj',
        'Aegis.Cafeteria/Aegis.Cafeteria.Services/Aegis.Cafeteria.Services.csproj',
        'Aegis.Studio/Aegis.Studio.Web/Aegis.Studio.Web.csproj'
    )) {
        $project = Join-Path $fixture $relative
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $project) | Out-Null
        Set-Content -LiteralPath $project -Value '<Project />'
    }

    $deploy = Join-Path $scripts 'Deploy-Kratos.ps1'
    $deployArgs = @{ ProjectsRoot = $fixture; HostName = 'offline.invalid'; SkipAuthoritativeBuild = $true }
    $capture = @{ ArchiveEntries = @(); RemoteCommand = ''; PlanBytes = @() }
    & $deploy @deployArgs -Applications RequestPortal,Cafeteria
    foreach ($app in @('requestportal', 'cafeteria')) {
        Assert-True ($capture.ArchiveEntries -contains "./payload/$app/published.txt") "Missing $app publish payload."
    }
    Assert-True ($capture.RemoteCommand.Contains("--apps 'requestportal,cafeteria'")) 'Incorrect deployment selection.'

    & $deploy @deployArgs -Applications Studio
    Assert-True ($capture.ArchiveEntries -notcontains './Studio-Demo-Cutover.py') 'Standard Studio deployment included the optional Python helper.'

    $studio = Join-Path $fixture 'Aegis.Studio'
    & git -C $studio init --quiet
    Assert-True ($LASTEXITCODE -eq 0) 'Could not initialize Studio fixture.'
    & git -C $studio -c 'user.name=Offline Test' -c 'user.email=offline@example.invalid' -c 'commit.gpgsign=false' commit --allow-empty --quiet -m 'Studio test fixture'
    Assert-True ($LASTEXITCODE -eq 0) 'Could not commit Studio fixture.'
    $commit = & git -C $studio rev-parse HEAD
    Assert-True ($LASTEXITCODE -eq 0) 'Could not read Studio fixture commit.'
    $cutover = Join-Path $fixture 'demo settings'
    New-Item -ItemType Directory -Path $cutover | Out-Null
    $actor = 'Jos' + [char]0x00E9
    foreach ($name in @('appsettings.Demo.json', 'studio-demo.env', 'plan.json')) {
        $path = Join-Path $cutover $name
        [IO.File]::WriteAllText($path, ('{"expectedSourceCommit":"","actorId":"' + $actor + '"}'))
        if ($ExpectedPlatform -ne 'Windows') {
            & chmod 600 $path
            Assert-True ($LASTEXITCODE -eq 0) 'Could not set fixture permissions.'
        }
    }

    & $deploy @deployArgs -Applications Studio -StudioDemoCutoverDirectory $cutover
    Assert-True ($capture.ArchiveEntries -contains './Studio-Demo-Cutover.py') 'Missing required Demo cutover helper.'
    Assert-True ($capture.RemoteCommand.Contains("--apps 'studio' --studio-demo-cutover")) 'Missing Studio-only cutover invocation.'
    Assert-True ($capture.RemoteCommand.Contains('umask 077') -and $capture.RemoteCommand.Contains('tar --no-same-permissions')) 'Remote extraction must apply the owner-only umask.'
    Assert-True ($capture.PlanBytes[0] -eq 0x7B) 'Expected UTF-8 JSON without a BOM.'
    $plan = [Text.Encoding]::UTF8.GetString($capture.PlanBytes) | ConvertFrom-Json
    Assert-True ($plan.expectedSourceCommit -eq $commit -and $plan.actorId -ceq $actor) 'Studio plan lost source commit or non-ASCII data.'

    if ($ExpectedPlatform -ne 'Windows') {
        & chmod 640 (Join-Path $cutover 'studio-demo.env')
        Assert-True ($LASTEXITCODE -eq 0) 'Could not make the fixture group-readable.'
        $capture.RemoteCommand = ''
        try {
            & $deploy @deployArgs -Applications Studio -StudioDemoCutoverDirectory $cutover
            throw 'Group-readable cutover input was accepted.'
        }
        catch {
            if ($_.Exception.Message -ne 'Demo cutover inputs must be owner-only.') { throw }
        }
        Assert-True (-not $capture.RemoteCommand) 'Unsafe input reached the deployment command.'
    }

    try {
        & (Join-Path $scripts 'Build-Deploy-RequestPortalBridge-Kratos.ps1')
        throw 'Bridge accepted a missing HTTPS origin.'
    }
    catch {
        if ($_.Exception.Message -notlike 'BridgeBaseUrl must be an absolute HTTPS origin*') { throw }
    }
}
finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force
}

Write-Host "PowerShell $($PSVersionTable.PSVersion) compatibility checks passed on $ExpectedPlatform."
