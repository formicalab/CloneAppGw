# clone-appgw.ps1

Clones an Azure Application Gateway configuration from a source to a target — creating the target if it doesn't exist, or updating it in-place if it does. Uses the ARM REST API with full PUT semantics for complete fidelity.

## Prerequisites

- **PowerShell 7+**
- **Az.Accounts** module (`Install-Module Az.Accounts`)
- An active Azure session (`Connect-AzAccount`)

## Modes of Operation

| Mode | Use Case |
|---|---|
| **Direct** | Same-tenant clone in a single session |
| **Export** | Step 1 of cross-tenant clone — exports source config to a JSON file |
| **Import** | Step 2 of cross-tenant clone — imports from JSON and deploys to target |

## Parameters

### Source Parameters (Direct & Export modes)

| Parameter | Required | Description |
|---|---|---|
| `-SourceResourceGroupName` | Yes | Resource group of the source Application Gateway |
| `-SourceAppGwName` | Yes | Name of the source Application Gateway |

### Target Parameters (Direct & Import modes)

| Parameter | Required | Description |
|---|---|---|
| `-TargetResourceGroupName` | Yes | Resource group of the target Application Gateway |
| `-TargetAppGwName` | Yes | Name of the target Application Gateway |
| `-TargetSubnetId` | Yes | Full ARM resource ID of the target subnet |
| `-TargetPublicIpId` | No | Full ARM resource ID of the target public IP (required if source has a public frontend) |
| `-TargetPrivateIpAddress` | No | Private IP address for the target private frontend |
| `-TargetPrivateLinkSubnetId` | No | Full ARM resource ID of the Private Link subnet |
| `-TargetZones` | No | Availability zones for the target (e.g. `'1','2','3'`). Overrides source zones |
| `-TargetLocation` | No | Azure region for the target (e.g. `'westeurope'`). Overrides source location |
| `-TargetUserAssignedIdentityIds` | No | Managed identity resource IDs (Direct mode only) |

### Mode-Specific Parameters

| Parameter | Mode | Description |
|---|---|---|
| `-ExportPath` | Export | File path to write the export JSON |
| `-ImportPath` | Import | File path of the export JSON to import |
| `-WhatIf` | Direct/Import | Preview changes without applying them |
| `-Confirm` | Direct/Import | Prompt for confirmation before deploying |

## Examples

### Direct Mode — Preview Changes

```powershell
./clone-appgw.ps1 `
    -SourceResourceGroupName rg-src `
    -SourceAppGwName appgw-src `
    -TargetResourceGroupName rg-tgt `
    -TargetAppGwName appgw-tgt `
    -TargetSubnetId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>" `
    -TargetPublicIpId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/publicIPAddresses/<pip>" `
    -WhatIf
```

### Direct Mode — Apply

```powershell
./clone-appgw.ps1 `
    -SourceResourceGroupName rg-src `
    -SourceAppGwName appgw-src `
    -TargetResourceGroupName rg-tgt `
    -TargetAppGwName appgw-tgt `
    -TargetSubnetId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>" `
    -TargetPublicIpId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/publicIPAddresses/<pip>"
```

### Direct Mode — Override Availability Zones

Use `-TargetZones` when the source has no zones but the target should be zone-redundant (or vice versa). Zones are immutable on existing gateways, so this only takes effect when **creating** a new target.

```powershell
./clone-appgw.ps1 `
    -SourceResourceGroupName rg-src `
    -SourceAppGwName appgw-src `
    -TargetResourceGroupName rg-tgt `
    -TargetAppGwName appgw-tgt `
    -TargetSubnetId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>" `
    -TargetPublicIpId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/publicIPAddresses/<pip>" `
    -TargetZones '1','2','3'
```

### Direct Mode — Override Managed Identities

```powershell
./clone-appgw.ps1 `
    -SourceResourceGroupName rg-src `
    -SourceAppGwName appgw-src `
    -TargetResourceGroupName rg-tgt `
    -TargetAppGwName appgw-tgt `
    -TargetSubnetId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>" `
    -TargetPublicIpId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/publicIPAddresses/<pip>" `
    -TargetUserAssignedIdentityIds @(
        "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>"
    )
```

### Cross-Tenant Clone — Step 1: Export

Log into the source tenant, then export:

```powershell
Connect-AzAccount -TenantId <source-tenant-id>

./clone-appgw.ps1 `
    -SourceResourceGroupName rg-src `
    -SourceAppGwName appgw-src `
    -ExportPath ./appgw-export.json
```

The export file contains:
- The full AppGw configuration (read-only properties stripped)
- Diagnostic settings
- An `externalReferences` catalog listing all cross-tenant references (WAF policies, Key Vault secrets, managed identities, diagnostic sinks) with their JSON paths

**Edit the export file** to update external references for the target tenant:
- WAF policy resource IDs
- Key Vault secret URIs
- Managed identity resource IDs
- Diagnostic sink resource IDs (Log Analytics, Storage Account, Event Hub)

### Cross-Tenant Clone — Step 2: Import

Log into the target tenant, then import:

```powershell
Connect-AzAccount -TenantId <target-tenant-id>

./clone-appgw.ps1 `
    -ImportPath ./appgw-export.json `
    -TargetResourceGroupName rg-tgt `
    -TargetAppGwName appgw-tgt `
    -TargetSubnetId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>" `
    -TargetPublicIpId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/publicIPAddresses/<pip>" `
    -WhatIf
```

## What Gets Cloned

The script performs a full-state clone of the Application Gateway configuration:

- Backend address pools, HTTP settings, and backend settings
- Frontend IP configurations and ports
- HTTP listeners, TCP/TLS listeners
- Request routing rules and routing rules
- URL path maps and path rules
- SSL certificates (Key Vault-referenced only — see Limitations)
- Trusted root, client, and authentication certificates
- SSL policies and SSL profiles
- Probes
- Rewrite rule sets
- Redirect configurations
- Load distribution policies
- WAF/firewall policy associations (linked, not copied)
- Private Link configurations
- Entra JWT validation configurations
- Autoscale configuration
- Custom error configurations
- Global configuration
- SKU, tags, and zones
- Diagnostic settings (Log Analytics, Storage, Event Hub)

## What Gets Remapped

These properties are environment-specific and are automatically remapped to the target:

| Property | Source |
|---|---|
| Subnet references | `-TargetSubnetId` parameter |
| Public IP reference | `-TargetPublicIpId` parameter |
| Private IP address | `-TargetPrivateIpAddress` parameter |
| Private Link subnet | `-TargetPrivateLinkSubnetId` parameter |
| Availability zones | `-TargetZones` parameter |
| Location | `-TargetLocation` parameter |
| Managed identity IDs | `-TargetUserAssignedIdentityIds` parameter |
| Internal cross-references | Automatically rewritten to target AppGw resource ID |

## Pre-Flight Validation

Before deploying, the script validates:

- **Source** is in `Succeeded` provisioning state
- **Network isolation** compatibility (feature flag check between source and target subscription)
- **Target subnet** exists, is not `GatewaySubnet`, is adequately sized, and has no conflicting resources
- **Target public IP** exists with correct SKU (Standard) and allocation (Static) for v2
- **Subnet delegation** for network-isolated deployments
- **NSG rules** for GatewayManager inbound (non-isolated deployments) — advisory warning
- **Zone mismatch** on existing targets — advisory warning (zones are immutable)
- **SKU compatibility** between source and target
- **Managed identity** existence and Key Vault access permissions
- **Diagnostic sinks** existence (Log Analytics workspace, Storage Account, Event Hub)
- **Cross-region Key Vault** accessibility when `-TargetLocation` differs from source region

## Limitations

| Limitation | Detail |
|---|---|
| **Inline PFX certificates** | Private key material is never returned by the API. Certificates using inline PFX will generate a warning and must be manually re-uploaded or migrated to Key Vault |
| **Private endpoint connections** | Managed by PE consumers, not the AppGw owner. Stripped during clone — consumers must reconnect |
| **Zones are immutable** | Cannot be changed on an existing AppGw. Use `-TargetZones` only when creating a new target |
| **WAF policies** | Linked by reference, not copied. Must exist and be accessible from the target subscription |
| **Deployment time** | AppGw PUT operations can take 10–30 minutes. The script shows a progress bar and polls for completion |
| **Transient failures** | ARM REST calls (429, 500, 502, 503, 504) are automatically retried with exponential backoff |

## Drift Correction

The clone is **authoritative from source**: the target's final state will exactly match the source configuration (after environment-specific remapping). This means:

- Extra elements on the target that don't exist on the source **will be removed**
- Modified elements on the target **will be overwritten** with source values
- Missing elements **will be created**
- Diagnostic settings follow the same logic

## Security Notes

- The export file may contain sensitive data (certificate public data, backend IPs/FQDNs). Protect it accordingly.
- Ensure the target's managed identity has the same Key Vault access policies as the source identity.
- The script requires `Contributor` level access on the target resource group.
