$base = "DC=northgate-lab,DC=local"
$usersOu = "OU=Employees,$base"
$groupsOu = "OU=Groups,$base"

function Ensure-OU($name, $path) {
    $dn = "OU=$name,$path"
    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$dn'")) {
        New-ADOrganizationalUnit -Name $name -Path $path -ProtectedFromAccidentalDeletion $false
        Write-Host "Created OU $dn"
    } else { Write-Host "OU exists: $dn" }
}

Ensure-OU "Employees" $base
Ensure-OU "Groups" $base
"CloudEng","HR","Helpdesk","Finance","Sales","ITAdmins","Security","Network","DisabledUsers" |
    ForEach-Object { Ensure-OU $_ $usersOu }

"GRP_CloudEng_Users","GRP_HR_Users","GRP_Helpdesk_Users","GRP_Finance_Users",
"GRP_Sales_Users","GRP_IT_Admins","GRP_Security_Users","GRP_Network_Users" |
    ForEach-Object {
        if (-not (Get-ADGroup -Filter "Name -eq '$_'")) {
            New-ADGroup -Name $_ -GroupScope Global -GroupCategory Security -Path $groupsOu
            Write-Host "Created group $_"
        } else { Write-Host "Group exists: $_" }
    }
