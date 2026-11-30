<#
.SYNOPSIS
  Creates the database user the server signs in as: the container app's
  managed identity, with only the rights the server needs.

.DESCRIPTION
  The template makes you (the person deploying) the Microsoft Entra
  administrator of the database server. This script signs in as you, with the
  account "az login" is using, and in the database:

    - creates a user for the managed identity, if it is not there yet;
    - lets it read and write data and create or alter tables (OneBusAway
      creates its own tables when it first starts). Nothing else: it cannot
      manage users, permissions or the server.

  Your computer is not normally allowed through the database's firewall, so a
  rule for your current address is added for the minute this takes and removed
  again at the end. Safe to run again; it changes nothing that is already
  right.

.EXAMPLE
  .\Initialize-Database.ps1

.EXAMPLE
  .\Initialize-Database.ps1 -Query "select count(*) from oba_user_indices"
  # Runs one statement as you instead, to look at the data.
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$NamePrefix = 'oba-mbta',
    [string]$DatabaseName = 'oba_database',
    # Run this statement and show its rows, instead of creating the user.
    [string]$Query
)

. (Join-Path $PSScriptRoot 'Common.ps1')

$server = Invoke-AzJson sql server list --resource-group $ResourceGroup --query '[0].{name:name, fqdn:fullyQualifiedDomainName}'
if (-not $server) { throw "No SQL server in $ResourceGroup. Run Deploy.ps1 first." }
$identity = Invoke-AzJson identity show --resource-group $ResourceGroup --name "id-$NamePrefix-app" --query '{name:name, clientId:clientId}'

# Azure SQL knows a managed identity by its client ID. Giving that here, as
# the 16 bytes SQL Server stores for a GUID, means the database does not have
# to look the identity up in Microsoft Entra, which it would need extra
# directory permissions for.
$sid = '0x' + (-join (([guid]$identity.clientId).ToByteArray() | ForEach-Object { $_.ToString('X2') }))
$name = $identity.name.Replace(']', ']]')
$setup = @"
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'$($identity.name.Replace("'", "''"))')
    EXEC(N'CREATE USER [$name] WITH SID = $sid, TYPE = E');
IF IS_ROLEMEMBER(N'db_datareader', N'$($identity.name)') = 0 ALTER ROLE db_datareader ADD MEMBER [$name];
IF IS_ROLEMEMBER(N'db_datawriter', N'$($identity.name)') = 0 ALTER ROLE db_datawriter ADD MEMBER [$name];
IF IS_ROLEMEMBER(N'db_ddladmin', N'$($identity.name)') = 0 ALTER ROLE db_ddladmin ADD MEMBER [$name];
SELECT p.name AS [user], p.type_desc AS [kind], r.name AS [role]
FROM sys.database_principals p
LEFT JOIN sys.database_role_members m ON m.member_principal_id = p.principal_id
LEFT JOIN sys.database_principals r ON r.principal_id = m.role_principal_id
WHERE p.name = N'$($identity.name.Replace("'", "''"))'
ORDER BY r.name;
"@
$statement = if ($Query) { $Query } else { $setup }

function Invoke-Sql {
    param([string]$Sql)
    # A token for the signed-in account. It goes straight into the connection
    # and is never written anywhere.
    $token = (Invoke-Az account get-access-token --resource 'https://database.windows.net/' --query accessToken -o tsv | Out-String).Trim()
    $connection = New-Object System.Data.SqlClient.SqlConnection("Server=tcp:$($server.fqdn),1433;Database=$DatabaseName;Encrypt=True;TrustServerCertificate=False;Connect Timeout=30")
    $connection.AccessToken = $token
    try {
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandText = $Sql
        $command.CommandTimeout = 120
        $table = New-Object System.Data.DataTable
        $reader = $command.ExecuteReader()
        try { $table.Load($reader) } finally { $reader.Dispose() }
        return , $table
    }
    finally { $connection.Dispose() }
}

$ruleName = $null
try {
    $deadline = (Get-Date).AddMinutes(6)
    while ($true) {
        try {
            $rows = Invoke-Sql $statement
            break
        }
        catch {
            $message = $_.Exception.GetBaseException().Message
            # The firewall's refusal names the address it saw.
            if ($message -match "Client with IP address '([0-9.]+)' is not allowed") {
                if (-not $ruleName) {
                    $ruleName = 'temporary-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
                    Write-Host "Letting this computer ($($Matches[1])) through the database firewall for a moment..."
                    Invoke-Az sql server firewall-rule create --resource-group $ResourceGroup --server $server.name --name $ruleName `
                        --start-ip-address $Matches[1] --end-ip-address $Matches[1] | Out-Null
                }
                if ((Get-Date) -gt $deadline) { throw 'The firewall rule did not take effect within six minutes.' }
                Start-Sleep -Seconds 10
                continue
            }
            throw
        }
    }
}
finally {
    if ($ruleName) {
        Invoke-Az sql server firewall-rule delete --resource-group $ResourceGroup --server $server.name --name $ruleName | Out-Null
        Write-Host 'Firewall rule for this computer removed.'
    }
}

$rows | Format-Table -AutoSize
