#requires -Version 7.4
[CmdletBinding()]
param(
    [string]$Plugin,
    [ValidateSet('stable','beta')][string]$Channel,
    [string]$Repository,
    [string]$SourceRoot,
    [string]$DalamudPath,
    [string]$NotesFile,
    [string]$GitHubCli,
    [switch]$PrepareOnly
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force -DisableNameChecking
if (-not $Plugin) {
    $plugins = Get-Content -LiteralPath (Join-Path $root 'plugins.json') -Raw | ConvertFrom-Json -AsHashtable
    $choices = @($plugins.Keys)
    for ($i = 0; $i -lt $choices.Count; $i++) {
        Write-Host "$($i + 1). $($plugins[$choices[$i]].title)"
    }
    $selection = Read-Host 'Plugin number [1]'
    if (-not $selection) { $selection = '1' }
    if ($selection -notmatch '^[1-9][0-9]*$' -or [int]$selection -gt $choices.Count) { throw 'Choose a listed plugin.' }
    $Plugin = $choices[[int]$selection - 1]
}
if (-not $Channel) {
    $Channel = Read-Host 'Channel [stable]'
    if (-not $Channel) { $Channel = 'stable' }
}
$Channel = $Channel.ToLowerInvariant()
if ($Channel -notin @('stable','beta')) { throw 'Choose stable or beta.' }

$spec = Get-PluginSpec $Plugin
if (-not $SourceRoot) { $SourceRoot = Join-Path $root $spec.workspace }
$source = (Resolve-Path -LiteralPath $SourceRoot).Path
$project = Join-Path $source $spec.project
[xml]$definition = Get-Content -LiteralPath $project -Raw
$declaredVersion = $definition.SelectSingleNode('/Project/PropertyGroup/Version[not(@Condition)]')
if (-not $declaredVersion) { throw "Declare the source version in $project." }

$index = Read-RepositoryIndex (Get-Content -LiteralPath (Join-Path $root 'repo.json') -Raw)
$releases = @()
if (-not $PrepareOnly) {
    $null = Initialize-GitHubCli $GitHubCli
    if (-not $Repository) {
        $origin = git -C $root remote get-url origin 2>$null
        if ($origin -match '^(?:https://github\.com/|git@github\.com:)([a-zA-Z0-9-]+/MidnightSecrets-Plugins)(?:\.git)?$') {
            $Repository = $Matches[1]
        }
    }
    $remote = Get-DistributionRepository $Repository
    $Repository = $remote.full_name
    $branch = $remote.default_branch
    $index = (Read-GitHubIndex $Repository $branch).Entries
    $pages = Invoke-Gh api --hostname github.com --paginate --slurp "repos/$Repository/releases?per_page=100" | ConvertFrom-Json -NoEnumerate
    $releases = @(foreach ($page in $pages) { $page })
}
$version = Get-NextPluginVersion $index $Plugin ([version]$declaredVersion.InnerText) @($releases.tag_name)
$identity = Get-ReleaseIdentity $Plugin $Channel $version
$api = if ($Channel -eq 'beta' -and $spec.betaApi) { [int]$spec.betaApi } else { [int]$spec.api }

if (-not $DalamudPath) { $DalamudPath = $env:DALAMUD_HOME }
if (-not $DalamudPath) {
    $subWorkspace = Join-Path $root ((Get-PluginSpec 'MidnightSecretsSubmarines').workspace)
    $locations = @(
        (Join-Path $env:APPDATA 'XIVLauncher/addon/Hooks'),
        (Join-Path $subWorkspace 'artifacts')
    )
    $installed = foreach ($location in $locations) {
        foreach ($folder in Get-ChildItem -LiteralPath $location -Directory -ErrorAction SilentlyContinue) {
            $file = Join-Path $folder.FullName 'Dalamud.dll'
            if (-not [IO.File]::Exists($file)) { continue }
            $hostVersion = [Reflection.AssemblyName]::GetAssemblyName($file).Version
            if ($hostVersion.Major -eq $api) { [pscustomobject]@{ Path = $folder.FullName; Version = $hostVersion } }
        }
    }
    $DalamudPath = ($installed | Sort-Object Version -Descending | Select-Object -First 1).Path
}
if (-not $DalamudPath) { throw "Install Dalamud API $api with XIVLauncher, or pass its SDK directory as -DalamudPath." }
$sdk = (Resolve-Path -LiteralPath $DalamudPath).Path
$hostVersion = [Reflection.AssemblyName]::GetAssemblyName((Join-Path $sdk 'Dalamud.dll')).Version
if ($hostVersion.Major -ne $api) { throw "Selected Dalamud API $($hostVersion.Major), expected $api." }

$work = New-Item -ItemType Directory -Force -Path (Join-Path $root "artifacts/$($identity.Tag)-$([guid]::NewGuid().ToString('N'))")
$archive = Join-Path $work.FullName $identity.Asset
$notes = Join-Path $work.FullName 'changelog.md'
$proof = Join-Path $work.FullName 'release-proof.json'
$sourceNotes = if ($NotesFile) { (Get-Content -LiteralPath $NotesFile -Raw).Trim() }
if (-not $sourceNotes) {
    $sourceNotes = "Built and verified $($spec.title) for Dalamud API $api."
    if (-not @($index | Where-Object InternalName -CEQ $Plugin).Count) {
        $sourceNotes = "First $Channel release through the Midnight Secrets Dalamud repository. $sourceNotes"
    }
}
$notesText = "## $($spec.title) $version ($Channel)", '', $sourceNotes, '' -join [Environment]::NewLine
[IO.File]::WriteAllText($notes, $notesText)

Write-Host "Building $($spec.title) $version ($Channel) against Dalamud $hostVersion."
$oldSdk = $env:DALAMUD_HOME
Push-Location -LiteralPath $source
try {
    $env:DALAMUD_HOME = $sdk
    $buildArgs = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',(Join-Path $source $spec.build),
        '-ReleaseArchivePath',$archive,'-ReleaseVersion',$version)
    powershell.exe @buildArgs | Tee-Object -FilePath (Join-Path $work.FullName 'build.log')
    if ($LASTEXITCODE -ne 0) { throw 'The build failed. No GitHub draft was created.' }
} finally {
    $env:DALAMUD_HOME = $oldSdk
    Pop-Location
}
$package = Test-ReleasePackage $archive $identity
[ordered]@{
    InternalName = $Plugin
    Channel = $Channel
    Version = $version
    Configuration = 'Release'
    DalamudVersion = $hostVersion.ToString()
    Asset = $identity.Asset
    Bytes = $package.Bytes
    PayloadBytes = $package.PayloadBytes
    Sha256 = $package.Sha256
} | ConvertTo-Json | Set-Content -LiteralPath $proof -Encoding utf8

if ($PrepareOnly) {
    Write-Host "Verified package and changelog at $($work.FullName)"
    return
}

$uploadArgs = @('release','create',$identity.Tag,$archive,$proof,'--repo',$Repository,'--target',$branch,'--draft',
    '--title',"$($spec.title) $version ($Channel)",'--notes-file',$notes)
if ($Channel -eq 'beta') { $uploadArgs += '--prerelease' }
Invoke-Gh @uploadArgs | Write-Host
$pages = Invoke-Gh api --hostname github.com --paginate --slurp "repos/$Repository/releases?per_page=100" | ConvertFrom-Json -NoEnumerate
$matching = @(foreach ($page in $pages) { $page | Where-Object tag_name -CEQ $identity.Tag })
if ($matching.Count -ne 1 -or -not $matching[0].draft) { throw 'Could not identify the uploaded draft uniquely.' }
$releaseId = $matching[0].id
Invoke-Gh workflow run publish.yml --repo $Repository --ref $branch -f "release_id=$releaseId" | Write-Host
Write-Host "GitHub is verifying release $releaseId. Track publication at https://github.com/$Repository/actions/workflows/publish.yml"
