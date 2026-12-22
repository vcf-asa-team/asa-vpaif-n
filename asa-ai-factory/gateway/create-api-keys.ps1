<#
.SYNOPSIS
  Generate random API keys and create/update the runai-api-keys Secret that the
  runai-api-keys policy (resources/security.yaml) reads. Run against the VKS guest cluster.

.EXAMPLES
  .\create-api-keys.ps1                                   # keys for open-webui and team-a
  .\create-api-keys.ps1 -Names open-webui,alice,bob       # your own key names
  .\create-api-keys.ps1 -Kubeconfig .\runai-asa-kubeconfig.yaml
  .\create-api-keys.ps1 -PrintOnly                        # just print keys, touch nothing

.NOTES
  Re-running REPLACES every key in the Secret. The keys are shown once, here; nothing is
  written to disk. Clients send:  Authorization: Bearer <key>
#>
param(
  [string[]]$Names = @("open-webui", "team-a"),
  [string]$Namespace = "vmware-vks-agentgateway-system",
  [string]$SecretName = "runai-api-keys",
  [string]$Kubeconfig,
  [switch]$PrintOnly
)

$ErrorActionPreference = "Stop"
$Names = @($Names | ForEach-Object { $_ -split "," } | Where-Object { $_ })  # also accepts "a,b" as one string

function New-ApiKey {
  $bytes = New-Object byte[] 20
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $rng.GetBytes($bytes)
  $rng.Dispose()
  "sk-" + (($bytes | ForEach-Object { $_.ToString("x2") }) -join "")
}

$keys = [ordered]@{}
foreach ($n in $Names) { $keys[$n] = New-ApiKey }

if (-not $PrintOnly) {
  $kube = @()
  if ($Kubeconfig) { $kube = @("--kubeconfig", $Kubeconfig) }
  $literals = $keys.GetEnumerator() | ForEach-Object { "--from-literal=$($_.Key)=$($_.Value)" }
  # create --dry-run | apply makes this safe to re-run (creates or replaces the Secret)
  kubectl @kube create secret generic $SecretName -n $Namespace @literals --dry-run=client -o yaml |
    kubectl @kube apply -f -
  if ($LASTEXITCODE -ne 0) { throw "kubectl failed; the Secret was not written" }
  Write-Host "`nSecret $Namespace/$SecretName written."
}

Write-Host "`nKeys (shown once - copy them now):"
$keys.GetEnumerator() | ForEach-Object { Write-Host ("  {0,-12} {1}" -f $_.Key, $_.Value) }
Write-Host "`nUse:  curl.exe -H `"Authorization: Bearer <key>`" http://<gateway-ip>:8080/v1/chat/completions ..."
