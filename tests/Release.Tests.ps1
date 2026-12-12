#requires -Version 7.4
param([string]$PackageRoot, [string]$DalamudPath)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../scripts/Release.psm1') -Force -DisableNameChecking

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
    Write-Host "PASS $Message"
}

function Assert-Throws([scriptblock]$Operation, [string]$Pattern) {
    try { $null = & $Operation }
    catch {
        Assert ($_.Exception.Message -like $Pattern) $_.Exception.Message
        return
    }
    throw "Expected a rejection matching $Pattern."
}

function New-TestManifest($Identity) {
    return [ordered]@{
        InternalName = $Identity.InternalName
        AssemblyVersion = $Identity.Version
        DalamudApiLevel = 15
        ApplicableVersion = 'any'
        Author = 'Midnight Secrets'
        Name = $Identity.InternalName
        Description = 'Release test fixture'
    }
}

$repository = 'fixture/MidnightSecrets-Plugins'
$name = 'MidnightSecretsSubmarines'
$stable = Get-ReleaseIdentity $name 'stable' '1.7.4.0'
$beta = Get-ReleaseIdentity $name 'beta' '1.7.5.0'
$newStable = Get-ReleaseIdentity $name 'stable' '1.7.6.0'
$housing = Get-ReleaseIdentity 'MidnightHousing' 'stable' '2.2.1.0'
$timestamp = 1797080000

$index = Read-RepositoryIndex '[]'
Assert ($index -is [array] -and $index.Count -eq 0) 'The initial repository is a valid empty array.'
$index = Update-RepositoryIndex $index $housing (New-TestManifest $housing) $repository $timestamp 'Housing stable.'
$index = Update-RepositoryIndex $index $stable (New-TestManifest $stable) $repository $timestamp 'Submarines stable.'
$originalStable = $index | Where-Object InternalName -CEQ $name
$index = Update-RepositoryIndex $index $beta (New-TestManifest $beta) $repository ($timestamp + 1) 'Submarines beta.'
$sub = $index | Where-Object InternalName -CEQ $name
Assert ($index.Count -eq 2 -and $sub.AssemblyVersion -ceq $stable.Version -and $sub.TestingAssemblyVersion -ceq $beta.Version) 'Publishing a beta keeps the stable version and other plugin entries.'
Assert ($sub.DownloadLinkInstall -ceq $originalStable.DownloadLinkInstall -and $sub.DownloadLinkUpdate -ceq $originalStable.DownloadLinkUpdate -and
    $sub.DownloadLinkTesting -like "*/$($beta.Tag)/$($beta.Asset)" -and $sub.TestingDalamudApiLevel -eq 15 -and
    $sub.Changelog -eq 'Submarines stable.' -and $sub.TestingChangelog -eq 'Submarines beta.' -and $sub.LastUpdate -eq ($timestamp + 1)) 'Native download URLs, API, timestamp and changelogs match their channels.'
Assert ((Get-NextPluginVersion $index $name '1.7.3' @($housing.Tag, "$name-stable-v1.7.7.0")) -eq '1.7.8.0') 'Version calculation includes pending releases and ignores unrelated plugins.'

$idem = Update-RepositoryIndex $index $beta (New-TestManifest $beta) $repository ($timestamp + 2) 'Ignored retry note.'
Assert (($idem | Where-Object InternalName -CEQ $name).LastUpdate -eq ($timestamp + 1)) 'A release retry is idempotent.'
$betaOnly = Update-RepositoryIndex @() $beta (New-TestManifest $beta) $repository $timestamp 'First beta.'
Assert ($betaOnly -is [array] -and $betaOnly.Count -eq 1 -and $betaOnly[0].IsTestingExclusive -and
    ([version]$betaOnly[0].TestingAssemblyVersion) -gt ([version]$betaOnly[0].AssemblyVersion)) 'A first beta is visible to testing users only.'

$json = ConvertTo-Json -InputObject $index -Depth 15
Assert ((Read-RepositoryIndex $json).Count -eq 2) 'The generated feed round-trips as a single JSON array.'
if ($DalamudPath) {
    $loadContext = [Runtime.Loader.AssemblyLoadContext]::new('MidnightFeedQA', $true)
    $sdk = (Resolve-Path $DalamudPath).Path
    $loadContext.add_Resolving({
        param($context, $name)
        $library = Join-Path $sdk ($name.Name + '.dll')
        if ([IO.File]::Exists($library)) { return $context.LoadFromAssemblyPath($library) }
        return $null
    })
    try {
        $assembly = $loadContext.LoadFromAssemblyPath((Join-Path $sdk 'Dalamud.dll'))
        $type = $assembly.GetType('Dalamud.Plugin.Internal.Types.Manifest.RemotePluginManifest', $true)
        $native = [Newtonsoft.Json.JsonConvert]::DeserializeObject($json, $type.MakeArrayType())
        $nativeSub = $native | Where-Object InternalName -CEQ $name
        Assert ($nativeSub.AssemblyVersion -eq [version]$stable.Version -and $nativeSub.TestingAssemblyVersion -eq [version]$beta.Version -and
            $nativeSub.IsAvailableForTesting -and $nativeSub.DownloadLinkTesting -ceq $sub.DownloadLinkTesting) 'The Dalamud API 15 manifest class reads stable and beta metadata.'
    } finally { $loadContext.Unload() }
}

$updated = Update-RepositoryIndex $index $newStable (New-TestManifest $newStable) $repository ($timestamp + 2) 'New stable.'
Assert (($updated | Where-Object InternalName -CEQ $name).TestingAssemblyVersion -eq $null) 'Publishing a newer stable release retires the older beta from the feed.'
Assert-Throws { Update-RepositoryIndex $updated $stable (New-TestManifest $stable) $repository $timestamp 'Older.' } '*newer or conflicting*'
Assert-Throws { Read-RepositoryIndex '{"InternalName":"MidnightHousing"}' } '*must contain a JSON array*'
Assert-Throws { Get-ReleaseIdentity 'Midnighthousing' 'stable' '2.2.1.0' } '*Unknown InternalName*'

if ($PackageRoot) {
    $proofFiles = @(Get-ChildItem -LiteralPath $PackageRoot -Recurse -Filter 'release-proof.json' -File)
    Assert ($proofFiles.Count -ge 3) 'Found the three prepared plugin packages.'
    foreach ($file in $proofFiles) {
        $proof = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
        $identity = Get-ReleaseIdentity $proof.InternalName $proof.Channel $proof.Version
        $archive = Join-Path $file.DirectoryName $identity.Asset
        $package = Test-ReleasePackage $archive $identity
        Assert ($package.Sha256 -ceq $proof.Sha256) "$($identity.Tag) has the expected release checksum."
    }
    $fixture = @($proofFiles | Where-Object DirectoryName -like '*MidnightSecretsSubmarines-*')[0]
    $fixtureProof = Get-Content -LiteralPath $fixture.FullName -Raw | ConvertFrom-Json
    $archive = Join-Path $fixture.DirectoryName $fixtureProof.Asset
    $actual = Get-ReleaseIdentity $fixtureProof.InternalName $fixtureProof.Channel $fixtureProof.Version
    $wrong = Get-ReleaseIdentity $fixtureProof.InternalName $fixtureProof.Channel '0.0.0.0'
    Assert-Throws { Test-ReleasePackage $archive $wrong } '*does not match the registered plugin, version, or Dalamud API*'
    $badPath = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::Copy($archive, $badPath, $true)
        $zip = [IO.Compression.ZipFile]::Open($badPath, 'Update')
        try {
            $asset = $zip.Entries | Where-Object FullName -like '*abyssal-violet-skin.png'
            $asset.Delete()
        } finally { $zip.Dispose() }
        Assert-Throws { Test-ReleasePackage $badPath $actual } '*Required release file*abyssal-violet-skin.png*'
    } finally { [IO.File]::Delete($badPath) }
}
