param(
    [int]$Port = 8780,
    [string]$ManifestsPath = './manifests'
)


# Import Pode module
Import-Module -Name Pode -MaximumVersion 2.99.99

# Ensure manifests directory exists
if (!(Test-Path $ManifestsPath)) {
    New-Item -ItemType Directory -Path $ManifestsPath | Out-Null
}

# Ensure logs directory exists
if (!(Test-Path 'logs')) {
    New-Item -ItemType Directory -Path 'logs' | Out-Null
}

Start-PodeServer {
    # Add endpoint
    # Add-PodeEndpoint -Address * -Port $Port -Protocol Http
    # Add-PodeEndpoint -Address localhost -Port $Port -Protocol Http
    Add-PodeEndpoint -Address * -Port $Port -Protocol Https `
        -CertificateName '*.thehuntzman.net' `
        -CertificateStoreLocation LocalMachine `
        -CertificateStoreName My

    Set-PodeState -Name 'ManifestsPath' -Value $ManifestsPath

    # Enable CORS
    Set-PodeSecurityAccessControl -Origin '*' -Methods 'GET', 'POST', 'OPTIONS' -Headers 'Content-Type' -WithOptions

    # Setup logging
    $requestLog = New-PodeLoggingMethod -File -Path 'logs/requests.log' -Name 'requests'
    $requestLog | Enable-PodeRequestLogging

    $errorLog = New-PodeLoggingMethod -File -Path 'logs/errors.log' -Name 'errors'
    $errorLog | Enable-PodeErrorLogging

    # Function to get all manifests
    function Get-AllManifests {
        $manifests = @()
        $ManifestsPath = (Get-PodeState -Name 'ManifestsPath')
        $files = Get-ChildItem -Path $ManifestsPath -Filter '*.json'
        foreach ($file in $files) {
            try {
                $content = Get-Content -Path $file.FullName -Raw | ConvertFrom-Json
                $manifests += $content
            }
            catch {
                Write-PodeErrorLog -Exception $_.Exception
            }
        }
        return $manifests
    }

    # POST /manifestSearch
    Add-PodeRoute -Method Post -Path '/manifestSearch' -ScriptBlock {
        $data = $WebEvent.Data
        $manifests = Get-AllManifests

        # Start with all manifests
        $filteredManifests = $manifests

        # Apply Query if present
        if ($data.Query -and $data.Query.KeyWord) {
            $keyword = $data.Query.KeyWord
            $filteredManifests = $filteredManifests | Where-Object {
                $_.PackageIdentifier -like "*$keyword*" -or
                $_.PackageName -like "*$keyword*" -or
                $_.Publisher -like "*$keyword*"
            }
        }

        # Apply Inclusions if present
        if ($data.Inclusions) {
            $inclusionResults = @()
            foreach ($inclusion in $data.Inclusions) {
                $field = $inclusion.PackageMatchField
                $keyword = $inclusion.RequestMatch.KeyWord

                $matchedManifests = $filteredManifests | Where-Object {
                    switch ($field) {
                        'PackageIdentifier' { $_.PackageIdentifier -like "*$keyword*" }
                        'PackageName' { $_.PackageName -and $_.PackageName -like "*$keyword*" }
                        'Publisher' { $_.Publisher -and $_.Publisher -like "*$keyword*" }
                        'ProductCode' { $_.PackageIdentifier -like "*$keyword*" } # Use identifier as fallback
                        'PackageFamilyName' { $_.PackageName -like "*$keyword*" } # Use name as fallback
                        default { $false }
                    }
                }
                $inclusionResults += $matchedManifests
            }
            # Union of all inclusions
            $filteredManifests = $inclusionResults | Select-Object -Unique
        }

        # Apply Filters if present
        if ($data.Filters) {
            foreach ($filter in $data.Filters) {
                $field = $filter.PackageMatchField
                $keyword = $filter.RequestMatch.KeyWord

                $filteredManifests = $filteredManifests | Where-Object {
                    switch ($field) {
                        'PackageIdentifier' { $_.PackageIdentifier -like "*$keyword*" }
                        'PackageName' { $_.PackageName -and $_.PackageName -like "*$keyword*" }
                        'Publisher' { $_.Publisher -and $_.Publisher -like "*$keyword*" }
                        default { $true }
                    }
                }
            }
        }

        # Only include manifests that have versions
        $filteredManifests = $filteredManifests | Where-Object { $_.Versions -and $_.Versions.Count -gt 0 }

        # Build results
        $results = @()
        foreach ($manifest in $filteredManifests) {
            $result = @{
                PackageIdentifier = $manifest.PackageIdentifier
                PackageName       = $manifest.PackageName
                Publisher         = $manifest.Publisher
                Versions          = @()
            }
            foreach ($version in $manifest.Versions) {
                $result.Versions += @{ PackageVersion = $version.PackageVersion }
            }
            $results += $result
        }

        Write-PodeJsonResponse -Value @{ Data = $results; ContinuationToken = $null }
    }

    # GET /packageManifests
    Add-PodeRoute -Method Get -Path '/packageManifests/:packageId' -ScriptBlock {
        $ManifestsPath = (Get-PodeState -Name 'ManifestsPath')
        $packageId = $WebEvent.Parameters['packageId']
        if (!$packageId) {
            Write-PodeJsonResponse -Value @{ error = 'packageId is required' } -StatusCode 400
            return
        }

        $version = $WebEvent.Query['Version']

        $manifestFile = Join-Path $ManifestsPath "$packageId.json"
        if (!(Test-Path $manifestFile)) {
            # Return 204 No Content as per winget.pro implementation
            Write-PodeJsonResponse -Value $null -StatusCode 204
            return
        }

        try {
            $manifest = Get-Content -Path $manifestFile -Raw | ConvertFrom-Json

            # Filter by version if specified
            if ($version) {
                $filteredVersions = $manifest.Versions | Where-Object { $_.PackageVersion -eq $version }
                if ($filteredVersions) {
                    $manifest.Versions = $filteredVersions
                }
                else {
                    Write-PodeJsonResponse -Value @{ error = 'Version not found' } -StatusCode 404
                    return
                }
            }

            # Note: Channel filtering not implemented as per basic requirements

            $response = @{
                Data = @{
                    PackageIdentifier = $manifest.PackageIdentifier
                    Versions          = $manifest.Versions
                }
            }
            Write-PodeJsonResponse -Value $response
        }
        catch {
            Write-PodeErrorLog -Exception $_.Exception
            Write-PodeJsonResponse -Value @{ error = 'Invalid manifest' } -StatusCode 500
        }
    }

    # GET /information
    Add-PodeRoute -Method Get -Path '/information' -ScriptBlock {
        $response = @{
            Data = @{
                SourceIdentifier = 'Pode'
                ServerSupportedVersions = @('1.4.0', '1.5.0')
            }
        }
        Write-PodeJsonResponse -Value $response
    }
}
