<#
.SYNOPSIS
    CSV-driven joiner / mover / leaver provisioning against Active Directory.

.DESCRIPTION
    Reads one or more CSV files (joiners, movers, leavers), validates every row,
    then applies the change in Active Directory. Okta picks the change up on its
    next AD import, so the script ends by telling you to run Import Now.

    Order of work per type:
      Joiner : create account -> add role group -> verify
      Mover  : add new group  -> remove old GRP_ groups -> update title/dept + move OU -> verify
      Leaver : disable account -> move to DisabledUsers -> remove all groups -> verify

    Safe to rerun: rows that are already in the target state are reported and skipped.

.PARAMETER CsvPath
    One or more CSV paths. Wildcards are allowed (for example data\*.csv).
    Files are processed in the order joiners, movers, leavers.

.PARAMETER ConfigPath
    Optional config file (config.local.json). Used for logPath only.
    If it is missing, defaults are used.

.PARAMETER LogPath
    Where to write the run log. Overrides the config file.

.PARAMETER WhatIf
    Validate everything and log what WOULD happen. Nothing is changed.

.PARAMETER Strict
    Stop the whole run if any row fails validation. Without it, invalid rows
    are logged and skipped and the valid rows still run.

.EXAMPLE
    .\scripts\Invoke-JMLProvisioning.ps1 -CsvPath .\data\joiners.csv -WhatIf

.EXAMPLE
    .\scripts\Invoke-JMLProvisioning.ps1 -CsvPath .\data\*.csv
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string[]]$CsvPath,
    [string]$ConfigPath = ".\config.local.json",
    [string]$LogPath,
    [switch]$WhatIf,
    [switch]$Strict
)

$ErrorActionPreference = "Stop"
Import-Module ActiveDirectory

# ----------------------------------------------------------------------------
# Settings
# ----------------------------------------------------------------------------
$cfg = $null
if (Test-Path $ConfigPath) {
    $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
}
if (-not $LogPath) {
    if ($cfg -and $cfg.logPath) { $LogPath = $cfg.logPath } else { $LogPath = ".\logs\provisioning.log" }
}
$logDir = Split-Path $LogPath -Parent
if ($logDir -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

# Role table: what each role gets. Must match the role names and AD groups in the CSVs.
$Roles = @{
    "Cloud Engineer"   = @{ Title = "Cloud Engineer I";        Dept = "Cloud Engineering";    Group = "GRP_CloudEng_Users" }
    "HR Coordinator"   = @{ Title = "HR Coordinator";          Dept = "Human Resources";      Group = "GRP_HR_Users" }
    "Helpdesk Analyst" = @{ Title = "Helpdesk Analyst";        Dept = "IT Support";           Group = "GRP_Helpdesk_Users" }
    "Finance Analyst"  = @{ Title = "Finance Analyst";         Dept = "Finance";              Group = "GRP_Finance_Users" }
    "Sales Executive"  = @{ Title = "Account Executive";       Dept = "Sales";                Group = "GRP_Sales_Users" }
    "IT Admin"         = @{ Title = "Systems Administrator";   Dept = "IT Operations";        Group = "GRP_IT_Admins" }
    "Security Analyst" = @{ Title = "Security Analyst";        Dept = "Information Security"; Group = "GRP_Security_Users" }
    "Network Engineer" = @{ Title = "Network Engineer";        Dept = "IT Infrastructure";    Group = "GRP_Network_Users" }
}

# Fields every row of each type must have.
$Required = @{
    joiner = @("ticket", "employee_id", "display_name", "sam_account", "upn", "role", "employee_type", "ad_group_to", "ad_ou_to", "effective_date", "approval_ref")
    mover  = @("ticket", "employee_id", "display_name", "sam_account", "role", "ad_group_to", "ad_ou_to", "effective_date", "approval_ref")
    leaver = @("ticket", "employee_id", "display_name", "sam_account", "ad_ou_to", "effective_date", "approval_ref")
}

$script:OktaPending = New-Object System.Collections.Generic.List[string]

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------
function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet("INFO", "OK", "WARN", "ERROR", "WHATIF")][string]$Level = "INFO"
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    $color = "Gray"
    switch ($Level) {
        "OK"     { $color = "Green" }
        "WARN"   { $color = "Yellow" }
        "ERROR"  { $color = "Red" }
        "WHATIF" { $color = "Cyan" }
    }
    Write-Host $line -ForegroundColor $color
    Add-Content -Path $LogPath -Value $line
}

# Error format: [TICKET] STAGE FAILED - Reason | Action | Impact
function Write-StageError {
    param([string]$Ticket, [string]$Stage, [string]$Reason, [string]$Action, [string]$Impact)
    Write-Log ("[{0}] {1} FAILED - {2} | {3} | {4}" -f $Ticket, $Stage, $Reason, $Action, $Impact) "ERROR"
}

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
function Get-TypeFromFileName {
    param([System.IO.FileInfo]$File)
    $n = $File.BaseName.ToLower()
    if ($n -match "joiner") { return "joiner" }
    if ($n -match "mover")  { return "mover" }
    if ($n -match "leaver") { return "leaver" }
    return $null
}

function Get-TypeOrder {
    param([string]$Type)
    switch ($Type) {
        "joiner" { return 0 }
        "mover"  { return 1 }
        "leaver" { return 2 }
        default  { return 3 }
    }
}

function Test-IsoDate {
    param([string]$Value)
    $d = [datetime]::MinValue
    $ok = [datetime]::TryParseExact($Value, "yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)
    return $ok
}

function Test-OuExists {
    param([string]$Dn)
    try { $null = Get-ADOrganizationalUnit -Identity $Dn -ErrorAction Stop; return $true } catch { return $false }
}

function Test-GroupExists {
    param([string]$Name)
    try { $null = Get-ADGroup -Identity $Name -ErrorAction Stop; return $true } catch { return $false }
}

function Get-LabUser {
    param([string]$Sam)
    return Get-ADUser -Filter "SamAccountName -eq '$Sam'" -Properties EmployeeID, Enabled, MemberOf, Title, Department
}

function Get-GroupNames {
    param($User)
    $names = @()
    foreach ($dn in $User.MemberOf) {
        $names += (Get-ADGroup -Identity $dn).Name
    }
    return $names
}

# Runs one stage. In WhatIf mode it only logs. Returns $true on success.
function Invoke-Stage {
    param(
        [string]$Ticket,
        [int]$Number,
        [string]$Name,
        [scriptblock]$Block,
        [string]$FixHint,
        [string]$Impact
    )
    if ($WhatIf) {
        Write-Log ("[{0}] Stage {1} would run: {2}" -f $Ticket, $Number, $Name) "WHATIF"
        return $true
    }
    try {
        $null = & $Block
        Write-Log ("[{0}] Stage {1} OK - {2}" -f $Ticket, $Number, $Name) "OK"
        return $true
    }
    catch {
        Write-StageError -Ticket $Ticket -Stage ("Stage {0} ({1})" -f $Number, $Name) -Reason $_.Exception.Message -Action $FixHint -Impact $Impact
        return $false
    }
}

function Get-NoteName {
    param($Row)
    if ($Row.upn) { return $Row.upn }
    return $Row.sam_account
}

function Add-OktaNote {
    param([string]$Ticket, [string]$Upn, [string]$Action)
    Write-Log ("[{0}] Okta sync pending - run Import Now, then check {1} ({2})" -f $Ticket, $Upn, $Action) "INFO"
    $script:OktaPending.Add($Upn)
}

# ----------------------------------------------------------------------------
# Validation (returns a list of problems; empty list = valid)
# ----------------------------------------------------------------------------
function Test-Row {
    param($Row, [string]$FileType)
    $problems = New-Object System.Collections.Generic.List[string]

    $action = ("" + $Row.action).Trim().ToLower()
    if ($action -notin @("joiner", "mover", "leaver")) {
        $problems.Add("action must be joiner, mover or leaver (found '$action')")
        return $problems
    }
    if ($FileType -and $FileType -ne $action) {
        $problems.Add("file name says $FileType but action says $action")
    }

    foreach ($f in $Required[$action]) {
        if ([string]::IsNullOrWhiteSpace($Row.$f)) { $problems.Add("missing value for '$f'") }
    }
    if ($problems.Count -gt 0) { return $problems }

    if ($Row.sam_account -notmatch '^[A-Za-z0-9._-]+$') { $problems.Add("sam_account has unexpected characters") }
    if (-not (Test-IsoDate $Row.effective_date)) { $problems.Add("effective_date must be YYYY-MM-DD") }

    if ($action -in @("joiner", "mover")) {
        if (-not $Roles.ContainsKey($Row.role)) {
            $problems.Add("unknown role '$($Row.role)'")
        }
        elseif ($Roles[$Row.role].Group -ne $Row.ad_group_to) {
            $problems.Add("ad_group_to '$($Row.ad_group_to)' does not match role '$($Row.role)' (expected $($Roles[$Row.role].Group))")
        }
        if (-not (Test-GroupExists $Row.ad_group_to)) { $problems.Add("AD group '$($Row.ad_group_to)' does not exist") }
    }

    if (-not (Test-OuExists $Row.ad_ou_to)) { $problems.Add("OU '$($Row.ad_ou_to)' does not exist") }

    if ($action -eq "joiner" -and $Row.employee_type -eq "Contractor") {
        if ([string]::IsNullOrWhiteSpace($Row.end_date)) { $problems.Add("contractor needs end_date") }
        elseif (-not (Test-IsoDate $Row.end_date)) { $problems.Add("end_date must be YYYY-MM-DD") }
        elseif ((Test-IsoDate $Row.effective_date) -and ([datetime]$Row.end_date -le [datetime]$Row.effective_date)) {
            $problems.Add("end_date must be after effective_date")
        }
    }
    return $problems
}

# ----------------------------------------------------------------------------
# Joiner
# ----------------------------------------------------------------------------
function Invoke-Joiner {
    param($Row)
    $t = $Row.ticket
    $sam = $Row.sam_account
    $role = $Roles[$Row.role]
    $existing = Get-LabUser $sam

    if ($existing) {
        if (-not $existing.Enabled) {
            Write-StageError $t "Stage 1 (create account)" "$sam already exists and is disabled (possible rehire)" "Review the old account; rehires are not handled by this script" "Stages 2-3 skipped"
            return "Failed"
        }
        if ($existing.EmployeeID -and $existing.EmployeeID -ne $Row.employee_id) {
            Write-StageError $t "Stage 1 (create account)" "$sam belongs to employee $($existing.EmployeeID), not $($Row.employee_id)" "Pick a different sam_account" "Stages 2-3 skipped"
            return "Failed"
        }
        Write-Log "[$t] $sam already exists, skipping account creation" "INFO"
    }
    else {
        $ok = Invoke-Stage -Ticket $t -Number 1 -Name "create account $sam in $($Row.ad_ou_to)" -FixHint "Check the OU path and that the username is unique" -Impact "Stages 2-3 skipped" -Block {
            $parts = $Row.display_name -split " ", 2
            $pw = ConvertTo-SecureString ("Lab!" + [guid]::NewGuid().ToString("N").Substring(0, 12) + "aA1") -AsPlainText -Force
            $params = @{
                Name                  = $Row.display_name
                SamAccountName        = $sam
                UserPrincipalName     = $Row.upn
                EmailAddress          = $Row.upn
                EmployeeID            = $Row.employee_id
                Title                 = $role.Title
                Department            = $role.Dept
                Path                  = $Row.ad_ou_to
                AccountPassword       = $pw
                Enabled               = $true
                ChangePasswordAtLogon = $false
            }
            if ($parts[0]) { $params["GivenName"] = $parts[0] }
            if ($parts.Count -gt 1 -and $parts[1]) { $params["Surname"] = $parts[1] }
            if ($Row.employee_type -eq "Contractor") {
                $params["AccountExpirationDate"] = ([datetime]::ParseExact($Row.end_date, "yyyy-MM-dd", $null)).AddDays(1)
            }
            New-ADUser @params
        }
        if (-not $ok) { return "Failed" }
    }

    $ok = Invoke-Stage -Ticket $t -Number 2 -Name "add $sam to $($Row.ad_group_to)" -FixHint "Check the group exists and the user was created" -Impact "Stage 3 skipped" -Block {
        $members = Get-ADGroupMember -Identity $Row.ad_group_to | Select-Object -ExpandProperty SamAccountName
        if ($members -notcontains $sam) { Add-ADGroupMember -Identity $Row.ad_group_to -Members $sam }
    }
    if (-not $ok) { return "Failed" }

    $ok = Invoke-Stage -Ticket $t -Number 3 -Name "verify $sam in AD" -FixHint "Compare the account in AD with the CSV row" -Impact "Okta sync not requested" -Block {
        $u = Get-LabUser $sam
        if (-not $u) { throw "account not found after creation" }
        if (-not $u.Enabled) { throw "account is not enabled" }
        if ($u.DistinguishedName -notlike "*,$($Row.ad_ou_to)") { throw "account is not in $($Row.ad_ou_to)" }
        $gdn = (Get-ADGroup -Identity $Row.ad_group_to).DistinguishedName
        if ($u.MemberOf -notcontains $gdn) { throw "account is not a member of $($Row.ad_group_to)" }
    }
    if (-not $ok) { return "Failed" }

    if (-not $WhatIf) { Add-OktaNote $t (Get-NoteName $Row) "new user expected" }
    return "Succeeded"
}

# ----------------------------------------------------------------------------
# Mover
# ----------------------------------------------------------------------------
function Invoke-Mover {
    param($Row)
    $t = $Row.ticket
    $sam = $Row.sam_account
    $role = $Roles[$Row.role]
    $target = $Row.ad_group_to

    $u = Get-LabUser $sam
    if (-not $u) {
        Write-StageError $t "Stage 1 (find user)" "$sam not found in AD" "Run the seed script, or check sam_account" "All stages skipped"
        return "Failed"
    }
    if ($u.EmployeeID -and $u.EmployeeID -ne $Row.employee_id) {
        Write-StageError $t "Stage 1 (find user)" "$sam has employee ID $($u.EmployeeID), CSV says $($Row.employee_id)" "Check the CSV row" "All stages skipped"
        return "Failed"
    }

    $oldGroups = @(Get-GroupNames $u | Where-Object { $_ -like "GRP_*" -and $_ -ne $target })
    if ($oldGroups.Count -gt 0) { Write-Log "[$t] groups to remove after the new one is added: $($oldGroups -join ', ')" "INFO" }

    # Add the new group first so the user never loses access mid-change.
    $ok = Invoke-Stage -Ticket $t -Number 1 -Name "add $sam to $target" -FixHint "Check the group exists" -Impact "Stages 2-4 skipped" -Block {
        $members = Get-ADGroupMember -Identity $target | Select-Object -ExpandProperty SamAccountName
        if ($members -notcontains $sam) { Add-ADGroupMember -Identity $target -Members $sam }
    }
    if (-not $ok) { return "Failed" }

    $ok = Invoke-Stage -Ticket $t -Number 2 -Name "remove old role groups from $sam" -FixHint "Remove the old group manually, then rerun" -Impact "Stages 3-4 skipped; user has both old and new access" -Block {
        foreach ($g in $oldGroups) { Remove-ADGroupMember -Identity $g -Members $sam -Confirm:$false }
    }
    if (-not $ok) { return "Failed" }

    $ok = Invoke-Stage -Ticket $t -Number 3 -Name "set title/department and move $sam to $($Row.ad_ou_to)" -FixHint "Check the OU path" -Impact "Stage 4 skipped" -Block {
        $cur = Get-LabUser $sam
        Set-ADUser -Identity $cur.DistinguishedName -Title $role.Title -Department $role.Dept
        if ($cur.DistinguishedName -notlike "*,$($Row.ad_ou_to)") {
            Move-ADObject -Identity $cur.DistinguishedName -TargetPath $Row.ad_ou_to
        }
    }
    if (-not $ok) { return "Failed" }

    $ok = Invoke-Stage -Ticket $t -Number 4 -Name "verify $sam in AD" -FixHint "Compare the account in AD with the CSV row" -Impact "Okta sync not requested" -Block {
        $v = Get-LabUser $sam
        if ($v.DistinguishedName -notlike "*,$($Row.ad_ou_to)") { throw "account is not in $($Row.ad_ou_to)" }
        if ($v.Title -ne $role.Title) { throw "title is '$($v.Title)', expected '$($role.Title)'" }
        if ($v.Department -ne $role.Dept) { throw "department is '$($v.Department)', expected '$($role.Dept)'" }
        $names = Get-GroupNames $v
        if ($names -notcontains $target) { throw "not a member of $target" }
        $left = @($names | Where-Object { $_ -like "GRP_*" -and $_ -ne $target })
        if ($left.Count -gt 0) { throw "still a member of $($left -join ', ')" }
    }
    if (-not $ok) { return "Failed" }

    if (-not $WhatIf) { Add-OktaNote $t (Get-NoteName $Row) "group and profile change expected" }
    return "Succeeded"
}

# ----------------------------------------------------------------------------
# Leaver
# ----------------------------------------------------------------------------
function Invoke-Leaver {
    param($Row)
    $t = $Row.ticket
    $sam = $Row.sam_account

    $u = Get-LabUser $sam
    if (-not $u) {
        Write-StageError $t "Stage 1 (find user)" "$sam not found in AD" "Check sam_account" "All stages skipped"
        return "Failed"
    }
    if ($u.EmployeeID -and $u.EmployeeID -ne $Row.employee_id) {
        Write-StageError $t "Stage 1 (find user)" "$sam has employee ID $($u.EmployeeID), CSV says $($Row.employee_id)" "Check the CSV row" "All stages skipped"
        return "Failed"
    }

    $before = @(Get-GroupNames $u)
    Write-Log "[$t] groups before offboarding: $(if ($before.Count) { $before -join ', ' } else { 'none' })" "INFO"

    $ok = Invoke-Stage -Ticket $t -Number 1 -Name "disable $sam" -FixHint "Check permissions on the account" -Impact "Stages 2-4 skipped; account still active" -Block {
        $cur = Get-LabUser $sam
        if ($cur.Enabled) { Disable-ADAccount -Identity $cur.DistinguishedName }
        Set-ADUser -Identity (Get-LabUser $sam).DistinguishedName -Description ("Disabled {0} - {1}" -f (Get-Date -Format "yyyy-MM-dd"), $t)
    }
    if (-not $ok) { return "Failed" }

    $ok = Invoke-Stage -Ticket $t -Number 2 -Name "move $sam to $($Row.ad_ou_to)" -FixHint "Check the DisabledUsers OU path" -Impact "Stages 3-4 skipped; account is disabled but not moved" -Block {
        $cur = Get-LabUser $sam
        if ($cur.DistinguishedName -notlike "*,$($Row.ad_ou_to)") {
            Move-ADObject -Identity $cur.DistinguishedName -TargetPath $Row.ad_ou_to
        }
    }
    if (-not $ok) { return "Failed" }

    $ok = Invoke-Stage -Ticket $t -Number 3 -Name "remove all group memberships from $sam" -FixHint "Remove the remaining groups manually, then rerun" -Impact "Stage 4 skipped" -Block {
        $cur = Get-LabUser $sam
        foreach ($dn in $cur.MemberOf) { Remove-ADGroupMember -Identity $dn -Members $cur.DistinguishedName -Confirm:$false }
    }
    if (-not $ok) { return "Failed" }

    $ok = Invoke-Stage -Ticket $t -Number 4 -Name "verify $sam is offboarded" -FixHint "Compare the account in AD with the expected state" -Impact "Okta sync not requested" -Block {
        $v = Get-LabUser $sam
        if ($v.Enabled) { throw "account is still enabled" }
        if ($v.DistinguishedName -notlike "*,$($Row.ad_ou_to)") { throw "account is not in $($Row.ad_ou_to)" }
        if (@($v.MemberOf).Count -gt 0) { throw "account still has group memberships" }
    }
    if (-not $ok) { return "Failed" }

    if (-not $WhatIf) { Add-OktaNote $t (Get-NoteName $Row) "user expected to be deactivated" }
    return "Succeeded"
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
Write-Log "===== JML provisioning run started. WhatIf=$($WhatIf.IsPresent) Strict=$($Strict.IsPresent) =====" "INFO"

# 1. Find files, in joiner -> mover -> leaver order.
$files = @()
foreach ($p in $CsvPath) {
    $found = @(Get-ChildItem -Path $p -File -ErrorAction SilentlyContinue)
    if ($found.Count -eq 0) { Write-Log "No file matches '$p'" "ERROR"; exit 1 }
    $files += $found
}
$files = $files | Sort-Object @{ Expression = { Get-TypeOrder (Get-TypeFromFileName $_) } }, Name

# 2. Read and validate every row before changing anything.
$work = New-Object System.Collections.Generic.List[object]
$results = New-Object System.Collections.Generic.List[object]

foreach ($file in $files) {
    $fileType = Get-TypeFromFileName $file
    Write-Log "Reading $($file.Name) (type from file name: $(if ($fileType) { $fileType } else { 'not detected' }))" "INFO"
    $rows = @(Import-Csv -Path $file.FullName)
    $n = 1
    foreach ($row in $rows) {
        $n++
        $ticket = if ($row.ticket) { $row.ticket } else { "$($file.Name):row$n" }
        $problems = @(Test-Row -Row $row -FileType $fileType)
        if ($problems.Count -gt 0) {
            Write-StageError $ticket "VALIDATION" ($problems -join "; ") "Fix the CSV row" "Row skipped"
            $results.Add([pscustomobject]@{ Ticket = $ticket; Action = $row.action; User = $row.sam_account; Result = "Skipped"; Detail = "validation" })
        }
        else {
            $work.Add([pscustomobject]@{ Row = $row; Action = $row.action.Trim().ToLower() })
        }
    }
}

$invalid = @($results | Where-Object { $_.Result -eq "Skipped" }).Count
if ($Strict -and $invalid -gt 0) {
    Write-Log "Strict mode: $invalid invalid row(s). Nothing was changed." "ERROR"
    exit 1
}

# 3. Apply.
foreach ($item in $work) {
    $row = $item.Row
    Write-Log "[$($row.ticket)] $($item.Action.ToUpper()) $($row.display_name) ($($row.sam_account)), approval $($row.approval_ref)" "INFO"
    $outcome = "Failed"
    try {
        switch ($item.Action) {
            "joiner" { $outcome = Invoke-Joiner -Row $row }
            "mover"  { $outcome = Invoke-Mover  -Row $row }
            "leaver" { $outcome = Invoke-Leaver -Row $row }
        }
    }
    catch {
        Write-StageError $row.ticket "UNEXPECTED ERROR" $_.Exception.Message "Check the log and the account in AD" "Row stopped"
        $outcome = "Failed"
    }
    if ($WhatIf -and $outcome -eq "Succeeded") { $outcome = "WouldSucceed" }
    $results.Add([pscustomobject]@{ Ticket = $row.ticket; Action = $item.Action; User = $row.sam_account; Result = $outcome; Detail = "" })
}

# 4. Summary.
$ok = @($results | Where-Object { $_.Result -in @("Succeeded", "WouldSucceed") }).Count
$failed = @($results | Where-Object { $_.Result -eq "Failed" }).Count
$skipped = @($results | Where-Object { $_.Result -eq "Skipped" }).Count

Write-Host ""
$results | Format-Table Ticket, Action, User, Result, Detail -AutoSize
Write-Log "===== Summary: Succeeded=$ok Failed=$failed Skipped=$skipped (WhatIf=$($WhatIf.IsPresent)) =====" "INFO"

if ($WhatIf) {
    Write-Log "WhatIf run: nothing was changed." "WHATIF"
}
elseif ($script:OktaPending.Count -gt 0) {
    Write-Log "NEXT STEP: in Okta go to Directory > Directory Integrations > your AD > Import > Import Now, then confirm the changes." "INFO"
}

if ($failed -gt 0) { exit 1 }
exit 0
