$ErrorActionPreference = 'Stop'
$script:Registry = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../plugins.json') -Raw | ConvertFrom-Json -AsHashtable
$script:ReleaseLimit = 1900000000L

function Get-PluginSpec([string]$InternalName) {
    if ($InternalName -cnotin $script:Registry.Keys) {
        throw "Unknown InternalName '$InternalName'. Available plugins: $($script:Registry.Keys -join ', ')."
    }
    return $script:Registry[$InternalName]
}

function Get-ReleaseIdentity([string]$InternalName, [string]$Channel, [string]$Version) {
    $null = Get-PluginSpec $InternalName
    if ($InternalName -cnotmatch '^[A-Za-z][A-Za-z0-9_.-]*$' -or
        $Channel -cnotin @('stable', 'beta') -or $Version -cnotmatch '^\d+(?:\.\d+){3}$' -or
        ([version]$Version).ToString() -cne $Version) {
        throw 'A release requires a registered InternalName, a stable or beta channel and a four-part version.'
    }
    return [pscustomobject]@{
        InternalName = $InternalName
        Channel = $Channel
        Version = $Version
        Tag = "$InternalName-$Channel-v$Version"
        Asset = "$InternalName-$Version-win-x64.zip"
    }
}

function Read-RepositoryIndex([string]$Json) {
    $entries = ConvertFrom-Json -InputObject $Json -AsHashtable -NoEnumerate
    if ($entries -isnot [array]) { throw 'repo.json must contain a JSON array.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries) {
        if ($entry.InternalName -cnotin $script:Registry.Keys -or -not $seen.Add($entry.InternalName)) {
            throw 'repo.json contains an unknown or duplicate InternalName.'
        }
        if ($entry.AssemblyVersion -notmatch '^\d+(?:\.\d+){3}$' -or
            [int]$entry.DalamudApiLevel -lt 1 -or [long]$entry.LastUpdate -lt 1 -or
            -not ($entry.Name -and $entry.Author -and $entry.Description -and $entry.ApplicableVersion)) {
            throw "repo.json contains incomplete metadata for $($entry.InternalName)."
        }
        $links = @($entry.DownloadLinkInstall, $entry.DownloadLinkUpdate)
        if ($entry.TestingAssemblyVersion -or $entry.IsTestingExclusive) {
            if ($entry.TestingAssemblyVersion -notmatch '^\d+(?:\.\d+){3}$' -or
                [version]$entry.TestingAssemblyVersion -le [version]$entry.AssemblyVersion -or [int]$entry.TestingDalamudApiLevel -lt 1) {
                throw "repo.json contains incomplete testing metadata for $($entry.InternalName)."
            }
            $links += $entry.DownloadLinkTesting
        }
        foreach ($link in $links) {
            $uri = $null
            if (-not [uri]::TryCreate($link, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -cne 'https' -or $uri.UserInfo) {
                throw "repo.json has an invalid download URL for $($entry.InternalName)."
            }
        }
    }
    return ,$entries
}

function Get-NextPluginVersion($Entries, [string]$InternalName, [version]$SourceVersion, [string[]]$ReleaseTags) {
    $versions = @($SourceVersion)
    foreach ($entry in $Entries) {
        if ($entry.InternalName -cne $InternalName) { continue }
        $versions += [version]$entry.AssemblyVersion
        if ($entry.TestingAssemblyVersion) { $versions += [version]$entry.TestingAssemblyVersion }
    }
    $tagPattern = '^' + [regex]::Escape($InternalName) + '-(?:stable|beta)-v(\d+(?:\.\d+){3})$'
    foreach ($tag in $ReleaseTags) {
        if ($tag -cmatch $tagPattern) { $versions += [version]$Matches[1] }
    }
    $latest = $versions | Sort-Object -Descending | Select-Object -First 1
    if ($latest.Build -ge 65534) { throw 'Increment the major or minor source version before releasing again.' }
    return [version]::new($latest.Major, $latest.Minor, ($latest.Build + 1), 0).ToString()
}

function Test-ReleasePackage([string]$Path, $Identity) {
    $spec = Get-PluginSpec $Identity.InternalName
    $archive = Get-Item -LiteralPath $Path
    if ($archive.Length -gt $script:ReleaseLimit) { throw 'The compressed release exceeds 1.9 GB.' }

    $files = [Collections.Generic.Dictionary[string, IO.Compression.ZipArchiveEntry]]::new([StringComparer]::OrdinalIgnoreCase)
    $zip = [IO.Compression.ZipFile]::OpenRead($archive.FullName)
    try {
        $expanded = 0L
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            $segments = $name.TrimEnd('/') -split '/'
            if ($segments -match '^$|^\.\.?$|[<>:"|?*\x00-\x1f]|[. ]$') { throw "Invalid archive path '$name'." }
            if ($name.EndsWith('/')) { continue }
            if ($name -match '\.(pdb|tmp|sqlite3(?:-shm|-wal)?)$|(?:^|/)(?:bin|obj|artifacts|pluginConfigs|\.git|theme-previews)/|(?:^|/)(?:SAFE_MODE|(?:settings|reports|alerts)-v\d+\.json|PACKAGE_VERIFICATION\.json)$' -or
                $name -match '(?:^|/)(?:Dalamud(?:\..*)?|FFXIVClientStructs|Lumina(?:\.Excel)?|InteropGenerator\.Runtime|System\.(?:Private\..*|Runtime)|coreclr|hostfxr|hostpolicy|cimgui)\.dll$') {
                throw "Unexpected development, configuration or host file '$name'."
            }
            if (-not $files.TryAdd($name, $entry)) { throw "Duplicate archive path '$name'." }
            $expanded += $entry.Length
            if ($expanded -gt $script:ReleaseLimit) { throw 'The unpacked release exceeds 1.9 GB.' }
        }

        $id = $Identity.InternalName
        $required = @("$id.dll", "$id.json", "$id.deps.json") + @($spec.requiredFiles)
        foreach ($name in $required) {
            if (-not $files.ContainsKey($name) -or $files[$name].Length -le 0) { throw "Required release file '$name' is missing or empty." }
        }
        if ($files["$id.json"].Length -gt 256KB -or $files["$id.dll"].Length -gt 128MB) {
            throw 'The packaged manifest or assembly is unexpectedly large.'
        }
        $reader = [IO.StreamReader]::new($files["$id.json"].Open())
        try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable }
        finally { $reader.Dispose() }
        $api = if ($Identity.Channel -eq 'beta' -and $spec.betaApi) { [int]$spec.betaApi } else { [int]$spec.api }
        if ($manifest.InternalName -cne $id -or $manifest.AssemblyVersion -cne $Identity.Version -or
            $manifest.DalamudApiLevel -ne $api -or -not $manifest.ApplicableVersion -or
            -not $manifest.Author -or -not $manifest.Name -or -not $manifest.Description) {
            throw 'The manifest inside the ZIP does not match the registered plugin, version, or Dalamud API.'
        }

        # Inspect ECMA-335 metadata without loading or running uploaded plugin code.
        $image = [IO.MemoryStream]::new()
        $dll = $files["$id.dll"].Open()
        try {
            $dll.CopyTo($image)
            $image.Position = 0
            $pe = [Reflection.PortableExecutable.PEReader]::new($image)
            try {
                $metadata = [Reflection.Metadata.PEReaderExtensions]::GetMetadataReader($pe)
                $assembly = $metadata.GetAssemblyDefinition()
                if ($metadata.GetString($assembly.Name) -cne $id -or $assembly.Version.ToString() -cne $Identity.Version) {
                    throw 'The compiled assembly identity differs from the release manifest.'
                }
                $hostReferences = @(foreach ($handle in $metadata.AssemblyReferences) {
                    $reference = $metadata.GetAssemblyReference($handle)
                    if ($metadata.GetString($reference.Name) -ceq 'Dalamud') { $reference.Version }
                })
                if ($hostReferences.Count -ne 1 -or $hostReferences[0].Major -ne $api) {
                    throw "The assembly was not compiled against Dalamud API $api."
                }
            } finally { $pe.Dispose() }
        } finally { $dll.Dispose(); $image.Dispose() }
    } finally { $zip.Dispose() }

    return [pscustomobject]@{
        Manifest = $manifest
        Bytes = $archive.Length
        PayloadBytes = $expanded
        Sha256 = (Get-FileHash -LiteralPath $archive.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function Update-RepositoryIndex($Entries, $Identity, $Manifest, [string]$Repository, [long]$LastUpdate, [string]$Changelog) {
    $id = $Identity.InternalName
    $releaseUrl = "https://github.com/$Repository/releases/download/$($Identity.Tag)/$($Identity.Asset)"
    $prior = @($Entries | Where-Object InternalName -CEQ $id) | Select-Object -First 1
    $test = $Identity.Channel -eq 'beta'
    $previousVersion = if ($test) { $prior.TestingAssemblyVersion } elseif (-not $prior.IsTestingExclusive) { $prior.AssemblyVersion }
    $previousLink = if ($test) { $prior.DownloadLinkTesting } else { $prior.DownloadLinkInstall }
    if ($previousVersion -ceq $Identity.Version -and $previousLink -ceq $releaseUrl) { return ,@($Entries) }

    $version = [version]$Identity.Version
    if (($prior.AssemblyVersion -and $version -le [version]$prior.AssemblyVersion) -or
        ($prior.TestingAssemblyVersion -and $version -le [version]$prior.TestingAssemblyVersion)) {
        throw "A newer or conflicting $id release is already advertised."
    }

    $entry = [ordered]@{}
    if ($test -and $prior -and -not $prior.IsTestingExclusive) {
        foreach ($key in $prior.Keys) { $entry[$key] = $prior[$key] }
    } else {
        foreach ($key in @('Author','Name','Description','InternalName','AssemblyVersion','ApplicableVersion','DalamudApiLevel',
            'Punchline','Tags','MinimumDalamudVersion','AcceptsFeedback')) {
            if ($Manifest.Contains($key)) { $entry[$key] = $Manifest[$key] }
        }
        $entry.RepoUrl = "https://github.com/$Repository"
        $entry.IsHide = $false
        $entry.IsTestingExclusive = $test
        $entry.DownloadLinkInstall = $releaseUrl
        $entry.DownloadLinkUpdate = $releaseUrl
        if ($test) { $entry.AssemblyVersion = '0.0.0.0' }
        else { $entry.Changelog = $Changelog }
    }
    if ($test) {
        $entry.TestingAssemblyVersion = $Identity.Version
        $entry.TestingDalamudApiLevel = $Manifest.DalamudApiLevel
        $entry.TestingChangelog = $Changelog
        $entry.DownloadLinkTesting = $releaseUrl
    }
    $entry.LastUpdate = $LastUpdate
    return ,@((@($Entries | Where-Object InternalName -CNE $id) + @($entry)) | Sort-Object { $_.InternalName })
}

function Initialize-GitHubCli([string]$Path) {
    if (-not $Path) { $Path = $env:MIDNIGHT_GH_PATH }
    if (-not $Path) { $Path = (Get-Command gh -CommandType Application -ErrorAction SilentlyContinue).Source }
    if (-not $Path) {
        $portable = Join-Path $PSScriptRoot '../artifacts/tools/gh.exe'
        if ([IO.File]::Exists($portable)) { $Path = $portable }
    }
    if (-not $Path) { throw 'Install GitHub CLI and sign in with gh auth login.' }
    $script:Gh = (Get-Item -LiteralPath $Path).FullName
    return $script:Gh
}

function Invoke-Gh {
    $output = & $script:Gh @args
    if ($LASTEXITCODE -ne 0) { throw "GitHub CLI command failed ($($args[0]), exit $LASTEXITCODE)." }
    return $output
}

function Get-DistributionRepository([string]$Repository) {
    if ($Repository -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*/MidnightSecrets-Plugins$') {
        throw 'Set the destination to OWNER/MidnightSecrets-Plugins.'
    }
    $info = Invoke-Gh api --hostname github.com "repos/$Repository" | ConvertFrom-Json
    if ($info.private -or $info.archived) { throw 'The distribution repository must be public and active so Dalamud can read it.' }
    return $info
}

function Read-GitHubIndex([string]$Repository, [string]$Branch) {
    $ref = [uri]::EscapeDataString($Branch)
    $record = Invoke-Gh api --hostname github.com "repos/$Repository/contents/repo.json?ref=$ref" | ConvertFrom-Json
    if ($record.encoding -ne 'base64' -or $record.sha -notmatch '^[0-9a-f]{40}$') { throw 'GitHub did not return repo.json as a tracked file.' }
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($record.content))
    return [pscustomobject]@{ Sha = $record.sha; Entries = Read-RepositoryIndex $json }
}

function Save-GitHubAsset([string]$Repository, [long]$AssetId, [string]$Path) {
    & $script:Gh api --hostname github.com -H 'Accept: application/octet-stream' "repos/$Repository/releases/assets/$AssetId" > $Path
    if ($LASTEXITCODE -ne 0) { throw "GitHub could not deliver asset $AssetId." }
}

Export-ModuleMember -Function Get-PluginSpec, Get-ReleaseIdentity, Read-RepositoryIndex, Get-NextPluginVersion,
    Test-ReleasePackage, Update-RepositoryIndex, Initialize-GitHubCli, Invoke-Gh, Get-DistributionRepository, Read-GitHubIndex,
    Save-GitHubAsset
