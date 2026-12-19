<#
.SYNOPSIS
  Read-only verification of Joiner/Mover/Leaver results in Okta (and AD) for every
  user in the lab CSVs. Nothing is created, changed or deleted.

.DESCRIPTION
  1. Reads config.local.json (org URL, client ID, key ID, private key path).
  2. Authenticates to Okta as an API Services app with private_key_jwt
     (scopes: okta.users.read, okta.groups.read).
  3. For each ticket row in joiners.csv, movers.csv and leavers.csv it checks:
       Joiner : Okta user exists, status STAGED/ACTIVE, title matches AD, in the new group
       Mover  : same as joiner, plus NOT in the old group
       Leaver : Okta status DEPROVISIONED, AD account disabled with no groups
  4. Prints a PASS/FAIL table and writes a log. Exit code 1 if anything failed.

  Run on DC01 (PowerShell 5.1) from C:\lab:
     .\scripts\Verify-JMLOkta.ps1
     .\scripts\Verify-JMLOkta.ps1 -Detailed      # show every individual check
     .\scripts\Verify-JMLOkta.ps1 -SkipAd        # Okta-only (no AD comparison)

  The private key and token are never printed or logged.
#>
[CmdletBinding()]
param(
    [string]$DataDir,
    [string]$ConfigPath,
    [string]$LogPath,
    [switch]$Detailed,
    [switch]$SkipAd
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$root = Split-Path -Parent $PSScriptRoot
if (-not $DataDir)    { $DataDir    = Join-Path $root 'data' }
if (-not $ConfigPath) { $ConfigPath = Join-Path $root 'config.local.json' }
if (-not $LogPath)    { $LogPath    = Join-Path $root ('logs\verify-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss')) }

$logDir = Split-Path -Parent $LogPath
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

function Write-Log {
    param([string]$Level, [string]$Message)
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -Path $LogPath -Value $line
    $color = switch ($Level) { 'OK' { 'Green' } 'FAIL' { 'Red' } 'WARN' { 'Yellow' } default { 'Gray' } }
    Write-Host $line -ForegroundColor $color
}

# ---------- helpers: base64url, RSA key from JWK ----------
function ConvertFrom-B64Url([string]$s) {
    $s = $s.Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) { 2 { $s += '==' } 3 { $s += '=' } }
    return ,[Convert]::FromBase64String($s)
}
function ConvertTo-B64Url([byte[]]$b) {
    return [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}
function Get-Fixed([string]$s, [int]$len) {
    [byte[]]$b = ConvertFrom-B64Url $s
    if ($b.Length -gt $len) { $b = [byte[]]$b[($b.Length - $len)..($b.Length - 1)] }
    if ($b.Length -lt $len) { $pad = New-Object byte[] ($len - $b.Length); $b = [byte[]]($pad + $b) }
    return ,$b
}

# ---------- config ----------
if (-not (Test-Path $ConfigPath)) { throw "Config not found: $ConfigPath" }
$cfg = Get-Content -Raw -Path $ConfigPath | ConvertFrom-Json
foreach ($k in 'oktaOrgUrl', 'clientId', 'keyId', 'privateKeyPath') {
    if (-not $cfg.$k -or $cfg.$k -match 'YOUR-ORG|XXXX') { throw "config.local.json: '$k' is missing or still a placeholder." }
}
$org = $cfg.oktaOrgUrl.TrimEnd('/')
if (-not (Test-Path $cfg.privateKeyPath)) { throw "Private key file not found at the path in config." }

Write-Log 'INFO' '===== Okta verification started (read-only) ====='

# ---------- build the signed client assertion (RS256) ----------
$jwk = Get-Content -Raw -Path $cfg.privateKeyPath | ConvertFrom-Json
if ($jwk.kty -ne 'RSA' -or -not $jwk.d) { throw 'Key file is not an RSA private JWK (needs kty=RSA and d).' }

[byte[]]$modulus = ConvertFrom-B64Url $jwk.n
if ($modulus[0] -eq 0) { $modulus = [byte[]]$modulus[1..($modulus.Length - 1)] }
$modLen = $modulus.Length
$half   = [int]($modLen / 2)

$rp = New-Object System.Security.Cryptography.RSAParameters
$rp.Modulus  = $modulus
$rp.Exponent = ConvertFrom-B64Url $jwk.e
$rp.D        = Get-Fixed $jwk.d  $modLen
$rp.P        = Get-Fixed $jwk.p  $half
$rp.Q        = Get-Fixed $jwk.q  $half
$rp.DP       = Get-Fixed $jwk.dp $half
$rp.DQ       = Get-Fixed $jwk.dq $half
$rp.InverseQ = Get-Fixed $jwk.qi $half

$rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
$rsa.ImportParameters($rp)

$tokenUrl = "$org/oauth2/v1/token"
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$header  = @{ alg = 'RS256'; typ = 'JWT'; kid = $cfg.keyId } | ConvertTo-Json -Compress
$payload = @{
    iss = $cfg.clientId; sub = $cfg.clientId; aud = $tokenUrl
    iat = $now; exp = $now + 300; jti = [guid]::NewGuid().ToString()
} | ConvertTo-Json -Compress

$unsigned = (ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes($header))) + '.' +
            (ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes($payload)))
$sig = $rsa.SignData([Text.Encoding]::UTF8.GetBytes($unsigned), 'SHA256')
$assertion = $unsigned + '.' + (ConvertTo-B64Url $sig)

function Get-ErrText($err) {
    $t = $null
    if ($err.ErrorDetails -and $err.ErrorDetails.Message) { $t = $err.ErrorDetails.Message }
    if (-not $t) { $t = $err.Exception.Message }
    if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
    return $t
}

# ---------- get an access token ----------
try {
    $tok = Invoke-RestMethod -Method Post -Uri $tokenUrl -ContentType 'application/x-www-form-urlencoded' `
        -Headers @{ Accept = 'application/json' } -Body @{
            grant_type            = 'client_credentials'
            scope                 = 'okta.users.read okta.groups.read'
            client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
            client_assertion      = $assertion
        }
    $token = $tok.access_token
    Write-Log 'OK' "Authenticated to Okta with private_key_jwt. Scopes granted: $($tok.scope)"
} catch {
    Write-Log 'FAIL' ("Token request failed: " + (Get-ErrText $_))
    Write-Log 'INFO' 'Check: client ID, key ID (kid), scopes granted on the app, DPoP unchecked, and the key file matches the public key in Okta.'
    exit 2
}

function Invoke-Okta([string]$Path) {
    Invoke-RestMethod -Method Get -Uri ($org + $Path) -Headers @{ Authorization = "Bearer $token"; Accept = 'application/json' }
}
function Get-OktaUser([string]$Login) {
    try { return Invoke-Okta ('/api/v1/users/' + [uri]::EscapeDataString($Login)) }
    catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { return $null }
        throw
    }
}

# ---------- AD (optional) ----------
$adOk = $false
if (-not $SkipAd) {
    try { Import-Module ActiveDirectory -ErrorAction Stop; $adOk = $true }
    catch { Write-Log 'WARN' 'ActiveDirectory module not available. AD comparison skipped (use -SkipAd to silence).' }
}

# ---------- run the checks ----------
$files = @(
    @{ Type = 'joiner'; File = 'joiners.csv' },
    @{ Type = 'mover';  File = 'movers.csv'  },
    @{ Type = 'leaver'; File = 'leavers.csv' }
)
$results = New-Object System.Collections.ArrayList
$allChecks = New-Object System.Collections.ArrayList

foreach ($f in $files) {
    $path = Join-Path $DataDir $f.File
    if (-not (Test-Path $path)) { Write-Log 'WARN' "$($f.File) not found in $DataDir - skipped."; continue }

    foreach ($r in (Import-Csv -Path $path)) {
        $checks = New-Object System.Collections.ArrayList
        function Add-Check([string]$Name, [string]$Expected, [string]$Actual, [string]$Status) {
            [void]$checks.Add([pscustomobject]@{ Ticket = $r.ticket; User = $r.sam_account; Check = $Name; Expected = $Expected; Actual = $Actual; Status = $Status })
        }

        $ou = Get-OktaUser $r.upn
        $oktaStatus = '-'
        $oktaGroups = @()

        if (-not $ou) {
            Add-Check 'Okta user exists' 'found' 'not found' 'FAIL'
        } else {
            $oktaStatus = [string]$ou.status
            $oktaGroups = @(Invoke-Okta ("/api/v1/users/$($ou.id)/groups") | ForEach-Object { $_.profile.name })
            $adUser = $null
            if ($adOk) { try { $adUser = Get-ADUser -Identity $r.sam_account -Properties Title, Enabled, MemberOf } catch { $adUser = $null } }
            $adGroups = @()
            if ($adUser) { $adGroups = @($adUser.MemberOf | ForEach-Object { ($_ -split ',')[0] -replace '^CN=', '' }) }

            if ($f.Type -eq 'leaver') {
                $st = if ($oktaStatus -eq 'DEPROVISIONED') { 'PASS' } else { 'FAIL' }
                Add-Check 'Okta status' 'DEPROVISIONED' $oktaStatus $st
                if ($adUser) {
                    $st = if (-not $adUser.Enabled) { 'PASS' } else { 'FAIL' }
                    Add-Check 'AD account disabled' 'Enabled=False' ("Enabled=" + $adUser.Enabled) $st
                    $st = if ($adGroups.Count -eq 0) { 'PASS' } else { 'FAIL' }
                    Add-Check 'AD groups removed' 'none' ($(if ($adGroups.Count) { $adGroups -join '; ' } else { 'none' })) $st
                }
                if ($r.okta_group_from) {
                    $st = if ($oktaGroups -notcontains $r.okta_group_from) { 'PASS' } else { 'WARN' }
                    Add-Check 'Okta group membership cleared' ("not in " + $r.okta_group_from) ($(if ($oktaGroups -contains $r.okta_group_from) { 'still a member' } else { 'not a member' })) $st
                }
            } else {
                $st = if ($oktaStatus -in 'STAGED', 'ACTIVE') { 'PASS' } else { 'FAIL' }
                Add-Check 'Okta status' 'STAGED or ACTIVE' $oktaStatus $st

                if ($adUser) {
                    $st = if ($ou.profile.title -eq $adUser.Title) { 'PASS' } else { 'FAIL' }
                    Add-Check 'Title matches AD' ([string]$adUser.Title) ([string]$ou.profile.title) $st
                }
                if ($r.ad_group_to) {
                    $st = if ($oktaGroups -contains $r.ad_group_to) { 'PASS' } else { 'FAIL' }
                    Add-Check 'Okta new group' ("in " + $r.ad_group_to) ($(if ($oktaGroups -contains $r.ad_group_to) { 'member' } else { 'not a member' })) $st
                }
                if ($f.Type -eq 'mover' -and $r.okta_group_from) {
                    $st = if ($oktaGroups -notcontains $r.okta_group_from) { 'PASS' } else { 'FAIL' }
                    Add-Check 'Okta old group removed' ("not in " + $r.okta_group_from) ($(if ($oktaGroups -contains $r.okta_group_from) { 'still a member' } else { 'not a member' })) $st
                }
            }
        }

        foreach ($c in $checks) {
            [void]$allChecks.Add($c)
            Write-Log $(if ($c.Status -eq 'PASS') { 'OK' } else { $c.Status }) ("[{0}] {1} - {2}: expected '{3}', got '{4}'" -f $c.Ticket, $c.User, $c.Check, $c.Expected, $c.Actual)
        }
        $failed = @($checks | Where-Object { $_.Status -eq 'FAIL' })
        $warned = @($checks | Where-Object { $_.Status -eq 'WARN' })
        $overall = if ($failed.Count) { 'FAIL' } elseif ($warned.Count) { 'PASS (warn)' } else { 'PASS' }
        [void]$results.Add([pscustomobject]@{
            Ticket     = $r.ticket
            Type       = $f.Type
            User       = $r.sam_account
            OktaStatus = $oktaStatus
            OktaGroups = (($oktaGroups | Where-Object { $_ -ne 'Everyone' }) -join '; ')
            Result     = $overall
        })
    }
}

# ---------- report ----------
Write-Host ''
if ($Detailed) { $allChecks | Format-Table Ticket, User, Check, Expected, Actual, Status -AutoSize }
$results | Format-Table Ticket, Type, User, OktaStatus, OktaGroups, Result -AutoSize

$total  = $results.Count
$nFail  = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
$nPass  = $total - $nFail
Write-Log 'INFO' ("===== Summary: Users checked={0} Passed={1} Failed={2} (read-only, nothing changed) =====" -f $total, $nPass, $nFail)
Write-Log 'INFO' "Log written to $LogPath"
if ($nFail -gt 0) { exit 1 } else { exit 0 }
