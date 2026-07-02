#requires -RunAsAdministrator
$ErrorActionPreference = "Stop"

$DomainName       = "bervid.local"
$ComputerName     = "addc01"
$ServerIPv4       = "xx.3.xx.10"
$ReverseZoneName  = "xx.3.xx.in-addr.arpa"
$ExpectedUsers    = @("bervid","user1","user2","user3")

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "=== $Message ===" -ForegroundColor Cyan
}

function Get-BaseDN {
    $parts = $DomainName.Split(".")
    ($parts | ForEach-Object { "DC=$_" }) -join ","
}

Import-Module ActiveDirectory
Import-Module DnsServer

$baseDN = Get-BaseDN

Write-Step "Checking domain"
Get-ADDomain | Select-Object DNSRoot, NetBIOSName | Format-Table -AutoSize

Write-Step "Checking forward DNS"
Resolve-DnsName "$ComputerName.$DomainName" | Format-Table -AutoSize

Write-Step "Checking reverse DNS zone"
$rev = Get-DnsServerZone -Name $ReverseZoneName -ErrorAction SilentlyContinue
if ($rev) {
    Write-Host "Reverse zone exists: $ReverseZoneName"
} else {
    Write-Warning "Reverse zone is missing: $ReverseZoneName"
}

Write-Step "Checking PTR for addc01"
try {
    Resolve-DnsName $ServerIPv4 | Format-Table -AutoSize
}
catch {
    Write-Warning "PTR lookup failed for $ServerIPv4"
}

Write-Step "Checking OUs"
$ous = @("Servers","Users","Service Accounts")
foreach ($ou in $ous) {
    $ouDn = "OU=$ou,$baseDN"
    $exists = Get-ADOrganizationalUnit -LDAPFilter "(distinguishedName=$ouDn)" -ErrorAction SilentlyContinue
    if ($exists) {
        Write-Host "OU exists: $ouDn"
    } else {
        Write-Warning "OU missing: $ouDn"
    }
}

Write-Step "Checking users"
foreach ($u in $ExpectedUsers) {
    $user = Get-ADUser -Filter "SamAccountName -eq '$u'" -ErrorAction SilentlyContinue
    if ($user) {
        Write-Host "User exists: $u"
    } else {
        Write-Warning "User missing: $u"
    }
}

Write-Step "Checking Domain Admins membership for bervid"
$da = Get-ADGroupMember "Domain Admins" | Where-Object { $_.SamAccountName -eq "bervid" }
if ($da) {
    Write-Host "bervid is a member of Domain Admins"
} else {
    Write-Warning "bervid is NOT a member of Domain Admins"
}
