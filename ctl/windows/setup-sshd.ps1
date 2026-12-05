#Requires -RunAsAdministrator
<#
Step 1 on Windows: install and lock down OpenSSH Server, authorize the Mac's key,
create the reverse-tunnel key, and record the relay server's host key.

Usage (in an elevated PowerShell):
  powershell -ExecutionPolicy Bypass -File .\setup-sshd.ps1 -ServerIp <relay server IP> -MacPubKey "<contents of ~/.ssh/id_ed25519_win.pub on the Mac>"

Safe to run more than once. See ../windows-setup.md for details.
#>
param(
    [Parameter(Mandatory = $true)][string]$ServerIp,
    [Parameter(Mandatory = $true)][string]$MacPubKey
)

$RelayDir   = 'C:\ProgramData\ssh-relay'
$SshDataDir = 'C:\ProgramData\ssh'
$SidSystem  = '*S-1-5-18'
$SidAdmins  = '*S-1-5-32-544'

function Step($msg) { Write-Host ""; Write-Host "==> $msg" -ForegroundColor Cyan }
function Fail($msg) { Write-Host ""; Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }

if ($MacPubKey -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+( .*)?$') {
    Fail "MacPubKey does not look like an ssh-ed25519 public key: $MacPubKey"
}
if (-not (Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue)) {
    Fail "OpenSSH client (ssh-keygen.exe) not found. Install the 'OpenSSH Client' optional feature first."
}

# ---------------------------------------------------------------- 1. install
Step "Installing OpenSSH Server"
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    Write-Host "Downloading from Windows Update. This usually takes 1-5 minutes."
    Write-Host "If nothing happens for 10 minutes, press Ctrl+C, install the OpenSSH MSI instead"
    Write-Host "(see 'Install OpenSSH Server from the MSI' in ctl/windows-setup.md), then run this script again."
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cap -and $cap.State -ne 'Installed') {
        Add-WindowsCapability -Online -Name $cap.Name | Out-Null
    }
}
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    Fail ("OpenSSH Server could not be installed via Windows Update.`n" +
          "Install the OpenSSH MSI instead (see ctl/windows-setup.md), then run this script again.")
}
Start-Service sshd
Set-Service -Name sshd -StartupType Automatic
Write-Host "sshd installed and set to start automatically."

Step "Setting PowerShell as the default SSH shell"
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force -ErrorAction SilentlyContinue | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell `
    -Value "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -PropertyType String -Force | Out-Null

# ---------------------------------------------------------------- 2. lock down
Step "Restricting sshd to localhost and key-only login"
$cfg = Join-Path $SshDataDir 'sshd_config'
if (-not (Test-Path $cfg)) { Fail "$cfg not found. sshd did not create its config on first start." }
$wanted = @('ListenAddress 127.0.0.1', 'PasswordAuthentication no', 'KbdInteractiveAuthentication no')
$lines = @(Get-Content $cfg)
$missing = @($wanted | Where-Object { $lines -notcontains $_ })
if ($missing.Count -gt 0) {
    if (-not (Test-Path "$cfg.bak")) { Copy-Item $cfg "$cfg.bak" }
    # Must go at the top: settings after the trailing "Match Group administrators" block only apply to
    # that group, and sshd uses the first value it reads for each setting.
    $rest = @($lines | Where-Object { $wanted -notcontains $_ })
    Set-Content -Encoding ascii -Path $cfg -Value ($wanted + $rest)
    Write-Host "sshd_config updated: added $($missing -join ', ') (original saved as $cfg.bak)."
} else {
    Write-Host "sshd_config already restricted."
}
Disable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
Restart-Service sshd

# ---------------------------------------------------------------- 3. no sleep
Step "Disabling sleep and hibernate on AC power"
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0

# ---------------------------------------------------------------- 4. authorize Mac
Step "Authorizing the Mac's key"
# For members of Administrators, sshd only reads this file, not the user's own ~/.ssh/authorized_keys.
$ak = Join-Path $SshDataDir 'administrators_authorized_keys'
$existing = if (Test-Path $ak) { Get-Content $ak } else { @() }
if ($existing -notcontains $MacPubKey) {
    Add-Content -Encoding ascii -Path $ak -Value $MacPubKey
}
icacls $ak /inheritance:r /grant "${SidAdmins}:F" /grant "${SidSystem}:F" | Out-Null
# Also add it for the current user, in case the login account is not an administrator.
$userSsh = Join-Path $env:USERPROFILE '.ssh'
New-Item -ItemType Directory -Force -Path $userSsh | Out-Null
$uak = Join-Path $userSsh 'authorized_keys'
$uexisting = if (Test-Path $uak) { Get-Content $uak } else { @() }
if ($uexisting -notcontains $MacPubKey) {
    Add-Content -Encoding ascii -Path $uak -Value $MacPubKey
}
Write-Host "Mac key authorized."

# ---------------------------------------------------------------- 5. tunnel key
Step "Creating the reverse-tunnel key in $RelayDir"
New-Item -ItemType Directory -Force -Path $RelayDir | Out-Null
icacls $RelayDir /inheritance:r /grant "${SidSystem}:(OI)(CI)F" /grant "${SidAdmins}:(OI)(CI)F" | Out-Null
$key = Join-Path $RelayDir 'id_ed25519'
if (-not (Test-Path $key)) {
    # Run through cmd so the empty passphrase ("") is passed correctly on every PowerShell version.
    cmd /c "ssh-keygen -q -t ed25519 -C windows-relay -f $key -N """""
    if (-not (Test-Path $key)) { Fail "ssh-keygen did not create $key" }
} else {
    Write-Host "Key already exists, keeping it."
}
# ssh-keygen may add an explicit ACE for the creating user. When the tunnel runs as SYSTEM, Windows
# OpenSSH treats that as "other users can read the key" and refuses it. Reset to the folder's
# inherited ACL (SYSTEM + Administrators only).
icacls $key /reset | Out-Null
# Windows OpenSSH also requires the key owner to be the current user, SYSTEM or Administrators.
# Owner = Administrators lets both an elevated manual run and the SYSTEM task use it.
icacls $key /setowner $SidAdmins | Out-Null

Step "Recording the relay server's host key"
$kh = Join-Path $RelayDir 'known_hosts'
$scan = & ssh-keyscan.exe -t ed25519 $ServerIp 2>$null
if (-not $scan) { Fail "ssh-keyscan could not reach $ServerIp on port 22." }
$scan | Out-File -Encoding ascii $kh

# ---------------------------------------------------------------- report
Write-Host ""
Write-Host "===================== SEND EVERYTHING BELOW THIS LINE =====================" -ForegroundColor Yellow
"whoami:              $(whoami)"
"sshd:                $((Get-Service sshd).Status) / $((Get-Service sshd).StartType)"
"listening on :22:"
netstat -ano | findstr ":22 " | findstr LISTENING
"administrators:"
try { Get-LocalGroupMember -SID S-1-5-32-544 -ErrorAction Stop | ForEach-Object { "  " + $_.Name } } catch { "  (could not list)" }
"relay server fingerprint:"
ssh-keygen -lf $kh
"windows host fingerprint:"
ssh-keygen -lf (Join-Path $SshDataDir 'ssh_host_ed25519_key.pub')
"tunnel public key:"
Get-Content "$key.pub"
Write-Host "===========================================================================" -ForegroundColor Yellow
