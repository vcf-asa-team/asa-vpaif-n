<#
Creates a self-signed certificate for the gateway and stores it in the Secret
agentgateway-tls (the one the `https` listener in resources/gateway.yaml uses).
For clusters WITHOUT cert-manager; with cert-manager use tls.yaml instead.

  .\tls\create-self-signed-cert.ps1
  .\tls\create-self-signed-cert.ps1 -GatewayIp 192.168.16.154 -DnsNames gateway.pse.lab

Needs openssl (found on PATH or in Git for Windows) and kubectl. Writes agentgateway.crt to
the current directory: that public certificate is what clients must trust (curl --cacert,
Open WebUI trust store). The private key only goes into the Secret; it is deleted locally.
The certificate is valid only for the IP and DNS names given here, so list every name that
clients will use. Tested: the https listener works with the resulting Secret.
#>
param(
  [string]$GatewayIp = "192.168.16.154",
  [string[]]$DnsNames = @(),
  [string]$Namespace = "vmware-vks-agentgateway-system",
  [string]$Kubeconfig = ".\runai-asa-kubeconfig.yaml",
  [int]$Days = 365
)
$ErrorActionPreference = "Stop"

$openssl = (Get-Command openssl -ErrorAction SilentlyContinue).Source
if (-not $openssl) {
  foreach ($p in "C:\Program Files\Git\usr\bin\openssl.exe", "C:\Program Files\Git\mingw64\bin\openssl.exe") {
    if (Test-Path $p) { $openssl = $p; break }
  }
}
if (-not $openssl) { throw "openssl not found. Install Git for Windows (includes openssl) or add openssl to PATH." }

$names = @("agentgateway-proxy.$Namespace.svc.cluster.local") + $DnsNames
$san = "IP:$GatewayIp," + (($names | ForEach-Object { "DNS:$_" }) -join ",")

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("agw-tls-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
  $key = Join-Path $tmp "tls.key"; $crt = Join-Path $tmp "tls.crt"
  & $openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days $Days `
    -keyout $key -out $crt -subj "/CN=agentgateway-proxy" -addext "subjectAltName=$san"
  if ($LASTEXITCODE -ne 0) { throw "openssl failed (needs OpenSSL 1.1.1+ for -addext)" }

  kubectl create secret tls agentgateway-tls -n $Namespace --cert=$crt --key=$key `
    --dry-run=client -o yaml --kubeconfig $Kubeconfig | kubectl apply -f - --kubeconfig $Kubeconfig
  Copy-Item $crt ".\agentgateway.crt" -Force
  Write-Host "Secret agentgateway-tls applied. SANs: $san"
  Write-Host "Clients trust .\agentgateway.crt, e.g. curl.exe --cacert agentgateway.crt https://${GatewayIp}:8443/v1/models"
} finally {
  Remove-Item -Recurse -Force $tmp
}
