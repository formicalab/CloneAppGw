#Requires -Version 7.0
#Requires -Modules Az.Accounts

<#
.SYNOPSIS
    Clones Azure Application Gateway configuration from a source to a target.

.DESCRIPTION
    Reads the full configuration of a source Azure Application Gateway via REST API
    and applies it to a target Application Gateway — creating it if it doesn't exist,
    or updating it in-place if it does. Uses full PUT semantics (authoritative from source).

    Three modes:
    - Direct: reads source and writes to target in a single session.
    - Export: exports source config to a user-editable JSON file (cross-tenant step 1).
    - Import: reads from exported JSON and applies to target (cross-tenant step 2).

.PARAMETER SourceResourceGroupName
    Resource group of the source Application Gateway.

.PARAMETER SourceAppGwName
    Name of the source Application Gateway.

.PARAMETER TargetResourceGroupName
    Resource group of the target Application Gateway.

.PARAMETER TargetAppGwName
    Name of the target Application Gateway.

.PARAMETER TargetSubnetId
    Full ARM resource ID of the target subnet for the AppGw.

.PARAMETER TargetPublicIpId
    Full ARM resource ID of the target public IP (required if source has a public frontend).

.PARAMETER TargetPrivateIpAddress
    Private IP address for the target private frontend (overrides source value).

.PARAMETER TargetPrivateLinkSubnetId
    Full ARM resource ID of the Private Link subnet in the target environment.

.PARAMETER TargetZones
    Array of availability zone strings (e.g. '1','2','3') for the target AppGw.
    Overrides the source zones value. Use this when the target needs different
    zone-redundancy than the source (e.g. source has no zones but target should
    be zone-redundant). Pass an empty array @() to explicitly create without zones.

.PARAMETER TargetLocation
    Azure region for the target AppGw (e.g. 'italynorth', 'westeurope').
    Overrides the source location. If omitted, the source location is used.

.PARAMETER TargetUserAssignedIdentityIds
    Array of managed identity resource IDs for the target (Direct mode only).

.PARAMETER ExportPath
    File path to write the export JSON (Export mode).

.PARAMETER ImportPath
    File path of the export JSON to import (Import mode).

.EXAMPLE
    # Direct mode — preview changes
    ./clone-appgw.ps1 -SourceResourceGroupName rg-src -SourceAppGwName appgw-src `
        -TargetResourceGroupName rg-tgt -TargetAppGwName appgw-tgt `
        -TargetSubnetId "/subscriptions/.../subnets/appgw-subnet" `
        -TargetPublicIpId "/subscriptions/.../publicIPAddresses/appgw-pip" -WhatIf

.EXAMPLE
    # Export (step 1 — logged into source tenant)
    ./clone-appgw.ps1 -SourceResourceGroupName rg-src -SourceAppGwName appgw-src `
        -ExportPath ./appgw-export.json

.EXAMPLE
    # Import (step 2 — logged into target tenant)
    ./clone-appgw.ps1 -ImportPath ./appgw-export.json `
        -TargetResourceGroupName rg-tgt -TargetAppGwName appgw-tgt `
        -TargetSubnetId "/subscriptions/.../subnets/appgw-subnet"
#>

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Direct')]
param(
    # ── Source (Direct + Export) ──────────────────────────────────────────
    [Parameter(Mandatory, ParameterSetName = 'Direct')]
    [Parameter(Mandatory, ParameterSetName = 'Export')]
    [ValidateNotNullOrEmpty()]
    [string]$SourceResourceGroupName,

    [Parameter(Mandatory, ParameterSetName = 'Direct')]
    [Parameter(Mandatory, ParameterSetName = 'Export')]
    [ValidateNotNullOrEmpty()]
    [string]$SourceAppGwName,

    # ── Target (Direct + Import) ─────────────────────────────────────────
    [Parameter(Mandatory, ParameterSetName = 'Direct')]
    [Parameter(Mandatory, ParameterSetName = 'Import')]
    [ValidateNotNullOrEmpty()]
    [string]$TargetResourceGroupName,

    [Parameter(Mandatory, ParameterSetName = 'Direct')]
    [Parameter(Mandatory, ParameterSetName = 'Import')]
    [ValidateNotNullOrEmpty()]
    [string]$TargetAppGwName,

    [Parameter(Mandatory, ParameterSetName = 'Direct')]
    [Parameter(Mandatory, ParameterSetName = 'Import')]
    [ValidatePattern('^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Network/virtualNetworks/[^/]+/subnets/[^/]+$')]
    [string]$TargetSubnetId,

    [Parameter(ParameterSetName = 'Direct')]
    [Parameter(ParameterSetName = 'Import')]
    [ValidatePattern('^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Network/publicIPAddresses/[^/]+$')]
    [string]$TargetPublicIpId,

    [Parameter(ParameterSetName = 'Direct')]
    [Parameter(ParameterSetName = 'Import')]
    [ValidatePattern('^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$')]
    [string]$TargetPrivateIpAddress,

    [Parameter(ParameterSetName = 'Direct')]
    [Parameter(ParameterSetName = 'Import')]
    [ValidatePattern('^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Network/virtualNetworks/[^/]+/subnets/[^/]+$')]
    [string]$TargetPrivateLinkSubnetId,

    [Parameter(ParameterSetName = 'Direct')]
    [Parameter(ParameterSetName = 'Import')]
    [ValidateScript({ foreach ($z in $_) { if ($z -notmatch '^[1-9]$') { throw "Invalid zone '$z'. Expected a digit 1-9." } }; $true })]
    [string[]]$TargetZones,

    [Parameter(ParameterSetName = 'Direct')]
    [Parameter(ParameterSetName = 'Import')]
    [ValidateNotNullOrEmpty()]
    [string]$TargetLocation,

    [Parameter(ParameterSetName = 'Direct')]
    [string[]]$TargetUserAssignedIdentityIds,

    # ── Export mode ──────────────────────────────────────────────────────
    [Parameter(Mandatory, ParameterSetName = 'Export')]
    [ValidateNotNullOrEmpty()]
    [string]$ExportPath,

    # ── Import mode ──────────────────────────────────────────────────────
    [Parameter(Mandatory, ParameterSetName = 'Import')]
    [ValidateScript({ Test-Path $_ -PathType Leaf })]
    [string]$ImportPath
)

# ═════════════════════════════════════════════════════════════════════════════
# Strict mode & constants
# ═════════════════════════════════════════════════════════════════════════════

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ApiVersionAppGw = '2025-05-01'
$script:ApiVersionDiag = '2021-05-01-preview'
$script:ApiVersionFeatures = '2021-07-01'
$script:ApiVersionNetwork = '2025-05-01'

# Sub-resource array names shared by Remove-ReadOnlyProps and Compare-AppGwConfig.
# Keep one list to prevent drift.
$script:SubResourceArrays = @(
    'backendAddressPools', 'backendHttpSettingsCollection',
    'backendSettingsCollection', 'frontendIPConfigurations',
    'frontendPorts', 'gatewayIPConfigurations',
    'httpListeners', 'listeners',
    'loadDistributionPolicies', 'probes',
    'redirectConfigurations', 'requestRoutingRules',
    'rewriteRuleSets', 'routingRules',
    'sslCertificates', 'trustedRootCertificates',
    'trustedClientCertificates', 'authenticationCertificates',
    'urlPathMaps', 'sslProfiles',
    'privateLinkConfigurations', 'entraJWTValidationConfigs'
)

# Diagnostic setting sink property → friendly type name.
# Shared by Find-ExternalReferences and Test-DiagnosticSinks.
$script:DiagSinkKeys = [ordered]@{
    workspaceId                 = 'Log Analytics Workspace'
    storageAccountId            = 'Storage Account'
    eventHubAuthorizationRuleId = 'Event Hub'
    marketplacePartnerId        = 'Marketplace Partner'
}

# ═════════════════════════════════════════════════════════════════════════════
#region Logging
# ═════════════════════════════════════════════════════════════════════════════

function Write-Log {
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS', 'DEBUG')]
        [string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $color = switch ($Level) {
        'INFO' { 'Cyan' }
        'WARN' { 'Yellow' }
        'ERROR' { 'Red' }
        'SUCCESS' { 'Green' }
        'DEBUG' { 'DarkGray' }
    }
    Write-Host "[$ts] [$Level] $Message" -ForegroundColor $color
}

function Write-Fatal {
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Message
    )
    Write-Log $Message -Level ERROR
    throw $Message
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Resource ID utilities
# ═════════════════════════════════════════════════════════════════════════════

function Get-SubscriptionIdFromResourceId {
    param([Parameter(Mandatory)][string]$ResourceId)
    if ($ResourceId -match '/subscriptions/([^/]+)') { return $Matches[1] }
    Write-Fatal "Cannot extract subscription ID from resource ID: $ResourceId"
}

function Get-CurrentSubscriptionId {
    $ctx = Get-AzContext
    if (-not $ctx) { Write-Fatal "No Azure context. Run Connect-AzAccount first." }
    $ctx.Subscription.Id
}

function Build-AppGwResourceId {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][string]$AppGwName
    )
    "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Network/applicationGateways/$AppGwName"
}

function Get-NestedValue {
    <#
    .SYNOPSIS
        Safely navigates a chain of hashtable keys. Returns $null if any
        intermediate key is missing or null — avoids 'Cannot index into a null array'.
    .EXAMPLE
        Get-NestedValue $obj 'properties','firewallPolicy','id'
    #>
    param(
        [object]$Object,
        [Parameter(Mandatory)][string[]]$Keys
    )
    $current = $Object
    foreach ($key in $Keys) {
        if ($current -is [hashtable]) { $current = $current[$key] }
        else { return $null }
    }
    $current
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region REST API helpers
# ═════════════════════════════════════════════════════════════════════════════

function Format-ArmErrorMessage {
    <#
    .SYNOPSIS
        Extracts a human-readable error message from a raw ARM REST response.
    #>
    param([Parameter(Mandatory)]$Response)
    $detail = try { $Response.Content | ConvertFrom-Json -AsHashtable } catch { $null }
    $(if ($detail) { $detail['error']?['message'] } else { $null }) ?? $Response.Content ?? "HTTP $($Response.StatusCode)"
}

function Invoke-ArmRestMethod {
    <#
    .SYNOPSIS
        Thin wrapper around Invoke-AzRestMethod with error handling and JSON parsing.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PUT', 'DELETE')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Path,

        [object]$Body,

        [switch]$AllowNotFound,
        [switch]$RawResponse
    )

    $params = @{ Method = $Method; Path = $Path }
    if ($Body) {
        $params['Payload'] = $Body | ConvertTo-Json -Depth 100 -Compress
    }

    Write-Log "REST $Method $($Path.Split('?')[0])" -Level DEBUG
    $response = Invoke-AzRestMethod @params -WhatIf:$false -Confirm:$false

    # When caller wants the raw response, return immediately (caller handles status codes)
    if ($RawResponse) { return $response }

    # 404 passthrough
    if ($response.StatusCode -eq 404 -and $AllowNotFound) { return $null }

    # Error handling
    if ($response.StatusCode -ge 400) {
        Write-Fatal "REST $Method $($Path.Split('?')[0]) failed ($($response.StatusCode)): $(Format-ArmErrorMessage $response)"
    }

    # Parse JSON content
    if ([string]::IsNullOrWhiteSpace($response.Content)) { return $null }
    $response.Content | ConvertFrom-Json -AsHashtable
}

function Invoke-ArmWithRetry {
    <#
    .SYNOPSIS
        Calls Invoke-ArmRestMethod with automatic retry for transient failures
        (429 / 500 / 502 / 503 / 504). Honours Retry-After header when present.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PUT', 'DELETE')]
        [string]$Method,

        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
        [int]$MaxRetries = 5,
        [int]$BaseDelaySeconds = 10
    )

    $retryable = @(429, 500, 502, 503, 504)

    for ($attempt = 1; $attempt -le ($MaxRetries + 1); $attempt++) {
        $params = @{ Method = $Method; Path = $Path; RawResponse = $true }
        if ($Body) { $params['Body'] = $Body }

        $response = Invoke-ArmRestMethod @params

        if ($response.StatusCode -notin $retryable -or $attempt -gt $MaxRetries) {
            return $response
        }

        # Determine delay: honour Retry-After header, otherwise exponential backoff
        $retryAfter = $null
        try { $retryAfter = [int]($response.Headers['Retry-After'] | Select-Object -First 1) } catch {}
        $delay = if ($retryAfter -and $retryAfter -gt 0) { $retryAfter } else {
            [math]::Min($BaseDelaySeconds * [math]::Pow(2, $attempt - 1), 120)
        }

        Write-Log "REST $Method $($Path.Split('?')[0]) returned $($response.StatusCode) — retry $attempt/$MaxRetries in ${delay}s..." -Level WARN
        Start-Sleep -Seconds $delay
    }
}

function Get-AppGwJson {
    <#
    .SYNOPSIS
        GET an Application Gateway as a hashtable.
    #>
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][string]$AppGwName,
        [switch]$AllowNotFound
    )
    $path = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Network/applicationGateways/${AppGwName}?api-version=$script:ApiVersionAppGw"
    Invoke-ArmRestMethod -Method GET -Path $path -AllowNotFound:$AllowNotFound
}

function Get-DiagnosticSettings {
    <#
    .SYNOPSIS
        GET all diagnostic settings for a given resource.
    #>
    param([Parameter(Mandatory)][string]$ResourceId)

    $path = "${ResourceId}/providers/Microsoft.Insights/diagnosticSettings?api-version=$script:ApiVersionDiag"
    $response = Invoke-ArmRestMethod -Method GET -Path $path -AllowNotFound
    if (-not $response) { return @() }
    [array]($response['value'] ?? @())
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Phase 1 — Strip read-only & server-generated properties
# ═════════════════════════════════════════════════════════════════════════════

function Remove-ReadOnlyProps {
    <#
    .SYNOPSIS
        Strips all server-generated / read-only properties from the AppGw hashtable (in-place).
    #>
    param([Parameter(Mandatory)][hashtable]$AppGw)

    # ── Top-level ────────────────────────────────────────────────────────
    foreach ($key in @('id', 'etag', 'type')) {
        $AppGw.Remove($key)
    }

    # Normalize zone order (order is not significant for Azure)
    if ($AppGw['zones'] -is [array] -and $AppGw['zones'].Count -gt 0) {
        $AppGw['zones'] = @($AppGw['zones'] | Sort-Object)
    }

    # ── properties.* ────────────────────────────────────────────────────
    $props = $AppGw['properties']
    if ($props) {
        foreach ($key in @('provisioningState', 'operationalState', 'resourceGuid',
                'defaultPredefinedSslPolicy', 'privateEndpointConnections')) {
            $props.Remove($key)
        }
    }

    # ── identity.* ──────────────────────────────────────────────────────
    $identity = $AppGw['identity']
    if ($identity) {
        $identity.Remove('principalId')
        $identity.Remove('tenantId')

        # Each userAssignedIdentities value must be an empty object {} for PUT.
        # The GET response populates them with principalId/clientId — strip those.
        $uai = $identity['userAssignedIdentities']
        if ($uai -is [hashtable]) {
            foreach ($key in @($uai.Keys)) {
                $uai[$key] = @{}
            }
        }
    }

    # ── First-level sub-resource arrays ─────────────────────────────────
    foreach ($arrayName in $script:SubResourceArrays) {
        [array]$items = $props[$arrayName]
        if (-not $items) { continue }
        foreach ($item in $items) {
            $item.Remove('etag')
            $item.Remove('id')
            $item.Remove('type')
            $item['properties']?.Remove('provisioningState')
        }
    }

    # ── Nested sub-resource arrays ──────────────────────────────────────

    # urlPathMaps[].properties.pathRules[]
    [array]$urlPathMaps = $props['urlPathMaps']
    foreach ($upm in ($urlPathMaps ?? @())) {
        [array]$pathRules = Get-NestedValue $upm 'properties', 'pathRules'
        foreach ($pr in ($pathRules ?? @())) {
            $pr.Remove('etag'); $pr.Remove('id'); $pr.Remove('type')
            $pr['properties']?.Remove('provisioningState')
        }
    }

    # privateLinkConfigurations[].properties.ipConfigurations[]
    [array]$plConfigs = $props['privateLinkConfigurations']
    foreach ($plc in ($plConfigs ?? @())) {
        [array]$ipConfigs = Get-NestedValue $plc 'properties', 'ipConfigurations'
        foreach ($ipc in ($ipConfigs ?? @())) {
            $ipc.Remove('etag'); $ipc.Remove('id'); $ipc.Remove('type')
            $ipc['properties']?.Remove('provisioningState')
        }
    }

    # loadDistributionPolicies[].properties.loadDistributionTargets[]
    [array]$ldPolicies = $props['loadDistributionPolicies']
    foreach ($ldp in ($ldPolicies ?? @())) {
        [array]$ldTargets = Get-NestedValue $ldp 'properties', 'loadDistributionTargets'
        foreach ($ldt in ($ldTargets ?? @())) {
            $ldt.Remove('etag'); $ldt.Remove('id'); $ldt.Remove('type')
            $ldt['properties']?.Remove('provisioningState')
        }
    }

    # ── Type-specific read-only properties ──────────────────────────────

    # sslCertificates[].properties
    foreach ($cert in @($props['sslCertificates'] ?? @())) {
        $cert['properties']?.Remove('publicCertData')       # private key never returned
        $cert['properties']?.Remove('httpListeners')        # back-ref
    }

    # trustedClientCertificates[].properties
    foreach ($cert in @($props['trustedClientCertificates'] ?? @())) {
        $cert['properties']?.Remove('validatedCertData')
        $cert['properties']?.Remove('clientCertIssuerDN')
    }

    # ── Server-populated back-reference arrays ───────────────────────────
    # These are populated by GET but ignored on PUT. Stripping prevents
    # false positives in the diff comparison.

    foreach ($pool in @($props['backendAddressPools'] ?? @())) {
        $pool['properties']?.Remove('backendIPConfigurations')  # server-populated
        $pool['properties']?.Remove('requestRoutingRules')      # back-ref
    }

    foreach ($bhs in @($props['backendHttpSettingsCollection'] ?? @())) {
        $bhs['properties']?.Remove('requestRoutingRules')       # back-ref
    }

    foreach ($fe in @($props['frontendIPConfigurations'] ?? @())) {
        $fe['properties']?.Remove('httpListeners')              # back-ref
    }

    foreach ($fp in @($props['frontendPorts'] ?? @())) {
        $fp['properties']?.Remove('httpListeners')              # back-ref
    }

    foreach ($hl in @($props['httpListeners'] ?? @())) {
        $hl['properties']?.Remove('requestRoutingRules')        # back-ref
    }

    foreach ($probe in @($props['probes'] ?? @())) {
        $probe['properties']?.Remove('backendHttpSettings')     # back-ref
    }

    foreach ($rc in @($props['redirectConfigurations'] ?? @())) {
        $rc['properties']?.Remove('pathRules')                  # back-ref
        $rc['properties']?.Remove('requestRoutingRules')        # back-ref
        $rc['properties']?.Remove('urlPathMaps')                # back-ref
    }
}

function Remove-DiagSettingReadOnlyProps {
    <#
    .SYNOPSIS
        Strips read-only and metadata properties from a diagnostic setting hashtable (in-place).
        Also removes null-valued property keys to prevent null-vs-absent false positives.
    #>
    param([Parameter(Mandatory)][hashtable]$Setting)
    foreach ($key in @('id', 'type', 'systemData', 'location', 'kind', 'tags', 'identity')) {
        $Setting.Remove($key)
    }
    # Strip null-valued keys from properties to avoid null vs absent diffs
    $p = $Setting['properties']
    if ($p -is [hashtable]) {
        foreach ($pKey in @($p.Keys)) {
            if ($null -eq $p[$pKey]) { $p.Remove($pKey) }
        }
    }
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Phase 2 — Rewrite internal cross-reference IDs
# ═════════════════════════════════════════════════════════════════════════════

function Update-InternalRefs {
    <#
    .SYNOPSIS
        Recursively replaces source AppGw resource ID prefix with target prefix
        on every string value in the hashtable tree.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw,
        [Parameter(Mandatory)][string]$SourcePrefix,
        [Parameter(Mandatory)][string]$TargetPrefix
    )

    function Update-Node {
        param([object]$Node)
        if ($Node -is [hashtable]) {
            foreach ($key in @($Node.Keys)) {
                $val = $Node[$key]
                if ($val -is [string] -and $val.StartsWith($SourcePrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $Node[$key] = $TargetPrefix + $val.Substring($SourcePrefix.Length)
                }
                elseif ($val -is [hashtable] -or $val -is [System.Collections.IList]) {
                    Update-Node $val
                }
            }
        }
        elseif ($Node -is [System.Collections.IList]) {
            for ($i = 0; $i -lt $Node.Count; $i++) {
                $val = $Node[$i]
                if ($val -is [string] -and $val.StartsWith($SourcePrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $Node[$i] = $TargetPrefix + $val.Substring($SourcePrefix.Length)
                }
                elseif ($val -is [hashtable] -or $val -is [System.Collections.IList]) {
                    Update-Node $val
                }
            }
        }
    }

    Update-Node $AppGw
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Phase 3 — Remap external resource references
# ═════════════════════════════════════════════════════════════════════════════

function Update-ExternalRefs {
    <#
    .SYNOPSIS
        Remaps infrastructure-specific external references (subnet, PIP, private IP,
        Private Link subnet, managed identity) to target-environment values.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw,
        [Parameter(Mandatory)][string]$TargetSubnetId,
        [string]$TargetPublicIpId,
        [string]$TargetPrivateIpAddress,
        [string]$TargetPrivateLinkSubnetId,
        [string[]]$TargetUserAssignedIdentityIds
    )

    $props = $AppGw['properties']

    # ── Warn if target subnet is the same as source subnet ──────────────
    foreach ($gic in @($props['gatewayIPConfigurations'] ?? @())) {
        $srcSubnetId = Get-NestedValue $gic 'properties', 'subnet', 'id'
        if ($srcSubnetId -and $srcSubnetId -eq $TargetSubnetId) {
            Write-Log ("Target subnet is the same as the source subnet ($TargetSubnetId). " +
                "While multiple AppGws can share a subnet, this reduces the number of available " +
                "instances per AppGw. Consider using a dedicated subnet for the target.") -Level WARN
            break
        }
    }

    # ── gatewayIPConfigurations → subnet ────────────────────────────────
    foreach ($gic in @($props['gatewayIPConfigurations'] ?? @())) {
        $gicSubnet = Get-NestedValue $gic 'properties', 'subnet'
        if ($gicSubnet) {
            $gicSubnet['id'] = $TargetSubnetId
        }
    }

    # ── frontendIPConfigurations → PIP / private IP / subnet ───────────
    foreach ($fe in @($props['frontendIPConfigurations'] ?? @())) {
        $feProps = $fe['properties']
        if (-not $feProps) { continue }

        # Public IP
        if ($feProps.ContainsKey('publicIPAddress') -and $TargetPublicIpId) {
            $feProps['publicIPAddress']['id'] = $TargetPublicIpId
        }

        # Private frontend subnet (same target subnet)
        if ($feProps.ContainsKey('subnet')) {
            $feProps['subnet']['id'] = $TargetSubnetId
        }

        # Private IP address override
        if ($TargetPrivateIpAddress -and $feProps.ContainsKey('privateIPAddress')) {
            $feProps['privateIPAddress'] = $TargetPrivateIpAddress
            $feProps['privateIPAllocationMethod'] = 'Static'
        }
    }

    # ── privateLinkConfigurations → subnet ──────────────────────────────
    if ($TargetPrivateLinkSubnetId) {
        foreach ($plc in @($props['privateLinkConfigurations'] ?? @())) {
            foreach ($ipc in @($plc['properties']['ipConfigurations'] ?? @())) {
                $ipcSubnet = Get-NestedValue $ipc 'properties', 'subnet'
                if ($ipcSubnet) {
                    $ipcSubnet['id'] = $TargetPrivateLinkSubnetId
                }
            }
        }
    }

    # ── identity → user-assigned managed identities ─────────────────────
    if ($TargetUserAssignedIdentityIds -and $AppGw.ContainsKey('identity')) {
        $newIds = @{}
        foreach ($uaiId in $TargetUserAssignedIdentityIds) { $newIds[$uaiId] = @{} }
        $AppGw['identity']['userAssignedIdentities'] = $newIds
    }
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Phase 4 — Handle SSL certificates
# ═════════════════════════════════════════════════════════════════════════════

function Update-SslCertificates {
    <#
    .SYNOPSIS
        Processes SSL certificates. KeyVault-referenced certs clone cleanly.
        Inline PFX certs cannot be cloned (private key never returned by API).
        Returns an array of warning strings for inline PFX certs.
    #>
    param([Parameter(Mandatory)][hashtable]$AppGw)

    [System.Collections.Generic.List[string]]$warnings = @()

    foreach ($cert in @($AppGw['properties']['sslCertificates'] ?? @())) {
        $certName = $cert['name'] ?? '<unnamed>'
        $certProps = $cert['properties']
        if (-not $certProps) { continue }

        if ($certProps.ContainsKey('keyVaultSecretId') -and $certProps['keyVaultSecretId']) {
            Write-Log "SSL cert '$certName': KeyVault-referenced." -Level DEBUG
            continue
        }

        # Inline PFX — private key is never returned
        $msg = "SSL cert '$certName': Inline PFX — private key not available from API. This certificate CANNOT be cloned. Migrate to KeyVault-referenced certificate."
        $warnings.Add($msg)
        Write-Log $msg -Level WARN
    }

    , $warnings.ToArray()   # comma forces array output even if empty
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Phase 5 — Set target identity
# ═════════════════════════════════════════════════════════════════════════════

function Update-TargetIdentity {
    <#
    .SYNOPSIS
        Sets target-specific top-level properties (name, location, zones).
        Tags, sku, and identity (if not overridden) are kept from source.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw,
        [Parameter(Mandatory)][string]$TargetAppGwName,
        [string[]]$TargetZones,
        [string]$TargetLocation
    )
    $AppGw['name'] = $TargetAppGwName

    if ($PSBoundParameters.ContainsKey('TargetLocation')) {
        $AppGw['location'] = $TargetLocation
        Write-Log "Location overridden to: $TargetLocation" -Level INFO
    }

    if ($PSBoundParameters.ContainsKey('TargetZones')) {
        if ($TargetZones -and $TargetZones.Count -gt 0) {
            $AppGw['zones'] = @($TargetZones | Sort-Object)
            Write-Log "Zones overridden to: $($AppGw['zones'] -join ',')" -Level INFO
        }
        else {
            # Explicit empty array — remove zones
            $AppGw.Remove('zones')
            Write-Log 'Zones explicitly cleared (target will have no zone redundancy).' -Level INFO
        }
    }
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Advisory warnings
# ═════════════════════════════════════════════════════════════════════════════

function Test-SkuCompatibility {
    <#
    .SYNOPSIS
        Warns when source and target SKU tiers differ (e.g. Standard_v2 vs WAF_v2).
    #>
    param(
        [Parameter(Mandatory)][hashtable]$SourceAppGw,
        [Parameter(Mandatory)][hashtable]$TargetAppGw
    )
    $srcTier = Get-NestedValue $SourceAppGw 'properties', 'sku', 'tier'
    $tgtTier = Get-NestedValue $TargetAppGw 'properties', 'sku', 'tier'
    if ($srcTier -and $tgtTier -and $srcTier -ne $tgtTier) {
        Write-Log "SKU tier mismatch: source='$srcTier' target='$tgtTier'. Changing between Standard_v2 and WAF_v2 may require a WAF policy. Verify compatibility." -Level WARN
    }
}

function Show-AdvisoryWarnings {
    <#
    .SYNOPSIS
        Emits advisory warnings for cross-subscription WAF policies, cross-region
        KeyVault references, and managed-identity KV access reminders.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw,
        [Parameter(Mandatory)][string]$TargetSubscriptionId,
        [Parameter(Mandatory)][string]$TargetLocation
    )

    $props = $AppGw['properties']
    $sourceLocation = $AppGw['location'] ?? ''

    # ── Cross-subscription WAF policy warning ────────────────────────
    $wafIds = [System.Collections.Generic.List[string]]@()
    $topFp = Get-NestedValue $props 'firewallPolicy', 'id'
    if ($topFp) { $wafIds.Add($topFp) }
    foreach ($hl in @($props['httpListeners'] ?? @())) {
        $fp = Get-NestedValue $hl 'properties', 'firewallPolicy', 'id'
        if ($fp) { $wafIds.Add($fp) }
    }
    foreach ($upm in @($props['urlPathMaps'] ?? @())) {
        foreach ($pr in @((Get-NestedValue $upm 'properties', 'pathRules') ?? @())) {
            $fp = Get-NestedValue $pr 'properties', 'firewallPolicy', 'id'
            if ($fp) { $wafIds.Add($fp) }
        }
    }
    foreach ($wafId in $wafIds) {
        try {
            $wafSub = Get-SubscriptionIdFromResourceId -ResourceId $wafId
            if ($wafSub -ne $TargetSubscriptionId) {
                Write-Log "WAF policy '$wafId' is in subscription '$wafSub', which differs from the target subscription '$TargetSubscriptionId'. Ensure cross-subscription access is configured." -Level WARN
            }
        }
        catch { <# non-parseable id — skip #> }
    }

    # ── Cross-region KeyVault warning ────────────────────────────────
    $isCrossRegion = $sourceLocation -and $TargetLocation -and ($sourceLocation -ne $TargetLocation)
    if ($isCrossRegion) {
        $hasKvCerts = $false
        foreach ($cert in @($props['sslCertificates'] ?? @())) {
            if (Get-NestedValue $cert 'properties', 'keyVaultSecretId') { $hasKvCerts = $true; break }
        }
        if (-not $hasKvCerts) {
            foreach ($cert in @($props['trustedRootCertificates'] ?? @())) {
                if (Get-NestedValue $cert 'properties', 'keyVaultSecretId') { $hasKvCerts = $true; break }
            }
        }
        if ($hasKvCerts) {
            Write-Log "Target region '$TargetLocation' differs from source region '$sourceLocation'. Ensure the Key Vault is accessible from the target region." -Level WARN
        }
    }
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region External reference scanning
# ═════════════════════════════════════════════════════════════════════════════

function Find-ExternalReferences {
    <#
    .SYNOPSIS
        Scans AppGw and diagnostic settings for external resource references
        (WAF policies, KeyVault secrets, managed identities, diagnostic sinks)
        and returns a catalog array for the export file.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw,
        [array]$DiagSettings = @()
    )

    [System.Collections.Generic.List[hashtable]]$refs = @()

    $props = $AppGw['properties']

    # ── WAF / Firewall policies ─────────────────────────────────────────

    # Top-level
    $topFp = $props['firewallPolicy']
    if ($topFp) {
        $refs.Add(@{ jsonPath = 'appGateway.properties.firewallPolicy.id'; currentValue = $topFp['id']; type = 'WAF Policy' })
    }

    # Per-listener
    [array]$httpListeners = $props['httpListeners'] ?? @()
    for ($i = 0; $i -lt $httpListeners.Count; $i++) {
        $fp = Get-NestedValue $httpListeners[$i] 'properties', 'firewallPolicy'
        if ($fp) {
            $refs.Add(@{ jsonPath = "appGateway.properties.httpListeners[$i].properties.firewallPolicy.id"; currentValue = $fp['id']; type = 'WAF Policy' })
        }
    }

    # Per-path-rule
    [array]$urlPathMaps = $props['urlPathMaps'] ?? @()
    for ($i = 0; $i -lt $urlPathMaps.Count; $i++) {
        [array]$pathRules = (Get-NestedValue $urlPathMaps[$i] 'properties', 'pathRules') ?? @()
        for ($j = 0; $j -lt $pathRules.Count; $j++) {
            $fp = Get-NestedValue $pathRules[$j] 'properties', 'firewallPolicy'
            if ($fp) {
                $refs.Add(@{ jsonPath = "appGateway.properties.urlPathMaps[$i].properties.pathRules[$j].properties.firewallPolicy.id"; currentValue = $fp['id']; type = 'WAF Policy' })
            }
        }
    }

    # ── KeyVault secret IDs ─────────────────────────────────────────────

    foreach ($arrayName in @('sslCertificates', 'trustedRootCertificates')) {
        [array]$certs = $props[$arrayName] ?? @()
        for ($i = 0; $i -lt $certs.Count; $i++) {
            $kvId = Get-NestedValue $certs[$i] 'properties', 'keyVaultSecretId'
            if ($kvId) {
                $refs.Add(@{ jsonPath = "appGateway.properties.${arrayName}[$i].properties.keyVaultSecretId"; currentValue = $kvId; type = 'KeyVault Secret' })
            }
        }
    }

    # ── Managed identity IDs ────────────────────────────────────────────

    $identity = $AppGw['identity']
    $uai = if ($identity) { $identity['userAssignedIdentities'] } else { $null }
    if ($uai -is [hashtable] -and $uai.Count -gt 0) {
        $refs.Add(@{ jsonPath = 'appGateway.identity.userAssignedIdentities'; currentValue = @($uai.Keys); type = 'Managed Identity' })
    }

    # ── Diagnostic setting sinks ────────────────────────────────────────

    for ($i = 0; $i -lt $DiagSettings.Count; $i++) {
        $ds = $DiagSettings[$i]
        $dsProps = $ds['properties']
        if (-not $dsProps) { continue }

        foreach ($sinkKey in $script:DiagSinkKeys.Keys) {
            $sinkVal = $dsProps[$sinkKey]
            if ($sinkVal) {
                $sinkType = $script:DiagSinkKeys[$sinkKey]
                $refs.Add(@{ jsonPath = "diagnosticSettings[$i].properties.$sinkKey"; currentValue = $sinkVal; type = $sinkType })
            }
        }
    }

    , $refs.ToArray()
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Pre-flight validation
# ═════════════════════════════════════════════════════════════════════════════

function Test-NetworkIsolation {
    <#
    .SYNOPSIS
        Compares source networkIsolationEnabled flag against target subscription's
        EnableApplicationGatewayNetworkIsolation feature registration.
        Fatal on mismatch in either direction.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$SourceAppGw,
        [Parameter(Mandatory)][string]$TargetSubscriptionId
    )

    $sourceIsolated = (Get-NestedValue $SourceAppGw 'properties', 'networkIsolationEnabled') -eq $true

    $featurePath = "/subscriptions/$TargetSubscriptionId/providers/Microsoft.Features/providers/Microsoft.Network/features/EnableApplicationGatewayNetworkIsolation?api-version=$script:ApiVersionFeatures"
    $featureResp = Invoke-ArmRestMethod -Method GET -Path $featurePath -AllowNotFound
    $flagRegistered = (Get-NestedValue $featureResp 'properties', 'state') -eq 'Registered'

    if ($sourceIsolated -and -not $flagRegistered) {
        Write-Fatal (
            "Source AppGw is network-isolated (private deployment) but target subscription " +
            "does not have the EnableApplicationGatewayNetworkIsolation feature flag registered.`n" +
            "Register it first: az feature register --name EnableApplicationGatewayNetworkIsolation --namespace Microsoft.Network`n" +
            "See: https://learn.microsoft.com/en-us/azure/application-gateway/application-gateway-private-deployment"
        )
    }

    if (-not $sourceIsolated -and $flagRegistered) {
        Write-Fatal (
            "Source AppGw is NOT network-isolated but target subscription has the " +
            "EnableApplicationGatewayNetworkIsolation feature flag registered.`n" +
            "The target AppGw would be created as network-isolated, which differs from the source.`n" +
            "Unregister the flag first: az feature unregister --name EnableApplicationGatewayNetworkIsolation --namespace Microsoft.Network"
        )
    }

    Write-Log "Network isolation check passed (source isolated: $sourceIsolated, target flag: $flagRegistered)." -Level INFO
}

function Test-TargetInfrastructure {
    <#
    .SYNOPSIS
        Pre-flight validation of target infrastructure when the target AppGw does NOT
        yet exist. Checks subnet, PIP, delegation, NSG rules, etc.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$SourceAppGw,
        [Parameter(Mandatory)][string]$TargetSubnetId,
        [Parameter(Mandatory)][string]$TargetSubscriptionId,
        [Parameter(Mandatory)][string]$TargetResourceGroupName,
        [string]$TargetPublicIpId,
        [string]$TargetPrivateLinkSubnetId
    )

    Write-Log 'Running pre-flight infrastructure validation...' -Level INFO

    # ── Check 0: Target resource group exists ───────────────────────────
    $rgPath = "/subscriptions/$TargetSubscriptionId/resourceGroups/${TargetResourceGroupName}?api-version=2022-09-01"
    $rgData = Invoke-ArmRestMethod -Method GET -Path $rgPath -AllowNotFound
    if (-not $rgData) {
        Write-Fatal "Target resource group '$TargetResourceGroupName' does not exist in subscription '$TargetSubscriptionId'."
    }
    Write-Log "Target resource group '$TargetResourceGroupName' exists." -Level INFO

    $sourceIsolated = (Get-NestedValue $SourceAppGw 'properties', 'networkIsolationEnabled') -eq $true
    $skuTier = (Get-NestedValue $SourceAppGw 'properties', 'sku', 'tier') ?? 'Standard_v2'
    $isV2 = $skuTier -match 'v2'

    # ── Parse subnet ID ────────────────────────────────────────────────
    if ($TargetSubnetId -match '/subnets/([^/]+)$') {
        $subnetName = $Matches[1]
    }
    else {
        Write-Fatal "Invalid subnet ID format: $TargetSubnetId"
    }

    # ── Check 1: Subnet exists ─────────────────────────────────────────
    $subnetPath = "${TargetSubnetId}?api-version=$script:ApiVersionNetwork"
    $subnetData = Invoke-ArmRestMethod -Method GET -Path $subnetPath -AllowNotFound
    if (-not $subnetData) {
        Write-Fatal "Target subnet does not exist: $TargetSubnetId"
    }

    # ── Check 2: Not GatewaySubnet ─────────────────────────────────────
    if ($subnetName -eq 'GatewaySubnet') {
        Write-Fatal "Target subnet cannot be 'GatewaySubnet' — reserved for VPN/ExpressRoute gateways."
    }

    # ── Check 3: No conflicting resources ──────────────────────────────
    [array]$existingIpConfigs = $subnetData['properties']['ipConfigurations'] ?? @()
    foreach ($ipc in $existingIpConfigs) {
        $ipcId = $ipc['id'] ?? ''
        if ($ipcId -and $ipcId -notmatch 'Microsoft\.Network/applicationGateways') {
            Write-Log "Subnet has non-AppGw resource attached: $ipcId" -Level WARN
        }
    }

    # ── Check 4: Subnet size ───────────────────────────────────────────
    $addrPrefix = $subnetData['properties']['addressPrefix']
    if (-not $addrPrefix) {
        [array]$prefixes = $subnetData['properties']['addressPrefixes'] ?? @()
        $addrPrefix = $prefixes.Count -gt 0 ? $prefixes[0] : ''
    }
    if ($addrPrefix -match '/(\d+)$') {
        $prefixLen = [int]$Matches[1]
        if ($prefixLen -gt 26) {
            Write-Log "Subnet prefix /$prefixLen is smaller than minimum /26 — AppGw may fail." -Level WARN
        }
        elseif ($prefixLen -gt 24 -and $isV2) {
            Write-Log "Subnet prefix /$prefixLen is valid but /24 recommended for v2." -Level INFO
        }
    }

    # ── Check 5-7: Public IP ───────────────────────────────────────────
    if ($TargetPublicIpId) {
        $pipPath = "${TargetPublicIpId}?api-version=$script:ApiVersionNetwork"
        $pipData = Invoke-ArmRestMethod -Method GET -Path $pipPath -AllowNotFound
        if (-not $pipData) {
            Write-Fatal "Target public IP does not exist: $TargetPublicIpId"
        }
        if ($isV2) {
            $pipSku = $pipData['sku']['name'] ?? 'Basic'
            if ($pipSku -ne 'Standard') {
                Write-Fatal "Target public IP SKU must be 'Standard' for v2 AppGw (got: $pipSku)."
            }
            $pipAlloc = $pipData['properties']['publicIPAllocationMethod'] ?? 'Dynamic'
            if ($pipAlloc -ne 'Static') {
                Write-Fatal "Target public IP allocation must be 'Static' for v2 AppGw (got: $pipAlloc)."
            }
        }
    }

    # ── Check 8: Source has public frontend → PIP required ─────────────
    $hasPublicFe = $false
    foreach ($fe in @($SourceAppGw['properties']['frontendIPConfigurations'] ?? @())) {
        if ($fe['properties']?.ContainsKey('publicIPAddress')) { $hasPublicFe = $true; break }
    }
    if ($hasPublicFe -and -not $TargetPublicIpId) {
        Write-Fatal "Source AppGw has a public frontend IP but -TargetPublicIpId was not provided."
    }

    # ── Check 9: Private Link subnet exists ────────────────────────────
    if ($TargetPrivateLinkSubnetId) {
        $plPath = "${TargetPrivateLinkSubnetId}?api-version=$script:ApiVersionNetwork"
        $plSubnet = Invoke-ArmRestMethod -Method GET -Path $plPath -AllowNotFound
        if (-not $plSubnet) {
            Write-Fatal "Target Private Link subnet does not exist: $TargetPrivateLinkSubnetId"
        }
    }

    # ── Network-isolated specific (checks 10-11) ──────────────────────
    if ($sourceIsolated) {
        [array]$delegations = $subnetData['properties']['delegations'] ?? @()
        $hasDelegation = $false
        foreach ($d in $delegations) {
            if ($d['properties']['serviceName'] -eq 'Microsoft.Network/applicationGateways') {
                $hasDelegation = $true; break
            }
        }
        if (-not $hasDelegation) {
            Write-Fatal "Network-isolated AppGw requires subnet delegation to 'Microsoft.Network/applicationGateways'."
        }
        Write-Log 'Subnet delegation to Microsoft.Network/applicationGateways confirmed.' -Level INFO
    }
    else {
        # ── Non-isolated checks (12-14) ────────────────────────────────
        $nsgId = Get-NestedValue $subnetData 'properties', 'networkSecurityGroup', 'id'
        if ($nsgId) {
            $nsgPath = "${nsgId}?api-version=$script:ApiVersionNetwork"
            $nsgData = Invoke-ArmRestMethod -Method GET -Path $nsgPath -AllowNotFound
            if ($nsgData) {
                [array]$rules = $nsgData['properties']['securityRules'] ?? @()
                $gwManagerPorts = $isV2 ? '65200-65535' : '65503-65534'

                # Check 13: GatewayManager inbound
                $hasGwMgr = $false
                foreach ($r in $rules) {
                    $rp = $r['properties']
                    if ($rp['direction'] -eq 'Inbound' -and $rp['access'] -eq 'Allow' -and
                        ($rp['sourceAddressPrefix'] -eq 'GatewayManager' -or
                        'GatewayManager' -in @($rp['sourceAddressPrefixes'] ?? @()))) {
                        $hasGwMgr = $true; break
                    }
                }
                if (-not $hasGwMgr) {
                    Write-Log "NSG may be missing Allow inbound from GatewayManager on ports $gwManagerPorts." -Level WARN
                }

                # Check 14: Internet outbound
                $hasInetOut = $false
                foreach ($r in $rules) {
                    $rp = $r['properties']
                    if ($rp['direction'] -eq 'Outbound' -and $rp['access'] -eq 'Allow' -and
                        ($rp['destinationAddressPrefix'] -eq 'Internet' -or
                        'Internet' -in @($rp['destinationAddressPrefixes'] ?? @()))) {
                        $hasInetOut = $true; break
                    }
                }
                if (-not $hasInetOut) {
                    Write-Log "NSG may be missing Allow outbound to Internet." -Level WARN
                }
            }
        }
    }

    Write-Log 'Pre-flight infrastructure validation passed.' -Level SUCCESS
}

function Test-ManagedIdentityExists {
    <#
    .SYNOPSIS
        Validates that user-assigned managed identities referenced in the AppGw
        configuration actually exist in Azure. Returns an ordered hashtable mapping
        each identity resource ID to its principalId (used by Test-KeyVaultAccess).
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw
    )

    $uai = Get-NestedValue $AppGw 'identity', 'userAssignedIdentities'
    if (-not $uai -or $uai -isnot [hashtable] -or $uai.Count -eq 0) {
        return @{}  # No identity to validate
    }

    $principalMap = [ordered]@{}   # uaiResourceId → principalId

    foreach ($uaiId in $uai.Keys) {
        $uaiShortName = ($uaiId -split '/')[-1]
        $msiPath = "${uaiId}?api-version=2024-11-30"

        # Use RawResponse to handle 401/403 (cross-tenant) and 404 ourselves
        $response = Invoke-ArmRestMethod -Method GET -Path $msiPath -RawResponse
        if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) {
            $msiData = $response.Content | ConvertFrom-Json -AsHashtable
            $msiPrincipalId = Get-NestedValue $msiData 'properties', 'principalId'
            if ($msiPrincipalId) { $principalMap[$uaiId] = $msiPrincipalId }
            Write-Log "Identity '$uaiShortName' exists (principalId: $msiPrincipalId)." -Level DEBUG
            continue
        }

        # 401/403 = cross-tenant (token doesn't work), 404 = doesn't exist
        if ($response.StatusCode -in @(401, 403)) {
            Write-Fatal (
                "User-assigned identity '$uaiShortName' is in a different tenant and is not accessible: $uaiId`n" +
                "In cross-tenant (Export/Import) scenarios, the source identity cannot be used.`n" +
                "Fix: Edit the export file and replace the identity resource ID under 'appGateway.identity.userAssignedIdentities'`n" +
                "with a user-assigned managed identity that exists in the target subscription."
            )
        }
        elseif ($response.StatusCode -eq 404) {
            Write-Fatal (
                "User-assigned identity '$uaiShortName' not found: $uaiId`n" +
                "Fix: Edit the export file and replace the identity resource ID under 'appGateway.identity.userAssignedIdentities'`n" +
                "with a user-assigned managed identity that exists in the target subscription."
            )
        }
        else {
            Write-Fatal "Failed to validate identity '$uaiShortName': $(Format-ArmErrorMessage $response)"
        }
    }

    $principalMap
}

function Test-DiagnosticSinks {
    <#
    .SYNOPSIS
        Pre-flight check that validates all diagnostic setting sink resources
        (Log Analytics workspace, Storage Account, Event Hub, Marketplace Partner)
        actually exist. Sinks may legitimately be in a different subscription.
    #>
    param(
        [Parameter(Mandatory)][array]$DiagSettings
    )

    if ($DiagSettings.Count -eq 0) { return }

    # Collect unique sink resource IDs with their type labels
    $sinks = [ordered]@{}   # resourceId → friendly type
    foreach ($ds in $DiagSettings) {
        $dsProps = $ds['properties']
        if (-not $dsProps) { continue }
        foreach ($key in $script:DiagSinkKeys.Keys) {
            $val = $dsProps[$key]
            if ($val -and -not $sinks.Contains($val)) {
                $sinks[$val] = $script:DiagSinkKeys[$key]
            }
        }
    }

    if ($sinks.Count -eq 0) { return }

    Write-Log "Validating $($sinks.Count) diagnostic setting sink(s)..." -Level INFO

    # API versions for each resource type
    $apiVersionMap = @{
        'Log Analytics Workspace' = '2025-07-01'
        'Storage Account'         = '2025-06-01'
        'Event Hub'               = '2024-01-01'
        'Marketplace Partner'     = '2024-01-01'
    }

    foreach ($entry in $sinks.GetEnumerator()) {
        $resourceId = $entry.Key
        $sinkType = $entry.Value
        $shortName = ($resourceId -split '/')[-1]
        $apiVersion = $apiVersionMap[$sinkType] ?? '2023-01-01'

        # For Event Hub auth rules the resource path is already the full path
        $getPath = "${resourceId}?api-version=$apiVersion"
        $response = Invoke-ArmRestMethod -Method GET -Path $getPath -RawResponse

        if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) {
            Write-Log "  $sinkType '$shortName': exists." -Level DEBUG
        }
        elseif ($response.StatusCode -in @(401, 403)) {
            Write-Fatal (
                "$sinkType '$shortName' is in a different tenant and is not accessible: $resourceId`n" +
                "In cross-tenant (Export/Import) scenarios, diagnostic sinks from the source tenant cannot be reached.`n" +
                "Fix: Edit the diagnostic settings in the export file to point to a sink in the target tenant."
            )
        }
        elseif ($response.StatusCode -eq 404) {
            Write-Fatal (
                "$sinkType '$shortName' not found: $resourceId`n" +
                "The diagnostic setting references a sink resource that does not exist.`n" +
                "Fix: Ensure the resource exists, or edit the diagnostic settings in the export file to point to a valid sink."
            )
        }
        else {
            Write-Fatal "Failed to validate $sinkType '$shortName': $(Format-ArmErrorMessage $response)"
        }
    }

    Write-Log 'Diagnostic sink validation passed.' -Level SUCCESS
}

function Test-KeyVaultAccess {
    <#
    .SYNOPSIS
        Pre-flight check that verifies the managed identity assigned to the target AppGw
        has the necessary permissions on every Key Vault referenced by SSL / trusted-root
        certificates. Checks both access-policy and RBAC-based vaults. Also warns about
        Key Vault network ACL restrictions.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw,
        [Parameter(Mandatory)][string[]]$SearchSubscriptionIds,
        [hashtable]$PrincipalMap = @{}
    )

    # ── 1. Collect all keyVaultSecretId values ─────────────────────────
    [System.Collections.Generic.List[string]]$kvSecretIds = @()
    foreach ($arrayName in @('sslCertificates', 'trustedRootCertificates')) {
        foreach ($cert in @($AppGw['properties'][$arrayName] ?? @())) {
            $kvId = Get-NestedValue $cert 'properties', 'keyVaultSecretId'
            if ($kvId) { $kvSecretIds.Add($kvId) }
        }
    }
    if ($kvSecretIds.Count -eq 0) {
        Write-Log 'No KeyVault-referenced certificates found — skipping KV access check.' -Level DEBUG
        return
    }

    # ── 2. Parse unique vault names ────────────────────────────────────
    $vaultNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($secretId in $kvSecretIds) {
        if ($secretId -match '^https://([^.]+)\.vault\.azure\.net/') {
            [void]$vaultNames.Add($Matches[1])
        }
    }
    if ($vaultNames.Count -eq 0) {
        Write-Log 'Could not parse any vault names from keyVaultSecretId URLs.' -Level WARN
        return
    }

    # ── 3. Resolve MSI principal IDs (skip if caller already provided) ─
    if ($PrincipalMap.Count -eq 0) {
        $uai = Get-NestedValue $AppGw 'identity', 'userAssignedIdentities'
        if (-not $uai -or $uai -isnot [hashtable] -or $uai.Count -eq 0) {
            Write-Log 'AppGw has no user-assigned identity — cannot verify KV access. Ensure the identity has GET permission on the referenced Key Vault secrets.' -Level WARN
            return
        }

        $PrincipalMap = [ordered]@{}
        foreach ($uaiId in $uai.Keys) {
            $uaiShortName = ($uaiId -split '/')[-1]
            $msiPath = "${uaiId}?api-version=2024-11-30"
            $response = Invoke-ArmRestMethod -Method GET -Path $msiPath -RawResponse
            if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) {
                $msiData = $response.Content | ConvertFrom-Json -AsHashtable
                $msiPrincipalId = Get-NestedValue $msiData 'properties', 'principalId'
                if ($msiPrincipalId) { $PrincipalMap[$uaiId] = $msiPrincipalId }
            }
            elseif ($response.StatusCode -in @(401, 403)) {
                Write-Log "Identity '$uaiShortName' is in a different tenant — cannot resolve principalId for KV access check." -Level WARN
            }
            elseif ($response.StatusCode -eq 404) {
                Write-Log "Identity '$uaiShortName' not found — cannot resolve principalId for KV access check." -Level WARN
            }
            else {
                Write-Log "Failed to resolve identity '$uaiShortName' (HTTP $($response.StatusCode)) — skipping." -Level WARN
            }
        }
    }

    $principalMap = $PrincipalMap
    if ($principalMap.Count -eq 0) {
        Write-Log 'Could not resolve any MSI principal IDs — skipping KV access check.' -Level WARN
        return
    }

    Write-Log "Checking KV access for $($principalMap.Count) identity/ies against $($vaultNames.Count) vault(s)..." -Level INFO

    # ── 4. For each vault: locate, check access, check network ACLs ───
    # Use Azure Resource Graph to find vaults across all accessible subscriptions
    foreach ($vaultName in $vaultNames) {
        # 4a. Find the vault via Resource Graph (cross-subscription)
        $vaultData = $null
        $argBody = @{
            query         = "resources | where type =~ 'microsoft.keyvault/vaults' | where name =~ '$vaultName' | project id, name, location, resourceGroup, subscriptionId | take 1"
            subscriptions = @($SearchSubscriptionIds)
        }
        $argPath = '/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01'
        $argResult = Invoke-ArmRestMethod -Method POST -Path $argPath -Body $argBody -AllowNotFound
        [array]$argData = @($argResult['data'] ?? @())

        if ($argData.Count -gt 0) {
            $vaultResourceId = $argData[0]['id']
            $vaultPath = "${vaultResourceId}?api-version=2022-07-01"
            $vaultResp = Invoke-ArmRestMethod -Method GET -Path $vaultPath -RawResponse
            if ($vaultResp.StatusCode -ge 200 -and $vaultResp.StatusCode -lt 300) {
                $vaultData = $vaultResp.Content | ConvertFrom-Json -AsHashtable
            }
            elseif ($vaultResp.StatusCode -in @(401, 403)) {
                Write-Fatal (
                    "Key Vault '$vaultName' is in a different tenant and is not accessible.`n" +
                    "In cross-tenant scenarios, ensure the Key Vault is accessible from the target tenant,`n" +
                    "or edit the export file to reference Key Vault secrets in the target tenant."
                )
            }
        }

        if (-not $vaultData) {
            Write-Fatal (
                "Key Vault '$vaultName' not found in any accessible subscription. Cannot verify MSI access.`n" +
                "The target AppGw will fail to retrieve KV secrets during provisioning.`n" +
                "Ensure the Key Vault exists and the running identity has Reader access on it, then retry."
            )
        }

        Write-Log "Found Key Vault '$vaultName': $vaultResourceId" -Level INFO

        $vaultProps = $vaultData['properties']
        $isRbac = $vaultProps['enableRbacAuthorization'] -eq $true

        # 4b. Check each MSI's access
        foreach ($entry in $principalMap.GetEnumerator()) {
            $uaiId = $entry.Key
            $principalId = $entry.Value
            $uaiShortName = ($uaiId -split '/')[-1]

            if ($isRbac) {
                # RBAC-based vault: check role assignments for this principalId
                $raPath = "${vaultResourceId}/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=principalId eq '$principalId'"
                $raResp = Invoke-ArmRestMethod -Method GET -Path $raPath -RawResponse
                $raResult = if ($raResp.StatusCode -ge 200 -and $raResp.StatusCode -lt 300) {
                    $raResp.Content | ConvertFrom-Json -AsHashtable
                }
                elseif ($raResp.StatusCode -in @(401, 403)) {
                    Write-Log "Cannot check RBAC on Key Vault '$vaultName' — cross-tenant access denied. Verify manually." -Level WARN
                    continue
                }
                else { @{ value = @() } }
                [array]$assignments = @($raResult['value'] ?? @())

                if ($assignments.Count -eq 0) {
                    Write-Fatal (
                        "Identity '$uaiShortName' (principalId: $principalId) has NO RBAC role assignment on Key Vault '$vaultName'.`n" +
                        "The target AppGw will fail to retrieve KV secrets during provisioning.`n" +
                        "Fix: Assign the 'Key Vault Secrets User' role to this identity on the vault:`n" +
                        "  az role assignment create --assignee-object-id $principalId --assignee-principal-type ServicePrincipal ``" +
                        "    --role 'Key Vault Secrets User' --scope $vaultResourceId"
                    )
                }
                else {
                    Write-Log "Identity '$uaiShortName' has $($assignments.Count) RBAC role assignment(s) on Key Vault '$vaultName'." -Level INFO
                }
            }
            else {
                # Access-policy-based vault: check for principalId with GET on secrets or certificates
                [array]$policies = $vaultProps['accessPolicies'] ?? @()
                $hasAccess = $false
                foreach ($pol in $policies) {
                    if ($pol['objectId'] -eq $principalId) {
                        $secretPerms = @($pol['permissions']['secrets'] ?? @())
                        $certPerms = @($pol['permissions']['certificates'] ?? @())
                        $hasSecretGet = ($secretPerms -contains 'get') -or ($secretPerms -contains 'all')
                        $hasCertGet = ($certPerms -contains 'get') -or ($certPerms -contains 'all')
                        if ($hasSecretGet -or $hasCertGet) {
                            Write-Log "Identity '$uaiShortName' has access policy on Key Vault '$vaultName' (secrets: $($secretPerms -join ','), certificates: $($certPerms -join ','))." -Level INFO
                            $hasAccess = $true
                        }
                        break
                    }
                }

                if (-not $hasAccess) {
                    Write-Fatal (
                        "Identity '$uaiShortName' (principalId: $principalId) has NO access policy with GET permission on Key Vault '$vaultName'.`n" +
                        "The target AppGw will fail to retrieve KV secrets during provisioning.`n" +
                        "Fix: Add an access policy granting GET on secrets:`n" +
                        "  az keyvault set-policy --name $vaultName --object-id $principalId --secret-permissions get"
                    )
                }
            }
        }

        # 4c. Check network ACLs
        $netAcls = $vaultProps['networkAcls']
        if ($netAcls) {
            $defaultAction = $netAcls['defaultAction'] ?? 'Allow'
            if ($defaultAction -eq 'Deny') {
                $bypass = $netAcls['bypass'] ?? ''
                if ($bypass -match 'AzureServices') {
                    Write-Log "Key Vault '$vaultName' has firewall with default Deny but allows trusted Azure services bypass." -Level INFO
                }
                else {
                    Write-Log "Key Vault '$vaultName' has firewall with default Deny and does NOT allow Azure services bypass. The target AppGw may fail to access KV secrets unless its subnet is allowed via virtual network rules. Verify network ACLs." -Level WARN
                }
            }
        }

        # 4d. Verify each referenced secret/certificate exists on this vault
        $vaultUrl = "https://${vaultName}.vault.azure.net"
        $vaultCerts = @($kvSecretIds | Where-Object { $_ -like "${vaultUrl}/*" })
        if ($vaultCerts.Count -gt 0) {
            try {
                $kvToken = (Get-AzAccessToken -ResourceUrl 'https://vault.azure.net' -AsSecureString -ErrorAction Stop)
                $kvHeaders = @{ Authorization = "Bearer $(ConvertFrom-SecureString $kvToken.Token -AsPlainText)" }
            }
            catch {
                Write-Log "Cannot obtain data-plane token for Key Vault — skipping secret existence check. Error: $_" -Level WARN
                $kvHeaders = $null
            }

            if ($kvHeaders) {
                foreach ($secretUrl in $vaultCerts) {
                    # Normalize: strip version if present, add api-version
                    $checkUrl = if ($secretUrl -match '^(https://[^/]+/secrets/[^/]+)') { $Matches[1] } else { $secretUrl }
                    $certShortName = ($checkUrl -split '/')[-1]
                    try {
                        $null = Invoke-RestMethod -Uri "${checkUrl}?api-version=7.4" -Headers $kvHeaders -Method GET -ErrorAction Stop
                        Write-Log "  Secret '$certShortName' exists in vault '$vaultName'." -Level DEBUG
                    }
                    catch {
                        $statusCode = $_.Exception.Response.StatusCode.value__
                        if ($statusCode -eq 404) {
                            Write-Fatal (
                                "Secret '$certShortName' not found in Key Vault '$vaultName'.`n" +
                                "The keyVaultSecretId URL references a secret that does not exist: $secretUrl`n" +
                                "Fix: Create the secret in the vault, or edit the export file to reference a valid secret."
                            )
                        }
                        elseif ($statusCode -eq 403) {
                            Write-Log "Cannot read secret '$certShortName' from vault '$vaultName' — access denied (403). The running identity may not have GET permission on secrets." -Level WARN
                        }
                        else {
                            Write-Log "Failed to verify secret '$certShortName' in vault '$vaultName' (HTTP $statusCode): $_" -Level WARN
                        }
                    }
                }
            }
        }
    }

    Write-Log 'KeyVault access pre-flight check completed.' -Level SUCCESS
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Export / Import
# ═════════════════════════════════════════════════════════════════════════════

function Export-AppGwConfig {
    <#
    .SYNOPSIS
        Exports source AppGw configuration to a user-editable JSON file.
        Applies Phase 1 (read-only stripping) and catalogs external references.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$AppGw,
        [Parameter(Mandatory)][array]$DiagSettings,
        [Parameter(Mandatory)][string]$SourceSubscriptionId,
        [Parameter(Mandatory)][string]$SourceResourceGroup,
        [Parameter(Mandatory)][string]$SourceAppGwName,
        [Parameter(Mandatory)][string]$ExportFilePath
    )

    # Phase 1 — clean AppGw
    Remove-ReadOnlyProps -AppGw $AppGw

    # Phase 1 — clean diagnostic settings
    foreach ($ds in $DiagSettings) {
        Remove-DiagSettingReadOnlyProps -Setting $ds
    }

    # Scan external references
    [array]$extRefs = Find-ExternalReferences -AppGw $AppGw -DiagSettings $DiagSettings

    # Build export structure
    $export = [ordered]@{
        exportMetadata     = [ordered]@{
            exportedAt           = (Get-Date -Format 'o')
            sourceResourceId     = (Build-AppGwResourceId $SourceSubscriptionId $SourceResourceGroup $SourceAppGwName)
            sourceSubscriptionId = $SourceSubscriptionId
            sourceResourceGroup  = $SourceResourceGroup
            sourceAppGwName      = $SourceAppGwName
            apiVersion           = $script:ApiVersionAppGw
        }
        appGateway         = $AppGw
        diagnosticSettings = $DiagSettings
        externalReferences = $extRefs
    }

    # Ensure parent directory exists
    $parentDir = Split-Path $ExportFilePath -Parent
    if ($parentDir -and -not (Test-Path $parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }

    $export | ConvertTo-Json -Depth 100 | Set-Content -Path $ExportFilePath -Encoding utf8
    Write-Log "Export written to: $ExportFilePath" -Level SUCCESS
    Write-Log "WARNING: The export file may contain sensitive data (backend IPs/FQDNs, certificate public data). Protect this file and consider encryption at rest." -Level WARN

    # Report external references
    Write-Log "$($extRefs.Count) external reference(s) cataloged." -Level INFO
    if ($extRefs.Count -gt 0) {
        Write-Log "Review 'externalReferences' in the file. Edit values in 'appGateway' and 'diagnosticSettings' if targeting a different tenant." -Level WARN
        foreach ($ref in $extRefs) {
            Write-Log "  [$($ref.type)] $($ref.jsonPath) = $($ref.currentValue)" -Level INFO
        }
    }
}

function Import-AppGwConfig {
    <#
    .SYNOPSIS
        Loads and validates an export JSON file. Returns the components
        (AppGw hashtable, diagnostic settings array, metadata, external refs).
    #>
    param([Parameter(Mandatory)][string]$ImportFilePath)

    $raw = Get-Content -Path $ImportFilePath -Raw -Encoding utf8
    $export = $raw | ConvertFrom-Json -AsHashtable

    # Validate required sections
    if (-not $export.ContainsKey('exportMetadata')) {
        Write-Fatal "Invalid export file: missing 'exportMetadata' section."
    }
    if (-not $export.ContainsKey('appGateway')) {
        Write-Fatal "Invalid export file: missing 'appGateway' section."
    }
    if (-not $export['exportMetadata'].ContainsKey('sourceSubscriptionId')) {
        Write-Fatal "Invalid export file: missing 'exportMetadata.sourceSubscriptionId'."
    }

    $meta = $export['exportMetadata']
    Write-Log "Loaded export from $($meta['exportedAt']) — source: $($meta['sourceResourceId'])" -Level INFO

    @{
        AppGw        = $export['appGateway']
        DiagSettings = [array]($export['diagnosticSettings'] ?? @())
        Metadata     = $meta
        ExtRefs      = [array]($export['externalReferences'] ?? @())
    }
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Diff / WhatIf
# ═════════════════════════════════════════════════════════════════════════════

function Compare-AppGwConfig {
    <#
    .SYNOPSIS
        Compares transformed source config against current target config.
        Returns a diff result hashtable with per-section diffs and diagnostic diffs.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Source,
        [hashtable]$Target,
        [array]$SourceDiagSettings = @(),
        [array]$TargetDiagSettings = @()
    )

    $targetExists = $null -ne $Target
    [System.Collections.Generic.List[hashtable]]$sectionDiffs = @()

    # Collections to diff by name (uses shared constant)
    $namedArrays = $script:SubResourceArrays

    # Scalar properties to compare
    $scalarProps = @(
        'sku', 'sslPolicy', 'autoscaleConfiguration', 'webApplicationFirewallConfiguration',
        'customErrorConfigurations', 'globalConfiguration', 'enableFips',
        'enableHttp2', 'forceFirewallPolicyAssociation', 'firewallPolicy',
        'networkIsolationEnabled'
    )

    $srcProps = $Source['properties'] ?? @{}
    $tgtProps = if ($targetExists) { $Target['properties'] ?? @{} } else { @{} }

    # ── Named array diffs ────────────────────────────────────────────
    foreach ($section in $namedArrays) {
        [array]$srcItems = $srcProps[$section] ?? @()
        [array]$tgtItems = if ($targetExists) { $tgtProps[$section] ?? @() } else { @() }

        $srcByName = @{}; foreach ($s in $srcItems) { $srcByName[$s['name']] = $s }
        $tgtByName = @{}; foreach ($t in $tgtItems) { $tgtByName[$t['name']] = $t }

        $allNames = @($srcByName.Keys) + @($tgtByName.Keys) | Select-Object -Unique

        foreach ($name in $allNames) {
            $inSrc = $srcByName.ContainsKey($name)
            $inTgt = $tgtByName.ContainsKey($name)

            if ($inSrc -and -not $inTgt) {
                $sectionDiffs.Add(@{ Section = $section; Name = $name; Action = 'ADD'; Detail = 'Exists in source, missing from target.' })
            }
            elseif (-not $inSrc -and $inTgt) {
                $sectionDiffs.Add(@{ Section = $section; Name = $name; Action = 'REMOVE'; Detail = 'Exists on target but not in source (drift). Will be removed.' })
            }
            else {
                $srcJson = $srcByName[$name] | ConvertTo-Json -Depth 50 -Compress
                $tgtJson = $tgtByName[$name] | ConvertTo-Json -Depth 50 -Compress
                if ($srcJson -ne $tgtJson) {
                    $sectionDiffs.Add(@{ Section = $section; Name = $name; Action = 'UPDATE'; Detail = 'Configuration differs. Will be overwritten to match source.' })
                }
            }
        }
    }

    # ── Scalar property diffs ────────────────────────────────────────
    foreach ($prop in $scalarProps) {
        $srcVal = $srcProps[$prop]
        $tgtVal = if ($targetExists) { $tgtProps[$prop] } else { $null }
        # Treat empty collections as null (semantically equivalent for absent config)
        if ($srcVal -is [array] -and $srcVal.Count -eq 0) { $srcVal = $null }
        if ($tgtVal -is [array] -and $tgtVal.Count -eq 0) { $tgtVal = $null }
        if ($srcVal -is [hashtable] -and $srcVal.Count -eq 0) { $srcVal = $null }
        if ($tgtVal -is [hashtable] -and $tgtVal.Count -eq 0) { $tgtVal = $null }
        $srcJson = if ($null -ne $srcVal) { $srcVal | ConvertTo-Json -Depth 20 -Compress } else { '' }
        $tgtJson = if ($null -ne $tgtVal) { $tgtVal | ConvertTo-Json -Depth 20 -Compress } else { '' }
        if ($srcJson -ne $tgtJson) {
            $action = if (-not $targetExists -or $tgtJson -eq '') { 'ADD' } elseif ($srcJson -eq '') { 'REMOVE' } else { 'UPDATE' }
            $srcDisplay = if ($srcJson -ne '') { $srcJson } else { '<does not exist>' }
            $tgtDisplay = if ($tgtJson -ne '') { $tgtJson } else { '<does not exist>' }
            $sectionDiffs.Add(@{ Section = 'properties'; Name = $prop; Action = $action; Detail = "Source: $srcDisplay | Target: $tgtDisplay" })
        }
    }

    # ── Top-level property diffs (tags, sku, zones, location) ────────
    foreach ($tlProp in @('tags', 'zones', 'location')) {
        $srcVal = $Source[$tlProp]
        $tgtVal = if ($targetExists) { $Target[$tlProp] } else { $null }
        # Normalize zone order (order is not significant)
        if ($tlProp -eq 'zones') {
            if ($srcVal -is [array] -and $srcVal.Count -gt 0) { $srcVal = @($srcVal | Sort-Object) }
            if ($tgtVal -is [array] -and $tgtVal.Count -gt 0) { $tgtVal = @($tgtVal | Sort-Object) }
        }
        $srcJson = if ($null -ne $srcVal) { $srcVal | ConvertTo-Json -Depth 10 -Compress } else { '' }
        $tgtJson = if ($null -ne $tgtVal) { $tgtVal | ConvertTo-Json -Depth 10 -Compress } else { '' }
        if ($srcJson -ne $tgtJson) {
            $action = if ($tgtJson -eq '') { 'ADD' } elseif ($srcJson -eq '') { 'REMOVE' } else { 'UPDATE' }
            $srcDisplay = if ($srcJson -ne '') { $srcJson } else { '<does not exist>' }
            $tgtDisplay = if ($tgtJson -ne '') { $tgtJson } else { '<does not exist>' }
            $sectionDiffs.Add(@{ Section = 'top-level'; Name = $tlProp; Action = $action; Detail = "Source: $srcDisplay | Target: $tgtDisplay" })
        }
    }

    # ── Diagnostic settings diffs ────────────────────────────────────
    [System.Collections.Generic.List[hashtable]]$diagDiffs = @()
    $srcDiagByName = @{}; foreach ($d in $SourceDiagSettings) { $srcDiagByName[$d['name']] = $d }
    $tgtDiagByName = @{}; foreach ($d in $TargetDiagSettings) { $tgtDiagByName[$d['name']] = $d }
    $allDiagNames = @($srcDiagByName.Keys) + @($tgtDiagByName.Keys) | Select-Object -Unique

    foreach ($dsName in $allDiagNames) {
        $inSrc = $srcDiagByName.ContainsKey($dsName)
        $inTgt = $tgtDiagByName.ContainsKey($dsName)

        if ($inSrc -and -not $inTgt) {
            $diagDiffs.Add(@{ Name = $dsName; Action = 'ADD'; Detail = 'Will create on target.' })
        }
        elseif (-not $inSrc -and $inTgt) {
            $diagDiffs.Add(@{ Name = $dsName; Action = 'REMOVE'; Detail = 'Exists on target but not in source. Will delete.' })
        }
        else {
            $srcDJson = $srcDiagByName[$dsName] | ConvertTo-Json -Depth 30 -Compress
            $tgtDJson = $tgtDiagByName[$dsName] | ConvertTo-Json -Depth 30 -Compress
            if ($srcDJson -ne $tgtDJson) {
                $diagDiffs.Add(@{ Name = $dsName; Action = 'UPDATE'; Detail = 'Configuration differs. Will overwrite.' })
            }
        }
    }

    @{
        Sections     = $sectionDiffs.ToArray()
        DiagDiffs    = $diagDiffs.ToArray()
        TargetExists = $targetExists
    }
}

function Show-DiffReport {
    <#
    .SYNOPSIS
        Renders the diff result to the console with color coding.
    #>
    param(
        [Parameter(Mandatory)][hashtable]$DiffResult,
        [array]$SslWarnings = @()
    )

    $isWhatIf = $WhatIfPreference -eq $true
    $title = if ($isWhatIf) { '  WhatIf — Clone Preview Report' } else { '  Clone Preview Report' }

    Write-Host ''
    Write-Host '════════════════════════════════════════════════════════════' -ForegroundColor Cyan
    Write-Host $title -ForegroundColor Cyan
    Write-Host '════════════════════════════════════════════════════════════' -ForegroundColor Cyan
    Write-Host ''

    if (-not $DiffResult['TargetExists']) {
        Write-Host '  Target AppGw does not exist — it will be CREATED.' -ForegroundColor Yellow
        Write-Host ''
    }

    [array]$sections = $DiffResult['Sections'] ?? @()
    [array]$diagDiffs = $DiffResult['DiagDiffs'] ?? @()

    if ($sections.Count -eq 0 -and $diagDiffs.Count -eq 0) {
        Write-Host '  No changes detected — source and target are identical.' -ForegroundColor Green
        Write-Host ''
        return
    }

    # ── AppGw configuration changes ──────────────────────────────────
    if ($sections.Count -gt 0) {
        Write-Host '  Application Gateway Configuration Changes:' -ForegroundColor White
        Write-Host '  ───────────────────────────────────────────' -ForegroundColor DarkGray

        # Group by section
        $grouped = $sections | Group-Object { $_['Section'] }
        foreach ($grp in $grouped) {
            Write-Host "    [$($grp.Name)]" -ForegroundColor White
            foreach ($diff in $grp.Group) {
                $icon = switch ($diff['Action']) {
                    'ADD' { '+' }
                    'REMOVE' { '-' }
                    'UPDATE' { '~' }
                }
                $color = switch ($diff['Action']) {
                    'ADD' { 'Green' }
                    'REMOVE' { 'Red' }
                    'UPDATE' { 'Yellow' }
                }
                Write-Host "      [$icon] $($diff['Name']): $($diff['Detail'])" -ForegroundColor $color
            }
        }
        Write-Host ''
    }

    # ── Diagnostic settings changes ──────────────────────────────────
    if ($diagDiffs.Count -gt 0) {
        Write-Host '  Diagnostic Settings Changes:' -ForegroundColor White
        Write-Host '  ───────────────────────────────────────────' -ForegroundColor DarkGray
        foreach ($dd in $diagDiffs) {
            $icon = switch ($dd['Action']) {
                'ADD' { '+' }
                'REMOVE' { '-' }
                'UPDATE' { '~' }
            }
            $color = switch ($dd['Action']) {
                'ADD' { 'Green' }
                'REMOVE' { 'Red' }
                'UPDATE' { 'Yellow' }
            }
            Write-Host "    [$icon] $($dd['Name']): $($dd['Detail'])" -ForegroundColor $color
        }
        Write-Host ''
    }

    # ── SSL warnings ─────────────────────────────────────────────────
    if ($SslWarnings.Count -gt 0) {
        Write-Host '  SSL Certificate Warnings:' -ForegroundColor Yellow
        Write-Host '  ───────────────────────────────────────────' -ForegroundColor DarkGray
        foreach ($w in $SslWarnings) {
            Write-Host "    [!] $w" -ForegroundColor Yellow
        }
        Write-Host ''
    }

    # ── Summary ──────────────────────────────────────────────────────
    $adds = @($sections | Where-Object { $_['Action'] -eq 'ADD' }).Count
    $removes = @($sections | Where-Object { $_['Action'] -eq 'REMOVE' }).Count
    $updates = @($sections | Where-Object { $_['Action'] -eq 'UPDATE' }).Count
    Write-Host "  Summary: $adds add(s), $updates update(s), $removes removal(s), $($diagDiffs.Count) diagnostic setting change(s)." -ForegroundColor Cyan
    if ($isWhatIf) {
        Write-Host '  No changes were applied (WhatIf mode).' -ForegroundColor Cyan
    }
    else {
        Write-Host '  Applying changes...' -ForegroundColor Cyan
    }
    Write-Host '════════════════════════════════════════════════════════════' -ForegroundColor Cyan
    Write-Host ''
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Deploy & clone diagnostic settings
# ═════════════════════════════════════════════════════════════════════════════

function Deploy-AppGw {
    <#
    .SYNOPSIS
        PUTs the transformed AppGw JSON to the target endpoint and
        polls until provisioning completes.
    #>
    param(
        [Parameter(Mandatory)][string]$TargetResourceId,
        [Parameter(Mandatory)][hashtable]$Body,
        [int]$TimeoutMinutes = 30
    )

    $resourcePath = "${TargetResourceId}?api-version=$script:ApiVersionAppGw"
    $rgName = ($TargetResourceId -split '/resourceGroups/')[1] -split '/' | Select-Object -First 1

    Write-Log 'Submitting PUT to create/update target Application Gateway...' -Level INFO
    $response = Invoke-ArmWithRetry -Method PUT -Path $resourcePath -Body $Body -MaxRetries 3 -BaseDelaySeconds 30

    # ── Synchronous success ───────────────────────────────────────────
    if ($response.StatusCode -in @(200, 201)) {
        $result = $response.Content | ConvertFrom-Json -AsHashtable
        $state = Get-NestedValue $result 'properties', 'provisioningState'

        if ($state -eq 'Succeeded') {
            Write-Log 'AppGw deployment completed (synchronous success).' -Level SUCCESS
            return
        }

        # Might be Updating — fall through to polling
        Write-Log "Initial PUT returned provisioningState: $state — will poll." -Level INFO
    }
    elseif ($response.StatusCode -eq 202) {
        Write-Log 'PUT accepted (202) — will poll for completion.' -Level INFO
    }
    else {
        $errorMsg = Format-ArmErrorMessage $response
        $errorMsg += "`nTip: Check the Activity Log on resource group '$rgName' for the full error detail (Operation = 'Create or Update Application Gateway', Status = Failed)."
        Write-Fatal "AppGw PUT failed ($($response.StatusCode)): $errorMsg"
    }

    # ── Poll provisioningState ───────────────────────────────────────
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $pollDelay = 15   # seconds between polls
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $appGwName = ($TargetResourceId -split '/')[-1]
    $progressId = 1

    try {
        while ((Get-Date) -lt $deadline) {
            $elapsedSec = [math]::Floor($stopwatch.Elapsed.TotalSeconds)
            $totalSec   = $TimeoutMinutes * 60
            $pct        = [math]::Min([math]::Floor(($elapsedSec / $totalSec) * 100), 99)
            $mins       = [math]::Floor($elapsedSec / 60)
            $secs       = $elapsedSec % 60

            Write-Progress -Id $progressId -Activity "Deploying Application Gateway '$appGwName'" `
                -Status "Waiting for provisioning... (${mins}m ${secs}s elapsed)" `
                -PercentComplete $pct

            Start-Sleep -Seconds $pollDelay

            $pollResp = Invoke-ArmRestMethod -Method GET -Path $resourcePath
            $state = Get-NestedValue $pollResp 'properties', 'provisioningState'

            Write-Log "  Provisioning state: $state  (${mins}m ${secs}s elapsed)" -Level INFO

            switch ($state) {
                'Succeeded' {
                    Write-Progress -Id $progressId -Activity "Deploying Application Gateway '$appGwName'" -Completed
                    Write-Log 'AppGw deployment completed successfully.' -Level SUCCESS
                    return
                }
                'Failed' {
                    Write-Progress -Id $progressId -Activity "Deploying Application Gateway '$appGwName'" -Completed
                    $failMsg = 'AppGw deployment FAILED.'
                    $failMsg += "`n`nTo see the full error details:"
                    $failMsg += "`n  1. Open the Azure Portal"
                    $failMsg += "`n  2. Navigate to Resource Group '$rgName'"
                    $failMsg += "`n  3. Open the Activity Log (left menu)"
                    $failMsg += "`n  4. Filter by Operation = 'Create or Update Application Gateway' and Status = 'Failed'"
                    $failMsg += "`n  5. Click the failed entry and inspect the JSON tab → properties.statusMessage for the exact error"
                    $failMsg += "`n  Or use CLI: az monitor activity-log list --resource-group $rgName --status Failed --offset 1h --query `"[?operationName.value=='Microsoft.Network/applicationGateways/write'].properties.statusMessage`" -o json"
                    Write-Fatal $failMsg
                }
                'Canceled' {
                    Write-Progress -Id $progressId -Activity "Deploying Application Gateway '$appGwName'" -Completed
                    Write-Fatal 'AppGw deployment was CANCELED.'
                }
            }
        }

        Write-Progress -Id $progressId -Activity "Deploying Application Gateway '$appGwName'" -Completed
    }
    finally {
        # Ensure progress bar is cleared even on unexpected termination
        Write-Progress -Id $progressId -Activity "Deploying Application Gateway '$appGwName'" -Completed
        $stopwatch.Stop()
    }

    Write-Fatal "AppGw deployment timed out after $TimeoutMinutes minutes (last state: $state). Check the Activity Log on resource group '$rgName' for current status."
}

function Copy-DiagnosticSettings {
    <#
    .SYNOPSIS
        Clones diagnostic settings from source to target (Phase 6).
        Creates, updates, or deletes settings to match source exactly.
    #>
    param(
        [Parameter(Mandatory)][string]$TargetResourceId,
        [array]$SourceDiagSettings = @(),
        [array]$TargetDiagSettings = @()
    )

    Write-Log 'Phase 6 — cloning diagnostic settings...' -Level INFO

    # Caller is responsible for cleaning both sides via Remove-DiagSettingReadOnlyProps
    # before calling this function (done during the diff step).

    # Index by name
    $srcByName = @{}; foreach ($d in $SourceDiagSettings) { $srcByName[$d['name']] = $d }
    $tgtByName = @{}; foreach ($d in $TargetDiagSettings) { $tgtByName[$d['name']] = $d }

    $ops = 0

    # ── Create or update source settings on target ─────────────────
    foreach ($dsName in $srcByName.Keys) {
        $setting = $srcByName[$dsName]
        $settingBody = @{ properties = $setting['properties'] }
        $putPath = "${TargetResourceId}/providers/Microsoft.Insights/diagnosticSettings/${dsName}?api-version=$script:ApiVersionDiag"

        if ($tgtByName.ContainsKey($dsName)) {
            # Compare to skip no-op PUTs
            $srcJson = $srcByName[$dsName] | ConvertTo-Json -Depth 30 -Compress
            $tgtJson = $tgtByName[$dsName] | ConvertTo-Json -Depth 30 -Compress
            if ($srcJson -eq $tgtJson) {
                Write-Log "  Diagnostic setting '$dsName': unchanged — skipping." -Level DEBUG
                continue
            }
            Write-Log "  Diagnostic setting '$dsName': updating." -Level INFO
        }
        else {
            Write-Log "  Diagnostic setting '$dsName': creating." -Level INFO
        }

        $putResp = Invoke-ArmWithRetry -Method PUT -Path $putPath -Body $settingBody
        if ($putResp.StatusCode -ge 400) {
            Write-Log "  Diagnostic setting '$dsName': PUT failed ($($putResp.StatusCode)): $(Format-ArmErrorMessage $putResp)" -Level ERROR
        }
        $ops++
    }

    # ── Delete target-only settings (drift) ────────────────────────
    foreach ($dsName in $tgtByName.Keys) {
        if (-not $srcByName.ContainsKey($dsName)) {
            Write-Log "  Diagnostic setting '$dsName': deleting (not in source)." -Level WARN
            $delPath = "${TargetResourceId}/providers/Microsoft.Insights/diagnosticSettings/${dsName}?api-version=$script:ApiVersionDiag"
            $delResp = Invoke-ArmWithRetry -Method DELETE -Path $delPath
            if ($delResp.StatusCode -ge 400) {
                Write-Log "  Diagnostic setting '$dsName': DELETE failed ($($delResp.StatusCode)): $(Format-ArmErrorMessage $delResp)" -Level ERROR
            }
            $ops++
        }
    }

    if ($ops -eq 0) {
        Write-Log 'Diagnostic settings already match — no changes needed.' -Level SUCCESS
    }
    else {
        Write-Log "Diagnostic settings clone complete ($ops operation(s))." -Level SUCCESS
    }
}

#endregion

# ═════════════════════════════════════════════════════════════════════════════
#region Main execution flow
# ═════════════════════════════════════════════════════════════════════════════

$mode = $PSCmdlet.ParameterSetName
Write-Log "clone-appgw.ps1 — mode: $mode" -Level INFO

switch ($mode) {

    'Export' {
        # ── Step 1: Read source ────────────────────────────────────────
        $srcSubId = Get-CurrentSubscriptionId
        Write-Log "Source subscription: $srcSubId" -Level INFO

        $srcAppGw = Get-AppGwJson -SubscriptionId $srcSubId -ResourceGroupName $SourceResourceGroupName -AppGwName $SourceAppGwName
        if ($srcAppGw['properties']['provisioningState'] -ne 'Succeeded') {
            Write-Fatal "Source AppGw provisioning state is '$($srcAppGw.properties.provisioningState)' — must be 'Succeeded'."
        }
        Write-Log "Source AppGw '$SourceAppGwName' loaded (provisioningState: Succeeded)." -Level SUCCESS

        $srcResourceId = Build-AppGwResourceId $srcSubId $SourceResourceGroupName $SourceAppGwName
        [array]$srcDiag = Get-DiagnosticSettings -ResourceId $srcResourceId
        Write-Log "$($srcDiag.Count) diagnostic setting(s) found on source." -Level INFO

        # ── Step 2: Export ─────────────────────────────────────────────
        Export-AppGwConfig -AppGw $srcAppGw -DiagSettings $srcDiag `
            -SourceSubscriptionId $srcSubId `
            -SourceResourceGroup $SourceResourceGroupName `
            -SourceAppGwName $SourceAppGwName `
            -ExportFilePath $ExportPath
    }

    'Import' {
        # ── Step 1: Load export file ───────────────────────────────────
        $imported = Import-AppGwConfig -ImportFilePath $ImportPath
        $appGw = $imported.AppGw
        [array]$diagSettings = $imported.DiagSettings
        $meta = $imported.Metadata

        $srcSubId = $meta['sourceSubscriptionId']
        $srcRg = $meta['sourceResourceGroup']
        $srcName = $meta['sourceAppGwName']

        $tgtSubId = Get-SubscriptionIdFromResourceId -ResourceId $TargetSubnetId
        $tgtResourceId = Build-AppGwResourceId $tgtSubId $TargetResourceGroupName $TargetAppGwName

        $srcPrefix = Build-AppGwResourceId $srcSubId $srcRg $srcName
        $tgtPrefix = $tgtResourceId

        # ── Step 2: Transform (Phases 2-5) ─────────────────────────────
        Write-Log 'Applying Phase 2 — rewriting internal cross-references...' -Level INFO
        Update-InternalRefs -AppGw $appGw -SourcePrefix $srcPrefix -TargetPrefix $tgtPrefix

        Write-Log 'Applying Phase 3 — remapping external references...' -Level INFO
        $extParams = @{
            AppGw                     = $appGw
            TargetSubnetId            = $TargetSubnetId
            TargetPublicIpId          = $TargetPublicIpId
            TargetPrivateIpAddress    = $TargetPrivateIpAddress
            TargetPrivateLinkSubnetId = $TargetPrivateLinkSubnetId
        }
        Update-ExternalRefs @extParams

        Write-Log 'Applying Phase 4 — processing SSL certificates...' -Level INFO
        [array]$sslWarnings = Update-SslCertificates -AppGw $appGw

        Write-Log 'Applying Phase 5 — setting target identity...' -Level INFO
        $p5Params = @{ AppGw = $appGw; TargetAppGwName = $TargetAppGwName }
        if ($PSBoundParameters.ContainsKey('TargetZones')) { $p5Params['TargetZones'] = $TargetZones }
        if ($PSBoundParameters.ContainsKey('TargetLocation')) { $p5Params['TargetLocation'] = $TargetLocation }
        Update-TargetIdentity @p5Params

        # ── Step 3: Warn on stale external refs ────────────────────────
        # Skip diagnostic sinks (they can legitimately be cross-subscription; validated by Test-DiagnosticSinks)
        $diagSinkTypes = @('Log Analytics Workspace', 'Storage Account', 'Event Hub', 'Marketplace Partner')
        foreach ($ref in ($imported.ExtRefs ?? @())) {
            if ($ref['type'] -in $diagSinkTypes) { continue }
            $val = $ref['currentValue']
            # Only check ARM resource IDs (skip KV data-plane URIs, arrays, etc.)
            if ($val -is [string] -and $val -match '^/subscriptions/([^/]+)') {
                $refSub = $Matches[1]
                if ($refSub -ne $tgtSubId) {
                    Write-Log "External ref [$($ref.type)] $($ref.jsonPath) still points to subscription $refSub (target: $tgtSubId)." -Level WARN
                }
            }
        }

        # ── Step 4: Pre-flight checks ─────────────────────────────────
        Test-NetworkIsolation -SourceAppGw $appGw -TargetSubscriptionId $tgtSubId

        $tgtAppGw = Get-AppGwJson -SubscriptionId $tgtSubId -ResourceGroupName $TargetResourceGroupName -AppGwName $TargetAppGwName -AllowNotFound
        if ($tgtAppGw) {
            Write-Log "Target AppGw '$TargetAppGwName' exists — will update." -Level INFO
            # Zone / SKU warnings
            $srcZones = @($appGw['zones'] ?? @() | Sort-Object)
            $tgtZones = @($tgtAppGw['zones'] ?? @() | Sort-Object)
            if (($srcZones -join ',') -ne ($tgtZones -join ',')) {
                Write-Log "Zone mismatch: desired=$($srcZones -join ',') existing=$($tgtZones -join ',') — zones are immutable on an existing AppGw." -Level WARN
            }
            Test-SkuCompatibility -SourceAppGw $appGw -TargetAppGw $tgtAppGw
        }
        else {
            Write-Log "Target AppGw '$TargetAppGwName' does not exist — will create." -Level INFO
            Test-TargetInfrastructure -SourceAppGw $appGw -TargetSubnetId $TargetSubnetId `
                -TargetSubscriptionId $tgtSubId -TargetResourceGroupName $TargetResourceGroupName `
                -TargetPublicIpId $TargetPublicIpId -TargetPrivateLinkSubnetId $TargetPrivateLinkSubnetId
        }

        # Advisory warnings
        $effectiveLocation = if ($PSBoundParameters.ContainsKey('TargetLocation')) { $TargetLocation } else { $appGw['location'] ?? '' }
        Show-AdvisoryWarnings -AppGw $appGw -TargetSubscriptionId $tgtSubId -TargetLocation $effectiveLocation

        # Identity pre-flight (critical for cross-tenant Export/Import)
        $principalMap = Test-ManagedIdentityExists -AppGw $appGw

        # KeyVault access pre-flight (search source + target subs)
        $kvSearchSubs = @($tgtSubId)
        if ($srcSubId -and $srcSubId -ne $tgtSubId) { $kvSearchSubs += $srcSubId }
        Test-KeyVaultAccess -AppGw $appGw -SearchSubscriptionIds $kvSearchSubs -PrincipalMap $principalMap

        # Diagnostic sink pre-flight
        Test-DiagnosticSinks -DiagSettings $diagSettings

        # ── Step 5: WhatIf or Deploy ──────────────────────────────────
        # Clean target for comparison (needed for both WhatIf and deploy)
        if ($tgtAppGw) { Remove-ReadOnlyProps -AppGw $tgtAppGw }
        [array]$tgtDiag = if ($tgtAppGw) { Get-DiagnosticSettings -ResourceId $tgtResourceId } else { @() }

        # Always compute and show diff report (both WhatIf and normal mode)
        foreach ($ds in $tgtDiag) { Remove-DiagSettingReadOnlyProps -Setting $ds }
        $diff = Compare-AppGwConfig -Source $appGw -Target $tgtAppGw -SourceDiagSettings $diagSettings -TargetDiagSettings $tgtDiag
        Show-DiffReport -DiffResult $diff -SslWarnings $sslWarnings

        if ($PSCmdlet.ShouldProcess("Application Gateway '$TargetAppGwName' in '$TargetResourceGroupName'", 'Clone configuration')) {
            # Check if AppGw config actually differs before PUTting
            $srcJson = $appGw | ConvertTo-Json -Depth 100 -Compress
            $tgtJson = if ($tgtAppGw) { $tgtAppGw | ConvertTo-Json -Depth 100 -Compress } else { '' }
            if ($srcJson -eq $tgtJson) {
                Write-Log 'AppGw configuration already matches target — skipping PUT.' -Level SUCCESS
            }
            else {
                Deploy-AppGw -TargetResourceId $tgtResourceId -Body $appGw
            }
            Copy-DiagnosticSettings -TargetResourceId $tgtResourceId -SourceDiagSettings $diagSettings -TargetDiagSettings $tgtDiag
            Write-Log 'Clone complete.' -Level SUCCESS
        }
    }

    'Direct' {
        # ── Step 1: Read source ────────────────────────────────────────
        $srcSubId = Get-CurrentSubscriptionId
        Write-Log "Source subscription: $srcSubId" -Level INFO

        $srcAppGw = Get-AppGwJson -SubscriptionId $srcSubId -ResourceGroupName $SourceResourceGroupName -AppGwName $SourceAppGwName
        if ($srcAppGw['properties']['provisioningState'] -ne 'Succeeded') {
            Write-Fatal "Source AppGw provisioning state is '$($srcAppGw.properties.provisioningState)' — must be 'Succeeded'."
        }
        Write-Log "Source AppGw '$SourceAppGwName' loaded (provisioningState: Succeeded)." -Level SUCCESS

        $srcResourceId = Build-AppGwResourceId $srcSubId $SourceResourceGroupName $SourceAppGwName
        [array]$srcDiag = Get-DiagnosticSettings -ResourceId $srcResourceId
        Write-Log "$($srcDiag.Count) diagnostic setting(s) found on source." -Level INFO

        $tgtSubId = Get-SubscriptionIdFromResourceId -ResourceId $TargetSubnetId
        $tgtResourceId = Build-AppGwResourceId $tgtSubId $TargetResourceGroupName $TargetAppGwName

        # ── Step 2: Pre-flight — network isolation ─────────────────────
        Test-NetworkIsolation -SourceAppGw $srcAppGw -TargetSubscriptionId $tgtSubId

        # ── Step 3: Transform (Phases 1-5) ─────────────────────────────
        Write-Log 'Applying Phase 1 — stripping read-only properties...' -Level INFO
        Remove-ReadOnlyProps -AppGw $srcAppGw

        Write-Log 'Applying Phase 2 — rewriting internal cross-references...' -Level INFO
        Update-InternalRefs -AppGw $srcAppGw -SourcePrefix $srcResourceId -TargetPrefix $tgtResourceId

        Write-Log 'Applying Phase 3 — remapping external references...' -Level INFO
        $extParams = @{
            AppGw                         = $srcAppGw
            TargetSubnetId                = $TargetSubnetId
            TargetPublicIpId              = $TargetPublicIpId
            TargetPrivateIpAddress        = $TargetPrivateIpAddress
            TargetPrivateLinkSubnetId     = $TargetPrivateLinkSubnetId
            TargetUserAssignedIdentityIds = $TargetUserAssignedIdentityIds
        }
        Update-ExternalRefs @extParams

        Write-Log 'Applying Phase 4 — processing SSL certificates...' -Level INFO
        [array]$sslWarnings = Update-SslCertificates -AppGw $srcAppGw

        Write-Log 'Applying Phase 5 — setting target identity...' -Level INFO
        $p5Params = @{ AppGw = $srcAppGw; TargetAppGwName = $TargetAppGwName }
        if ($PSBoundParameters.ContainsKey('TargetZones')) { $p5Params['TargetZones'] = $TargetZones }
        if ($PSBoundParameters.ContainsKey('TargetLocation')) { $p5Params['TargetLocation'] = $TargetLocation }
        Update-TargetIdentity @p5Params

        # ── Step 4: Get target & validate ──────────────────────────────
        $tgtAppGw = Get-AppGwJson -SubscriptionId $tgtSubId -ResourceGroupName $TargetResourceGroupName -AppGwName $TargetAppGwName -AllowNotFound
        if ($tgtAppGw) {
            Write-Log "Target AppGw '$TargetAppGwName' exists — will update." -Level INFO
            $srcZones = @($srcAppGw['zones'] ?? @() | Sort-Object)
            $tgtZones = @($tgtAppGw['zones'] ?? @() | Sort-Object)
            if (($srcZones -join ',') -ne ($tgtZones -join ',')) {
                Write-Log "Zone mismatch: desired=$($srcZones -join ',') existing=$($tgtZones -join ',') — zones are immutable on an existing AppGw." -Level WARN
            }
            Test-SkuCompatibility -SourceAppGw $srcAppGw -TargetAppGw $tgtAppGw
        }
        else {
            Write-Log "Target AppGw '$TargetAppGwName' does not exist — will create." -Level INFO
            Test-TargetInfrastructure -SourceAppGw $srcAppGw -TargetSubnetId $TargetSubnetId `
                -TargetSubscriptionId $tgtSubId -TargetResourceGroupName $TargetResourceGroupName `
                -TargetPublicIpId $TargetPublicIpId -TargetPrivateLinkSubnetId $TargetPrivateLinkSubnetId
        }

        # Advisory warnings
        $effectiveLocation = if ($PSBoundParameters.ContainsKey('TargetLocation')) { $TargetLocation } else { $srcAppGw['location'] ?? '' }
        Show-AdvisoryWarnings -AppGw $srcAppGw -TargetSubscriptionId $tgtSubId -TargetLocation $effectiveLocation

        # Identity pre-flight
        $principalMap = Test-ManagedIdentityExists -AppGw $srcAppGw

        # KeyVault access pre-flight (search source + target subs)
        $kvSearchSubs = @($tgtSubId)
        if ($srcSubId -ne $tgtSubId) { $kvSearchSubs += $srcSubId }
        Test-KeyVaultAccess -AppGw $srcAppGw -SearchSubscriptionIds $kvSearchSubs -PrincipalMap $principalMap

        # Diagnostic sink pre-flight
        Test-DiagnosticSinks -DiagSettings $srcDiag

        # ── Step 5: WhatIf or Deploy ──────────────────────────────────
        # Clean target for comparison (needed for both WhatIf and deploy)
        if ($tgtAppGw) { Remove-ReadOnlyProps -AppGw $tgtAppGw }
        [array]$tgtDiag = if ($tgtAppGw) { Get-DiagnosticSettings -ResourceId $tgtResourceId } else { @() }

        # Always compute and show diff report (both WhatIf and normal mode)
        foreach ($ds in $srcDiag) { Remove-DiagSettingReadOnlyProps -Setting $ds }
        foreach ($ds in $tgtDiag) { Remove-DiagSettingReadOnlyProps -Setting $ds }
        $diff = Compare-AppGwConfig -Source $srcAppGw -Target $tgtAppGw -SourceDiagSettings $srcDiag -TargetDiagSettings $tgtDiag
        Show-DiffReport -DiffResult $diff -SslWarnings $sslWarnings

        if ($PSCmdlet.ShouldProcess("Application Gateway '$TargetAppGwName' in '$TargetResourceGroupName'", 'Clone configuration')) {
            # Check if AppGw config actually differs before PUTting
            $srcJson = $srcAppGw | ConvertTo-Json -Depth 100 -Compress
            $tgtJson = if ($tgtAppGw) { $tgtAppGw | ConvertTo-Json -Depth 100 -Compress } else { '' }
            if ($srcJson -eq $tgtJson) {
                Write-Log 'AppGw configuration already matches target — skipping PUT.' -Level SUCCESS
            }
            else {
                Deploy-AppGw -TargetResourceId $tgtResourceId -Body $srcAppGw
            }
            Copy-DiagnosticSettings -TargetResourceId $tgtResourceId -SourceDiagSettings $srcDiag -TargetDiagSettings $tgtDiag
            Write-Log 'Clone complete.' -Level SUCCESS
        }
    }
}

#endregion
