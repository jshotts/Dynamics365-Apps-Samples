param(
    [string]$SamplePath = (Join-Path $PSScriptRoot '..\configureSubcontractorAgent.ps1')
)

$ErrorActionPreference = 'Stop'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

$flowIds = @(
    'e6c9d4cb-d867-4d25-a886-6eda9db7d4eb'
    'da3cc168-a079-f111-ab0f-000d3a59de25'
    'ecc5c741-3532-44d7-a206-d520080160de'
    '2cdfa7df-f389-f111-ab10-000d3a5b62f2'
)

function Test-Sample {
    param([string]$FailedFlowId, [string]$FailedMethod)

    $requests = [System.Collections.Generic.List[object]]::new()
    $messages = [System.Collections.Generic.List[string]]::new()
    $token = ConvertTo-SecureString 'mock-token' -AsPlainText -Force

    function Get-Module { [pscustomobject]@{ Version = [version]'2.17.0' } }
    function Install-Module { throw 'Tests must not install modules.' }
    function Import-Module {}
    function Connect-AzAccount {}
    function Get-AzAccessToken { @{ Token = $token; UserId = 'agent@example.com' } }
    function Get-PowerAppEnvironment { @{ DisplayName = 'Mock environment' } }
    function Get-PowerAppConnection {
        @(
            @{ ConnectionName = 'dataverse-connection' }
            @{ ConnectionName = 'copilot-connection' }
        )
    }
    function Write-Host {
        param([string]$Object, $ForegroundColor)
        $messages.Add($Object)
    }
    function Invoke-RestMethod {
        param($Method, $Uri, $Authentication, $Token, $ContentType, $Body)

        Assert-True ($Authentication -eq 'Bearer' -and $Token -is [securestring]) 'Expected secure Bearer authentication.'
        Assert-True ($ContentType -eq 'application/json') 'Expected JSON content type.'
        $requests.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body })
        if ($FailedFlowId -and $Uri.EndsWith("workflows($FailedFlowId)") -and $Method -eq $FailedMethod) {
            throw 'Simulated flow request failure.'
        }
        if ($Method -eq 'Get' -and $Uri -like '*connectionreferences?*') {
            $referenceId = if ($Uri -like '*shared_commondataserviceforapps*') { 'dataverse-ref' } else { 'copilot-ref' }
            return @{ value = @(@{ connectionreferenceid = $referenceId; connectionreferencedisplayname = $referenceId }) }
        }
        if ($Method -eq 'Get' -and $Uri -like '*workflows(*)') {
            return @{ name = 'Mock flow' }
        }
        Assert-True ($Method -eq 'Patch') "Unexpected REST method: $Method"
    }

    $caught = $null
    try {
        & $SamplePath -environmentId 'mock-environment' -dataverseUrl 'https://example.crm.dynamics.com' `
            -DVConnectionName 'dataverse-connection' -MCSConnectionName 'copilot-connection'
    }
    catch {
        $caught = $_
    }

    if ($FailedFlowId) {
        Assert-True ($null -ne $caught -and $caught.ToString() -like '*Simulated flow request failure*') 'Expected the simulated failure to propagate.'
        $last = $requests[$requests.Count - 1]
        Assert-True ($last.Uri.EndsWith("workflows($FailedFlowId)") -and $last.Method -eq $FailedMethod) 'Execution continued after the failed request.'
        Assert-True (@($messages | Where-Object { $_ -like '*ready for use*' }).Count -eq 0) 'Failure must not report readiness.'
        return
    }

    if ($caught) { throw $caught }
    Assert-True ($requests.Count -eq 12) "Expected two connection reads/updates and four flow reads/activations; got $($requests.Count) requests."
    $connectionIds = @('dataverse', 'copilot')
    for ($i = 0; $i -lt $connectionIds.Count; $i++) {
        $read = $requests[$i * 2]
        $update = $requests[$i * 2 + 1]
        $name = $connectionIds[$i]
        Assert-True ($read.Method -eq 'Get' -and $read.Uri -like '*connectionreferences?*') 'Expected connection reference lookup before update.'
        Assert-True ($update.Method -eq 'Patch' -and $update.Uri.EndsWith("connectionreferences($name-ref)")) 'Expected connection updates before flow activation.'
        Assert-True (($update.Body | ConvertFrom-Json).connectionid -eq "$name-connection") 'Incorrect connection assignment.'
    }
    for ($i = 0; $i -lt $flowIds.Count; $i++) {
        $read = $requests[4 + $i * 2]
        $update = $requests[5 + $i * 2]
        $uri = "https://example.crm.dynamics.com/api/data/v9.2/workflows($($flowIds[$i]))"
        Assert-True ($read.Method -eq 'Get' -and $read.Uri -eq $uri) "Expected lookup for flow $($flowIds[$i])."
        Assert-True ($update.Method -eq 'Patch' -and $update.Uri -eq $uri) "Expected activation for flow $($flowIds[$i])."
        $body = $update.Body | ConvertFrom-Json
        Assert-True ($body.statecode -eq 1 -and $body.statuscode -eq 2) 'Expected activated state and status.'
    }
    Assert-True (@($messages | Where-Object { $_ -eq 'Field Service Subcontractor Agent is ready for use' }).Count -eq 1) 'Expected Subcontractor Agent readiness after all activations.'
}

Test-Sample
foreach ($flowId in $flowIds) {
    foreach ($method in @('Get', 'Patch')) {
        Test-Sample -FailedFlowId $flowId -FailedMethod $method
    }
}
Write-Host 'PASS: connection updates, four flow activations, and eight flow failure scenarios.'
