<#
.SYNOPSIS
  Gives all of the server's traffic to one revision, after checking that
  revision on its own address. Also the way back to an earlier revision.

.DESCRIPTION
  The server's container app keeps every deployment as a revision and shares
  requests between revisions by name. A new revision therefore starts with no
  requests. This script:

    1. waits until the revision is running and healthy (starting it first if
       it had been stopped),
    2. moves the label "maglev" to it, which gives it an address of its own,
    3. checks that address answers with the MBTA in its agency list,
    4. gives the revision 100% and stops the other revisions.

  If a step fails it stops there, and traffic is as it was.

  Deploy.ps1 runs this for the revision it has just created. Run it yourself
  to go back:

    .\Switch-Revision.ps1 -Status                      # what is serving, and what came before
    .\Switch-Revision.ps1 -Revision <earlier revision>  # start it, check it, give it everything

.EXAMPLE
  .\Switch-Revision.ps1 -Status
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # The revision to serve, by its full name or by the part after "--".
    # Without it: the newest revision that is running.
    [string]$Revision,
    [switch]$Status
)

. (Join-Path $PSScriptRoot 'Common.ps1')
$appName = "ca-$NamePrefix-api$EnvironmentSuffix"
$label = 'maglev'

function Get-State {
    $app = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName
    [pscustomobject]@{
        App       = $app
        Mode      = $app.properties.configuration.activeRevisionsMode
        Traffic   = @($app.properties.configuration.ingress.traffic)
        Revisions = @(Invoke-AzJson containerapp revision list --resource-group $ResourceGroup --name $appName --all | ForEach-Object { $_ } | Sort-Object { $_.properties.createdTime })
        CheckUrl  = 'https://' + $app.properties.configuration.ingress.fqdn.Replace("$appName.", "$appName---$label.")
    }
}

function Get-Share {
    param($State, [string]$Name)
    $newest = $State.App.properties.latestRevisionName
    return [int](($State.Traffic | Where-Object { $_.revisionName -eq $Name -or ($_.latestRevision -and $Name -eq $newest) } | Measure-Object weight -Sum).Sum)
}

function Show-State {
    $state = Get-State
    $describe = { param($r) '{0} [{1}]' -f $r.name, $r.properties.template.containers[0].image.Split('/')[-1] }
    $stopped = @($state.Revisions | Where-Object { -not $_.properties.active })
    [pscustomobject]@{
        Serving  = ($state.Revisions | Where-Object { (Get-Share $state $_.name) -gt 0 } | ForEach-Object { '{0} ({1}%)' -f (& $describe $_), (Get-Share $state $_.name) }) -join ', '
        Running  = ($state.Revisions | Where-Object { $_.properties.active } | ForEach-Object { $_.name }) -join ', '
        # Reaches the labelled revision only, whatever its share of traffic.
        CheckUrl = if ($state.Traffic | Where-Object { $_.label -eq $label }) { $state.CheckUrl } else { '' }
        # Newest first. Any of them can be served again with -Revision.
        Earlier  = @($stopped | Select-Object -Last 3 | ForEach-Object { & $describe $_ })[-1..-3] | Where-Object { $_ }
    }
}

function Wait-ForRevision {
    param([string]$Name, [int]$TimeoutSeconds)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Seconds 5
        # A revision created a moment ago may not be listed yet.
        try { $p = (Invoke-AzJson containerapp revision show --resource-group $ResourceGroup --name $appName --revision $Name).properties }
        catch { continue }
        if ($p.provisioningState -eq 'Provisioned' -and $p.healthState -eq 'Healthy' -and $p.runningState -like 'Running*' -and $p.replicas -ge 1) { return $true }
    } until ((Get-Date) -gt $deadline)
    return $false
}

if ($Status) { return Show-State }

$state = Get-State
if ($state.Mode -ne 'Multiple') {
    throw "$appName is in single-revision mode, where Azure itself gives the newest revision everything. Deploy.ps1 puts it in multiple-revision mode."
}

$target = if ($Revision) {
    $state.Revisions | Where-Object { $_.name -eq $Revision -or $_.name -eq "$appName--$Revision" } | Select-Object -First 1
}
else {
    $state.Revisions | Where-Object { $_.properties.active } | Select-Object -Last 1
}
if (-not $target) { throw "No revision '$Revision' of $appName was found. See .\Switch-Revision.ps1 -Status." }
$name = $target.name

if (-not $target.properties.active) {
    Write-Host "Starting $name..."
    Invoke-Az containerapp revision activate --resource-group $ResourceGroup --name $appName --revision $name | Out-Null
}
if (-not (Wait-ForRevision -Name $name -TimeoutSeconds 300)) {
    throw "$name did not become healthy. Traffic was not changed."
}

# The label gives the revision an address of its own.
$labelled = ($state.Traffic | Where-Object { $_.label -eq $label } | Select-Object -First 1).revisionName
if ($labelled -ne $name) {
    if ($labelled) { Invoke-Az containerapp revision label remove --resource-group $ResourceGroup --name $appName --label $label | Out-Null }
    Invoke-Az containerapp revision label add --resource-group $ResourceGroup --name $appName --label $label --revision $name | Out-Null
}

# It must answer on its own address before it is given anyone's request.
if (-not (Wait-ForApi -ApiUrl $state.CheckUrl -TimeoutSeconds 120)) {
    throw "$($state.CheckUrl) does not answer with the MBTA in its agency list. Traffic was not changed; $name is running with no requests."
}

# Each share is an argument of its own: Azure refuses them joined into one.
$state = Get-State
$weights = @("$name=100")
foreach ($entry in $state.Traffic) {
    if ($entry.weight -gt 0 -and $entry.latestRevision) { $weights += 'latest=0' }
    elseif ($entry.weight -gt 0 -and $entry.revisionName -ne $name) { $weights += "$($entry.revisionName)=0" }
}
Write-Host "Traffic: $name 100%..."
Invoke-Az containerapp ingress traffic set --resource-group $ResourceGroup --name $appName --revision-weight @weights | Out-Null

# Read back from Azure rather than trusting the command.
$state = Get-State
$share = Get-Share $state $name
if ($share -ne 100) { throw "$name has $share% of the traffic after the change, not 100%. Nothing was stopped. See .\Switch-Revision.ps1 -Status." }

foreach ($other in ($state.Revisions | Where-Object { $_.properties.active -and $_.name -ne $name })) {
    Write-Host "Stopping $($other.name)..."
    Invoke-Az containerapp revision deactivate --resource-group $ResourceGroup --name $appName --revision $other.name | Out-Null
}
Show-State
