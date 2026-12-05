<#
.SYNOPSIS
  Runs Maglev beside the Java server inside the server's own container app
  and sends it a share of the real traffic. Also takes that share away again.

.DESCRIPTION
  The Java server and Maglev become two revisions of ca-oba-mbta-api-v2. The
  app is put in multiple-revision mode and traffic is given to each revision
  by name, so a new revision of either kind gets no traffic until this script
  (or the roll-back below) says so.

  The Maglev revision is described in infra/modules/maglev-revision.json. It is always
  on (one replica), because a sleeping revision would make its share of riders
  wait for a start. Its image must hold the same MBTA feed as the Java image:
  a phone gets a trip or stop from one server and may ask the other about it.

  Roll back, leaving Maglev running with no traffic:

    .\Set-MaglevSplit.ps1 -MaglevPercent 0

  The separate test app (Deploy-MaglevTest.ps1) is not touched.

  While the split exists the app is in multiple-revision mode, and Deploy.ps1
  and Update-Bundle.ps1 refuse to run: they would start a Java revision that
  gets no traffic, or build on Maglev's settings. End the split first with
  -RestoreSingleMode, run them, then run this script again with a Maglev image
  built on the new feed.

.EXAMPLE
  .\Set-MaglevSplit.ps1 -Status
  .\Set-MaglevSplit.ps1 -Image oba-mbta-maglev:feed-20261127T215729Z-0772fd4-e7f1385f -MaglevPercent 0   # start Maglev, no traffic yet
  .\Set-MaglevSplit.ps1 -MaglevPercent 10
  .\Set-MaglevSplit.ps1 -MaglevPercent 0      # roll back: Java 100%
  .\Set-MaglevSplit.ps1 -MaglevPercent 100    # Maglev takes everything; Java stays running with nothing
  .\Set-MaglevSplit.ps1 -StopJava             # then: stop Java, which ends its charge
  .\Set-MaglevSplit.ps1 -StartJava            # the way back once Java is stopped: start it (a few minutes), then -MaglevPercent 0
  .\Set-MaglevSplit.ps1 -Image <new image> -MaglevPercent 100   # a new schedule once Maglev has everything: the new revision is checked on its own address first
  .\Set-MaglevSplit.ps1 -Remove               # Java 100% and stop the Maglev revision (nothing more is billed for it)
  .\Set-MaglevSplit.ps1 -RestoreSingleMode    # -Remove, then back to single-revision mode; starts a fresh Java revision
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # Share of requests sent to Maglev. The Java server gets the rest.
    [ValidateRange(0, 100)]
    [int]$MaglevPercent = 10,
    # Maglev image in the registry, as repository:tag (Build-MaglevImage.ps1,
    # then push). Needed the first time; later, only to change the image.
    [string]$Image,
    # vCPU for the Maglev revision. Memory follows at 2 GiB per vCPU. A
    # running revision keeps its size unless this is given.
    [ValidateSet('0.25', '0.5', '0.75', '1')]
    [string]$Cpu = '0.5',
    # Start Maglev although its image holds a different feed from the Java
    # image. Not needed at 0% or 100%, where only one of them is answering.
    [switch]$AllowFeedMismatch,
    # API keys the Java server accepts beyond the two phone-app keys listed in
    # infra/maglev/config.json. They are kept only in the app's secret
    # maglev-api-keys, never in the repository. Give them once; later runs
    # keep the secret as it is unless this is given again.
    [string[]]$ExtraApiKeys,
    # Stop the Java revision, which then costs nothing. Only when Maglev has
    # all traffic. The way back is then -StartJava (a few minutes) and
    # -MaglevPercent 0.
    [switch]$StopJava,
    # Start the newest stopped Java revision again, with no traffic.
    [switch]$StartJava,
    [switch]$Status,
    [switch]$Remove,
    [switch]$RestoreSingleMode
)

. (Join-Path $PSScriptRoot 'Common.ps1')
$appName = "ca-$NamePrefix-api$EnvironmentSuffix"
$revisionFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'modules\maglev-revision.json'
$label = 'maglev'
$secretName = 'maglev-protected-api-key'
$keysSecretName = 'maglev-api-keys'

function Get-SplitState {
    $app = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName
    $revisions = @(Invoke-AzJson containerapp revision list --resource-group $ResourceGroup --name $appName --all | ForEach-Object { $_ })
    $active = @($revisions | Where-Object { $_.properties.active })
    [pscustomobject]@{
        App         = $app
        Mode        = $app.properties.configuration.activeRevisionsMode
        Traffic     = @($app.properties.configuration.ingress.traffic)
        Java        = @($active | Where-Object { $_.properties.template.containers[0].image -match '/oba-mbta-api:' })
        Maglev      = @($active | Where-Object { $_.properties.template.containers[0].image -match '/oba-mbta-maglev:' })
        JavaStopped = @($revisions | Where-Object { -not $_.properties.active -and $_.properties.template.containers[0].image -match '/oba-mbta-api:' } | Sort-Object { $_.properties.createdTime })
    }
}

function Get-Probes {
    param([string]$Revision)
    $probes = Invoke-AzJson containerapp revision show --resource-group $ResourceGroup --name $appName --revision $Revision --query 'properties.template.containers[0].probes'
    return ($probes | ConvertTo-Json -Depth 8 -Compress)
}

function Wait-ForRevision {
    param([string]$Revision, [int]$TimeoutSeconds)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Seconds 5
        # A revision created a moment ago may not be listed yet.
        try { $p = (Invoke-AzJson containerapp revision show --resource-group $ResourceGroup --name $appName --revision $Revision).properties }
        catch { continue }
        if ($p.provisioningState -eq 'Provisioned' -and $p.healthState -eq 'Healthy' -and $p.runningState -like 'Running*' -and $p.replicas -ge 1) { return $true }
    } until ((Get-Date) -gt $deadline)
    return $false
}

function Set-Weights {
    param([string[]]$Weights)
    Invoke-Az containerapp ingress traffic set --resource-group $ResourceGroup --name $appName --revision-weight @Weights | Out-Null
}

function Get-FeedStamp {
    param([string]$ImageName)
    if ($ImageName -match ':feed-(\d{8}T\d{6}Z)') { return $Matches[1] }
    return ''
}

function Show-State {
    $state = Get-SplitState
    $fqdn = $state.App.properties.configuration.ingress.fqdn
    $newest = $state.App.properties.latestRevisionName
    $weight = { param($revision) [int](($state.Traffic | Where-Object { $_.revisionName -eq $revision.name -or ($_.latestRevision -and $revision.name -eq $newest) } | Measure-Object weight -Sum).Sum) }
    [pscustomobject]@{
        Mode           = $state.Mode
        JavaRevision   = if ($state.Java) { ($state.Java | ForEach-Object { '{0} ({1}%)' -f $_.name, (& $weight $_) }) -join ', ' } elseif ($state.JavaStopped) { "$($state.JavaStopped[-1].name) (stopped)" } else { '' }
        MaglevRevision = ($state.Maglev | ForEach-Object { '{0} ({1}%)' -f $_.name, (& $weight $_) }) -join ', '
        MaglevImage    = ($state.Maglev | ForEach-Object { $_.properties.template.containers[0].image.Split('/')[-1] }) -join ', '
        # Reaches the Maglev revision only, whatever its share of traffic.
        MaglevOnlyUrl  = if ($state.Traffic | Where-Object { $_.label -eq $label }) { 'https://' + $fqdn.Replace("$appName.", "$appName---$label.") } else { '' }
        RollBack       = '.\infra\scripts\Set-MaglevSplit.ps1 -MaglevPercent 0'
    }
}

if ($Status) { return Show-State }

$state = Get-SplitState

if ($StartJava) {
    if ($state.Java.Count -gt 0) { Write-Host "$($state.Java[0].name) is already running."; return Show-State }
    if (-not $state.JavaStopped) { throw "No stopped Java revision of $appName was found." }
    $revision = $state.JavaStopped[-1].name
    Write-Host "Starting $revision with no traffic (a few minutes)..."
    Invoke-Az containerapp revision activate --resource-group $ResourceGroup --name $appName --revision $revision | Out-Null
    if (-not (Wait-ForRevision -Revision $revision -TimeoutSeconds 900)) { throw "$revision did not become healthy. Traffic was not changed." }
    return Show-State
}

if ($state.Java.Count -gt 1) {
    throw "Expected one active Java revision of $appName and found $($state.Java.Count). If a deployment is in progress, wait for it; otherwise look at the revisions in the portal before changing traffic."
}
# With Java stopped, the only thing left to do here is to give Maglev everything.
$java = if ($state.Java.Count -eq 1) { $state.Java[0] } else { $null }
if (-not $java -and ($MaglevPercent -ne 100 -or $Remove -or $RestoreSingleMode -or $StopJava)) {
    throw "No Java revision of $appName is running, so Maglev has to keep all traffic. To bring Java back first: .\Set-MaglevSplit.ps1 -StartJava"
}
$javaProbesBefore = if ($java) { Get-Probes $java.name } else { '' }

if ($StopJava) {
    $javaShare = [int](($state.Traffic | Where-Object { $_.revisionName -eq $java.name -or $_.latestRevision } | Measure-Object weight -Sum).Sum)
    if ($javaShare -ne 0) { throw "$($java.name) still has $javaShare% of the traffic. Give Maglev everything first: .\Set-MaglevSplit.ps1 -MaglevPercent 100" }
    if ($state.Maglev.Count -lt 1) { throw 'No Maglev revision is running.' }
    Write-Host "Stopping $($java.name)..."
    Invoke-Az containerapp revision deactivate --resource-group $ResourceGroup --name $appName --revision $java.name | Out-Null
    return Show-State
}

if ($Remove -or $RestoreSingleMode) {
    if ($state.Mode -eq 'Single') {
        Write-Host "$appName is already in single-revision mode with no split."
        return Show-State
    }
    Write-Host "Giving $($java.name) all traffic..."
    Set-Weights (@("$($java.name)=100") + @($state.Maglev | ForEach-Object { "$($_.name)=0" }))
    if ($state.Traffic | Where-Object { $_.label -eq $label }) {
        Invoke-Az containerapp revision label remove --resource-group $ResourceGroup --name $appName --label $label | Out-Null
    }
    foreach ($revision in $state.Maglev) {
        Write-Host "Stopping $($revision.name)..."
        Invoke-Az containerapp revision deactivate --resource-group $ResourceGroup --name $appName --revision $revision.name | Out-Null
    }
    if ($RestoreSingleMode) {
        # Single-revision mode serves the newest revision, and the newest is
        # Maglev's. So a fresh copy of the Java revision is started first, and
        # the mode is changed only when that copy is serving everything.
        $suffix = 's' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
        $fresh = "$appName--$suffix"
        Write-Host "Starting $fresh, a copy of $($java.name) (a few minutes)..."
        Invoke-Az containerapp revision copy --resource-group $ResourceGroup --name $appName --from-revision $java.name --revision-suffix $suffix | Out-Null
        if (-not (Wait-ForRevision -Revision $fresh -TimeoutSeconds 900)) {
            Invoke-Az containerapp revision deactivate --resource-group $ResourceGroup --name $appName --revision $fresh | Out-Null
            throw "$fresh did not become healthy and was stopped. $($java.name) still has all traffic, and the app is still in multiple-revision mode."
        }
        if ((Get-Probes $fresh) -ne $javaProbesBefore) { throw "$fresh does not have the same probes as $($java.name). It is running with no traffic; nothing else was changed." }
        Set-Weights @("$fresh=100", "$($java.name)=0")
        Invoke-Az containerapp revision deactivate --resource-group $ResourceGroup --name $appName --revision $java.name | Out-Null
        Invoke-Az containerapp revision set-mode --resource-group $ResourceGroup --name $appName --mode single | Out-Null
    }
    return Show-State
}

# ---------------------------------------------------------------------------
# Multiple-revision mode, with the Java revision holding all traffic by name
# ---------------------------------------------------------------------------

if ($state.Mode -ne 'Multiple') {
    Write-Host "Putting $appName in multiple-revision mode and giving $($java.name) all traffic by name..."
    Invoke-Az containerapp revision set-mode --resource-group $ResourceGroup --name $appName --mode multiple | Out-Null
    Set-Weights @("$($java.name)=100")
    $state = Get-SplitState
}
# Nothing may be promised to "the newest revision": the next one is Maglev's.
$toLatest = [int](($state.Traffic | Where-Object { $_.latestRevision } | Measure-Object weight -Sum).Sum)
if ($toLatest -ne 0) { throw "Traffic is still given to the newest revision ($toLatest%), not by name. Nothing further was changed." }

# ---------------------------------------------------------------------------
# The Maglev revision
# ---------------------------------------------------------------------------

$maglev = $state.Maglev | Sort-Object { $_.properties.createdTime } | Select-Object -Last 1
$registryLoginServer = $state.App.properties.configuration.registries[0].server
$wanted = if ($Image) { "$registryLoginServer/$Image" } elseif ($maglev) { $maglev.properties.template.containers[0].image } else { throw 'No Maglev revision is running. Give -Image, a Maglev image in the registry as repository:tag.' }

# Only while both answer riders: a phone gets a trip from one and may ask the other about it.
if ($java -and $MaglevPercent -gt 0 -and $MaglevPercent -lt 100 -and -not $AllowFeedMismatch) {
    $javaFeed = Get-FeedStamp $java.properties.template.containers[0].image
    $maglevFeed = Get-FeedStamp $wanted
    if ($javaFeed -ne $maglevFeed) {
        throw "The Java image holds feed $javaFeed and $($wanted.Split('/')[-1]) holds $maglevFeed. Build Maglev on the same feed (Build-MaglevImage.ps1), or pass -AllowFeedMismatch."
    }
}

# The keys Maglev accepts come from the app's secret, so that keys which are
# not public stay out of the repository: the two phone-app keys from
# infra/maglev/config.json plus -ExtraApiKeys. Set when asked for, or when the
# secret does not exist yet. A running revision reads a changed secret only
# when it restarts, so a change of keys comes with a new revision.
$hasKeysSecret = [bool]($state.App.properties.configuration.secrets | Where-Object { $_.name -eq $keysSecretName })
$newKeys = $ExtraApiKeys -or -not $hasKeysSecret
if ($newKeys) {
    $publicKeys = @((Get-Content (Join-Path (Split-Path $PSScriptRoot -Parent) 'maglev\config.json') -Raw | ConvertFrom-Json).'api-keys')
    $allKeys = @($publicKeys + @($ExtraApiKeys | Where-Object { $_ }) | Select-Object -Unique)
    if (-not $ExtraApiKeys) { Write-Warning "Maglev will accept the $($allKeys.Count) keys in infra/maglev/config.json only. If the Java server accepts others, pass them with -ExtraApiKeys." }
    Invoke-Az containerapp secret set --resource-group $ResourceGroup --name $appName --secrets "$keysSecretName=$($allKeys -join ',')" | Out-Null
}

$memory = @{ '0.25' = '0.5Gi'; '0.5' = '1Gi'; '0.75' = '1.5Gi'; '1' = '2Gi' }[$Cpu]
$sameAsRunning = -not $newKeys -and $maglev -and $maglev.properties.template.containers[0].image -eq $wanted -and
    (-not $PSBoundParameters.ContainsKey('Cpu') -or
    [double]::Parse([string]$maglev.properties.template.containers[0].resources.cpu, [Globalization.CultureInfo]::InvariantCulture) -eq [double]::Parse($Cpu, [Globalization.CultureInfo]::InvariantCulture))
if (-not $sameAsRunning) {
    $suffix = 'g' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    $new = "$appName--$suffix"
    Write-Host "Starting $new with $($wanted.Split('/')[-1]) at $Cpu vCPU and $memory, with no traffic..."

    # Maglev will not start in production mode without a "protected" key, which
    # guards the listing of problem reports. A new one each time, kept only in
    # the app's secret. Changing a secret restarts nothing.
    Invoke-Az containerapp secret set --resource-group $ResourceGroup --name $appName --secrets "$secretName=$(New-RandomPassword -Length 40)" | Out-Null

    $body = (Get-Content $revisionFile -Raw).Replace('__SUFFIX__', $suffix).Replace('__IMAGE__', $wanted).Replace('__CPU__', $Cpu).Replace('__MEMORY__', $memory)
    $bodyFile = Join-Path ([System.IO.Path]::GetTempPath()) ("oba-maglev-revision-{0}.json" -f [guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($bodyFile, $body, (New-Object System.Text.UTF8Encoding($false)))
    try {
        # A patch of the template only: the app's own settings (ingress, custom
        # domain, secrets, identity) are not in the request.
        Invoke-Az rest --method patch --url "https://management.azure.com$($state.App.id)?api-version=2025-01-01" --body "@$bodyFile" | Out-Null
    }
    finally { Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue }

    if (-not (Wait-ForRevision -Revision $new -TimeoutSeconds 300)) {
        Invoke-Az containerapp revision deactivate --resource-group $ResourceGroup --name $appName --revision $new | Out-Null
        throw "$new did not become healthy and was stopped. Traffic was not changed."
    }
    # The label gives the revision an address of its own. It moves from the
    # previous Maglev revision if there was one.
    if ($state.Traffic | Where-Object { $_.label -eq $label }) {
        Invoke-Az containerapp revision label remove --resource-group $ResourceGroup --name $appName --label $label | Out-Null
    }
    Invoke-Az containerapp revision label add --resource-group $ResourceGroup --name $appName --label $label --revision $new | Out-Null
    $maglev = Invoke-AzJson containerapp revision show --resource-group $ResourceGroup --name $appName --revision $new
}
# Any other Maglev revision still running gives up its share and is stopped.
$previousMaglev = @($state.Maglev | Where-Object { $_.name -ne $maglev.name })

# Maglev must answer on its own address before it is given anyone's request.
$fqdn = $state.App.properties.configuration.ingress.fqdn
$maglevUrl = 'https://' + $fqdn.Replace("$appName.", "$appName---$label.")
if (-not (Wait-ForApi -ApiUrl $maglevUrl -TimeoutSeconds 120)) {
    throw "$maglevUrl does not answer with the MBTA in its agency list. Traffic was not changed; $($maglev.name) is running with whatever share it had."
}

$weights = @("$($maglev.name)=$MaglevPercent")
if ($java) { $weights += "$($java.name)=$(100 - $MaglevPercent)" }
foreach ($revision in $previousMaglev) { $weights += "$($revision.name)=0" }
Write-Host "Traffic: $($maglev.name) $MaglevPercent%$(if ($java) { ", $($java.name) $(100 - $MaglevPercent)%" })..."
Set-Weights $weights
foreach ($revision in $previousMaglev) {
    Invoke-Az containerapp revision deactivate --resource-group $ResourceGroup --name $appName --revision $revision.name | Out-Null
}

if ($java -and (Get-Probes $java.name) -ne $javaProbesBefore) { Write-Warning "The probes of $($java.name) are not what they were before this run. Compare them with infra/modules/app.bicep." }
Show-State
