[CmdletBinding()]
param(
  # Stale: plant an official stale launcher and prove the defect. Verify: run after the action.
  # Repeat: run after the action ran again.
  [Parameter(Mandatory = $true)]
  [ValidateSet('Stale', 'Verify', 'Repeat')]
  [string] $Phase,

  [string] $WorkPath = (Join-Path ($env:RUNNER_TEMP ?? [System.IO.Path]::GetTempPath()) 'install-dotnet-dnx-regression')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$env:DOTNET_NOLOGO = '1'
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'

$probePackage = 'Codebelt.InstallDotnet.ExitCodeProbe'
$launcherName = if ($IsWindows) { 'dnx.cmd' } else { 'dnx' }
$feedPath = Join-Path $WorkPath 'feed'
$pinnedPath = Join-Path $WorkPath 'pinned-sdk-8.0.100'
$plainPath = Join-Path $WorkPath 'plain'
$sdkInventoryPath = Join-Path $WorkPath 'sdks-before.txt'
$launcherStatePath = Join-Path $WorkPath 'launcher-state.json'

function Get-DotnetRoot {
  $dotnet = Get-Command dotnet -CommandType Application -ErrorAction Stop | Select-Object -First 1
  $target = [System.IO.File]::ResolveLinkTarget($dotnet.Source, $true)
  $path = if ($null -ne $target) { $target.FullName } else { $dotnet.Source }
  return [System.IO.Path]::GetDirectoryName($path)
}

function Get-InstalledSdkVersions {
  $lines = @(& dotnet --list-sdks)
  if ($LASTEXITCODE -ne 0) {
    throw "dotnet --list-sdks failed with exit code $LASTEXITCODE."
  }
  return @($lines | ForEach-Object { ($_ -split ' ')[0] })
}

function Invoke-Probe {
  param(
    [string] $Launcher,
    [int] $ExitCode,
    [string] $WorkingDirectory
  )

  # An isolated package cache proves that each run restores and executes the tool from the local feed.
  $env:NUGET_PACKAGES = Join-Path $WorkPath "packages-$([Guid]::NewGuid().ToString('N'))"
  Push-Location -LiteralPath $WorkingDirectory
  try {
    $output = & $Launcher $probePackage --source $feedPath --yes $ExitCode 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
  }
  finally {
    Pop-Location
  }
}

function Assert-ProbeExitCode {
  param(
    [string] $Launcher,
    [int] $ExitCode,
    [string] $WorkingDirectory,
    [string] $Scenario
  )

  $result = Invoke-Probe -Launcher $Launcher -ExitCode $ExitCode -WorkingDirectory $WorkingDirectory
  if ($result.ExitCode -ne $ExitCode -or -not $result.Output.Contains("exit-code-probe: exiting with $ExitCode")) {
    throw "$Scenario`: dnx must execute the packaged tool and return exit code $ExitCode, but returned $($result.ExitCode).`n$($result.Output)"
  }
  Write-Host "$Scenario`: dnx executed the packaged tool and returned exit code $ExitCode."
}

function Get-LauncherState {
  param([string] $Path)

  $item = Get-Item -LiteralPath $Path
  return [pscustomobject]@{
    Hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    LastWriteTimeUtc = $item.LastWriteTimeUtc.Ticks
  }
}

function Assert-SdksPreserved {
  $before = @(Get-Content -LiteralPath $sdkInventoryPath | Where-Object { $_ })
  $after = Get-InstalledSdkVersions
  $removed = @($before | Where-Object { $_ -notin $after })
  if ($removed.Count -gt 0) {
    throw "Previously installed SDKs are no longer available: $($removed -join ', ')"
  }
  Write-Host "All $($before.Count) previously installed SDKs remain available."
}

# Like the action: ends stalled responses and also retries interrupted connections, which -MaximumRetryCount does not.
$requestTimeout = @{ TimeoutSec = 30 }
if ((Get-Command Invoke-RestMethod).Parameters.ContainsKey('OperationTimeoutSeconds')) { $requestTimeout.OperationTimeoutSeconds = 30 }

function Invoke-WithRetry {
  param([scriptblock] $Request)

  $maximumAttempts = 4
  for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
    if ($attempt -gt 1) { Start-Sleep -Seconds 5 }
    try {
      return & $Request
    }
    catch {
      Write-Host "Download failed (attempt $attempt of $maximumAttempts): $($_.Exception.Message)"
      if ($attempt -eq $maximumAttempts) { throw }
    }
  }
}

function Get-OfficialLauncher {
  param([string] $SdkVersion)

  # Independent oracle: the launcher in the official runtime archive released with this SDK.
  $sdk = [System.Management.Automation.SemanticVersion]$SdkVersion
  $releases = Invoke-WithRetry { Invoke-RestMethod -Uri "https://builds.dotnet.microsoft.com/dotnet/release-metadata/$($sdk.Major).$($sdk.Minor)/releases.json" @requestTimeout }
  $release = @($releases.releases | Where-Object { @($_.sdks.version) -contains $SdkVersion }) | Select-Object -First 1
  $rid = [System.Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier
  $name = if ($IsWindows) { "dotnet-runtime-$rid.zip" } else { "dotnet-runtime-$rid.tar.gz" }
  $file = @($release.runtime.files | Where-Object { $_.name -eq $name }) | Select-Object -First 1
  $archivePath = Join-Path $WorkPath $name
  Invoke-WithRetry { Invoke-WebRequest -Uri $file.url -OutFile $archivePath @requestTimeout }
  if ((Get-FileHash -LiteralPath $archivePath -Algorithm SHA512).Hash -ne $file.hash) {
    throw "The oracle archive $($file.url) failed SHA512 verification."
  }

  $extractPath = Join-Path $WorkPath 'oracle'
  New-Item -ItemType Directory -Path $extractPath -Force | Out-Null
  if ($IsWindows) {
    Expand-Archive -LiteralPath $archivePath -DestinationPath $extractPath -Force
  }
  else {
    & tar -xzf $archivePath -C $extractPath
    if ($LASTEXITCODE -ne 0) { throw "tar failed with exit code $LASTEXITCODE." }
  }
  return Join-Path $extractPath $launcherName
}

function Get-ReleaseIndex {
  # Same sources as the action: an outage it survives through its fallback must not fail this test.
  $sources = @(
    'https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json',
    'https://raw.githubusercontent.com/dotnet/core/main/release-notes/releases-index.json'
  )
  $failures = [System.Collections.Generic.List[string]]::new()
  foreach ($source in $sources) {
    try {
      $response = Invoke-WithRetry { Invoke-RestMethod -Uri $source @requestTimeout }
      if ($null -eq $response -or $null -eq $response.PSObject.Properties['releases-index'] -or @($response.'releases-index' | Where-Object { $null -ne $_ }).Count -eq 0) {
        throw 'The response is not a .NET release index with at least one channel.'
      }
      return $response
    }
    catch {
      $failures.Add("'$source': $($_.Exception.Message)")
      Write-Host "Unable to read the .NET release index from $($failures[-1])"
    }
  }
  throw "Unable to download the .NET release index from any source.`n$($failures -join "`n")"
}

function Get-ExpectedAuthority {
  # Mirrors the action contract with default inputs: newest installed GA SDK of the current LTS/STS majors.
  $index = Get-ReleaseIndex
  $majors = @(
    foreach ($type in @('lts', 'sts')) {
      $channel = @(
        $index.'releases-index' |
          Where-Object { $_.product -eq '.NET' -and $_.'release-type' -eq $type -and $_.'support-phase' -in @('active', 'maintenance') } |
          Sort-Object { [Version]$_.'channel-version' }
      ) | Select-Object -Last 1
      if ($null -ne $channel) { ([Version]$channel.'channel-version').Major }
    }
  )
  $installed = @(Get-InstalledSdkVersions | ForEach-Object { [System.Management.Automation.SemanticVersion]$_ } | Where-Object { -not $_.PreReleaseLabel })
  foreach ($major in $majors) {
    if (-not ($installed | Where-Object { $_.Major -eq $major })) {
      throw "The action did not ensure an SDK for the current .NET $major channel. Installed: $($installed -join ', ')"
    }
  }
  Write-Host "The action ensured SDKs for the current .NET channels: $($majors -join ', ')."
  return (@($installed | Where-Object { $_.Major -in $majors }) | Sort-Object -Descending | Select-Object -First 1).ToString()
}

$dotnetRoot = Get-DotnetRoot
$launcherPath = Join-Path $dotnetRoot $launcherName
Write-Host "Active dotnet root: $dotnetRoot"

switch ($Phase) {
  'Stale' {
    if (Test-Path -LiteralPath $WorkPath) { Remove-Item -LiteralPath $WorkPath -Recurse -Force }
    New-Item -ItemType Directory -Path $WorkPath, $plainPath, $pinnedPath | Out-Null
    Set-Content -LiteralPath (Join-Path $pinnedPath 'global.json') -Value '{ "sdk": { "version": "8.0.100", "rollForward": "disable" } }'
    Get-InstalledSdkVersions | Set-Content -LiteralPath $sdkInventoryPath

    # Build the probe tool once; every later phase reuses this package.
    $probeSource = Join-Path $WorkPath 'probe'
    New-Item -ItemType Directory -Path $probeSource | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures' 'exit-code-probe' 'ExitCodeProbe.cs') -Destination $probeSource
    Push-Location -LiteralPath $probeSource
    try {
      & dotnet pack (Join-Path $probeSource 'ExitCodeProbe.cs') --output $feedPath
      if ($LASTEXITCODE -ne 0) { throw "Packing the probe tool failed with exit code $LASTEXITCODE." }
    }
    finally {
      Pop-Location
    }

    $fixture = if ($IsWindows) { Join-Path $PSScriptRoot 'fixtures' 'stale-dnx' 'sdk-10.0.405-win-x64' 'dnx.cmd' } else { Join-Path $PSScriptRoot 'fixtures' 'stale-dnx' 'sdk-10.0.116-linux-x64' 'dnx' }
    # Rewrite in place: hosted Linux dotnet roots are writable but not owned by the runner user.
    [System.IO.File]::WriteAllBytes($launcherPath, [System.IO.File]::ReadAllBytes($fixture))
    if (-not $IsWindows -and -not ([System.IO.File]::GetUnixFileMode($launcherPath) -band [System.IO.UnixFileMode]::UserExecute)) {
      & chmod 755 $launcherPath
    }
    Write-Host "Planted the stale official launcher $fixture."

    # Prove that the fixture reproduces the defect, so a later pass is meaningful.
    if ($IsWindows) {
      $result = Invoke-Probe -Launcher $launcherPath -ExitCode 3 -WorkingDirectory $plainPath
      if ($result.ExitCode -ne 0) {
        throw "The stale launcher was expected to hide exit code 3 by returning 0, but returned $($result.ExitCode)."
      }
      Write-Host 'Reproduced: the stale launcher returned 0 for a tool that exited with 3.'
    }
    else {
      $result = Invoke-Probe -Launcher $launcherPath -ExitCode 0 -WorkingDirectory $pinnedPath
      if ($result.ExitCode -eq 0) {
        throw "The stale launcher was expected to fail under a global.json pinned to SDK 8.0.100, but succeeded.`n$($result.Output)"
      }
      Write-Host "Reproduced: the stale launcher failed with exit code $($result.ExitCode) under a global.json pinned to SDK 8.0.100."
    }
  }

  'Verify' {
    Assert-SdksPreserved
    $authority = Get-ExpectedAuthority
    $official = Get-OfficialLauncher -SdkVersion $authority
    if ((Get-FileHash -LiteralPath $launcherPath).Hash -ne (Get-FileHash -LiteralPath $official).Hash) {
      throw "The active launcher '$launcherPath' does not match the official launcher released with SDK $authority."
    }
    if (-not $IsWindows -and -not ([System.IO.File]::GetUnixFileMode($launcherPath) -band [System.IO.UnixFileMode]::UserExecute)) {
      throw "The active launcher '$launcherPath' is not executable."
    }
    Write-Host "The active launcher matches the official launcher released with SDK $authority."

    $onPath = Get-Command dnx -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $onPath) {
      $target = [System.IO.File]::ResolveLinkTarget($onPath.Source, $true)
      $resolved = if ($null -ne $target) { $target.FullName } else { $onPath.Source }
      if ([System.IO.Path]::GetFullPath($resolved) -ne [System.IO.Path]::GetFullPath($launcherPath)) {
        throw "dnx on PATH resolves to '$resolved' instead of '$launcherPath'."
      }
    }

    Push-Location -LiteralPath $pinnedPath
    try {
      & dotnet --version *> $null
      $pinnedExitCode = $LASTEXITCODE
    }
    finally {
      Pop-Location
    }
    if ($pinnedExitCode -eq 0) {
      throw 'The global.json pin to SDK 8.0.100 is satisfiable on this runner, so it cannot prove that dnx bypasses it.'
    }

    Assert-ProbeExitCode -Launcher $launcherPath -ExitCode 0 -WorkingDirectory $plainPath -Scenario 'Successful tool'
    Assert-ProbeExitCode -Launcher $launcherPath -ExitCode 3 -WorkingDirectory $plainPath -Scenario 'Failing tool'
    Assert-ProbeExitCode -Launcher $launcherPath -ExitCode 0 -WorkingDirectory $pinnedPath -Scenario 'Successful tool under an incompatible global.json'
    Assert-ProbeExitCode -Launcher $launcherPath -ExitCode 5 -WorkingDirectory $pinnedPath -Scenario 'Failing tool under an incompatible global.json'

    Get-LauncherState -Path $launcherPath | ConvertTo-Json | Set-Content -LiteralPath $launcherStatePath
    # Repeat with all SDKs installed and no DOTNET_ROOT inherited from setup-dotnet.
    if ($IsMacOS) {
      'DOTNET_ROOT=' | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8NoBOM -Append
    }
  }

  'Repeat' {
    Assert-SdksPreserved
    if ($IsMacOS) {
      if ($env:DOTNET_ROOT -ne $dotnetRoot) { throw "Expected DOTNET_ROOT '$dotnetRoot', found '$env:DOTNET_ROOT'." }
      & dotnet tool install --global $probePackage --add-source $feedPath --version 1.0.0
      if ($LASTEXITCODE -ne 0) { throw "Global tool installation failed with exit code $LASTEXITCODE." }
      & (Join-Path $HOME '.dotnet/tools/exit-code-probe') 0
      if ($LASTEXITCODE -ne 0) { throw "Global tool execution failed with exit code $LASTEXITCODE." }
    }
    $expected = Get-Content -LiteralPath $launcherStatePath -Raw | ConvertFrom-Json
    $actual = Get-LauncherState -Path $launcherPath
    if ($actual.Hash -ne $expected.Hash -or $actual.LastWriteTimeUtc -ne $expected.LastWriteTimeUtc) {
      throw "Repeated execution must leave the already-correct launcher untouched. Expected $($expected | ConvertTo-Json -Compress), found $($actual | ConvertTo-Json -Compress)."
    }
    Write-Host 'Repeated execution left the already-correct launcher untouched.'
    Assert-ProbeExitCode -Launcher $launcherPath -ExitCode 3 -WorkingDirectory $plainPath -Scenario 'Failing tool after repeated execution'
  }
}

# Probes intentionally leave non-zero native exit codes; failures throw, so report success explicitly.
exit 0
