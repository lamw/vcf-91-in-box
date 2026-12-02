# Day 2: configures VCF Operations for networks on NTNX1 after
# deploy_ops_networks_ntnx1.ps1, and checks its integration with VCF Operations.
#
# Operations for networks: adds the management vCenter and the NSX Manager
#   cluster as data sources on the collector (vCenter first: an NSX data source
#   needs its vCenter already added), with NSX IPFIX and latency collection on.
#   Data sources that already exist (matched by FQDN) are left alone.
# VCF Operations: read-only. Fleet LCM creates the NETWORK_INSIGHT adapter
#   instance ("VCF OPS NI") with its own service account when it deploys
#   Operations for networks; this checks it exists, points at the platform and
#   is receiving data, as are the vCenter and NSX adapters.
#
#   pwsh scripts/configure_ops_networks_ntnx1.ps1            # check + plan only
#   pwsh scripts/configure_ops_networks_ntnx1.ps1 -Apply     # add the data sources
param([switch]$Apply)

# Operations for networks (platform; local admin is admin@local)
$NetPlatformFQDN = "uk-bhr-p-vcfnet-1.jameskilby.cloud"
$NetPlatformIP = "192.168.100.58"
$NetCollectorIP = "192.168.100.59"
$NetUser = "admin@local"
$NetPassword = "VMware123!VMware123!"

# Data sources. Lab: the built-in admin accounts; use read-only service
# accounts for anything that isn't a lab.
$VCenterFQDN = "uk-bhr-p-vc-2.jameskilby.cloud"
$VCenterUser = "administrator@vsphere.local"
$VCenterPassword = "VMware123!VMware123!"
$NSXFQDN = "uk-bhr-p-nsx-1.jameskilby.cloud"          # cluster VIP
$NSXUser = "admin"
$NSXPassword = "VMware123!VMware123!"
$NSXIpfix = $true      # NSX pushes an IPFIX profile to the hosts for flows
$NSXLatency = $true

# VCF Operations
$OpsFQDN = "uk-bhr-p-vcfops-1.jameskilby.cloud"
$OpsUser = "admin"
$OpsPassword = "VMware123!VMware123!"

$StatusWaitSec = 300

#### DO NOT EDIT BEYOND HERE ####

$ErrorActionPreference = "Stop"
$problems = 0

Function My-Logger {
    param(
        [Parameter(Mandatory=$true)][String]$message,
        [Parameter(Mandatory=$false)][String]$color="green"
    )
    $timeStamp = Get-Date -Format "MM-dd-yyyy_hh:mm:ss"
    Write-Host -NoNewline -ForegroundColor White "[$timestamp]"
    Write-Host -ForegroundColor $color " $message"
}

Function Get-ErrorDetail($err) {
    $d = $err.ErrorDetails.Message
    if ($d) {
        try {
            $j = $d | ConvertFrom-Json
            if ($j.details) { return ($j.details | ForEach-Object { $_.message }) -join "; " }
            if ($j.message) { return $j.message }
        } catch {}
        return $d
    }
    $err.Exception.Message
}

#### Operations for networks ####

$NetBase = "https://${NetPlatformFQDN}/api/ni"
$token = (Invoke-RestMethod -Uri "${NetBase}/auth/token" -Method POST -SkipCertificateCheck -ContentType "application/json" `
    -Body (@{ username = $NetUser; password = $NetPassword; domain = @{ domain_type = "LOCAL" } } | ConvertTo-Json)).token
$niHeaders = @{ Authorization = "NetworkInsight $token"; Accept = "application/json" }

Function Invoke-Ni([String]$method, [String]$path, $body) {
    $params = @{ Uri = "${NetBase}${path}"; Method = $method; Headers = $niHeaders; SkipCertificateCheck = $true }
    if ($body) { $params.Body = ($body | ConvertTo-Json -Depth 10); $params.ContentType = "application/json" }
    Invoke-RestMethod @params
}

$ver = Invoke-Ni GET "/info/version"
My-Logger "Operations for networks ${NetPlatformFQDN} $($ver.version_string)"

# The collector the data sources are attached to
$collector = $null
foreach ($n in (Invoke-Ni GET "/infra/nodes").results) {
    $node = Invoke-Ni GET "/infra/nodes/$($n.id)"
    if ($node.node_type -eq "PROXY_VM" -and $node.ip_address -eq $NetCollectorIP) { $collector = $node }
}
if (-not $collector) { throw "No collector (PROXY_VM) with IP ${NetCollectorIP} registered on ${NetPlatformFQDN}" }
My-Logger "Collector $($collector.name): $($collector.health.health_status)"
if ($collector.health.health_status -ne "HEALTHY") {
    throw "Collector $($collector.name) is $($collector.health.health_status); fix it before adding data sources"
}

# Returns the existing data source of $type whose fqdn/ip matches, or $null
Function Find-DataSource([String]$type, [String]$fqdn) {
    foreach ($r in (Invoke-Ni GET "/data-sources/${type}").results) {
        $ds = Invoke-Ni GET "/data-sources/${type}/$($r.entity_id)"
        if ($ds.fqdn -eq $fqdn -or $ds.ip -eq $fqdn) { return $ds }
    }
    $null
}

Function Wait-DataSource([String]$type, $ds, [String]$what) {
    $deadline = (Get-Date).AddSeconds($StatusWaitSec)
    $last = ""
    while ($true) {
        try { $st = Invoke-Ni GET "/data-sources/${type}/$($ds.entity_id)/status" } catch { $st = $null }
        $state = if ($st) { "$($st.status) $($st.message)".Trim() } else { "status unavailable" }
        if ($state -ne $last) { My-Logger "  ${what}: ${state}"; $last = $state }
        if ($st -and $st.status -match "^(SUCCESS|OK|RUNNING)$") { return $true }
        if ((Get-Date) -gt $deadline) { return $false }
        Start-Sleep -Seconds 15
    }
}

Function Add-DataSource([String]$type, [String]$what, [Hashtable]$body) {
    $existing = Find-DataSource $type $body.fqdn
    if ($existing) {
        My-Logger "${what} data source $($body.fqdn) already exists (enabled=$($existing.enabled)), skipping" "yellow"
        return $existing
    }
    if (-not $Apply) {
        My-Logger "Would add ${what} data source $($body.fqdn) on $($collector.name)" "yellow"
        return $null
    }
    My-Logger "Adding ${what} data source $($body.fqdn) ..."
    try {
        $ds = Invoke-Ni POST "/data-sources/${type}" $body
    } catch {
        $script:problems++
        My-Logger "  failed: $(Get-ErrorDetail $_)" "red"
        return $null
    }
    My-Logger "  added ($($ds.entity_id))"
    if (-not (Wait-DataSource $type $ds $what)) {
        $script:problems++
        My-Logger "  ${what} hasn't reported a successful collection after ${StatusWaitSec}s; check Settings > Accounts and Data Sources" "yellow"
    }
    $ds
}

$vc = Add-DataSource "vcenters" "vCenter" @{
    fqdn = $VCenterFQDN
    proxy_id = $collector.id
    nickname = $VCenterFQDN.Split(".")[0]
    enabled = $true
    credentials = @{ username = $VCenterUser; password = $VCenterPassword }
}

if (-not $vc -and $Apply) {
    $problems++
    My-Logger "Skipping NSX: it needs the vCenter data source first" "red"
} else {
    $nsx = Add-DataSource "nsxt-managers" "NSX Manager" @{
        fqdn = $NSXFQDN
        proxy_id = $collector.id
        nickname = $NSXFQDN.Split(".")[0]
        enabled = $true
        credentials = @{ username = $NSXUser; password = $NSXPassword }
        ipfix_enabled = $NSXIpfix
        latency_enabled = $NSXLatency
    }
    if ($nsx) {
        My-Logger "  NSX ipfix_enabled=$($nsx.ipfix_enabled) latency_enabled=$($nsx.latency_enabled)"
    }
}

#### VCF Operations (read-only) ####

$OpsBase = "https://${OpsFQDN}/suite-api/api"
$opsToken = (Invoke-RestMethod -Uri "${OpsBase}/auth/token/acquire" -Method POST -SkipCertificateCheck `
    -ContentType "application/json" -Headers @{ Accept = "application/json" } `
    -Body (@{ username = $OpsUser; password = $OpsPassword } | ConvertTo-Json)).token
$opsHeaders = @{ Authorization = "OpsToken $opsToken"; Accept = "application/json" }

$adapters = (Invoke-RestMethod -Uri "${OpsBase}/adapters" -Headers $opsHeaders -SkipCertificateCheck).adapterInstancesInfoDto

Function Get-Identifier($adapter, [String]$name) {
    ($adapter.resourceKey.resourceIdentifiers | Where-Object { $_.identifierType.name -eq $name }).value
}

# Status the adapter instance reports about itself (resourceStatusStates on its own resource)
Function Get-AdapterStatus($adapter) {
    $res = Invoke-RestMethod -Uri "${OpsBase}/resources/$($adapter.id)" -Headers $opsHeaders -SkipCertificateCheck
    ($res.resourceStatusStates | Where-Object { $_.adapterInstanceId -eq $adapter.id }).resourceStatus
}

Function Test-OpsAdapter([String]$what, $adapter) {
    if (-not $adapter) {
        $script:problems++
        My-Logger "VCF Operations: no ${what} adapter instance" "red"
        return
    }
    $status = Get-AdapterStatus $adapter
    $color = if ($status -eq "DATA_RECEIVING") { "green" } else { $script:problems++; "red" }
    My-Logger "VCF Operations: ${what} '$($adapter.resourceKey.name)' ${status}" $color
}

$niAdapter = $adapters | Where-Object {
    $_.resourceKey.adapterKindKey -eq "NETWORK_INSIGHT" -and
    (Get-Identifier $_ "VRNI_SERVER") -in @($NetPlatformIP, $NetPlatformFQDN)
} | Select-Object -First 1
Test-OpsAdapter "Operations for networks" $niAdapter
if (-not $niAdapter) {
    My-Logger "  Fleet LCM normally creates it; add it under VCF Operations > Administration > Integrations (Operations for networks, server ${NetPlatformIP})" "yellow"
}
Test-OpsAdapter "vCenter" ($adapters | Where-Object { $_.resourceKey.adapterKindKey -eq "VMWARE" -and (Get-Identifier $_ "VCURL") -eq $VCenterFQDN } | Select-Object -First 1)
Test-OpsAdapter "NSX" ($adapters | Where-Object { $_.resourceKey.adapterKindKey -eq "NSXTAdapter" -and (Get-Identifier $_ "NSXTHOST") -eq $NSXFQDN } | Select-Object -First 1)

if ($problems -gt 0) {
    My-Logger "Finished with ${problems} problem(s)" "red"
    exit 1
}
if (-not $Apply) {
    My-Logger "Checks passed. Re-run with -Apply to add the missing data sources." "yellow"
} else {
    My-Logger "Done. Flows appear in Operations for networks once IPFIX has been running for ~30 min."
}
