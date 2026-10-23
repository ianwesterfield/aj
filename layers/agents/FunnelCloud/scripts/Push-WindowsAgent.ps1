<#
.SYNOPSIS
    Push-model deploy of the FunnelCloud agent to a Windows client over WinRM.
    Updates binaries + certs of an existing FunnelCloudAgent service installation
    (first-time installs: run Deploy-FunnelCloudAgent.ps1 on the client once).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string]$ComputerName,
  [Parameter(Mandatory)] [string]$User,
  [Parameter(Mandatory)] [string]$Password,
  [Parameter(Mandatory)] [string]$SourceDir,
  [string]$CertDir,
  [string]$InstallPath = 'C:\FunnelCloud\Agent',
  [string]$ServiceName = 'FunnelCloudAgent'
)

$ErrorActionPreference = 'Stop'

$cred = [pscredential]::new($User, (ConvertTo-SecureString $Password -AsPlainText -Force))
$session = New-PSSession -ComputerName $ComputerName -Credential $cred

try {
  $zip = Join-Path ([IO.Path]::GetTempPath()) "fc-deploy-$([guid]::NewGuid().ToString('N')).zip"
  Compress-Archive -Path "$SourceDir\*" -DestinationPath $zip -Force
  Write-Host "Package: $((Get-Item $zip).Length / 1MB -as [int]) MB"

  $remoteZip = "C:\Windows\Temp\fc-deploy.zip"
  Copy-Item $zip -Destination $remoteZip -ToSession $session -Force
  if ($CertDir) {
    Invoke-Command -Session $session -ScriptBlock { Remove-Item 'C:\Windows\Temp\fc-certs' -Recurse -Force -ErrorAction SilentlyContinue }
    Copy-Item $CertDir -Destination 'C:\Windows\Temp\fc-certs' -ToSession $session -Recurse -Force
  }

  Invoke-Command -Session $session -ScriptBlock {
    param($remoteZip, $installPath, $serviceName, $hasCerts)

    $svc = Get-Service $serviceName -ErrorAction SilentlyContinue
    if (-not $svc) { throw "Service '$serviceName' not found on $env:COMPUTERNAME - run Deploy-FunnelCloudAgent.ps1 once for first-time install." }

    Stop-Service $serviceName -Force
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Service $serviceName).Status -ne 'Stopped' -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
    if ((Get-Service $serviceName).Status -ne 'Stopped') { throw "Could not stop $serviceName" }

    Expand-Archive $remoteZip -DestinationPath $installPath -Force
    if ($hasCerts) {
      $certTarget = Join-Path $installPath 'Certificates'
      New-Item -ItemType Directory -Path $certTarget -Force | Out-Null
      Copy-Item 'C:\Windows\Temp\fc-certs\*' $certTarget -Force
      Remove-Item 'C:\Windows\Temp\fc-certs' -Recurse -Force
    }
    Remove-Item $remoteZip -Force

    Start-Service $serviceName
    Start-Sleep 3
    $svc = Get-Service $serviceName
    Write-Host "Service status: $($svc.Status)"
    if ($svc.Status -ne 'Running') { throw "$serviceName failed to start after update" }
  } -ArgumentList $remoteZip, $InstallPath, $ServiceName, [bool]$CertDir

  Write-Host "Deploy to $ComputerName complete."
}
finally {
  Remove-PSSession $session -ErrorAction SilentlyContinue
  Remove-Item $zip -Force -ErrorAction SilentlyContinue
}
