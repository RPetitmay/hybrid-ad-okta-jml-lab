# Lab setup: Hyper-V, domain controller and Active Directory

This file records how the lab environment was built, so anyone can reproduce it. The main README covers what the lab proves; this file covers how to build the environment.

All names, domains and addresses below are fictional lab values. No passwords or keys appear in this repo.

## Environment

| Item | Value |
|---|---|
| Host | Windows (Pro or Enterprise) with Hyper-V |
| VM | `DC01`, Windows Server 2022 Standard Evaluation (Desktop Experience) |
| VM resources | 4 GB RAM (dynamic memory off), 2 vCPUs, 60 GB disk, Generation 2 |
| Lab network | Internal switch `LabNAT`, `192.168.50.0/24`, host side `192.168.50.1` |
| DC address | `192.168.50.10` |
| AD domain | `northgate-lab.local` (NetBIOS `NORTHGATE`) |

## 1. Enable Hyper-V

Run in PowerShell as administrator on the host, then restart:

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All
```

Virtualization (Intel VT-x or AMD-V) must be enabled in the BIOS or UEFI.

## 2. Create the lab network (NAT)

An internal switch with NAT gives the VM internet access without touching the host's physical adapter, and it keeps the domain controller's address fixed.

Run on the host:

```powershell
New-VMSwitch -SwitchName "LabNAT" -SwitchType Internal
$idx = (Get-NetAdapter -Name "vEthernet (LabNAT)").ifIndex
New-NetIPAddress -IPAddress 192.168.50.1 -PrefixLength 24 -InterfaceIndex $idx
New-NetNat -Name "LabNAT" -InternalIPInterfaceAddressPrefix 192.168.50.0/24
```

## 3. Create the VM

In Hyper-V Manager, choose New, then Virtual Machine, with these settings:

- Name `DC01`, Generation 2
- 4096 MB memory, dynamic memory off
- Network: `LabNAT`
- 60 GB virtual disk
- Install from the Windows Server 2022 evaluation ISO

Then set 2 virtual processors in the VM settings.

Install Windows Server 2022 Standard Evaluation (Desktop Experience), set an Administrator password (stored privately, not in this repo), and rename the computer:

```powershell
Rename-Computer -NewName DC01 -Restart
```

## 4. Set the static IP

Run inside the VM:

```powershell
New-NetIPAddress -InterfaceAlias "Ethernet" -IPAddress 192.168.50.10 -PrefixLength 24 -DefaultGateway 192.168.50.1
Set-DnsClientServerAddress -InterfaceAlias "Ethernet" -ServerAddresses 8.8.8.8
```

Verify:

```powershell
ping 8.8.8.8
ping google.com
```

The gateway address may not answer ping, because Windows Firewall on the host blocks it by default. That is expected. Internet and DNS replies prove the network works.

Take a checkpoint: `Static IP set`.

```powershell
Checkpoint-VM -Name DC01 -SnapshotName "Static IP set"
```

## 5. Install AD DS and create the forest

Run inside the VM:

```powershell
Install-WindowsFeature AD-Domain-Services -IncludeManagementTools

Install-ADDSForest -DomainName "northgate-lab.local" -DomainNetbiosName "NORTHGATE" -InstallDns -SafeModeAdministratorPassword (Read-Host -AsSecureString "DSRM password") -Force
```

The DSRM (recovery) password is entered at the prompt and is never stored in this repo. The server restarts when the promotion finishes. Sign in afterward as `NORTHGATE\Administrator`.

The same steps can be done in Server Manager (Add Roles and Features, then Promote this server to a domain controller). The result is the same.

## 6. Post-install DNS

After promotion, the server's DNS points at itself. Add a forwarder so it can still resolve outside names, which the Okta agent will need later:

```powershell
Add-DnsServerForwarder -IPAddress 8.8.8.8
Set-DnsClientServerAddress -InterfaceAlias "Ethernet" -ServerAddresses 127.0.0.1
ping google.com
```

Verify the domain, then take a checkpoint:

```powershell
Get-ADDomain
Checkpoint-VM -Name DC01 -SnapshotName "AD DS installed"
```

## Troubleshooting log

| Symptom | Cause | Fix |
|---|---|---|
| VM showed an `169.254.x.x` address (IPv4 autoconfiguration) | The VM never received an address from the router. The external switch was not bridging reliably on this network | Replaced the external switch with the internal `LabNAT` switch and gave the VM a static address |
| The host lost its wired connection after creating the external switch | Creating an external switch moves the host's connection onto the virtual switch, which failed on this adapter | Removed the switch with `Remove-VMSwitch -Name "LabExternal" -Force`. The connection returned on its own |
| `ping 192.168.50.1` from the VM showed 100% loss while internet pings worked | Windows Firewall on the host blocks ICMP echo requests by default | No fix needed. Internet and DNS pings confirm the network is healthy |

## Still to document

- UPN suffix `northgate-lab.example`
- OU structure and role groups
- Test accounts for movers and leavers
- Okta AD agent install and import scope
- Okta API service app and key setup
