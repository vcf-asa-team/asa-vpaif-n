<#
Exchanges a VCF Automation API token (a refresh token) for a short-lived access token and
shows its claims. Use it to find the values the gateway policy needs (iss, aud, groups, roles)
and to test oidc/oidc-test.yaml.

  $env:VCFA_API_TOKEN = "<api token from the VCFA UI>"
  .\oidc\get-token.ps1 -Org <org name>            # org user (provider user: omit -Org)
  .\oidc\get-token.ps1 -TokenUrl https://<vcfa>/<other path>   # if the default path 404s
  .\oidc\get-token.ps1 -Org <org name> -Raw      # prints only the access token

Needs curl.exe (ships with Windows). The issuer has a private certificate, so curl runs with
-k (certificate not verified) - fine for this test, not for production.
Tested: org user path worked (-Org pais): returns a JWT, expires_in 3600. -ClientId is not needed.
#>
param(
  [string]$ClientId,
  [string]$Org,
  [string]$TokenUrl,
  [string]$Host_ = "rp-r170-env3-auto.pse.lab",
  [string]$Issuer = "https://rp-r170-env3-auto.pse.lab/oidc",
  [string]$ApiToken = $env:VCFA_API_TOKEN,
  [switch]$Raw
)
$ErrorActionPreference = "Stop"
if (-not $ApiToken) { throw "Set `$env:VCFA_API_TOKEN or pass -ApiToken" }

function Decode-Jwt([string]$jwt) {
  $p = $jwt.Split(".")
  if ($p.Count -lt 2) { return $null }
  $s = $p[1].Replace("-", "+").Replace("_", "/")
  $s = $s + ("=" * ((4 - $s.Length % 4) % 4))
  [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) | ConvertFrom-Json
}

# VCFA API tokens are exchanged at the VCFA OAuth endpoints, not the OIDC token_endpoint:
#   org user:      https://<vcfa>/oauth/tenant/<org>/token   (tested; /tm/oauth/... is the 9.1 guide variant)
#   provider user: https://<vcfa>/oauth/provider/token
# (one 9.1 guide shows /tm/oauth/tenant/<org>/token; pass -TokenUrl to try another path)
if (-not $TokenUrl) {
  $TokenUrl = if ($Org) { "https://$Host_/oauth/tenant/$Org/token" } else { "https://$Host_/oauth/provider/token" }
}
$args2 = @("-d", "grant_type=refresh_token", "--data-urlencode", "refresh_token=$ApiToken")
if ($ClientId) { $args2 += @("-d", "client_id=$ClientId") }
$resp = curl.exe -sk -X POST $TokenUrl @args2 | ConvertFrom-Json
if (-not $resp.access_token) { Write-Host ($resp | ConvertTo-Json -Depth 5); throw "No access_token returned" }

if ($Raw) { $resp.access_token; return }

Write-Host "Token endpoint: $TokenUrl"
Write-Host "expires_in: $($resp.expires_in) s, token_type: $($resp.token_type)"
Write-Host "API token looks like a JWT: $([bool](Decode-Jwt $ApiToken))"
Write-Host "Access token claims:"
Decode-Jwt $resp.access_token | ConvertTo-Json -Depth 5
Write-Host "`nUse it:  `$t = .\oidc\get-token.ps1 -Org $Org -Raw"
