param([string[]]$Path = @("data\movers.csv","data\leavers.csv","data\mixed.csv"))
$base = "DC=northgate-lab,DC=local"

$roles = @(
  @{ Role="Cloud Engineer";   Okta="V2_Cloud_Engineer"; Ou="CloudEng";  Grp="GRP_CloudEng_Users";   Title="Cloud Engineer I";   Dept="Cloud Engineering" }
  @{ Role="HR Coordinator";   Okta="V2_HR";             Ou="HR";        Grp="GRP_HR_Users";         Title="HR Coordinator";     Dept="Human Resources" }
  @{ Role="Helpdesk Analyst"; Okta="V2_Helpdesk";       Ou="Helpdesk";  Grp="GRP_Helpdesk_Users";   Title="Helpdesk Analyst";   Dept="IT Support" }
  @{ Role="Finance Analyst";  Okta="V2_Finance";        Ou="Finance";   Grp="GRP_Finance_Users";    Title="Finance Analyst";    Dept="Finance" }
  @{ Role="Sales Executive";  Okta="V2_Sales";          Ou="Sales";     Grp="GRP_Sales_Users";      Title="Account Executive";  Dept="Sales" }
  @{ Role="IT Admin";         Okta="V2_IT_Admins";      Ou="ITAdmins";  Grp="GRP_IT_Admins";        Title="Systems Administrator"; Dept="IT Operations" }
  @{ Role="Security Analyst"; Okta="V2_Security";       Ou="Security";  Grp="GRP_Security_Users";   Title="Security Analyst";   Dept="Information Security" }
  @{ Role="Network Engineer"; Okta="V2_Network";        Ou="Network";   Grp="GRP_Network_Users";    Title="Network Engineer";   Dept="IT Infrastructure" }
)

$rows = $Path | ForEach-Object { Import-Csv $_ } |
        Where-Object { $_.action -in "mover","leaver" } |
        Sort-Object sam_account -Unique

foreach ($r in $rows) {
    $start = if ($r.action -eq "mover") { $roles | Where-Object { $_.Okta -eq $r.okta_group_from } }
             else                       { $roles | Where-Object { $_.Role -eq $r.role } }
    if (-not $start) { Write-Warning "Skipping $($r.sam_account): unknown starting role"; continue }
    if (Get-ADUser -Filter "SamAccountName -eq '$($r.sam_account)'") { Write-Host "Exists: $($r.sam_account)"; continue }

    $first, $last = $r.display_name -split " ", 2
    $pw = ConvertTo-SecureString ("Lab!" + [guid]::NewGuid().ToString("N").Substring(0,12) + "aA1") -AsPlainText -Force
    try {
        New-ADUser -Name $r.display_name -GivenName $first -Surname $last `
            -SamAccountName $r.sam_account -UserPrincipalName $r.upn -EmployeeID $r.employee_id `
            -Title $start.Title -Department $start.Dept -Path "OU=$($start.Ou),OU=Employees,$base" `
            -AccountPassword $pw -Enabled $true -ErrorAction Stop
        Add-ADGroupMember -Identity $start.Grp -Members $r.sam_account -ErrorAction Stop
        Write-Host "Created $($r.sam_account) in $($start.Ou)"
    } catch {
        Write-Warning "FAILED $($r.sam_account): $($_.Exception.Message)"
    }
}
