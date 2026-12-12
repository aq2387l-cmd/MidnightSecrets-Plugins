#requires -Version 7.4
[CmdletBinding()]
param([string]$Owner, [string]$GitHubCli)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force -DisableNameChecking
$GitHubCli = Initialize-GitHubCli $GitHubCli
$account = Invoke-Gh api --hostname github.com user | ConvertFrom-Json
if (-not $Owner) { $Owner = $account.login }
if ($Owner -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*$') { throw 'Enter the GitHub account or organization name.' }
$repository = "$Owner/MidnightSecrets-Plugins"
$branch = git -C $root branch --show-current
if ($LASTEXITCODE -ne 0 -or $branch -ne 'main' -or -not (Test-Path -LiteralPath (Join-Path $root '.git'))) {
    throw 'Run this from the committed MidnightSecrets-Plugins checkout on main.'
}
$null = git -C $root rev-parse --verify HEAD
if ($LASTEXITCODE -ne 0) { throw 'Commit the distribution tools before creating the remote repository.' }
$origin = git -C $root remote get-url origin 2>$null
if (-not $origin) {
    Invoke-Gh repo create $repository --public --description 'Midnight Secrets FFXIV plugins for Dalamud' --source $root --remote origin
} elseif ($origin -ine "https://github.com/$repository.git" -and $origin -ine "https://github.com/$repository") {
    throw 'This checkout already has a different origin. Select the corresponding GitHub owner.'
}
$remote = Get-DistributionRepository $repository

$priorPath = $env:PATH
try {
    $env:PATH = (Split-Path -Parent (Get-Item -LiteralPath $GitHubCli).FullName) + [IO.Path]::PathSeparator + $priorPath
    git -C $root -c 'credential.helper=' -c 'credential.helper=!gh auth git-credential' push -u origin main
    if ($LASTEXITCODE -ne 0) { throw 'GitHub did not accept the setup commit.' }
} finally {
    $env:PATH = $priorPath
}
$remote = Get-DistributionRepository $repository
$null = Read-GitHubIndex $remote.full_name $remote.default_branch
Write-Host "Dalamud feed https://raw.githubusercontent.com/$($remote.full_name)/$($remote.default_branch)/repo.json"
