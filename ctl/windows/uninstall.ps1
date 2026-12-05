#Requires -RunAsAdministrator
<#
Removes the reverse tunnel task and its files. Optionally disables or removes OpenSSH Server.

Usage (in an elevated PowerShell):
  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1                 # tunnel only
  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -RemoveSshd     # also remove OpenSSH Server
#>
param(
    [switch]$RemoveSshd,
    [string]$TaskName = 'ssh-relay-tunnel'
)

$RelayDir = 'C:\ProgramData\ssh-relay'

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Scheduled task '$TaskName' removed."
}
Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" |
    Where-Object { $_.CommandLine -like "*$RelayDir*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
if (Test-Path $RelayDir) {
    Remove-Item -Recurse -Force $RelayDir
    Write-Host "$RelayDir removed."
}

if ($RemoveSshd) {
    Stop-Service sshd -ErrorAction SilentlyContinue
    Set-Service -Name sshd -StartupType Disabled -ErrorAction SilentlyContinue
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cap -and $cap.State -eq 'Installed') {
        Remove-WindowsCapability -Online -Name $cap.Name | Out-Null
        Write-Host "OpenSSH Server removed."
    } else {
        Write-Host "sshd stopped and disabled. If it was installed with winget, remove it with: winget uninstall Microsoft.OpenSSH.Preview"
    }
}

Write-Host "Done. Remember to remove the 'windows-relay' line from /home/tunnel/.ssh/authorized_keys on the relay server."
