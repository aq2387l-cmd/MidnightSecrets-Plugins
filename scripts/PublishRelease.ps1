#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateRange(1, [long]::MaxValue)][long]$ReleaseId,
    [string]$Repository = $env:GITHUB_REPOSITORY,
    [string]$GitHubCli
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force -DisableNameChecking
$null = Initialize-GitHubCli $GitHubCli
$remote = Get-DistributionRepository $Repository
$Repository = $remote.full_name
$branch = $remote.default_branch
if ($env:GITHUB_ACTIONS -eq 'true' -and $env:GITHUB_REF -cne "refs/heads/$branch") {
    throw 'Only the default branch can publish releases.'
}
$releasePath = "repos/$Repository/releases/$ReleaseId"
$release = Invoke-Gh api --hostname github.com $releasePath | ConvertFrom-Json
$proofAsset = @($release.assets | Where-Object name -CEQ 'release-proof.json')
if ($release.assets.Count -ne 2 -or $proofAsset.Count -ne 1 -or $proofAsset[0].state -ne 'uploaded' -or
    $proofAsset[0].size -le 0 -or $proofAsset[0].size -gt 32KB -or [string]::IsNullOrWhiteSpace($release.body)) {
    throw 'The draft must have a release ZIP, verification record and changelog.'
}

$work = [IO.Directory]::CreateTempSubdirectory('midnight-publish-')
try {
    $proofPath = Join-Path $work.FullName 'release-proof.json'
    Save-GitHubAsset $Repository $proofAsset[0].id $proofPath
    $proof = Get-Content -LiteralPath $proofPath -Raw | ConvertFrom-Json
    $identity = Get-ReleaseIdentity $proof.InternalName $proof.Channel $proof.Version
    $zipAsset = @($release.assets | Where-Object name -CEQ $identity.Asset)
    if ($release.tag_name -cne $identity.Tag -or $release.prerelease -ne ($identity.Channel -eq 'beta') -or
        $proof.Configuration -cne 'Release' -or $proof.Asset -cne $identity.Asset -or
        $proof.Sha256 -cnotmatch '^[a-f0-9]{64}$' -or $zipAsset.Count -ne 1 -or
        $zipAsset[0].state -ne 'uploaded' -or $zipAsset[0].size -ne $proof.Bytes -or $proof.Bytes -gt 1900000000 -or
        $zipAsset[0].digest -cne "sha256:$($proof.Sha256)") {
        throw 'The draft assets, channel, version or SHA-256 do not match the successful build.'
    }

    $archive = Join-Path $work.FullName $identity.Asset
    Save-GitHubAsset $Repository $zipAsset[0].id $archive
    $package = Test-ReleasePackage $archive $identity
    if ($package.Sha256 -cne $proof.Sha256 -or $package.Bytes -ne $proof.Bytes -or
        $package.PayloadBytes -ne $proof.PayloadBytes -or
        $package.Manifest.DalamudApiLevel -ne ([version]$proof.DalamudVersion).Major) {
        throw 'The uploaded package failed independent verification.'
    }

    # Validate that this version can advance the feed before making the draft public.
    $index = Read-GitHubIndex $Repository $branch
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $null = Update-RepositoryIndex $index.Entries $identity $package.Manifest $Repository $now $release.body
    if ($release.draft) {
        $finalize = @('api','--hostname','github.com','--method','PATCH',$releasePath,'-F','draft=false','-f','make_latest=false')
        $release = Invoke-Gh @finalize | ConvertFrom-Json
    }
    if ($release.draft -or -not $release.published_at) { throw 'GitHub has not published the verified release.' }

    $publicUrl = "https://github.com/$Repository/releases/download/$($identity.Tag)/$($identity.Asset)"
    if (@($release.assets | Where-Object browser_download_url -CEQ $publicUrl).Count -ne 1) {
        throw 'The published release did not return the expected package URL.'
    }
    for ($attempt = 1; ; $attempt++) {
        try {
            $null = Invoke-WebRequest -Uri $publicUrl -Method Head -TimeoutSec 20 -MaximumRedirection 6
            break
        } catch {
            if ($attempt -ge 3) { throw }
            Start-Sleep -Seconds 3
        }
    }

    # Readers see either the old feed or the complete new feed. A competing write fails the blob SHA check.
    $index = Read-GitHubIndex $Repository $branch
    $updatedAt = ([DateTimeOffset]$release.published_at).ToUnixTimeSeconds()
    $entries = Update-RepositoryIndex $index.Entries $identity $package.Manifest $Repository $updatedAt $release.body
    $before = ConvertTo-Json -InputObject $index.Entries -Depth 20 -Compress
    $after = ConvertTo-Json -InputObject $entries -Depth 20 -Compress
    if ($before -cne $after) {
        $feed = ConvertTo-Json -InputObject $entries -Depth 20
        $null = Read-RepositoryIndex $feed
        $commit = Join-Path $work.FullName 'commit.json'
        [ordered]@{
            message = "Advertise $($identity.Tag)"
            content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($feed + [Environment]::NewLine))
            sha = $index.Sha
            branch = $branch
        } | ConvertTo-Json | Set-Content -LiteralPath $commit -Encoding utf8
        $null = Invoke-Gh api --hostname github.com --method PUT "repos/$Repository/contents/repo.json" --input $commit
    }
    $confirmed = (Read-GitHubIndex $Repository $branch).Entries
    $entry = @($confirmed | Where-Object InternalName -CEQ $identity.InternalName)[0]
    $link = if ($identity.Channel -eq 'beta') { $entry.DownloadLinkTesting } else { $entry.DownloadLinkInstall }
    if ($link -cne $publicUrl) { throw 'The final repository index did not advertise the published archive.' }
    Write-Host "Published $($identity.Tag)."
    Write-Host "Dalamud feed https://raw.githubusercontent.com/$Repository/$branch/repo.json"
} finally {
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if ($work.FullName.StartsWith($tempRoot + 'midnight-publish-', [StringComparison]::OrdinalIgnoreCase)) { $work.Delete($true) }
}
