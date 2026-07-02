#requires -RunAsAdministrator
param(
    [ValidateSet("Stage0","Stage1","Stage2","Stage3")]
    [string]$Stage = "Stage0"
)

$ErrorActionPreference = "Stop"

$ComputerName            = "addc02"
$DomainName              = "bervid.local"
$NetBIOSName             = "BERVID"
$ServerIPv4              = "xx.3.xx.11"
$PrefixLength            = 24
$DefaultGateway          = "xx.3.xx.1"

$InitialPreferredDNS     = @("xx.3.xx.10")
$PostPromotionDNS        = @("xx.3.xx.11","xx.3.xx.10")

$NtpServer               = "ntp.uio.no"
$ReverseNetworkId        = "xx.3.xx.0/24"
$ReverseZoneName         = "xx.3.xx.in-addr.arpa"

$ExistingDC              = "addc01.bervid.local"
$DomainAdminUser         = "Administrator"
$DomainAdminPassword     = "VMware123!"
$SafeModePassword        = "VMware123!"

$DnsForwarders           = @("1.1.1.1","8.8.8.8")
$SiteName                = "Default-First-Site-Name"

$ScriptPath              = $MyInvocation.MyCommand.Path
$TranscriptPath          = "C:\Build-ADDS-Lab-DC02-v3.log"

$TaskStage1              = "Build-ADDS-Lab-DC02-v3-Stage1"
$TaskStage2              = "Build-ADDS-Lab-DC02-v3-Stage2"
$TaskStage3              = "Build-ADDS-Lab-DC02-v3-Stage3"

Start-Transcript -Path $TranscriptPath -Append | Out-Null

if ($PSVersionTable.PSEdition -ne 'Desktop') {
    throw "Run this in Windows PowerShell 5.1 (powershell.exe), not pwsh."
}

function Write-Step { param([string]$Message) Write-Host ""; Write-Host "=== $Message ===" -ForegroundColor Cyan }

function Register-StartupTask {
    param([string]$TaskName,[string]$NextStage)
    $action  = New-ScheduledTaskAction -Execute "PowerShell.exe" -Argument "-ExecutionPolicy Bypass -File `"$ScriptPath`" -Stage $NextStage"
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal
    Register-ScheduledTask -TaskName $TaskName -InputObject $task -Force | Out-Null
}

function Remove-StartupTask {
    param([string]$TaskName)
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
}

function Ensure-StaticIP {
    param([string[]]$DnsServers)

    Write-Step "Checking IPv4 configuration"
    $adapter = Get-NetAdapter | Where-Object Status -eq "Up" | Sort-Object ifIndex | Select-Object -First 1
    if (-not $adapter) { throw "No active network adapter found." }

    $existing = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -ne "127.0.0.1" -and $_.IPAddress -notlike "169.254*" }

    if (-not $existing -or ($existing | Select-Object -First 1).IPAddress -ne $ServerIPv4) {
        $existing | ForEach-Object {
            try { Remove-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $_.IPAddress -Confirm:$false -ErrorAction Stop } catch {}
        }
        Get-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
            Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
        New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $ServerIPv4 -PrefixLength $PrefixLength -DefaultGateway $DefaultGateway | Out-Null
    }

    Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $DnsServers
}

function Disable-Firewall {
    Write-Step "Checking Windows Defender Firewall"
    if (Get-NetFirewallProfile | Where-Object Enabled -eq "True") {
        Set-NetFirewallProfile -Profile Domain,Private,Public -Enabled False
    }
}

function Disable-IESecurity {
    Write-Step "Disabling IE Enhanced Security Configuration"
    $adminKey = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{A509B1A7-37EF-4B3F-8CFC-4F3A74704073}"
    $userKey  = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{A509B1A8-37EF-4B3F-8CFC-4F3A74704073}"
    foreach ($key in @($adminKey, $userKey)) {
        if (Test-Path $key) { Set-ItemProperty -Path $key -Name "IsInstalled" -Value 0 -Type DWord }
    }
}

function Enable-RDP {
    Write-Step "Enabling Remote Desktop"
    Set-ItemProperty -Path "HKLM:\System\CurrentControlSet\Control\Terminal Server" -Name "fDenyTSConnections" -Value 0
    Enable-NetFirewallRule -DisplayGroup "Remote Desktop" -ErrorAction SilentlyContinue | Out-Null
}

function Set-TimeConfig {
    Write-Step "Configuring time zone and NTP"
    tzutil /s "W. Europe Standard Time"
    w32tm /config /manualpeerlist:$NtpServer /syncfromflags:manual /update | Out-Null
    Restart-Service w32time -Force
    Start-Sleep -Seconds 3
    w32tm /resync /force | Out-Null
}

function Ensure-HostNameOrReboot {
    Write-Step "Setting hostname"
    if ($env:COMPUTERNAME -ne $ComputerName) {
        Rename-Computer -NewName $ComputerName -Force
        Remove-StartupTask -TaskName $TaskStage1
        Remove-StartupTask -TaskName $TaskStage2
        Remove-StartupTask -TaskName $TaskStage3
        Register-StartupTask -TaskName $TaskStage1 -NextStage "Stage1"
        Restart-Computer -Force
        exit
    }
}

function Wait-ForDNSAndDC {
    Write-Step "Waiting for DNS and existing domain controller"
    $max = 30; $count = 0
    do {
        Start-Sleep -Seconds 10
        $count++
        $dnsOk = $false
        $dcOk  = $false
        try { Resolve-DnsName $ExistingDC -ErrorAction Stop | Out-Null; $dnsOk = $true } catch {}
        try { nltest /dsgetdc:$DomainName | Out-Null; $dcOk = $true } catch {}
    } until (($dnsOk -and $dcOk) -or $count -ge $max)

    if (-not ($dnsOk -and $dcOk)) {
        throw "Could not verify DNS and DC reachability for $DomainName"
    }
}

function New-DomainCredential {
    $user = "$DomainAdminUser@$DomainName"
    $securePwd = ConvertTo-SecureString $DomainAdminPassword -AsPlainText -Force
    New-Object System.Management.Automation.PSCredential($user, $securePwd)
}

function Test-DomainCredential {
    param([System.Management.Automation.PSCredential]$Credential)
    Write-Step "Validating domain credentials"
    try {
        if (Get-PSDrive -Name "ADTEST" -ErrorAction SilentlyContinue) {
            Remove-PSDrive -Name "ADTEST" -ErrorAction SilentlyContinue
        }
        $null = New-PSDrive -Name "ADTEST" -PSProvider FileSystem -Root "\\$ExistingDC\SYSVOL" -Credential $Credential -ErrorAction Stop
        Remove-PSDrive -Name "ADTEST" -ErrorAction SilentlyContinue
    } catch {
        throw "Domain credential validation failed against \\$ExistingDC\SYSVOL"
    }
}

function Join-DomainAndReboot {
    Write-Step "Joining existing domain"
    $currentComputerSystem = Get-CimInstance Win32_ComputerSystem
    if ($currentComputerSystem.PartOfDomain -and $currentComputerSystem.Domain -ieq $DomainName) {
        Write-Host "Server is already joined to $DomainName"
        return
    }

    $cred = New-DomainCredential
    Test-DomainCredential -Credential $cred

    Remove-StartupTask -TaskName $TaskStage2
    Register-StartupTask -TaskName $TaskStage2 -NextStage "Stage2"

    Add-Computer -DomainName $DomainName -Credential $cred -Force
    Restart-Computer -Force
    exit
}

function Install-ADDSAndPromote {
    Write-Step "Installing AD DS and DNS"
    Import-Module ServerManager -ErrorAction Stop
    Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools

    Remove-StartupTask -TaskName $TaskStage3
    Register-StartupTask -TaskName $TaskStage3 -NextStage "Stage3"

    Write-Step "Promoting server to additional domain controller"
    $cred = New-DomainCredential
    $smPwd = ConvertTo-SecureString $SafeModePassword -AsPlainText -Force

    Install-ADDSDomainController `
        -DomainName $DomainName `
        -Credential $cred `
        -InstallDns `
        -SafeModeAdministratorPassword $smPwd `
        -SiteName $SiteName `
        -Force `
        -NoRebootOnCompletion:$false
}

function Wait-ForAD {
    Write-Step "Waiting for Active Directory services"
    $max = 30; $count = 0
    do {
        Start-Sleep -Seconds 10
        $count++
        $adReady = Get-Service NTDS -ErrorAction SilentlyContinue
    } until (($adReady -and $adReady.Status -eq 'Running') -or $count -ge $max)

    if (-not $adReady -or $adReady.Status -ne 'Running') {
        throw "Active Directory services did not become ready in time."
    }
}

function Ensure-ReverseZone {
    Write-Step "Checking reverse lookup zone"
    Import-Module DnsServer
    $zone = Get-DnsServerZone -Name $ReverseZoneName -ErrorAction SilentlyContinue
    if (-not $zone) {
        Add-DnsServerPrimaryZone -NetworkId $ReverseNetworkId -ReplicationScope "Domain"
    }
}

function Ensure-DNSRecords {
    Write-Step "Ensuring A and PTR records for addc02"
    Import-Module DnsServer

    $aRecord = Get-DnsServerResourceRecord -ZoneName $DomainName -Name $ComputerName -RRType "A" -ErrorAction SilentlyContinue
    if (-not $aRecord) {
        Add-DnsServerResourceRecordA -ZoneName $DomainName -Name $ComputerName -IPv4Address $ServerIPv4
    }

    $lastOctet = ($ServerIPv4 -split '\.')[-1]
    $existingPTR = Get-DnsServerResourceRecord -ZoneName $ReverseZoneName -Name $lastOctet -RRType PTR -ErrorAction SilentlyContinue
    if (-not $existingPTR) {
        Add-DnsServerResourceRecordPtr -ZoneName $ReverseZoneName -Name $lastOctet -PtrDomainName "$ComputerName.$DomainName"
    }
}

function Set-DNSForwarders {
    Write-Step "Configuring DNS forwarders"
    Import-Module DnsServer
    $current = (Get-DnsServerForwarder -ErrorAction SilentlyContinue).IPAddress.IPAddressToString
    if ((@($current) -join ",") -ne (@($DnsForwarders) -join ",")) {
        Set-DnsServerForwarder -IPAddress $DnsForwarders -UseRecurse $true
    }
}

function Set-PostPromotionDNSClient {
    Write-Step "Configuring post-promotion DNS client settings"
    $adapter = Get-NetAdapter | Where-Object Status -eq "Up" | Sort-Object ifIndex | Select-Object -First 1
    if (-not $adapter) { throw "No active network adapter found." }
    Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $PostPromotionDNS
}

function Add-CheckResult {
    param([string]$Name,[bool]$Passed,[string]$Detail)
    [PSCustomObject]@{ Check=$Name; Status=$(if($Passed){"PASS"}else{"FAIL"}); Detail=$Detail }
}

function Final-Checks {
    Write-Step "Final validation summary"
    Import-Module ActiveDirectory
    Import-Module DnsServer

    $results = @()

    $results += Add-CheckResult "Hostname" ($env:COMPUTERNAME -eq $ComputerName) $env:COMPUTERNAME

    try {
        $domain = Get-ADDomain
        $results += Add-CheckResult "Domain reachable" ($domain.DNSRoot -eq $DomainName) $domain.DNSRoot
    } catch {
        $results += Add-CheckResult "Domain reachable" $false $_.Exception.Message
    }

    $dcJoined = (Get-CimInstance Win32_ComputerSystem).PartOfDomain
    $results += Add-CheckResult "Domain joined" $dcJoined $((Get-CimInstance Win32_ComputerSystem).Domain)

    $aRecord = Get-DnsServerResourceRecord -ZoneName $DomainName -Name $ComputerName -RRType "A" -ErrorAction SilentlyContinue
    $results += Add-CheckResult "A record addc02" ([bool]$aRecord) "$ComputerName.$DomainName"

    $rev = Get-DnsServerZone -Name $ReverseZoneName -ErrorAction SilentlyContinue
    $results += Add-CheckResult "Reverse zone" ([bool]$rev) $ReverseZoneName

    $lastOctet = ($ServerIPv4 -split '\.')[-1]
    $ptr = Get-DnsServerResourceRecord -ZoneName $ReverseZoneName -Name $lastOctet -RRType PTR -ErrorAction SilentlyContinue
    $results += Add-CheckResult "PTR record addc02" ([bool]$ptr) $ServerIPv4

    try {
        $repl = repadmin /replsummary 2>&1 | Out-String
        $results += Add-CheckResult "Replication summary ran" $true "repadmin /replsummary completed"
    } catch {
        $results += Add-CheckResult "Replication summary ran" $false $_.Exception.Message
    }

    $currentForwarders = (Get-DnsServerForwarder -ErrorAction SilentlyContinue).IPAddress.IPAddressToString
    $forwardersOk = ((@($currentForwarders) -join ",") -eq (@($DnsForwarders) -join ","))
    $results += Add-CheckResult "DNS forwarders" $forwardersOk (@($currentForwarders) -join ", ")

    $results | Format-Table -AutoSize
    $failCount = @($results | Where-Object Status -eq "FAIL").Count

    if ($failCount -eq 0) {
        Write-Host "`nDC02 build summary: SUCCESS" -ForegroundColor Green
    } else {
        Write-Host "`nDC02 build summary: COMPLETED WITH ISSUES ($failCount failed checks)" -ForegroundColor Yellow
    }
}

switch ($Stage) {
    "Stage0" {
        Write-Step "Stage 0 starting"
        Ensure-StaticIP -DnsServers $InitialPreferredDNS
        Disable-Firewall
        Disable-IESecurity
        Enable-RDP
        Set-TimeConfig
        Ensure-HostNameOrReboot
        Wait-ForDNSAndDC
        Join-DomainAndReboot
    }
    "Stage1" {
        Write-Step "Stage 1 starting"
        Remove-StartupTask -TaskName $TaskStage1
        Ensure-StaticIP -DnsServers $InitialPreferredDNS
        Disable-Firewall
        Disable-IESecurity
        Enable-RDP
        Set-TimeConfig
        Wait-ForDNSAndDC
        Join-DomainAndReboot
        Install-ADDSAndPromote
    }
    "Stage2" {
        Write-Step "Stage 2 starting"
        Remove-StartupTask -TaskName $TaskStage2
        Ensure-StaticIP -DnsServers $InitialPreferredDNS
        Disable-Firewall
        Disable-IESecurity
        Enable-RDP
        Set-TimeConfig
        Wait-ForDNSAndDC
        Install-ADDSAndPromote
    }
    "Stage3" {
        Write-Step "Stage 3 starting"
        Remove-StartupTask -TaskName $TaskStage3
        Wait-ForAD
        Set-PostPromotionDNSClient
        Ensure-ReverseZone
        Ensure-DNSRecords
        Set-DNSForwarders
        Final-Checks
    }
}

Stop-Transcript | Out-Null
