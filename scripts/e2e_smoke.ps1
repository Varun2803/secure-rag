<#
.SYNOPSIS
End-to-end live integration smoke test for SecureRAG.

.DESCRIPTION
Exercises the live Docker Compose / FastAPI stack:
1. Verifies /health, /health/database, and /health/vector-db.
2. Registers two users in two separate tenants.
3. Uploads a sample PDF to Tenant A (restricted to OWNER role).
4. Waits for ingestion to reach COMPLETED status.
5. Searches Tenant A documents as User A and confirms results.
6. Requests a grounded answer and verifies citations (or safe 503 / abstention if LLM_API_KEY is unset).
7. Confirms User B in Tenant B cannot list or search Tenant A documents.
8. Replaces the document ACL to a private empty ACL and confirms access is revoked immediately.
#>

[CmdletBinding()]
param(
    [string]$BaseUrl = "http://127.0.0.1:8000/api/v1",
    [int]$TimeoutSeconds = 60
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Net.Http

$BaseUrl = $BaseUrl.TrimEnd("/")
$RunId = [Guid]::NewGuid().ToString("N").Substring(0, 12)
$TempDir = Join-Path ([System.IO.Path]::GetTempPath()) "securerag-smoke-$RunId"
New-Item -ItemType Directory -Path $TempDir -Force | Out-Null

$HttpHandler = New-Object System.Net.Http.HttpClientHandler
$HttpHandler.AllowAutoRedirect = $false
$Client = New-Object System.Net.Http.HttpClient($HttpHandler)
$Client.Timeout = [TimeSpan]::FromSeconds([Math]::Max(30, $TimeoutSeconds))

function New-SmokePassword {
    $bytes = New-Object byte[] 18
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    }
    finally {
        $rng.Dispose()
    }
    return "Sr!" + [Convert]::ToBase64String($bytes)
}

function Invoke-ApiRequest {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [string]$Token = "",
        [object]$JsonBody = $null,
        [hashtable]$FormFields = $null
    )

    $uri = "$BaseUrl$Path"
    $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::new($Method), $uri)
    if ($Token) {
        $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $Token)
    }

    if ($null -ne $JsonBody) {
        $json = $JsonBody | ConvertTo-Json -Depth 6 -Compress
        $request.Content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, "application/json")
    }
    elseif ($null -ne $FormFields) {
        $pairs = New-Object 'System.Collections.Generic.List[System.Collections.Generic.KeyValuePair[string,string]]'
        foreach ($key in $FormFields.Keys) {
            $pairs.Add([System.Collections.Generic.KeyValuePair[string,string]]::new([string]$key, [string]$FormFields[$key]))
        }
        $request.Content = New-Object System.Net.Http.FormUrlEncodedContent(,$pairs)
    }

    try {
        $response = $Client.SendAsync($request).GetAwaiter().GetResult()
        $rawBody = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $parsed = $null
        if ($rawBody) {
            try {
                $parsed = $rawBody | ConvertFrom-Json
            }
            catch {
                $parsed = $rawBody
            }
        }
        return [pscustomobject]@{
            StatusCode = [int]$response.StatusCode
            Body       = $parsed
            RawBody    = $rawBody
        }
    }
    finally {
        $request.Dispose()
    }
}

function Invoke-PdfUpload {
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][string]$PdfPath
    )

    $uri = "$BaseUrl/tenants/$TenantId/documents/upload"
    $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $uri)
    $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", $Token)

    $multipart = New-Object System.Net.Http.MultipartFormDataContent
    $fileStream = [System.IO.File]::OpenRead($PdfPath)
    try {
        $fileContent = New-Object System.Net.Http.StreamContent($fileStream)
        $fileContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse("application/pdf")
        $multipart.Add($fileContent, "file", [System.IO.Path]::GetFileName($PdfPath))
        $multipart.Add((New-Object System.Net.Http.StringContent("1")), "classification")
        $multipart.Add((New-Object System.Net.Http.StringContent("false")), "is_public")
        $multipart.Add((New-Object System.Net.Http.StringContent("OWNER")), "allowed_roles")
        $request.Content = $multipart

        $response = $Client.SendAsync($request).GetAwaiter().GetResult()
        $rawBody = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $parsed = $null
        if ($rawBody) {
            $parsed = $rawBody | ConvertFrom-Json
        }
        return [pscustomobject]@{
            StatusCode = [int]$response.StatusCode
            Body       = $parsed
            RawBody    = $rawBody
        }
    }
    finally {
        $fileStream.Dispose()
        $multipart.Dispose()
        $request.Dispose()
    }
}

function New-SamplePdfFile {
    param([Parameter(Mandatory)][string]$Path)

    $ascii = [System.Text.Encoding]::ASCII
    $streamText = "BT /F1 12 Tf 72 720 Td (SecureRAG Smoke Test: Employees receive 20 paid annual leave days per calendar year.) Tj ET"
    $objects = @(
        "1 0 obj`n<< /Type /Catalog /Pages 2 0 R >>`nendobj`n",
        "2 0 obj`n<< /Type /Pages /Kids [3 0 R] /Count 1 >>`nendobj`n",
        "3 0 obj`n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>`nendobj`n",
        "4 0 obj`n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>`nendobj`n",
        "5 0 obj`n<< /Length $($streamText.Length) >>`nstream`n$streamText`nendstream`nendobj`n"
    )

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append("%PDF-1.4`n")
    $offsets = New-Object 'System.Collections.Generic.List[int]'
    foreach ($obj in $objects) {
        $offsets.Add($ascii.GetByteCount($builder.ToString()))
        [void]$builder.Append($obj)
    }

    $xrefOffset = $ascii.GetByteCount($builder.ToString())
    [void]$builder.Append("xref`n0 $($objects.Count + 1)`n0000000000 65535 f `n")
    foreach ($offset in $offsets) {
        [void]$builder.Append(("{0:D10} 00000 n `n" -f $offset))
    }
    [void]$builder.Append("trailer`n<< /Size $($objects.Count + 1) /Root 1 0 R >>`nstartxref`n$xrefOffset`n%%EOF`n")

    [System.IO.File]::WriteAllBytes($Path, $ascii.GetBytes($builder.ToString()))
}

function Assert-Condition {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $Condition) {
        throw "Smoke test assertion failed: $Message"
    }
}

try {
    Write-Host "[1/8] Checking service health..."
    foreach ($endpoint in @("/health", "/health/database", "/health/vector-db")) {
        $res = Invoke-ApiRequest -Method GET -Path $endpoint
        Assert-Condition ($res.StatusCode -eq 200) "$endpoint returned HTTP $($res.StatusCode)"
    }

    Write-Host "[2/8] Registering and signing in two users in separate tenants..."
    $passwordA = New-SmokePassword
    $passwordB = New-SmokePassword
    $emailA = "smoke-a-$RunId@example.com"
    $emailB = "smoke-b-$RunId@example.com"

    $regA = Invoke-ApiRequest -Method POST -Path "/auth/register" -JsonBody @{
        email     = $emailA
        password  = $passwordA
        full_name = "Smoke User A"
    }
    Assert-Condition ($regA.StatusCode -eq 201) "Register User A returned $($regA.StatusCode): $($regA.RawBody)"

    $regB = Invoke-ApiRequest -Method POST -Path "/auth/register" -JsonBody @{
        email     = $emailB
        password  = $passwordB
        full_name = "Smoke User B"
    }
    Assert-Condition ($regB.StatusCode -eq 201) "Register User B returned $($regB.StatusCode): $($regB.RawBody)"

    $loginA = Invoke-ApiRequest -Method POST -Path "/auth/login" -FormFields @{ username = $emailA; password = $passwordA }
    Assert-Condition ($loginA.StatusCode -eq 200) "Login User A returned $($loginA.StatusCode)"
    $tokenA = [string]$loginA.Body.access_token

    $loginB = Invoke-ApiRequest -Method POST -Path "/auth/login" -FormFields @{ username = $emailB; password = $passwordB }
    Assert-Condition ($loginB.StatusCode -eq 200) "Login User B returned $($loginB.StatusCode)"
    $tokenB = [string]$loginB.Body.access_token

    $tenantARes = Invoke-ApiRequest -Method POST -Path "/tenants" -Token $tokenA -JsonBody @{
        name        = "Smoke Tenant A"
        slug        = "smoke-tenant-a-$RunId"
        description = "E2E smoke tenant A"
    }
    Assert-Condition ($tenantARes.StatusCode -eq 201) "Create Tenant A returned $($tenantARes.StatusCode)"
    $tenantAId = [string]$tenantARes.Body.id

    $tenantBRes = Invoke-ApiRequest -Method POST -Path "/tenants" -Token $tokenB -JsonBody @{
        name        = "Smoke Tenant B"
        slug        = "smoke-tenant-b-$RunId"
        description = "E2E smoke tenant B"
    }
    Assert-Condition ($tenantBRes.StatusCode -eq 201) "Create Tenant B returned $($tenantBRes.StatusCode)"
    $tenantBId = [string]$tenantBRes.Body.id

    Write-Host "[3/8] Uploading sample PDF to Tenant A..."
    $pdfPath = Join-Path $TempDir "leave-policy-$RunId.pdf"
    New-SamplePdfFile -Path $pdfPath
    $uploadRes = Invoke-PdfUpload -TenantId $tenantAId -Token $tokenA -PdfPath $pdfPath
    Assert-Condition ($uploadRes.StatusCode -eq 201) "Upload PDF returned $($uploadRes.StatusCode): $($uploadRes.RawBody)"
    $documentId = [string]$uploadRes.Body.id

    Write-Host "[4/8] Waiting for document ingestion completion..."
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $docStatus = ""
    while ((Get-Date) -lt $deadline) {
        $statusRes = Invoke-ApiRequest -Method GET -Path "/tenants/$tenantAId/documents/$documentId/status" -Token $tokenA
        Assert-Condition ($statusRes.StatusCode -eq 200) "Document status returned $($statusRes.StatusCode)"
        $docStatus = [string]$statusRes.Body.status
        if ($docStatus -eq "COMPLETED") {
            break
        }
        Assert-Condition ($docStatus -ne "FAILED") "Document ingestion failed with code $($statusRes.Body.failure_detail)"
        Start-Sleep -Seconds 1
    }
    Assert-Condition ($docStatus -eq "COMPLETED") "Document did not complete within ${TimeoutSeconds}s (last status: $docStatus)"

    Write-Host "[5/8] Searching Tenant A documents as User A..."
    $searchRes = Invoke-ApiRequest -Method POST -Path "/tenants/$tenantAId/retrieval/search" -Token $tokenA -JsonBody @{
        query = "paid annual leave days"
        top_k = 5
    }
    Assert-Condition ($searchRes.StatusCode -eq 200) "Search returned $($searchRes.StatusCode)"
    $resultsList = @($searchRes.Body.results)
    Assert-Condition ($resultsList.Count -ge 1) "Expected at least 1 retrieval result"
    Assert-Condition ($resultsList[0].document_id -eq $documentId) "Expected retrieved chunk from uploaded document"

    Write-Host "[6/8] Requesting answer with citations (or safe 503/abstention without LLM key)..."
    $answerRes = Invoke-ApiRequest -Method POST -Path "/tenants/$tenantAId/generation/answer" -Token $tokenA -JsonBody @{
        query = "How many paid annual leave days do employees receive?"
        top_k = 5
    }
    if ($answerRes.StatusCode -eq 200) {
        $citationsList = @($answerRes.Body.citations)
        if ($answerRes.Body.grounded -eq $true) {
            Assert-Condition ($citationsList.Count -ge 1) "Grounded answer must include citations"
            foreach ($citation in $citationsList) {
                Assert-Condition ($citation.document_id -eq $documentId) "Unexpected citation document_id"
            }
            Write-Host "      Grounded answer returned with $($citationsList.Count) citation(s)."
        }
        else {
            Assert-Condition ($citationsList.Count -eq 0) "Ungrounded abstention must not return citations"
            Write-Host "      Safe abstention returned (grounded=false, no citations)."
        }
    }
    elseif ($answerRes.StatusCode -eq 503) {
        Assert-Condition ($answerRes.Body.detail -eq "Generation service unavailable") "Unexpected 503 detail: $($answerRes.RawBody)"
        Write-Host "      Safe 503 returned (LLM provider unavailable / key not configured)."
    }
    else {
        throw "Unexpected /generation/answer HTTP $($answerRes.StatusCode): $($answerRes.RawBody)"
    }

    Write-Host "[7/8] Verifying cross-tenant isolation for User B..."
    $crossList = Invoke-ApiRequest -Method GET -Path "/tenants/$tenantAId/documents" -Token $tokenB
    Assert-Condition ($crossList.StatusCode -in @(403, 404)) "User B unexpectedly accessed Tenant A documents: HTTP $($crossList.StatusCode)"
    $crossSearch = Invoke-ApiRequest -Method POST -Path "/tenants/$tenantAId/retrieval/search" -Token $tokenB -JsonBody @{
        query = "paid annual leave days"
        top_k = 5
    }
    Assert-Condition ($crossSearch.StatusCode -in @(403, 404)) "User B unexpectedly searched Tenant A: HTTP $($crossSearch.StatusCode)"
    $ownListB = Invoke-ApiRequest -Method GET -Path "/tenants/$tenantBId/documents" -Token $tokenB
    Assert-Condition ($ownListB.StatusCode -eq 200 -and $ownListB.Body.total -eq 0) "Tenant B should see 0 documents"

    Write-Host "[8/8] Revoking document ACL and confirming immediate access revocation..."
    $revokeRes = Invoke-ApiRequest -Method PUT -Path "/tenants/$tenantAId/documents/$documentId/permissions" -Token $tokenA -JsonBody @{
        classification = "CONFIDENTIAL"
        is_public      = $false
        allowed_roles  = @()
        allowed_users  = @()
    }
    Assert-Condition ($revokeRes.StatusCode -eq 200) "ACL revocation returned $($revokeRes.StatusCode): $($revokeRes.RawBody)"

    $revokedSearch = Invoke-ApiRequest -Method POST -Path "/tenants/$tenantAId/retrieval/search" -Token $tokenA -JsonBody @{
        query = "paid annual leave days"
        top_k = 5
    }
    Assert-Condition ($revokedSearch.StatusCode -eq 200 -and $revokedSearch.Body.result_count -eq 0) "Expected 0 search results after ACL revocation"

    $revokedAnswer = Invoke-ApiRequest -Method POST -Path "/tenants/$tenantAId/generation/answer" -Token $tokenA -JsonBody @{
        query = "How many paid annual leave days do employees receive?"
        top_k = 5
    }
    $revokedCitations = @($revokedAnswer.Body.citations)
    Assert-Condition ($revokedAnswer.StatusCode -eq 200 -and $revokedAnswer.Body.grounded -eq $false -and $revokedCitations.Count -eq 0) "Expected abstention with no citations after ACL revocation"

    Write-Host "E2E smoke test PASSED (RunId=$RunId)."
}
finally {
    $Client.Dispose()
    $HttpHandler.Dispose()
    if (Test-Path $TempDir) {
        Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
