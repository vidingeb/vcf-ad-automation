# VCF AD/DC/DNS Automation

PowerShell scripts to fully automate Active Directory domain controller deployment in a VMware VCF lab environment.

📝 **Blog post:** [Automating an AD/DC/DNS server in a VCF Pod](https://bervid.net/p/automating-ad-dc-dns-server-in-a-vcf-pod/)

## What's included

| Script | Purpose |
|--------|---------|
| `Build-ADDS-Lab-DC01-v4.ps1` | Deploy first domain controller (new forest) |
| `Build-ADDS-Lab-DC02-v3.ps1` | Deploy second domain controller (replica) |
| `PreCheck-ADDS-Lab.ps1` | Validate DC01 deployment before adding DC02 |

## Features

- Multi-stage with automatic reboot handling (scheduled tasks)
- Configures hostname, static IP, firewall, RDP, timezone, NTP
- Installs AD DS + DNS roles
- Creates domain forest (DC01) or joins existing domain (DC02)
- Creates OU structure, users, DNS records (forward + reverse)
- Final validation with pass/fail checks

## Usage

```powershell
# On DC01 (fresh Windows Server 2022)
Set-ExecutionPolicy Bypass -Scope Process -Force
.\Build-ADDS-Lab-DC01-v4.ps1

# After DC01 is complete, on DC02
Set-ExecutionPolicy Bypass -Scope Process -Force
.\Build-ADDS-Lab-DC02-v3.ps1
```

## Configuration

Edit the variables at the top of each script to match your environment (IPs, domain name, passwords, etc.).

> ⚠️ These scripts use example passwords. Change them for your environment.

## License

MIT
