$ErrorActionPreference = 'Stop'

$actionPath = Join-Path $PSScriptRoot '..\action.yml'
$readmePath = Join-Path $PSScriptRoot '..\README.md'
$actionText = Get-Content -LiteralPath $actionPath -Raw
$readmeText = Get-Content -LiteralPath $readmePath -Raw

function Assert-Contains {
  param(
    [string] $Text,
    [string] $Expected,
    [string] $Message
  )

  if (-not $Text.Contains($Expected)) {
    throw "$Message Expected to find: $Expected"
  }
}

function Assert-Equal {
  param(
    [object] $Actual,
    [object] $Expected,
    [string] $Message
  )

  if ($Actual -ne $Expected) {
    throw "$Message Expected: $Expected Actual: $Actual"
  }
}

function Assert-SequenceEqual {
  param(
    [string[]] $Actual,
    [string[]] $Expected,
    [string] $Message
  )

  $actualValue = [string]::Join(', ', $Actual)
  $expectedValue = [string]::Join(', ', $Expected)
  if ($Actual.Count -ne $Expected.Count) {
    throw "$Message Expected: [$expectedValue] Actual: [$actualValue]"
  }

  for ($index = 0; $index -lt $Expected.Count; $index++) {
    if ($Actual[$index] -ne $Expected[$index]) {
      throw "$Message Expected: [$expectedValue] Actual: [$actualValue]"
    }
  }
}

function Assert-Throws {
  param(
    [scriptblock] $Action,
    [string] $Expected
  )

  $failure = $null
  try {
    & $Action | Out-Null
  }
  catch {
    $failure = $_
  }

  if ($null -eq $failure) {
    throw "Expected an error containing: $Expected"
  }
  Assert-Contains -Text $failure.ToString() -Expected $Expected -Message 'The failure must explain what went wrong.'
}

function Get-RunScript {
  param([string] $StepName)

  $lines = Get-Content -LiteralPath $actionPath
  $stepLine = [Array]::FindIndex($lines, [Predicate[string]] {
    param($line)

    $trimmed = $line.Trim()
    return $trimmed -eq "- name: $StepName" -or $trimmed -eq "name: $StepName"
  })
  if ($stepLine -lt 0) {
    throw "Could not find action step '$StepName'."
  }

  $runLine = -1
  for ($index = $stepLine + 1; $index -lt $lines.Count; $index++) {
    if ($lines[$index].StartsWith('  - ')) {
      break
    }
    if ($lines[$index].Trim() -eq 'run: |') {
      $runLine = $index
      break
    }
  }

  if ($runLine -lt 0) {
    throw "Could not find the run block for action step '$StepName'."
  }

  $scriptLines = [System.Collections.Generic.List[string]]::new()
  for ($index = $runLine + 1; $index -lt $lines.Count; $index++) {
    $line = $lines[$index]
    if ($line.StartsWith('  - ') -or $line.StartsWith('    uses:') -or $line.StartsWith('    with:') -or $line.StartsWith('    shell:') -or $line -match '^\S') {
      break
    }
    if ([string]::IsNullOrWhiteSpace($line)) {
      $scriptLines.Add('')
      continue
    }
    if (-not $line.StartsWith('      ')) {
      throw "Unexpected indentation in the '$StepName' run block: $line"
    }
    $scriptLines.Add($line.Substring(6))
  }

  return $scriptLines -join "`n"
}

function Get-GitHubOutputValues {
  param(
    [string] $Text,
    [string] $Name
  )

  $lines = $Text -split "\r?\n"
  for ($index = 0; $index -lt $lines.Count; $index++) {
    $line = $lines[$index]
    if ($line -match "^$([Regex]::Escape($Name))=(?<value>.*)$") {
      if ([string]::IsNullOrEmpty($Matches.value)) {
        return @()
      }
      return @($Matches.value)
    }

    if ($line -match "^$([Regex]::Escape($Name))<<(?<delimiter>.+)$") {
      $values = [System.Collections.Generic.List[string]]::new()
      $delimiter = $Matches.delimiter
      for ($inner = $index + 1; $inner -lt $lines.Count; $inner++) {
        if ($lines[$inner] -eq $delimiter) {
          return $values.ToArray()
        }
        if (-not [string]::IsNullOrEmpty($lines[$inner])) {
          $values.Add($lines[$inner])
        }
      }

      throw "Output '$Name' did not terminate with its delimiter."
    }
  }

  throw "Could not find output '$Name'."
}

function Invoke-ResolveSdkPlan {
  param(
    [object[]] $ReleaseIndexChannels,
    [string[]] $InstalledSdkVersions,
    [bool] $IncludePreview,
    [string] $VersionPrecision = 'major',
    [string] $SdkRoot = 'C:\mock',
    [int] $DotnetExitCode = 0,
    [switch] $DotnetUnavailable,
    [hashtable] $SourceFailures = @{},
    # JSON returned by a host instead of the healthy release index.
    [hashtable] $SourceResponses = @{}
  )

  $resolveScript = Get-RunScript -StepName 'Resolve required .NET SDK versions'
  $resolveScript = $resolveScript.Replace('${{ inputs.includePreview }}', $IncludePreview.ToString().ToLowerInvariant())
  if ($DotnetUnavailable) {
    $resolveScript = $resolveScript.Replace('$dotnet = Get-Command dotnet -ErrorAction SilentlyContinue', '$dotnet = $null')
  }

  $script:mockReleaseIndex = [pscustomobject]@{ 'releases-index' = $ReleaseIndexChannels }
  $script:mockDotnetSdkLines = @($InstalledSdkVersions | ForEach-Object { "$_ [$SdkRoot]" })
  $script:mockDotnetExitCode = $DotnetExitCode
  $script:mockSourceFailures = $SourceFailures.Clone()
  $script:mockSourceResponses = $SourceResponses
  $script:mockIndexRequests = [System.Collections.Generic.List[string]]::new()

  $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "install-dotnet-contract-$([Guid]::NewGuid().ToString('N'))"
  $outputPath = Join-Path $tempRoot 'github-output.txt'
  New-Item -ItemType Directory -Path $tempRoot | Out-Null

  $previousOutput = $env:GITHUB_OUTPUT
  $previousPrecision = $env:CB_DOTNET_VERSION_PRECISION
  $previousExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
  $existingDotnetFunction = Get-Item -LiteralPath Function:\dotnet -ErrorAction SilentlyContinue
  try {
    $env:GITHUB_OUTPUT = $outputPath
    $env:CB_DOTNET_VERSION_PRECISION = $VersionPrecision
    Set-Content -LiteralPath $outputPath -Value ''

    function dotnet {
      param([Parameter(ValueFromRemainingArguments = $true)] $DotnetArguments)

      if ([string]::Join(' ', $DotnetArguments) -ne '--list-sdks') {
        throw 'The resolver must inspect installed SDKs with dotnet --list-sdks.'
      }
      $global:LASTEXITCODE = $script:mockDotnetExitCode
      return $script:mockDotnetSdkLines
    }

    # Functions take precedence over cmdlets, so these replace the network and the backoff delay.
    function Invoke-RestMethod {
      param([string] $Uri, [int] $TimeoutSec, [int] $OperationTimeoutSeconds)

      if ($OperationTimeoutSeconds -le 0) { throw 'A stalled release index response must time out.' }
      $script:mockIndexRequests.Add($Uri)
      $hostName = ([Uri]$Uri).Host
      if ($script:mockSourceFailures[$hostName] -gt 0) {
        $script:mockSourceFailures[$hostName]--
        throw "503 (Backend.max_conn reached) from $hostName"
      }
      if ($script:mockSourceResponses.ContainsKey($hostName)) {
        return $script:mockSourceResponses[$hostName] | ConvertFrom-Json
      }
      return $script:mockReleaseIndex
    }
    function Start-Sleep { param([double] $Seconds) }

    $messages = @(& { Invoke-Expression $resolveScript } 6>&1)

    $rawOutput = Get-Content -LiteralPath $outputPath -Raw
    return [pscustomobject]@{
      MissingVersions = @(Get-GitHubOutputValues -Text $rawOutput -Name 'missingVersions')
      DnxSdkVersion = @(Get-GitHubOutputValues -Text $rawOutput -Name 'dnxSdkVersion') -join ''
      DnxReleasesJson = @(Get-GitHubOutputValues -Text $rawOutput -Name 'dnxReleasesJson') -join ''
      Log = $messages -join "`n"
      IndexRequests = @($script:mockIndexRequests)
    }
  }
  finally {
    if ($null -eq $existingDotnetFunction) {
      Remove-Item -LiteralPath Function:\dotnet -ErrorAction SilentlyContinue
    }
    else {
      Set-Item -LiteralPath Function:\dotnet -Value $existingDotnetFunction.ScriptBlock
    }

    if ($null -eq $previousOutput) {
      Remove-Item Env:GITHUB_OUTPUT -ErrorAction SilentlyContinue
    }
    else {
      $env:GITHUB_OUTPUT = $previousOutput
    }
    if ($null -eq $previousPrecision) {
      Remove-Item Env:CB_DOTNET_VERSION_PRECISION -ErrorAction SilentlyContinue
    }
    else {
      $env:CB_DOTNET_VERSION_PRECISION = $previousPrecision
    }
    if ($null -eq $previousExitCode) {
      Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    }
    else {
      $global:LASTEXITCODE = $previousExitCode.Value
    }

    $tempPath = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    $resolvedTempRoot = [System.IO.Path]::GetFullPath($tempRoot)
    if (-not $resolvedTempRoot.StartsWith($tempPath, [System.StringComparison]::OrdinalIgnoreCase)) {
      throw "Refusing to remove contract-test path outside the temporary directory: $resolvedTempRoot"
    }
    Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force

    Remove-Variable -Name mockReleaseIndex -Scope Script -ErrorAction SilentlyContinue
    Remove-Variable -Name mockDotnetSdkLines -Scope Script -ErrorAction SilentlyContinue
    Remove-Variable -Name mockDotnetExitCode -Scope Script -ErrorAction SilentlyContinue
  }
}

$stableAndPreviewChannels = @(
  [pscustomobject]@{
    'channel-version' = '8.0'
    'releases.json' = 'https://example.invalid/8.0/releases.json'
    'latest-sdk' = '8.0.425'
    product = '.NET'
    'release-type' = 'lts'
    'support-phase' = 'maintenance'
  },
  [pscustomobject]@{
    'channel-version' = '9.0'
    'releases.json' = 'https://example.invalid/9.0/releases.json'
    'latest-sdk' = '9.0.318'
    product = '.NET'
    'release-type' = 'sts'
    'support-phase' = 'maintenance'
  },
  [pscustomobject]@{
    'channel-version' = '10.0'
    'releases.json' = 'https://example.invalid/10.0/releases.json'
    'latest-sdk' = '10.0.401'
    product = '.NET'
    'release-type' = 'lts'
    'support-phase' = 'active'
  },
  [pscustomobject]@{
    'channel-version' = '11.0'
    'releases.json' = 'https://example.invalid/11.0/releases.json'
    'latest-sdk' = '11.0.100-rc.1.26425.128'
    product = '.NET'
    'release-type' = 'sts'
    'support-phase' = 'go-live'
  },
  [pscustomobject]@{
    'channel-version' = '7.0'
    'releases.json' = 'https://example.invalid/7.0/releases.json'
    'latest-sdk' = '7.0.410'
    product = '.NET'
    'release-type' = 'sts'
    'support-phase' = 'eol'
  }
)

$gaOnlyResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('10.0.401') -IncludePreview:$false
Assert-SequenceEqual -Actual $gaOnlyResult.MissingVersions -Expected @('9.0.318') -Message 'The action must install only the current GA LTS and STS SDKs.'

$previewResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.401') -IncludePreview:$true
Assert-SequenceEqual -Actual $previewResult.MissingVersions -Expected @('11.0.100-rc.1.26425.128') -Message 'The action must install the preview/go-live SDK only when requested.'

$alreadyInstalledResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.401') -IncludePreview:$false
Assert-Equal -Actual $alreadyInstalledResult.MissingVersions.Count -Expected 0 -Message 'The action must skip setup-dotnet when all required GA SDKs are already installed.'

$olderPatches = @('9.0.317', '10.0.400')
$majorResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions $olderPatches -IncludePreview:$false
Assert-Equal -Actual $majorResult.MissingVersions.Count -Expected 0 -Message 'The default major precision must reuse older installed patches instead of downloading both SDKs again.'
Assert-Contains -Text $majorResult.Log -Expected 'Version precision: major' -Message 'Diagnostics must identify the matching policy.'
Assert-Contains -Text $majorResult.Log -Expected '10.0.400' -Message 'Diagnostics must identify the actual reused SDK.'

$precisionCases = @(
  @{ Name = 'major accepts another minor'; Precision = 'major'; Installed = @('9.1.100', '10.1.100'); Missing = @() },
  @{ Name = 'minor rejects another minor'; Precision = 'minor'; Installed = @('9.1.100', '10.1.100'); Missing = @('10.0.401', '9.0.318') },
  @{ Name = 'minor accepts older patches and feature bands'; Precision = 'minor'; Installed = @('9.0.100', '10.0.100'); Missing = @() },
  @{ Name = 'patch rejects older patches'; Precision = 'patch'; Installed = $olderPatches; Missing = @('10.0.401', '9.0.318') },
  @{ Name = 'patch rejects newer patches'; Precision = 'patch'; Installed = @('9.0.319', '10.0.402'); Missing = @('10.0.401', '9.0.318') },
  @{ Name = 'patch accepts exact versions'; Precision = 'patch'; Installed = @('9.0.318', '10.0.401'); Missing = @() },
  @{ Name = 'major rejects unrelated majors and textual prefixes'; Precision = 'major'; Installed = @('8.0.425', '90.0.100', '100.0.100'); Missing = @('10.0.401', '9.0.318') },
  @{ Name = 'minor rejects textual prefixes'; Precision = 'minor'; Installed = @('9.01.100', '10.01.100'); Missing = @('10.0.401', '9.0.318') },
  @{ Name = 'major installs only the missing major'; Precision = 'major'; Installed = @('10.0.100'); Missing = @('9.0.318') },
  @{ Name = 'empty SDK inventory installs both GA SDKs'; Precision = 'major'; Installed = @(); Missing = @('10.0.401', '9.0.318') }
)
foreach ($case in $precisionCases) {
  $result = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions $case.Installed -IncludePreview:$false -VersionPrecision $case.Precision
  Assert-SequenceEqual -Actual $result.MissingVersions -Expected $case.Missing -Message $case.Name
}

foreach ($precision in @('major', 'minor', 'patch')) {
  $previewOnlyResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318-preview.1', '10.0.401-rc.1') -IncludePreview:$false -VersionPrecision $precision
  Assert-SequenceEqual -Actual $previewOnlyResult.MissingVersions -Expected @('10.0.401', '9.0.318') -Message 'A preview SDK must never satisfy a GA requirement.'

  $olderPreviewResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.401', '11.0.100-preview.1') -IncludePreview:$true -VersionPrecision $precision
  $expectedPreview = @()
  if ($precision -eq 'patch') {
    $expectedPreview = @('11.0.100-rc.1.26425.128')
  }
  Assert-SequenceEqual -Actual $olderPreviewResult.MissingVersions -Expected $expectedPreview -Message 'Preview matching must follow the requested precision, including the complete prerelease suffix for patch.'
}

$exactPreviewResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.401', '11.0.100-rc.1.26425.128') -IncludePreview:$true -VersionPrecision 'patch'
Assert-Equal -Actual $exactPreviewResult.MissingVersions.Count -Expected 0 -Message 'Patch precision must reuse an exact preview version.'

foreach ($precision in @('major', 'minor')) {
  $stableForPreviewResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.401', '11.0.100') -IncludePreview:$true -VersionPrecision $precision
  Assert-SequenceEqual -Actual $stableForPreviewResult.MissingVersions -Expected @('11.0.100-rc.1.26425.128') -Message 'A stable SDK must not satisfy a preview requirement.'

  $otherMinorPreviewResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.401', '11.1.100-preview.1') -IncludePreview:$true -VersionPrecision $precision
  $expectedPreview = @()
  if ($precision -eq 'minor') {
    $expectedPreview = @('11.0.100-rc.1.26425.128')
  }
  Assert-SequenceEqual -Actual $otherMinorPreviewResult.MissingVersions -Expected $expectedPreview -Message 'Major and minor precision must also differ when matching preview SDKs.'
}

$multipleInstalledResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.99', '10.0.100', '11.0.100-preview.1') -IncludePreview:$false
Assert-Equal -Actual $multipleInstalledResult.MissingVersions.Count -Expected 0 -Message 'Multiple installed versions must not trigger unnecessary installations or opt into previews.'
Assert-Contains -Text $multipleInstalledResult.Log -Expected 'Already installed matching SDKs: 10.0.100, 9.0.318' -Message 'Diagnostics must choose the highest matching installed SDK using numeric version order.'

foreach ($sdkRoot in @('C:\Program Files\dotnet\sdk', '/usr/share/dotnet/sdk', '/usr/local/share/dotnet/sdk')) {
  $pathResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions $olderPatches -IncludePreview:$false -SdkRoot $sdkRoot
  Assert-Equal -Actual $pathResult.MissingVersions.Count -Expected 0 -Message "SDK detection must handle paths from each supported OS: $sdkRoot"
}

$missingDotnetResult = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @() -IncludePreview:$false -DotnetUnavailable
Assert-SequenceEqual -Actual $missingDotnetResult.MissingVersions -Expected @('10.0.401', '9.0.318') -Message 'A runner without dotnet must install the required SDKs.'

foreach ($invalidPrecision in @('', 'latest', 'major.minor')) {
  Assert-Throws -Action { Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @() -VersionPrecision $invalidPrecision } -Expected 'versionPrecision must be one of: major, minor, patch.'
}
$previewOnlyChannels = @($stableAndPreviewChannels | Where-Object { $_.'support-phase' -in @('preview', 'go-live') })
Assert-Throws -Action { Invoke-ResolveSdkPlan -ReleaseIndexChannels $previewOnlyChannels -InstalledSdkVersions @() } -Expected 'Unable to resolve the current GA LTS or STS .NET SDK'
Assert-Throws -Action { Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.0.401') -DotnetExitCode 42 } -Expected 'dotnet --list-sdks failed with exit code 42'

$cdnHost = 'builds.dotnet.microsoft.com'
$mirrorHost = 'raw.githubusercontent.com'
$indexArguments = @{ ReleaseIndexChannels = $stableAndPreviewChannels; InstalledSdkVersions = @('9.0.318', '10.0.401'); IncludePreview = $false }

$healthyResult = Invoke-ResolveSdkPlan @indexArguments
Assert-SequenceEqual -Actual @($healthyResult.IndexRequests | ForEach-Object { ([Uri]$_).Host }) -Expected @($cdnHost) -Message 'A healthy run must read the release index once, from the Microsoft CDN.'

$fallbackResult = Invoke-ResolveSdkPlan @indexArguments -SourceFailures @{ $cdnHost = 1 }
Assert-SequenceEqual -Actual @($fallbackResult.IndexRequests | ForEach-Object { ([Uri]$_).Host }) -Expected @($cdnHost, $mirrorHost) -Message 'A failing CDN must fall back to the GitHub copy.'
Assert-Contains -Text $fallbackResult.Log -Expected 'Backend.max_conn reached' -Message 'The upstream error must remain visible.'

$retryResult = Invoke-ResolveSdkPlan @indexArguments -SourceFailures @{ $cdnHost = 2; $mirrorHost = 2 }
Assert-SequenceEqual -Actual @($retryResult.IndexRequests | ForEach-Object { ([Uri]$_).Host }) -Expected @($cdnHost, $mirrorHost, $cdnHost, $mirrorHost, $cdnHost) -Message 'Transient failures of both sources must be retried.'
Assert-Equal -Actual $retryResult.DnxSdkVersion -Expected '10.0.401' -Message 'A retried download must resolve the same plan.'

Assert-Throws -Action { Invoke-ResolveSdkPlan @indexArguments -SourceFailures @{ $cdnHost = 4; $mirrorHost = 4 } } -Expected 'Unable to download the .NET release index'

$invalidIndexError = 'The response is not a .NET release index with at least one channel.'
foreach ($invalidIndex in @('null', '{}', '{ "releases-index": null }', '{ "releases-index": [] }', '{ "releases-index": [null] }')) {
  $invalidPrimaryResult = Invoke-ResolveSdkPlan @indexArguments -SourceResponses @{ $cdnHost = $invalidIndex }
  Assert-SequenceEqual -Actual @($invalidPrimaryResult.IndexRequests | ForEach-Object { ([Uri]$_).Host }) -Expected @($cdnHost, $mirrorHost) -Message "An invalid CDN response must fall back to the GitHub copy: $invalidIndex"
  Assert-Equal -Actual $invalidPrimaryResult.DnxSdkVersion -Expected '10.0.401' -Message "The plan must be resolved from the healthy GitHub copy: $invalidIndex"
  Assert-Contains -Text $invalidPrimaryResult.Log -Expected $invalidIndexError -Message "The rejected response must be logged: $invalidIndex"
  Assert-Throws -Action { Invoke-ResolveSdkPlan @indexArguments -SourceResponses @{ $cdnHost = $invalidIndex; $mirrorHost = $invalidIndex } } -Expected $invalidIndexError
}

$authorityCases = @(
  @{ Name = 'an installed SDK newer than a missing one is the dnx authority'; Installed = @('10.0.401'); Preview = $false; Precision = 'major'; Expected = '10.0.401'; Channel = '10.0' },
  @{ Name = 'a missing SDK is the dnx authority when it is the newest'; Installed = @('9.0.318'); Preview = $false; Precision = 'major'; Expected = '10.0.401'; Channel = '10.0' },
  @{ Name = 'the reused installed patch, not the resolved latest SDK, is the dnx authority'; Installed = $olderPatches; Preview = $false; Precision = 'major'; Expected = '10.0.400'; Channel = '10.0' },
  @{ Name = 'a missing preview SDK is the dnx authority when previews are requested'; Installed = @('9.0.318', '10.0.401'); Preview = $true; Precision = 'major'; Expected = '11.0.100-rc.1.26425.128'; Channel = '11.0' },
  @{ Name = 'installed SDKs outside the ensured set do not become the dnx authority'; Installed = @('9.0.318', '10.0.401', '11.0.100-preview.1'); Preview = $false; Precision = 'major'; Expected = '10.0.401'; Channel = '10.0' },
  @{ Name = 'the dnx authority uses semantic version order'; Installed = @('9.0.318', '10.0.99', '10.0.100'); Preview = $false; Precision = 'major'; Expected = '10.0.100'; Channel = '10.0' }
)
foreach ($case in $authorityCases) {
  $result = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions $case.Installed -IncludePreview:$case.Preview -VersionPrecision $case.Precision
  Assert-Equal -Actual $result.DnxSdkVersion -Expected $case.Expected -Message $case.Name
  Assert-Equal -Actual $result.DnxReleasesJson -Expected "https://example.invalid/$($case.Channel)/releases.json" -Message "$($case.Name): release metadata must come from the authority's channel."
  Assert-Contains -Text $result.Log -Expected "dnx launcher authority: SDK $($case.Expected)" -Message 'Diagnostics must identify the dnx launcher authority.'
}
$otherMinorAuthority = Invoke-ResolveSdkPlan -ReleaseIndexChannels $stableAndPreviewChannels -InstalledSdkVersions @('9.0.318', '10.1.100') -IncludePreview:$false
Assert-Equal -Actual $otherMinorAuthority.DnxSdkVersion -Expected '10.1.100' -Message 'A reused SDK from another minor channel remains the dnx authority.'
Assert-Equal -Actual $otherMinorAuthority.DnxReleasesJson -Expected '' -Message 'An authority without a published channel must not borrow another channel''s release metadata.'

$launcherName = if ($IsWindows) { 'dnx.cmd' } else { 'dnx' }
$runtimeIdentifier = [System.Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier
$archiveName = if ($IsWindows) { "dotnet-runtime-$runtimeIdentifier.zip" } else { "dotnet-runtime-$runtimeIdentifier.tar.gz" }
$officialLauncher = [System.Text.Encoding]::ASCII.GetBytes("official launcher for SDK 11.0.101`r`nendlocal & exit /b %ERRORLEVEL%`r`n")
$staleLauncher = [System.Text.Encoding]::ASCII.GetBytes("stale launcher`r`nendlocal`r`n")
$executableMode = [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute'

function New-RuntimeArchive {
  param(
    [string] $Path,
    [byte[]] $Launcher
  )

  $file = [System.IO.File]::Create($Path)
  try {
    if ($IsWindows) {
      $zip = [System.IO.Compression.ZipArchive]::new($file, [System.IO.Compression.ZipArchiveMode]::Create)
      $hostEntry = $zip.CreateEntry('dotnet.exe').Open()
      $hostEntry.Write([byte[]](1, 2, 3), 0, 3)
      $hostEntry.Dispose()
      if ($null -ne $Launcher) {
        $entry = $zip.CreateEntry($launcherName).Open()
        $entry.Write($Launcher, 0, $Launcher.Length)
        $entry.Dispose()
      }
      $zip.Dispose()
    }
    else {
      $gzip = [System.IO.Compression.GZipStream]::new($file, [System.IO.Compression.CompressionLevel]::Fastest)
      $tar = [System.Formats.Tar.TarWriter]::new($gzip, [System.Formats.Tar.TarEntryFormat]::Pax, $false)
      $hostEntry = [System.Formats.Tar.PaxTarEntry]::new([System.Formats.Tar.TarEntryType]::RegularFile, './dotnet')
      $hostEntry.DataStream = [System.IO.MemoryStream]::new([byte[]](1, 2, 3))
      $tar.WriteEntry($hostEntry)
      if ($null -ne $Launcher) {
        $entry = [System.Formats.Tar.PaxTarEntry]::new([System.Formats.Tar.TarEntryType]::RegularFile, "./$launcherName")
        $entry.Mode = $executableMode
        $entry.DataStream = [System.IO.MemoryStream]::new($Launcher)
        $tar.WriteEntry($entry)
      }
      $tar.Dispose()
      $gzip.Dispose()
    }
  }
  finally {
    $file.Dispose()
  }
}

function New-LauncherSandbox {
  param(
    [AllowNull()] [byte[]] $CurrentLauncher,
    [string] $SdkVersion = '11.0.101',
    [string[]] $OtherSdkDirectories = @(),
    [switch] $SdkMissing
  )

  $root = Join-Path ([System.IO.Path]::GetTempPath()) "install-dotnet-dnx-$([Guid]::NewGuid().ToString('N'))"
  $dotnetRoot = Join-Path $root 'dotnet root'
  New-Item -ItemType Directory -Path (Join-Path $dotnetRoot 'sdk') -Force | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $root 'toolcache') | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $root 'temp') | Out-Null
  $dotnetName = if ($IsWindows) { 'dotnet.exe' } else { 'dotnet' }
  [System.IO.File]::WriteAllBytes((Join-Path $dotnetRoot $dotnetName), [byte[]](0))
  if (-not $SdkMissing) {
    New-Item -ItemType Directory -Path (Join-Path $dotnetRoot 'sdk' $SdkVersion) | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $dotnetRoot 'sdk' $SdkVersion 'dotnet.dll'), [byte[]](0))
  }
  foreach ($directory in $OtherSdkDirectories) {
    New-Item -ItemType Directory -Path (Join-Path $dotnetRoot 'sdk' $directory) | Out-Null
  }
  if ($null -ne $CurrentLauncher) {
    [System.IO.File]::WriteAllBytes((Join-Path $dotnetRoot $launcherName), $CurrentLauncher)
    if (-not $IsWindows) {
      [System.IO.File]::SetUnixFileMode((Join-Path $dotnetRoot $launcherName), $executableMode)
    }
  }

  return [pscustomobject]@{
    Root = $root
    DotnetRoot = $dotnetRoot
    DotnetPath = Join-Path $dotnetRoot $dotnetName
    LauncherPath = Join-Path $dotnetRoot $launcherName
    ToolCache = Join-Path $root 'toolcache'
    CachePath = Join-Path $root 'toolcache' 'install-dotnet-dnx' $SdkVersion $runtimeIdentifier $launcherName
  }
}

function Remove-LauncherSandbox {
  param([object] $Sandbox)

  $tempPath = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
  $resolvedRoot = [System.IO.Path]::GetFullPath($Sandbox.Root)
  if (-not $resolvedRoot.StartsWith($tempPath, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing to remove launcher sandbox outside the temporary directory: $resolvedRoot"
  }
  Get-ChildItem -LiteralPath $resolvedRoot -Recurse -File | ForEach-Object { $_.IsReadOnly = $false }
  Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
}

function New-ReleaseMetadata {
  param(
    [string] $ArchivePath,
    [string] $SdkVersion = '11.0.101',
    [string] $ArchiveName = $archiveName,
    [string] $Hash
  )

  if ([string]::IsNullOrEmpty($Hash)) {
    $Hash = (Get-FileHash -LiteralPath $ArchivePath -Algorithm SHA512).Hash.ToLowerInvariant()
  }
  return [pscustomobject]@{
    releases = @(
      [pscustomobject]@{
        'release-version' = '11.0.2'
        sdks = @([pscustomobject]@{ version = '11.0.200' })
        runtime = [pscustomobject]@{ version = '11.0.2'; files = @() }
      },
      [pscustomobject]@{
        'release-version' = '11.0.1'
        sdks = @([pscustomobject]@{ version = $SdkVersion }, [pscustomobject]@{ version = '11.0.100' })
        runtime = [pscustomobject]@{
          version = '11.0.1'
          files = @([pscustomobject]@{ name = $ArchiveName; url = 'https://example.invalid/dotnet-runtime-archive'; hash = $Hash })
        }
      }
    )
  }
}

function Invoke-AlignDnxLauncher {
  param(
    [object] $Sandbox,
    [object] $Releases,
    [string] $ArchivePath,
    [string] $SdkVersion = '11.0.101',
    [string] $ReleasesJson = 'https://example.invalid/11.0/releases.json',
    [string] $RunnerEnvironment = 'github-hosted',
    [string] $ConfiguredRoot = '',
    [string] $DotnetPath = $Sandbox.DotnetPath,
    [string] $ActiveDnxPath = $Sandbox.LauncherPath,
    [System.Collections.IDictionary] $ExtraReplacements = @{},
    [int] $MetadataFailures = 0,
    [int] $DownloadFailures = 0
  )

  $alignScript = Get-RunScript -StepName 'Align dnx launcher with the newest ensured .NET SDK'
  $replacements = [ordered]@{
    '$dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1' = '$dotnet = [pscustomobject]@{ Source = $script:mockDotnetPath }'
    '$activeDnx = Get-Command dnx -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1' = '$activeDnx = if ($script:mockActiveDnxPath) { [pscustomobject]@{ Source = $script:mockActiveDnxPath } } else { $null }'
  }
  foreach ($extra in $ExtraReplacements.GetEnumerator()) {
    $replacements[$extra.Key] = $extra.Value
  }
  foreach ($replacement in $replacements.GetEnumerator()) {
    if (-not $alignScript.Contains($replacement.Key)) {
      throw "The dnx alignment step no longer contains the mocked line: $($replacement.Key)"
    }
    $alignScript = $alignScript.Replace($replacement.Key, $replacement.Value)
  }

  $script:mockDotnetPath = $DotnetPath
  $script:mockActiveDnxPath = $ActiveDnxPath
  $script:mockReleases = $Releases
  $script:mockArchivePath = $ArchivePath
  $script:mockMetadataRequests = 0
  $script:mockDownloads = 0
  $script:mockMetadataFailures = $MetadataFailures
  $script:mockDownloadFailures = $DownloadFailures

  # Functions take precedence over cmdlets, so these replace the network and the backoff delay.
  function Invoke-RestMethod {
    param([string] $Uri, [int] $TimeoutSec, [int] $OperationTimeoutSeconds)

    if ($OperationTimeoutSeconds -le 0) { throw 'A stalled metadata response must time out.' }
    $script:mockMetadataRequests++
    if ($script:mockMetadataRequests -le $script:mockMetadataFailures) { throw 'Connection reset by peer (metadata).' }
    return $script:mockReleases
  }
  function Invoke-WebRequest {
    param([string] $Uri, [string] $OutFile, [int] $TimeoutSec, [int] $OperationTimeoutSeconds)

    if ($OperationTimeoutSeconds -le 0) { throw 'A stalled archive response must time out.' }
    $script:mockDownloads++
    if ($script:mockDownloads -le $script:mockDownloadFailures) {
      # An interrupted transfer leaves a partial file behind.
      Set-Content -LiteralPath $OutFile -Value 'partial'
      throw 'The response ended prematurely (archive).'
    }
    Copy-Item -LiteralPath $script:mockArchivePath -Destination $OutFile -Force
  }
  function Start-Sleep { param([double] $Seconds) }

  $variables = @{
    GITHUB_ENV = Join-Path $Sandbox.Root 'github-env.txt'
    DOTNET_ROOT = $ConfiguredRoot
    CB_DOTNET_DNX_SDK_VERSION = $SdkVersion
    CB_DOTNET_DNX_RELEASES_JSON = $ReleasesJson
    RUNNER_TOOL_CACHE = $Sandbox.ToolCache
    RUNNER_TEMP = Join-Path $Sandbox.Root 'temp'
    RUNNER_ENVIRONMENT = $RunnerEnvironment
  }
  $previous = @{}
  foreach ($name in $variables.Keys) {
    $previous[$name] = [Environment]::GetEnvironmentVariable($name)
    [Environment]::SetEnvironmentVariable($name, $variables[$name])
  }
  try {
    $messages = @(& { Invoke-Expression $alignScript } 6>&1)
    return [pscustomobject]@{
      Log = $messages -join "`n"
      Downloads = $script:mockDownloads
      MetadataRequests = $script:mockMetadataRequests
    }
  }
  finally {
    foreach ($name in $variables.Keys) {
      [Environment]::SetEnvironmentVariable($name, $previous[$name])
    }
  }
}

function Assert-LauncherBytes {
  param(
    [string] $Path,
    [byte[]] $Expected,
    [string] $Message
  )

  if (-not (Test-Path -LiteralPath $Path)) {
    throw "$Message The launcher does not exist: $Path"
  }
  if ([System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Path)) -cne [System.Convert]::ToBase64String($Expected)) {
    throw "$Message The launcher content differs: $Path"
  }
  if (-not $IsWindows -and [System.IO.File]::GetUnixFileMode($Path) -ne $executableMode) {
    throw "$Message The launcher must keep the official executable mode: $Path"
  }
}

$fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) "install-dotnet-archives-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $fixtureRoot | Out-Null
try {
  $runtimeArchive = Join-Path $fixtureRoot $archiveName
  New-RuntimeArchive -Path $runtimeArchive -Launcher $officialLauncher
  $launcherlessArchive = Join-Path $fixtureRoot "launcherless-$archiveName"
  New-RuntimeArchive -Path $launcherlessArchive -Launcher $null
  $releases = New-ReleaseMetadata -ArchivePath $runtimeArchive

  # A stale launcher is replaced with the official bytes; a second run is a cached no-op.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
  try {
    $first = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $officialLauncher -Message 'A stale dnx launcher must be replaced with the official launcher.'
    Assert-Equal -Actual $first.Downloads -Expected 1 -Message 'A stale launcher requires exactly one verified runtime archive download.'
    Assert-Contains -Text $first.Log -Expected 'replaced stale launcher' -Message 'Diagnostics must state that the launcher was corrected.'
    Assert-Contains -Text $first.Log -Expected "dotnet root: $($sandbox.DotnetRoot)" -Message 'Diagnostics must identify the dotnet root.'
    Assert-Contains -Text $first.Log -Expected 'SDK 11.0.101' -Message 'Diagnostics must identify the launcher authority.'
    Assert-Contains -Text $first.Log -Expected "$archiveName from .NET 11.0.1" -Message 'Diagnostics must identify the additional download.'
    Assert-Contains -Text $first.Log -Expected 'SHA512 verified' -Message 'Diagnostics must state that the download was verified.'
    if ($first.Log.Contains('::warning')) {
      throw "A hosted runner correction must not emit warnings. Log: $($first.Log)"
    }
    Assert-LauncherBytes -Path $sandbox.CachePath -Expected $officialLauncher -Message 'The verified launcher must be cached for the runner.'
    if (@(Get-ChildItem -LiteralPath (Join-Path $sandbox.Root 'temp')).Count -ne 0) {
      throw 'The downloaded runtime archive must be removed.'
    }
    if (@(Get-ChildItem -LiteralPath $sandbox.DotnetRoot -File).Count -ne 2) {
      throw 'Only the dnx launcher may be added to or changed in the dotnet root.'
    }

    $writeTime = (Get-Item -LiteralPath $sandbox.LauncherPath).LastWriteTimeUtc
    Start-Sleep -Milliseconds 50
    $second = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -ConfiguredRoot $sandbox.DotnetRoot
    Assert-Equal -Actual (Get-Content (Join-Path $sandbox.Root 'github-env.txt') -Raw).Trim() -Expected "DOTNET_ROOT=$($sandbox.DotnetRoot)" -Message 'A configured DOTNET_ROOT must not be exported again.'
    Assert-Equal -Actual $second.Downloads -Expected 0 -Message 'Repeated execution must not download the runtime archive again.'
    Assert-Equal -Actual $second.MetadataRequests -Expected 0 -Message 'Repeated execution must not query release metadata again.'
    Assert-Equal -Actual (Get-Item -LiteralPath $sandbox.LauncherPath).LastWriteTimeUtc -Expected $writeTime -Message 'Repeated execution must not rewrite the launcher.'
    Assert-Contains -Text $second.Log -Expected 'already current | download: none' -Message 'Diagnostics must state that the launcher was already current.'
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # Interrupted connections are retried, for the metadata as well as for a partially written archive.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
  try {
    $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -MetadataFailures 1 -DownloadFailures 3
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $officialLauncher -Message 'An interrupted download must be retried.'
    Assert-Equal -Actual $result.MetadataRequests -Expected 2 -Message 'Interrupted metadata must be requested again.'
    Assert-Equal -Actual $result.Downloads -Expected 4 -Message 'An interrupted archive must be downloaded again.'
    Assert-Contains -Text $result.Log -Expected 'attempt 1 of 4): Connection reset by peer (metadata).' -Message 'Each failed metadata request must be logged.'
    Assert-Contains -Text $result.Log -Expected 'attempt 3 of 4): The response ended prematurely (archive).' -Message 'Each failed archive download must be logged.'
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # Persistent interruptions fail a hosted job with the upstream error and leave the launcher unchanged.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
  try {
    Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -DownloadFailures 4 } -Expected 'The response ended prematurely (archive).'
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $staleLauncher -Message 'A failed download must leave the launcher unchanged.'
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # An already-correct launcher is verified but never rewritten.
  $sandbox = New-LauncherSandbox -CurrentLauncher $officialLauncher
  try {
    $writeTime = (Get-Item -LiteralPath $sandbox.LauncherPath).LastWriteTimeUtc
    Start-Sleep -Milliseconds 50
    $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -RunnerEnvironment 'self-hosted'
    Assert-Equal -Actual (Get-Item -LiteralPath $sandbox.LauncherPath).LastWriteTimeUtc -Expected $writeTime -Message 'An already-correct launcher must not be rewritten.'
    Assert-Contains -Text $result.Log -Expected 'already current' -Message 'Diagnostics must state that the launcher was already current.'
    if ($result.Log.Contains('::warning')) {
      throw "An unchanged self-hosted installation must not emit warnings. Log: $($result.Log)"
    }
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # A missing launcher is installed from the official archive.
  $sandbox = New-LauncherSandbox -CurrentLauncher $null
  try {
    $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -ActiveDnxPath $null
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $officialLauncher -Message 'A missing dnx launcher must be installed.'
    Assert-Contains -Text $result.Log -Expected 'installed (was missing)' -Message 'Diagnostics must state that the launcher was missing.'
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # Self-hosted runners: a stale or missing launcher is reported with the verified replacement, never modified.
  foreach ($current in @($staleLauncher, $null)) {
    $sandbox = New-LauncherSandbox -CurrentLauncher $current
    try {
      $activeDnxPath = if ($null -eq $current) { '' } else { $sandbox.LauncherPath }
      $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -RunnerEnvironment 'self-hosted' -ActiveDnxPath $activeDnxPath
      if ($null -eq $current) {
        if (Test-Path -LiteralPath $sandbox.LauncherPath) {
          throw 'A missing launcher must not be created on a self-hosted runner.'
        }
      }
      else {
        Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $staleLauncher -Message 'A stale launcher on a self-hosted runner must not be modified.'
      }
      Assert-Contains -Text $result.Log -Expected "::warning title=dnx launcher out of date::'$($sandbox.LauncherPath)'" -Message 'A stale self-hosted launcher must be reported.'
      Assert-Contains -Text $result.Log -Expected "copy the verified launcher '$($sandbox.CachePath)'" -Message 'The self-hosted warning must name the verified replacement.'
      Assert-Contains -Text $result.Log -Expected 'left unchanged: self-hosted runner' -Message 'The summary must not claim a correction on a self-hosted runner.'
      Assert-LauncherBytes -Path $sandbox.CachePath -Expected $officialLauncher -Message 'The verified launcher must be available for the documented manual update.'
    }
    finally {
      Remove-LauncherSandbox -Sandbox $sandbox
    }
  }

  # Self-hosted runners: failing to obtain the official launcher is a warning and changes nothing.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
  try {
    $tampered = New-ReleaseMetadata -ArchivePath $runtimeArchive -Hash ('0' * 128)
    $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $tampered -ArchivePath $runtimeArchive -RunnerEnvironment 'self-hosted'
    Assert-Contains -Text $result.Log -Expected '::warning title=dnx launcher not checked::Unable to obtain the official dnx launcher for SDK 11.0.101: SHA512 mismatch' -Message 'A self-hosted acquisition failure must be reported as a warning.'
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $staleLauncher -Message 'A self-hosted acquisition failure must leave the launcher unchanged.'
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # No downgrades: a newer installed SDK keeps its launcher, without any download.
  foreach ($newerSdk in @('11.0.200', '12.0.100-preview.1.26101.1')) {
    $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher -OtherSdkDirectories @($newerSdk)
    try {
      $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive
      Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $staleLauncher -Message "A launcher must not be downgraded while SDK $newerSdk is installed."
      Assert-Equal -Actual $result.Downloads -Expected 0 -Message 'A skipped launcher must not trigger a download.'
      Assert-Equal -Actual (Get-Content (Join-Path $sandbox.Root 'github-env.txt') -Raw).Trim() -Expected "DOTNET_ROOT=$($sandbox.DotnetRoot)" -Message 'DOTNET_ROOT must be exported before skipping launcher alignment.'
      Assert-Equal -Actual $result.MetadataRequests -Expected 0 -Message 'A skipped launcher must not query release metadata.'
      Assert-Contains -Text $result.Log -Expected "left unchanged: newer SDK $newerSdk is installed" -Message 'The summary must explain why the launcher was left unchanged.'
    }
    finally {
      Remove-LauncherSandbox -Sandbox $sandbox
    }
  }

  # Older SDKs, the authority's own prerelease and non-SDK folders do not block a correction.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher -OtherSdkDirectories @('10.0.405', '11.0.101-rc.2.26501.1', 'NuGetFallbackFolder')
  try {
    Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive | Out-Null
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $officialLauncher -Message 'Only a newer SDK may prevent a correction.'
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # GitHub-hosted runners: failing to acquire or activate a required correction fails the action.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
  try {
    Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath (Join-Path $fixtureRoot 'unavailable.zip') } -Expected 'unavailable.zip'
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $staleLauncher -Message 'A failed download must leave the launcher unchanged.'
    $notActivated = @{ '[System.IO.File]::WriteAllBytes($launcherPath, $reference)' = '[System.IO.File]::WriteAllBytes($launcherPath, [byte[]](0))' }
    Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -ExtraReplacements $notActivated } -Expected "'$($sandbox.LauncherPath)' still differs from the official dnx launcher for SDK 11.0.101 after replacement."
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # A launcher shadowed on PATH is reported.
  $sandbox = New-LauncherSandbox -CurrentLauncher $officialLauncher
  try {
    $shadow = Join-Path $sandbox.Root $launcherName
    [System.IO.File]::WriteAllBytes($shadow, $officialLauncher)
    $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -ActiveDnxPath $shadow
    Assert-Contains -Text $result.Log -Expected "::warning title=dnx launcher shadowed::dnx on PATH resolves to '$shadow'" -Message 'A shadowed launcher must be reported.'
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  if (-not $IsWindows) {
    # A symlinked dotnet on PATH resolves to its real installation root.
    $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
    try {
      $link = Join-Path $sandbox.Root 'dotnet'
      New-Item -ItemType SymbolicLink -Path $link -Target $sandbox.DotnetPath | Out-Null
      Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -DotnetPath $link | Out-Null
      Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $officialLauncher -Message 'The launcher must be aligned in the real dotnet root behind a symlink.'
      if (Test-Path -LiteralPath (Join-Path $sandbox.Root $launcherName)) {
        throw 'The launcher must not be written next to the dotnet symlink.'
      }
    }
    finally {
      Remove-LauncherSandbox -Sandbox $sandbox
    }

    # Content is rewritten in place; the mode changes only when execute permission is missing,
    # because hosted Linux roots are writable without being owned by the runner user.
    $modeCases = @(
      @{ Name = 'an executable launcher keeps its broader mode'; Current = [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupWrite, GroupExecute, OtherRead, OtherWrite, OtherExecute'; Expected = [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupWrite, GroupExecute, OtherRead, OtherWrite, OtherExecute' },
      @{ Name = 'a non-executable launcher gets the official mode'; Current = [System.IO.UnixFileMode]'UserRead, UserWrite, GroupRead, OtherRead'; Expected = $executableMode }
    )
    foreach ($case in $modeCases) {
      $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
      try {
        [System.IO.File]::SetUnixFileMode($sandbox.LauncherPath, $case.Current)
        Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive | Out-Null
        Assert-Equal -Actual ([System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($sandbox.LauncherPath))) -Expected ([System.Convert]::ToBase64String($officialLauncher)) -Message "$($case.Name): the content must be replaced."
        Assert-Equal -Actual ([System.IO.File]::GetUnixFileMode($sandbox.LauncherPath)) -Expected $case.Expected -Message $case.Name
      }
      finally {
        Remove-LauncherSandbox -Sandbox $sandbox
      }
    }
  }

  # Integrity failures reject the archive and change nothing.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
  try {
    $tampered = New-ReleaseMetadata -ArchivePath $runtimeArchive -Hash ('0' * 128)
    Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $tampered -ArchivePath $runtimeArchive } -Expected 'SHA512 mismatch'
    Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $staleLauncher -Message 'A rejected archive must not change the launcher.'
    if (Test-Path -LiteralPath $sandbox.CachePath) {
      throw 'A rejected archive must not be cached.'
    }
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # Missing official sources leave the launcher unchanged with an actionable warning.
  $unavailableCases = @(
    @{ Name = 'an archive without a launcher'; Releases = (New-ReleaseMetadata -ArchivePath $launcherlessArchive); Archive = $launcherlessArchive; ReleasesJson = 'https://example.invalid/11.0/releases.json'; Expected = "$archiveName does not contain $launcherName" },
    @{ Name = 'an unpublished runtime identifier'; Releases = (New-ReleaseMetadata -ArchivePath $runtimeArchive -ArchiveName 'dotnet-runtime-other-rid.zip'); Archive = $runtimeArchive; ReleasesJson = 'https://example.invalid/11.0/releases.json'; Expected = "does not publish $archiveName" },
    @{ Name = 'an authority without release metadata'; Releases = $releases; Archive = $runtimeArchive; ReleasesJson = ''; Expected = 'No release metadata channel was found for SDK 11.0.101' }
  )
  foreach ($case in $unavailableCases) {
    $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
    try {
      $result = Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $case.Releases -ArchivePath $case.Archive -ReleasesJson $case.ReleasesJson
      Assert-Contains -Text $result.Log -Expected '::warning title=dnx launcher not aligned::' -Message "$($case.Name) must be reported as a warning."
      Assert-Contains -Text $result.Log -Expected $case.Expected -Message "$($case.Name) must explain why the launcher was not aligned."
      Assert-LauncherBytes -Path $sandbox.LauncherPath -Expected $staleLauncher -Message "$($case.Name) must leave the launcher unchanged."
    }
    finally {
      Remove-LauncherSandbox -Sandbox $sandbox
    }
  }

  # Incoherent installations fail fast.
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
  try {
    Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -SdkVersion '11.0.300' } -Expected "SDK 11.0.300 is not installed in the active dotnet root '$($sandbox.DotnetRoot)'"
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }
  $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher -SdkVersion '11.0.150'
  try {
    Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive -SdkVersion '11.0.150' } -Expected "SDK 11.0.150 was not found in 'https://example.invalid/11.0/releases.json'"
  }
  finally {
    Remove-LauncherSandbox -Sandbox $sandbox
  }

  # GitHub-hosted runners: a launcher that cannot be replaced fails with guidance. Root ignores Unix permissions, so skip it there.
  $canDenyWrites = $IsWindows -or ((& id -u) -ne '0')
  if ($canDenyWrites) {
    $sandbox = New-LauncherSandbox -CurrentLauncher $staleLauncher
    try {
      if ($IsWindows) {
        (Get-Item -LiteralPath $sandbox.LauncherPath).IsReadOnly = $true
      }
      else {
        [System.IO.File]::SetUnixFileMode($sandbox.LauncherPath, [System.IO.UnixFileMode]'UserRead, GroupRead, OtherRead')
      }
      Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive } -Expected "Unable to replace '$($sandbox.LauncherPath)'"
      Assert-Throws -Action { Invoke-AlignDnxLauncher -Sandbox $sandbox -Releases $releases -ArchivePath $runtimeArchive } -Expected 'DOTNET_INSTALL_DIR'
      Assert-Equal -Actual ([System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($sandbox.LauncherPath))) -Expected ([System.Convert]::ToBase64String($staleLauncher)) -Message 'A read-only launcher must remain unchanged.'
    }
    finally {
      if (-not $IsWindows) {
        [System.IO.File]::SetUnixFileMode($sandbox.LauncherPath, $executableMode)
      }
      Remove-LauncherSandbox -Sandbox $sandbox
    }
  }
}
finally {
  Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
}

if ($actionText -notmatch '(?m)^    uses: actions/setup-dotnet@(?:v\d+|[0-9a-f]{40})(?:\s|$)') {
  throw 'actions/setup-dotnet must reference a floating major tag (for example v6) or an immutable SHA; GitHub cannot resolve other refs such as a bare major number.'
}
if ($actionText -notmatch '(?m)^  versionPrecision:\r?\n(?:    .*\r?\n)*?    default: ''major''') {
  throw 'versionPrecision must default to major in the action metadata.'
}
Assert-Contains -Text $actionText -Expected 'CB_DOTNET_VERSION_PRECISION: ${{ inputs.versionPrecision }}' -Message 'The selected precision must reach the resolver through an environment variable.'
Assert-Contains -Text $actionText -Expected "if: steps.resolveSdkPlan.outputs.missingVersions != ''" -Message 'setup-dotnet must run only when SDKs are missing.'
Assert-Contains -Text $actionText -Expected "Where-Object { `$_.'release-type' -eq 'lts' }" -Message 'The action must resolve the current LTS channel dynamically.'
Assert-Contains -Text $actionText -Expected "Where-Object { `$_.'release-type' -eq 'sts' }" -Message 'The action must resolve the current STS channel dynamically.'
Assert-Contains -Text $actionText -Expected "Where-Object { `$_.'support-phase' -in `$previewSupportPhases }" -Message 'Preview selection must be limited to preview/go-live channels.'
Assert-Contains -Text $readmeText -Expected 'current GA LTS and STS channels' -Message 'README must describe the dynamic current-channel behavior.'
Assert-Contains -Text $readmeText -Expected 'preview/go-live' -Message 'README must describe preview/go-live behavior.'
Assert-Contains -Text $readmeText -Expected 'versionPrecision' -Message 'README must document the precision input.'
Assert-Contains -Text $readmeText -Expected 'For applications, we recommend `patch`' -Message 'README must recommend patch precision for applications.'
Assert-Contains -Text $readmeText -Expected 'For libraries and other uses, keep the default `major`' -Message 'README must recommend the default for other uses.'
Assert-Contains -Text $readmeText -Expected '### dnx launcher' -Message 'README must document dnx launcher alignment.'
Assert-Contains -Text $actionText -Expected 'CB_DOTNET_DNX_SDK_VERSION: ${{ steps.resolveSdkPlan.outputs.dnxSdkVersion }}' -Message 'The dnx authority must reach the launcher step through an environment variable.'
$setupIndex = $actionText.IndexOf('uses: actions/setup-dotnet@')
$alignIndex = $actionText.IndexOf('- name: Align dnx launcher with the newest ensured .NET SDK')
if ($alignIndex -lt $setupIndex) {
  throw 'The dnx launcher must be aligned after setup-dotnet installs missing SDKs.'
}

Write-Host 'install-dotnet action contract passed.'
