<#
.SYNOPSIS
    Push-model deploy of the FunnelCloud agent to a Windows client over WinRM.
    Updates binaries + certs of an existing FunnelCloudAgent service installation
    (first-time installs: run Deploy-FunnelCloudAgent.ps1 on the client once).
#>
[CmdletBinding(DefaultParameterSetName = 'Password')]
param(
  [Parameter(Mandatory)] [string]$ComputerName,
  [Parameter(Mandatory, ParameterSetName = 'Password')] [string]$User,
  [Parameter(Mandatory, ParameterSetName = 'Password')] [string]$Password,
  [Parameter(Mandatory, ParameterSetName = 'Current')] [switch]$UseCurrentCredentials,
  [Parameter(Mandatory)] [string]$SourceDir,
  [Parameter(Mandatory)] [string]$CertDir,
  [string]$AgentId,
  [string]$InstallPath = 'C:\FunnelCloud\Agent',
  [string]$ServiceName = 'FunnelCloudAgent'
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($env:FUNNEL_CERT_PASSWORD) -or [string]::IsNullOrWhiteSpace($env:FUNNEL_ALLOWED_CLIENT_SHA256)) {
  throw 'Set FUNNEL_CERT_PASSWORD and FUNNEL_ALLOWED_CLIENT_SHA256 before deploying certificates.'
}
$clientFingerprints = @($env:FUNNEL_ALLOWED_CLIENT_SHA256 -split ',' | ForEach-Object { $_.Trim() })
foreach ($fingerprint in $clientFingerprints) {
  if (($fingerprint -replace '(?i)^SHA256:', '' -replace ':', '') -notmatch '^[A-Fa-f0-9]{64}$') {
    throw 'FUNNEL_ALLOWED_CLIENT_SHA256 contains an invalid fingerprint.'
  }
}
$clientFingerprints = $clientFingerprints -join ','
foreach ($name in @('agent.pfx', 'ca.crt')) {
  if (-not (Test-Path -LiteralPath (Join-Path $CertDir $name))) { throw "Certificate directory must contain $name." }
}
if (-not (Test-Path -LiteralPath (Join-Path $SourceDir 'FunnelCloud.Agent.exe'))) {
  throw 'Source directory must contain FunnelCloud.Agent.exe.'
}

if ($UseCurrentCredentials) {
  $session = New-PSSession -ComputerName $ComputerName -Authentication Kerberos
}
else {
  $cred = [pscredential]::new($User, (ConvertTo-SecureString $Password -AsPlainText -Force))
  $session = New-PSSession -ComputerName $ComputerName -Credential $cred
}

try {
  $zip = Join-Path ([IO.Path]::GetTempPath()) "fc-deploy-$([guid]::NewGuid().ToString('N')).zip"
  Compress-Archive -Path "$SourceDir\*" -DestinationPath $zip -Force
  Write-Host "Package: $((Get-Item $zip).Length / 1MB -as [int]) MB"

  $remoteZip = "C:\Windows\Temp\fc-deploy.zip"
  Copy-Item $zip -Destination $remoteZip -ToSession $session -Force
  Invoke-Command -Session $session -ScriptBlock {
    $directory = 'C:\Windows\Temp\fc-certs'
    Remove-Item $directory -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    & icacls $directory /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not restrict certificate staging directory permissions.' }
  }
  foreach ($name in @('agent.pfx', 'ca.crt')) {
    Copy-Item (Join-Path $CertDir $name) -Destination "C:\Windows\Temp\fc-certs\$name" -ToSession $session -Force
  }

  Invoke-Command -Session $session -ScriptBlock {
    param($remoteZip, $installPath, $serviceName, $certPassword, $clientFingerprints, $agentId)

    $svc = Get-Service $serviceName -ErrorAction SilentlyContinue
    if (-not $svc) { throw "Service '$serviceName' not found on $env:COMPUTERNAME - run Deploy-FunnelCloudAgent.ps1 once for first-time install." }

    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName"
    $serviceParameters = Join-Path $serviceKey 'Parameters'
    $nssmSettings = Get-ItemProperty -LiteralPath $serviceParameters -ErrorAction SilentlyContinue
    if ($nssmSettings -and $nssmSettings.Application) {
      $environmentKey = $serviceParameters
      $environmentName = 'AppEnvironmentExtra'
      $application = $nssmSettings.Application
    }
    else {
      $environmentKey = $serviceKey
      $environmentName = 'Environment'
      $application = (Get-CimInstance Win32_Service -Filter "Name='$serviceName'").PathName
    }
    $expectedApplication = Join-Path $installPath 'FunnelCloud.Agent.exe'
    if (-not $application -or $application.IndexOf($expectedApplication, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
      throw "Service '$serviceName' does not point to the expected executable: $expectedApplication"
    }

    $serviceInfo = Get-CimInstance Win32_Service -Filter "Name='$serviceName'"
    $serviceProcess = if ($serviceInfo.ProcessId -gt 0) { Get-Process -Id $serviceInfo.ProcessId -ErrorAction SilentlyContinue } else { $null }
    Stop-Service $serviceName -Force
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Service $serviceName).Status -ne 'Stopped' -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
    if ((Get-Service $serviceName).Status -ne 'Stopped') { throw "Could not stop $serviceName" }
    if ($serviceProcess -and -not $serviceProcess.WaitForExit(30000)) { throw "Process for $serviceName did not exit after stopping." }

    Expand-Archive $remoteZip -DestinationPath $installPath -Force
    $certTarget = Join-Path $installPath 'Certificates'
    New-Item -ItemType Directory -Path $certTarget -Force | Out-Null
    & icacls $certTarget /reset | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not reset certificate directory permissions.' }
    & icacls $certTarget /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not restrict certificate directory permissions.' }
    Copy-Item 'C:\Windows\Temp\fc-certs\*' $certTarget -Force
    $passwordPath = Join-Path $certTarget 'pfx-password'
    [IO.File]::WriteAllText($passwordPath, $certPassword, [Text.UTF8Encoding]::new($false))
    foreach ($name in @('agent.pfx', 'ca.crt', 'pfx-password')) {
      & icacls (Join-Path $certTarget $name) /reset | Out-Null
      if ($LASTEXITCODE -ne 0) { throw "Could not restrict permissions on $name." }
    }
    Remove-Item 'C:\Windows\Temp\fc-certs' -Recurse -Force
    if ([string]::IsNullOrWhiteSpace($agentId)) { $agentId = $env:COMPUTERNAME.ToLowerInvariant() }
    $existingEnvironment = (Get-ItemProperty -LiteralPath $environmentKey -Name $environmentName -ErrorAction SilentlyContinue).$environmentName
    $serviceEnvironment = @($existingEnvironment | Where-Object {
      $_ -and $_ -notmatch '^(?i:FUNNEL_AGENT_ID|FUNNEL_CERT_PATH|FUNNEL_CERT_PASSWORD|FUNNEL_CERT_PASSWORD_FILE|FUNNEL_CA_PATH|FUNNEL_ALLOWED_CLIENT_SHA256)='
    }) + @(
      "FUNNEL_AGENT_ID=$agentId",
      "FUNNEL_CERT_PATH=$(Join-Path $certTarget 'agent.pfx')",
      "FUNNEL_CERT_PASSWORD_FILE=$passwordPath",
      "FUNNEL_CA_PATH=$(Join-Path $certTarget 'ca.crt')",
      "FUNNEL_ALLOWED_CLIENT_SHA256=$clientFingerprints"
    )
    New-ItemProperty -LiteralPath $environmentKey -Name $environmentName -PropertyType MultiString -Value $serviceEnvironment -Force | Out-Null
    Remove-Item $remoteZip -Force

    Start-Service $serviceName
    Start-Sleep 3
    $svc = Get-Service $serviceName
    Write-Host "Service status: $($svc.Status)"
    if ($svc.Status -ne 'Running') { throw "$serviceName failed to start after update" }
  } -ArgumentList $remoteZip, $InstallPath, $ServiceName, $env:FUNNEL_CERT_PASSWORD, $clientFingerprints, $AgentId

  Write-Host "Deploy to $ComputerName complete."
}
finally {
  Remove-PSSession $session -ErrorAction SilentlyContinue
  Remove-Item $zip -Force -ErrorAction SilentlyContinue
}
