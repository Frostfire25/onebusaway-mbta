# Shared helpers for the deployment scripts. Dot-source this file.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Get-AzCli {
    $command = Get-Command az -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $default = 'C:\Program Files\Microsoft SDKs\Azure\CLI2\wbin\az.cmd'
    if (Test-Path $default) { return $default }
    throw 'The Azure CLI (az) was not found. Install it, then run "az login".'
}

# Runs the Azure CLI and returns its standard output. Progress and warnings on
# stderr are shown but do not count as failure; the exit code decides.
function Invoke-Az {
    # A plain function on purpose: with a declared parameter PowerShell would
    # try to bind az options such as -o to its own common parameters.
    $Arguments = $args
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & (Get-AzCli) @Arguments 2>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-Host $_.Exception.Message -ForegroundColor DarkGray } else { $_ } } }
    finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "az $($Arguments[0..2] -join ' ') failed (exit code $LASTEXITCODE)." }
    return $output
}

function Invoke-AzJson {
    $Arguments = $args
    $text = (Invoke-Az @Arguments '-o' 'json') | Out-String
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json
}

function Invoke-Docker {
    $Arguments = $args
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & docker @Arguments 2>&1 | ForEach-Object { Write-Host "$_" -ForegroundColor DarkGray } }
    finally { $ErrorActionPreference = $previous }
    if ($LASTEXITCODE -ne 0) { throw "docker $($Arguments[0]) failed (exit code $LASTEXITCODE). Is Docker Desktop running?" }
}

# Letters and digits only, so the value needs no escaping anywhere it is used.
function New-RandomPassword {
    param([int]$Length = 32)
    $alphabet = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    $bytes = New-Object byte[] $Length
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        # The database requires a mix of character classes; a random draw can
        # miss the digits, so draw again until all three are present.
        do {
            $generator.GetBytes($bytes)
            $password = -join ($bytes | ForEach-Object { $alphabet[$_ % $alphabet.Length] })
        } until ($password -cmatch '[a-z]' -and $password -cmatch '[A-Z]' -and $password -match '[0-9]')
    }
    finally { $generator.Dispose() }
    return $password
}

# Writes deployment parameters to a temporary file so that secret values never
# appear on a command line. The caller removes the file.
function New-ParameterFile {
    param([hashtable]$Values)
    $parameters = @{}
    foreach ($key in $Values.Keys) { $parameters[$key] = @{ value = $Values[$key] } }
    $document = @{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = $parameters
    }
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("oba-params-{0}.json" -f [guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($path, ($document | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

# Pushes a locally built image to the registry and returns repository:tag.
function Push-BundleImage {
    param([string]$RegistryName, [string]$LocalImage)
    $loginServer = (Invoke-Az acr show --name $RegistryName --query loginServer -o tsv | Out-String).Trim()
    Invoke-Az acr login --name $RegistryName | Out-Null
    $remote = "$loginServer/$LocalImage"
    Invoke-Docker tag $LocalImage $remote
    Invoke-Docker push $remote
    return $LocalImage
}

# Maglev may be running beside the Java server as a second revision of the app
# (Set-MaglevSplit.ps1). The app is then in multiple-revision mode, where a new
# revision gets no traffic by itself and the app's current settings are those
# of whichever revision is newest. Deploy.ps1 and Update-Bundle.ps1 assume
# single-revision mode, so they stop here rather than half-work.
function Assert-SingleRevisionMode {
    param([string]$ResourceGroup, [string]$AppName)
    $mode = (Invoke-Az containerapp show --resource-group $ResourceGroup --name $AppName --query properties.configuration.activeRevisionsMode -o tsv | Out-String).Trim()
    if ($mode -ne 'Single') {
        throw "$AppName is in multiple-revision mode: Maglev runs beside the Java server. End that first with '.\Set-MaglevSplit.ps1 -RestoreSingleMode', run this script, then start Maglev again on the same feed with Set-MaglevSplit.ps1. Nothing was changed."
    }
}

# Waits until the API answers with the MBTA in its agency list.
function Wait-ForApi {
    param([string]$ApiUrl, [int]$TimeoutSeconds = 900)
    $url = "$ApiUrl/api/where/agencies-with-coverage.json?key=org.onebusaway.iphone"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 20
            if ($response.StatusCode -eq 200 -and $response.Content.Contains('"name":"MBTA"')) { return $true }
        }
        catch { }
        Start-Sleep -Seconds 15
    }
    return $false
}
