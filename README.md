# MidnightSecrets-Plugins

The shared Dalamud repository for Midnight Secrets Submarines, Midnight Secrets Housing and Midnight Secrets Tablet. Each plugin has its own version, stable release and optional beta.

## Install in Dalamud

On GitHub, open [repo.json](repo.json) and use **Raw** to copy its URL. In FFXIV, open **/xlsettings → Experimental → Custom Plugin Repositories**, add that URL, and save. Use **/xlplugins** to install your plugin.

For an existing development installation, disable the old developer entry before installing from the repository. Keep the existing Dalamud plugin configuration files. The repository builds use the same internal names and recover their settings from Dalamud's configuration directory.

Use the **Auto Updates** tab in Dalamud settings to choose how updates apply, including per-plugin overrides. Beta builds require Dalamud's testing setting and the plugin's **Receive plugin testing versions** opt-in. [Dalamud custom repository documentation](https://dalamud.dev/plugin-publishing/custom-repositories/)

## Publish a release

On Windows, open **PublishUpdate.bat**, choose the plugin, then select **stable** or **beta**. The build uses the installed .NET SDK, Windows PowerShell, PowerShell 7.4 or newer, and compatible Dalamud assemblies. Submarines also runs its game-data and software UI checks against the installed, reviewed game build.

To supply release notes, run from PowerShell:

    .\PublishUpdate.bat -Plugin MidnightSecretsSubmarines -Channel stable -NotesFile .\notes.md

The publisher chooses the next patch version from the source project, repository index and existing release tags. It generates a versioned changelog even when you omit a notes file. Archives use the existing plugin identity and the release version in both the DLL and its manifest. Each upload starts as a GitHub draft with its ZIP and a SHA-256 verification record.

GitHub Actions independently checks the draft, required files, compiled assembly metadata, version, API, checksums and the 1.9 GB limit. It publishes only a verified release and waits for its public ZIP URL before committing the new index. The workflow preserves other plugin entries. A beta updates the testing fields while a stable release newer than that beta becomes the stable version for both audiences. [Dalamud API 15 manifest requirements](https://dalamud.dev/versions/v15/)

Use **-PrepareOnly** to build and inspect the ZIP, changelog and verification record locally. Use **-SourceRoot** or **-DalamudPath** to select a different source folder or SDK. Draft and workflow progress are available in the repository's **Releases** and **Actions** tabs.

## One-time GitHub setup

Sign in to GitHub CLI using its browser flow with permission to push the initial workflow. From a committed distribution checkout, run:

    gh auth login --web --scopes workflow
    pwsh -File .\scripts\Initialize-GitHub.ps1

You can pass **-Owner** for an organization or **-GitHubCli** for a portable CLI. The script creates the public **MidnightSecrets-Plugins** repository and pushes the distribution tooling and initial index. The console prints the URL to add in Dalamud. GitHub's raw file endpoint serves the index directly. [GitHub CLI authentication](https://cli.github.com/manual/gh_auth_login)

The workflow uses GitHub's temporary repository token with write access to contents in the publishing job. For a separate local publishing credential, scope it to this repository with **Actions** and **Contents** write access. Keep credentials in GitHub CLI's credential store or supply them to the process through **GH_TOKEN**. Plugin source workspaces, build logs and user configuration stay local. [GitHub Actions token permissions](https://docs.github.com/en/actions/tutorials/authenticate-with-github_token)

## Add a plugin or recover a release

Register a plugin's exact **InternalName**, source path, project, API and required runtime files in **plugins.json**. Its Windows build script accepts **-ReleaseVersion** and **-ReleaseArchivePath**, runs its tests, and writes the verified Release ZIP to that path. An optional **betaApi** lets a beta target a different API after its source is ported and tested.

If publication stops after a successful draft upload, rerun **Publish Dalamud release** in GitHub Actions with the release ID shown by the publisher. A rerun verifies the same files and can finish updating the index. If a newer release superseded that draft, publish a new version.

Previous ZIPs and tags remain in GitHub Releases. For a rollback delivered through normal Dalamud updates, rebuild the last known-good source with a new, higher release version and a rollback changelog. Keep the same **InternalName**. Before a schema change, verify that older settings migrate with a recoverable backup and that a newer, unsupported schema is preserved. If the rollback needs an older schema, use its matching configuration backup after closing FFXIV. [GitHub release management](https://docs.github.com/en/repositories/releasing-projects-on-github/managing-releases-in-a-repository)
