#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.WARNING
    This code was mostly generated using Claude Sonnet 5.6. 
    I've reviewed it and tested it, but you should do the same!

.NOTES
    Requires RSAT - pre-install it at Settings > System > Optional features > 
    View or edit optional features > View features > See available features > 
    RSAT: Active Directory Domain Services and Lightweight Directory Services Tools

    If you can't run powershell scripts because running scripts is disabled, run this command first:
    Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser

    If you're getting an error because this is not remotely signed properly, you can unblock it with right click > properties > unblock 
    or by running Unblock-File .\Get-LabInventory.ps1 in powershell.

    If you are running into cross-domain issues, you'll need to give the script credentials for a user on the target domain.
    You'll know this is an issue because you'll see and error about Kerberos.
    If you run the command whoami, you'll probably get a result back like <COMPUTER_NAME>\<USERNAME> instead of attain\<USERNAME>
    
    To fix this, use the -Credential flag:
    .\Get-LabInventory.ps1 -Credential (Get-Credential attain\<USER>)
    It will ask for your attain\<USER>'s password, then run the rest of the script.

.SYNOPSIS
    Inventories lab computers found in AD and reports outliers.
.DESCRIPTION
    Collects Windows build, installed hotfixes and installed applications over
    PowerShell remoting (WinRM). The lab itself is the baseline: anything that
    differs from most machines is flagged. With -ReferenceComputer, everything is
    compared against that "golden" machine instead. Writes an HTML report and CSVs.
.EXAMPLE
    .\Get-LabInventory.ps1 -ReferenceComputer CDTST01
.EXAMPLE
    .\Get-LabInventory.ps1 -Server lab.example.edu
.EXAMPLE
    .\Get-LabInventory.ps1
.EXAMPLE
    .\Get-LabInventory.ps1 -NamePattern 'LIB*' -OutputPath C:\Reports -Credential (Get-Credential)
#>
[CmdletBinding()]
param(
    [string]$NamePattern = 'CDTST*',
    [string]$SearchBase,
    [string]$ReferenceComputer,
    [string]$Server = 'ATTAIN.sunyattain.org',    # AD domain or DC to query
    [string]$OutputPath = (Join-Path $PWD ("LabInventory_{0:yyyyMMdd_HHmmss}" -f (Get-Date))),
    [pscredential]$Credential,
    [ValidateRange(1, 128)][int]$ThrottleLimit = 32,
    [switch]$IncludeStoreApps
)

# ---------- 1. Find computers ----------
$adParams = @{
    Filter     = "Name -like '{0}'" -f ($NamePattern -replace "'", "''")
    Properties = 'DNSHostName', 'Enabled'
}
if ($SearchBase) { $adParams.SearchBase = $SearchBase }
if ($Server) { $adParams.Server = $Server }
if ($Credential) { $adParams.Credential = $Credential }

$adComputers = @(Get-ADComputer @adParams -ErrorAction Stop | Where-Object Enabled | Sort-Object Name)
if (-not $adComputers) { throw "No enabled computers in AD match '$NamePattern'." }

$targets = @($adComputers | ForEach-Object { if ($_.DNSHostName) { $_.DNSHostName } else { $_.Name } })
# The reference machine is scanned too, even if it doesn't match the pattern
$refTarget = $null
if ($ReferenceComputer) {
    $lookup = @{ Identity = ($ReferenceComputer -split '\.')[0]; Properties = 'DNSHostName' }
    if ($Credential) { $lookup.Credential = $Credential }
    if ($Server) { $lookup.Server = $Server }
    $ref = Get-ADComputer @lookup -ErrorAction Stop
    $refTarget = if ($ref.DNSHostName) { $ref.DNSHostName } else { $ref.Name }
    if ($refTarget -notin $targets) { $targets += $refTarget }
}

Write-Host "Scanning $($targets.Count) computers..."

# ---------- 2. Collect (runs on each computer) ----------
$collector = {
    param([bool]$StoreApps)

    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $os = Get-CimInstance Win32_OperatingSystem

    $release = $cv.DisplayVersion
    if (-not $release) { $release = $cv.ReleaseId }

    $hotfixes = @(Get-CimInstance Win32_QuickFixEngineering | ForEach-Object {
        [pscustomobject]@{ KB = $_.HotFixID; Type = $_.Description; InstalledOn = $_.InstalledOn }
    })

    # Registry, not Win32_Product (which is slow and can trigger MSI repairs)
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        # Per-user installs, only for users whose registry hive is loaded
        'Registry::HKEY_USERS\S-1-5-21-*\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $apps = @(Get-ItemProperty $paths -ErrorAction SilentlyContinue |
        Where-Object {
            $_.DisplayName -and $_.SystemComponent -ne 1 -and -not $_.ParentKeyName -and
            $_.ReleaseType -notmatch 'Update|Hotfix'
        } |
        ForEach-Object {
            $date = $null
            $parsed = [datetime]::MinValue
            if ([datetime]::TryParseExact([string]$_.InstallDate, 'yyyyMMdd',
                    [cultureinfo]::InvariantCulture, 'None', [ref]$parsed)) {
                $date = $parsed.ToString('yyyy-MM-dd')
            }
            [pscustomobject]@{
                Name        = ([string]$_.DisplayName).Trim()
                Version     = ([string]$_.DisplayVersion).Trim()
                Publisher   = ([string]$_.Publisher).Trim()
                InstallDate = $date
            }
        })

    if ($StoreApps) {
        $apps += @(Get-AppxPackage -AllUsers | Where-Object { -not $_.IsFramework } | ForEach-Object {
            [pscustomobject]@{
                Name = $_.Name; Version = [string]$_.Version
                Publisher = $_.Publisher; InstallDate = $null
            }
        })
    }

    [pscustomobject]@{
        Computer = $env:COMPUTERNAME
        OS       = $os.Caption
        Release  = $release
        Build    = [int]$cv.CurrentBuild
        UBR      = [int]$cv.UBR
        LastBoot = $os.LastBootUpTime
        Hotfixes = $hotfixes
        Apps     = @($apps | Sort-Object Name, Version, Publisher -Unique)
    }
}

$icmParams = @{
    ComputerName  = $targets
    ScriptBlock   = $collector
    ArgumentList  = $IncludeStoreApps.IsPresent
    ThrottleLimit = $ThrottleLimit
    SessionOption = New-PSSessionOption -OpenTimeout 20000 -OperationTimeout 300000
    ErrorAction   = 'SilentlyContinue'
    ErrorVariable = 'remoteErrors'
}
if ($Credential) { $icmParams.Credential = $Credential }
$results = @(Invoke-Command @icmParams | Sort-Object Computer)

$answered = @($results | ForEach-Object PSComputerName)
$failed = @(foreach ($t in $targets | Where-Object { $_ -notin $answered }) {
    $msg = ($remoteErrors | Where-Object {
        $_.TargetObject -eq $t -or $_.OriginInfo.PSComputerName -eq $t
    } | Select-Object -First 1).Exception.Message
    [pscustomobject]@{ Computer = $t; Error = $msg }
})

if (-not $results) {
    $failed | Format-Table -Wrap
    throw 'No computer returned data. Check WinRM, the firewall and your admin rights.'
}

# ---------- 3. Find outliers ----------
$golden = $null
if ($refTarget) {
    $golden = $results | Where-Object PSComputerName -eq $refTarget | Select-Object -First 1
    if (-not $golden) {
        $why = ($failed | Where-Object Computer -eq $refTarget).Error
        throw "Reference computer '$ReferenceComputer' returned no data. $why"
    }
}
$total = $results.Count
$outliers = New-Object System.Collections.Generic.List[object]

function Add-Outlier($Computer, $Category, $Item, $Found, $Expected) {
    $outliers.Add([pscustomobject]@{
        Computer = $Computer; Category = $Category; Item = $Item
        Found = $Found; Expected = $Expected
    })
}

function Get-MostCommon($Values) {
    ($Values | Group-Object | Sort-Object Count, Name -Descending | Select-Object -First 1).Name
}

# Windows build, and patch level (UBR) compared with the newest seen on that build
$commonBuild = if ($golden) { $golden.Build } else { [int](Get-MostCommon ($results.Build)) }
foreach ($r in $results) {
    if ($r.Build -ne $commonBuild) {
        Add-Outlier $r.Computer 'Different Windows build' 'Windows' "$($r.Build) ($($r.Release))" $commonBuild
    }
    $target = $null
    if (-not $golden) {
        $target = ($results | Where-Object Build -eq $r.Build | Measure-Object UBR -Maximum).Maximum
    }
    elseif ($r.Build -eq $golden.Build) { $target = $golden.UBR }

    if ($null -ne $target -and $r.UBR -ne $target) {
        $category = if ($r.UBR -lt $target) { 'Behind on patches' } else { 'Ahead of reference' }
        Add-Outlier $r.Computer $category 'Windows' "$($r.Build).$($r.UBR)" "$($r.Build).$target"
    }
}

# Presence check shared by hotfixes and apps.
# Reference mode: the reference decides what should be there.
# Majority mode: an item on more than half of machines is expected.
function Test-Presence($Map, $Kind) {
    foreach ($item in $Map.Keys | Sort-Object) {
        $have = @($Map[$item].Keys)
        if ($have.Count -eq $total) { continue }
        $share = "on $($have.Count) of $total"
        $expected = $have.Count -gt $total / 2
        if ($golden) {
            $expected = $golden.Computer -in $have
            $share = if ($expected) { 'on reference' } else { 'not on reference' }
        }
        if ($expected) {
            foreach ($c in $results.Computer | Where-Object { $_ -notin $have }) {
                Add-Outlier $c "Missing $Kind" $item 'not installed' $share
            }
        }
        else {
            foreach ($c in $have) {
                Add-Outlier $c "Extra $Kind" $item 'installed' $share
            }
        }
    }
}

# Hotfixes are only compared between machines on the same build as most of the lab
$kbMap = @{}
$sameBuild = @($results | Where-Object Build -eq $commonBuild)
$allResults = $results
$results = $sameBuild; $total = $sameBuild.Count
foreach ($r in $results) {
    foreach ($h in $r.Hotfixes) {
        if (-not $kbMap[$h.KB]) { $kbMap[$h.KB] = @{} }
        $kbMap[$h.KB][$r.Computer] = $true
    }
}
Test-Presence $kbMap 'hotfix'
$results = $allResults; $total = $results.Count

# Apps: remove version numbers from names so "Tool 1.2.3" and "Tool 1.2.4" match
$appMap = @{}
foreach ($r in $results) {
    foreach ($a in $r.Apps) {
        $key = ($a.Name -replace '\s*(-\s*)?\bv?\d+(\.\d+)+\b', '' -replace '\(\s*\)', '').Trim()
        if (-not $key) { $key = $a.Name }
        if (-not $appMap[$key]) { $appMap[$key] = @{} }
        if (-not $appMap[$key][$r.Computer]) { $appMap[$key][$r.Computer] = @() }
        $appMap[$key][$r.Computer] += $a.Version
    }
}
Test-Presence $appMap 'app'

# Version drift. Side-by-side versions are compared as a set.
foreach ($app in $appMap.Keys | Sort-Object) {
    $sets = @{}
    foreach ($c in $appMap[$app].Keys) {
        $sets[$c] = ($appMap[$app][$c] | Sort-Object -Unique) -join ', '
    }
    if (@($sets.Values | Sort-Object -Unique).Count -le 1) { continue }
    $common = Get-MostCommon @($sets.Values)
    if ($golden) {
        # Apps the reference lacks are already reported as extra
        if (-not $sets.ContainsKey($golden.Computer)) { continue }
        $common = $sets[$golden.Computer]
    }
    foreach ($c in $sets.Keys | Sort-Object) {
        if ($sets[$c] -ne $common) { Add-Outlier $c 'Version differs' $app $sets[$c] $common }
    }
}

# ---------- 4. Report ----------
New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null

$summary = @(foreach ($r in $results) {
    [pscustomobject]@{
        Computer = $r.Computer; OS = $r.OS; Release = $r.Release
        Build = "$($r.Build).$($r.UBR)"; LastBoot = $r.LastBoot
        LatestHotfix = ($r.Hotfixes.InstalledOn | Sort-Object -Descending | Select-Object -First 1)
        Apps = @($r.Apps).Count
        Outliers = @($outliers | Where-Object Computer -eq $r.Computer).Count
    }
})
$software = foreach ($r in $results) {
    $r.Apps | Select-Object @{n = 'Computer'; e = { $r.Computer } }, Name, Version, Publisher, InstallDate
}
$patches = foreach ($r in $results) {
    $r.Hotfixes | Select-Object @{n = 'Computer'; e = { $r.Computer } }, KB, Type, InstalledOn
}

$csv = @{ NoTypeInformation = $true; Encoding = 'UTF8' }
$summary  | Export-Csv (Join-Path $OutputPath 'Computers.csv') @csv
$software | Export-Csv (Join-Path $OutputPath 'Software.csv') @csv
$patches  | Export-Csv (Join-Path $OutputPath 'Hotfixes.csv') @csv
$outliers | Export-Csv (Join-Path $OutputPath 'Outliers.csv') @csv
$failed   | Export-Csv (Join-Path $OutputPath 'Unreachable.csv') @csv

function ConvertTo-Section($Title, $Data) {
    $body = '<p>None.</p>'
    if (@($Data).Count) { $body = ($Data | ConvertTo-Html -Fragment) -join "`n" }
    "<h2>$Title ($(@($Data).Count))</h2>$body"
}

$sections = @(
    ConvertTo-Section 'Unreachable computers' $failed
    ConvertTo-Section 'Computers' ($summary | Sort-Object Outliers -Descending)
    foreach ($cat in 'Different Windows build', 'Behind on patches', 'Ahead of reference', 'Missing hotfix',
                     'Extra hotfix', 'Missing app', 'Extra app', 'Version differs') {
        ConvertTo-Section $cat @($outliers | Where-Object Category -eq $cat |
            Sort-Object Item, Computer | Select-Object Item, Computer, Found, Expected)
    }
)

$head = @'
<meta charset="utf-8">
<style>
body { font-family: Segoe UI, sans-serif; margin: 2em; }
table { border-collapse: collapse; }
th, td { border: 1px solid #ccc; padding: 4px 10px; text-align: left; }
th { background: #eee; }
</style>
'@
$intro = "<h1>Lab inventory: $([System.Net.WebUtility]::HtmlEncode($NamePattern))</h1>" +
         "<p>$(Get-Date). $total of $($targets.Count) computers responded.</p>"
$baseline = 'the majority of responding computers'
if ($golden) { $baseline = "reference computer $($golden.Computer)" }
$intro += "<p>Compared against $([System.Net.WebUtility]::HtmlEncode($baseline)).</p>"
if (-not $golden -and $total -lt 3) { $intro += '<p><b>Fewer than 3 computers: outlier results are not meaningful.</b></p>' }

$report = Join-Path $OutputPath 'Report.html'
ConvertTo-Html -Head $head -Body (@($intro) + $sections) | Set-Content $report -Encoding UTF8

Write-Host "Done. $($outliers.Count) outliers, $($failed.Count) unreachable. Report: $report"
