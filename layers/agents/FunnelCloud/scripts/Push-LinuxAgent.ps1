<#
.SYNOPSIS
    Push-model deploy of the FunnelCloud agent to a Linux client over SSH (key auth).
    Mirrors scripts/deploy-linux-agents.py but runs non-interactively on a build agent.
    Uses FUNNEL_LINUX_SUDO_PASSWORD or scoped NOPASSWD sudoers on the target.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string]$TargetHost,
  [Parameter(Mandatory)] [string]$AgentId,
  [Parameter(Mandatory)] [string]$SshKeyPath,
  [Parameter(Mandatory)] [string]$SourceDir,
  [string]$CertDir,
  [string]$SshUser = 'ian',
  [string]$InstallPath = '/opt/funnelcloud',
  [string]$KnownHostsPath = (Join-Path $HOME '.ssh/known_hosts')
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($env:FUNNEL_CERT_PASSWORD)) {
  throw 'Set FUNNEL_CERT_PASSWORD before deploying an agent.'
}
if ([string]::IsNullOrWhiteSpace($env:FUNNEL_ALLOWED_CLIENT_SHA256)) {
  throw 'Set FUNNEL_ALLOWED_CLIENT_SHA256 before deploying an agent.'
}
$clientFingerprints = @($env:FUNNEL_ALLOWED_CLIENT_SHA256 -split ',' | ForEach-Object { $_.Trim() })
foreach ($fingerprint in $clientFingerprints) {
  if (($fingerprint -replace '(?i)^SHA256:', '' -replace ':', '') -notmatch '^[A-Fa-f0-9]{64}$') {
    throw 'FUNNEL_ALLOWED_CLIENT_SHA256 contains an invalid fingerprint.'
  }
}
$clientFingerprints = $clientFingerprints -join ','
foreach ($name in @('agent.pfx', 'ca.crt')) {
  if (-not $CertDir -or -not (Test-Path -LiteralPath (Join-Path $CertDir $name))) {
    throw "Certificate directory must contain $name."
  }
}
if (-not (Test-Path -LiteralPath (Join-Path $SourceDir 'FunnelCloud.Agent'))) {
  throw 'Source directory must contain FunnelCloud.Agent.'
}
if (-not (Test-Path -LiteralPath $KnownHostsPath)) { throw 'A trusted SSH known_hosts file is required.' }
& ssh-keygen -F $TargetHost -f $KnownHostsPath | Out-Null
if ($LASTEXITCODE -ne 0) { throw "No trusted SSH host key found for $TargetHost." }

# Windows OpenSSH refuses keys readable by other accounts; secure-file downloads are world-inherited
$me = (whoami)
icacls $SshKeyPath /inheritance:r /grant:r "${me}:R" | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not restrict the SSH private key permissions.' }

$sshArgs = @('-i', $SshKeyPath, '-o', 'StrictHostKeyChecking=yes', '-o', "UserKnownHostsFile=$KnownHostsPath", '-o', 'BatchMode=yes')
$dest = "$SshUser@$TargetHost"

function Invoke-Remote([string]$cmd) {
  $out = ssh @sshArgs $dest $cmd 2>&1
  if ($LASTEXITCODE -ne 0) { throw "ssh failed ($LASTEXITCODE): $cmd`n$out" }
  $out
}

function Invoke-Sudo([string]$cmd) {
  if ([string]::IsNullOrEmpty($env:FUNNEL_LINUX_SUDO_PASSWORD)) {
    $out = ssh @sshArgs $dest "sudo -n $cmd" 2>&1
  }
  else {
    $out = $env:FUNNEL_LINUX_SUDO_PASSWORD | ssh @sshArgs $dest "sudo -S -p '' $cmd" 2>&1
  }
  if ($LASTEXITCODE -ne 0) { throw "sudo failed ($LASTEXITCODE): $cmd`n$out" }
  $out
}

# Stage: single tarball beats 500 small scp transfers
$tarball = Join-Path ([IO.Path]::GetTempPath()) "fc-stage-$([guid]::NewGuid().ToString('N')).tgz"
$remoteStage = $null
try {
  tar -czf $tarball -C $SourceDir .
  if ($LASTEXITCODE -ne 0) { throw 'tar failed' }
  Write-Host "Package: $((Get-Item $tarball).Length / 1MB -as [int]) MB"

  if ([string]::IsNullOrEmpty($env:FUNNEL_LINUX_SUDO_PASSWORD)) {
    Invoke-Remote 'rm -rf /tmp/funnelcloud-stage && mkdir -m 700 /tmp/funnelcloud-stage'
    $remoteStage = '/tmp/funnelcloud-stage'
  }
  else {
    $candidate = (Invoke-Remote 'mktemp -d /tmp/funnelcloud-stage.XXXXXXXXXX' | Select-Object -Last 1).Trim()
    if ($candidate -notmatch '^/tmp/funnelcloud-stage\.[A-Za-z0-9]+$') { throw 'Invalid remote staging directory.' }
    $remoteStage = $candidate
  }
  scp @sshArgs $tarball "${dest}:${remoteStage}/agent.tar.gz"
  if ($LASTEXITCODE -ne 0) { throw 'scp failed' }
  Invoke-Remote "tar -xzf $remoteStage/agent.tar.gz -C $remoteStage && rm $remoteStage/agent.tar.gz && chmod +x $remoteStage/FunnelCloud.Agent"

  Invoke-Remote "mkdir -m 700 $remoteStage/Certificates"
  foreach ($name in @('agent.pfx', 'ca.crt')) {
    scp @sshArgs (Join-Path $CertDir $name) "${dest}:${remoteStage}/Certificates/$name"
    if ($LASTEXITCODE -ne 0) { throw "scp failed: $name" }
  }
  $env:FUNNEL_CERT_PASSWORD | ssh @sshArgs $dest "umask 077; tee $remoteStage/Certificates/pfx-password > /dev/null"
  if ($LASTEXITCODE -ne 0) { throw 'Could not stage certificate password.' }
  Invoke-Remote "chmod 600 $remoteStage/Certificates/agent.pfx $remoteStage/Certificates/pfx-password"

  $service = @"
[Unit]
Description=FunnelCloud Agent - $AgentId
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SshUser
WorkingDirectory=$InstallPath
ExecStart=$InstallPath/FunnelCloud.Agent
Restart=always
RestartSec=10
Environment=FUNNEL_AGENT_ID=$AgentId
Environment=FUNNEL_CERT_PATH=$InstallPath/Certificates/agent.pfx
LoadCredential=funnel-cert-password:$InstallPath/Certificates/pfx-password
Environment=FUNNEL_CERT_PASSWORD_FILE=%d/funnel-cert-password
Environment=FUNNEL_CA_PATH=$InstallPath/Certificates/ca.crt
Environment=FUNNEL_ALLOWED_CLIENT_SHA256=$clientFingerprints
StandardOutput=journal
StandardError=journal
SyslogIdentifier=funnelcloud-agent

[Install]
WantedBy=multi-user.target
"@

  Invoke-Sudo '/usr/bin/systemctl stop funnelcloud-agent'
  if ([string]::IsNullOrEmpty($env:FUNNEL_LINUX_SUDO_PASSWORD)) {
    $service -replace "`r" | ssh @sshArgs $dest 'sudo -n /usr/bin/tee /etc/systemd/system/funnelcloud-agent.service > /dev/null'
    if ($LASTEXITCODE -ne 0) { throw 'service file write failed' }
  }
  else {
    $service -replace "`r" | ssh @sshArgs $dest "tee $remoteStage/funnelcloud-agent.service > /dev/null"
    if ($LASTEXITCODE -ne 0) { throw 'service file staging failed' }
    Invoke-Sudo "/bin/cp $remoteStage/funnelcloud-agent.service /etc/systemd/system/funnelcloud-agent.service"
  }
  Invoke-Sudo '/bin/mkdir -p /opt/funnelcloud'
  Invoke-Sudo "/bin/cp -r $remoteStage/. /opt/funnelcloud/"
  Invoke-Sudo "/bin/chown -R ${SshUser}:${SshUser} /opt/funnelcloud"
  Invoke-Sudo '/usr/bin/systemctl daemon-reload'
  Invoke-Sudo '/usr/bin/systemctl enable funnelcloud-agent'
  Invoke-Sudo '/usr/bin/systemctl restart funnelcloud-agent'
}
finally {
  Remove-Item -LiteralPath $tarball -Force -ErrorAction SilentlyContinue
  if ($remoteStage) {
    try { Invoke-Remote "rm -rf $remoteStage" }
    catch { Write-Warning "Could not remove remote staging directory $remoteStage." }
  }
}

Start-Sleep 3
$status = Invoke-Remote 'systemctl is-active funnelcloud-agent || true'
Write-Host "Service status: $status"
if ($status.Trim() -ne 'active') { throw "funnelcloud-agent not active on $TargetHost" }
Write-Host "Deploy to $TargetHost complete."
