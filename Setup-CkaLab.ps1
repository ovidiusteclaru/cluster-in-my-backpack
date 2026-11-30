<#
.SYNOPSIS
    Rebuilds a 3-node Ubuntu CKA lab (cp, w1, w2) on Windows with Multipass + Hyper-V.

.DESCRIPTION
    Every run DELETES the existing cp/w1/w2 VMs and creates fresh ones. All in-guest
    setup happens through cloud-init on first boot:
      - 2nd NIC on internal switch 'cka-lab' with static IPs (survive restarts)
      - /etc/hosts entries for all nodes
      - Windows -> nodes and cp -> workers passwordless SSH
      - git clone https://github.com/sandervanvugt/cka, then setup-container.sh
        and setup-kubetools.sh
      - kubelet --node-ip pinned to the static IP
    kubeadm init/join is left to you. Guest log: /var/log/cka-provision.log

.EXAMPLE
    # Relaunches itself elevated (UAC prompt) if needed:
    powershell -ExecutionPolicy Bypass -File C:\dev\playground\cka\Setup-CkaLab.ps1

.EXAMPLE
    # Only delete the VMs:
    .\Setup-CkaLab.ps1 -Destroy
#>

[CmdletBinding()]
param(
    [string]   $Image      = "26.04",
    [string[]] $Nodes      = @("cp", "w1", "w2"),
    [string]   $ControlPlane = "cp",
    [int]      $Cpus       = 2,
    [string]   $CpMemory   = "4G",
    [string]   $WorkerMemory = "2G",
    [string]   $Disk       = "20G",
    [string]   $KeyPath    = "$env:USERPROFILE\.ssh\cka_lab",
    [string]   $WorkDir    = "C:\dev\playground\cka",
    [string]   $LabSwitch  = "cka-lab",
    [string]   $LabNetPrefix = "192.168.77",
    [switch]   $Destroy
)

$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Write-Step { param([string]$Message) Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Info { param([string]$Message) Write-Host "    $Message" -ForegroundColor DarkGray }

function Refresh-Path {
    $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
                [System.Environment]::GetEnvironmentVariable("Path", "User")
}

function Test-Multipass {
    if (Get-Command multipass -ErrorAction SilentlyContinue) { return $true }
    Refresh-Path
    return [bool](Get-Command multipass -ErrorAction SilentlyContinue)
}

# Raw command line via Start-Process: PS 5.1 drops empty '' args to native exes.
function New-SshKey {
    param([string]$Path, [string]$Comment)
    $p = Start-Process ssh-keygen -NoNewWindow -Wait -PassThru `
        -ArgumentList "-q -t ed25519 -C $Comment -f `"$Path`" -N `"`""
    if ($p.ExitCode -ne 0 -or -not (Test-Path "$Path.pub")) {
        throw "ssh-keygen failed for $Path (exit $($p.ExitCode))"
    }
}

# PS 5.1 turns native stderr into terminating errors when EAP is Stop.
function Invoke-Native {
    param([scriptblock]$Command)
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { & $Command 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $old }
}

function Format-Indented {
    param([string]$Text, [int]$Spaces)
    $pad = ' ' * $Spaces
    (($Text -replace "`r`n", "`n").TrimEnd("`n") -split "`n" | ForEach-Object { $pad + $_ }) -join "`n"
}

function Remove-LabVms {
    $existing = @((multipass list --format json | ConvertFrom-Json).list.name)
    $toDelete = @($Nodes | Where-Object { $existing -contains $_ })
    if ($toDelete.Count -eq 0) { Write-Info "No existing lab VMs"; return }
    Invoke-Native { multipass delete --purge @toDelete } | ForEach-Object { Write-Info $_ }
    Write-Info "Deleted: $($toDelete -join ', ')"
}

# ---------------------------------------------------------------------------
# 0. Ensure Multipass is installed and on PATH
# ---------------------------------------------------------------------------
Write-Step "Checking Multipass"
if (-not (Test-Multipass)) {
    Write-Info "Multipass not found on PATH. Attempting install via winget..."
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw "winget is not available. Install Multipass manually from https://multipass.run/download/windows and re-run this script."
    }
    winget install --id Canonical.Multipass -e --source winget --accept-source-agreements --accept-package-agreements
    Refresh-Path
    if (-not (Test-Multipass)) {
        $default = "C:\Program Files\Multipass\bin"
        if (Test-Path (Join-Path $default "multipass.exe")) {
            $env:Path += ";$default"
        }
    }
    if (-not (Test-Multipass)) {
        throw "Multipass installed but not on PATH. Close this window, open a NEW PowerShell, and re-run the script."
    }
}
multipass version

# Use the Hyper-V driver (Windows 11 Pro/Enterprise).
Write-Step "Ensuring Hyper-V driver"
try {
    $driver = (multipass get local.driver) 2>$null
    if ($driver -ne "hyperv") {
        multipass set local.driver=hyperv
        Write-Info "Set local.driver=hyperv"
    } else {
        Write-Info "Driver already set to hyperv"
    }
} catch {
    Write-Info "Could not read/set driver (needs elevation the first time). Continuing..."
}

# ---------------------------------------------------------------------------
# Teardown path
# ---------------------------------------------------------------------------
if ($Destroy) {
    Write-Step "Destroying lab VMs: $($Nodes -join ', ')"
    Remove-LabVms
    Write-Info "Done. (SSH keys and switch '$LabSwitch' were left in place.)"
    return
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "`nNot elevated - relaunching as Administrator in a new window (accept the UAC prompt)..." -ForegroundColor Yellow
    $cmd = "& '$PSCommandPath'"
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($kv.Value -is [switch]) { if ($kv.Value) { $cmd += " -$($kv.Key)" } }
        else { $cmd += " -$($kv.Key) " + ((@($kv.Value) | ForEach-Object { "'$_'" }) -join ',') }
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Start-Process (Get-Process -Id $PID).Path -Verb RunAs `
        -ArgumentList "-NoProfile -NoExit -ExecutionPolicy Bypass -EncodedCommand $encoded"
    return
}

$logDir = Join-Path $WorkDir "logs"
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ("Setup-CkaLab-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $logFile | Out-Null
Write-Info "Logging to $logFile"
Write-Info "User: $env:USERNAME  Profile: $env:USERPROFILE  PS: $($PSVersionTable.PSVersion)  Key: $KeyPath"

$ips  = @{}
$macs = @{}
for ($i = 0; $i -lt $Nodes.Count; $i++) {
    $ips[$Nodes[$i]]  = "$LabNetPrefix.$(10 + $i)"
    $macs[$Nodes[$i]] = "52:54:00:77:00:{0:x2}" -f (0x10 + $i)
}
$workers = @($Nodes | Where-Object { $_ -ne $ControlPlane })

# ---------------------------------------------------------------------------
# 1. Delete existing VMs
# ---------------------------------------------------------------------------
Write-Step "Deleting existing lab VMs"
Remove-LabVms

# ---------------------------------------------------------------------------
# 2. Host networking
# ---------------------------------------------------------------------------
Write-Step "Ensuring switch '$LabSwitch' ($LabNetPrefix.0/24)"
if (-not (Get-VMSwitch -Name $LabSwitch -ErrorAction SilentlyContinue)) {
    New-VMSwitch -Name $LabSwitch -SwitchType Internal | Out-Null
    Write-Info "Created internal switch '$LabSwitch'"
}
$hostIp = "$LabNetPrefix.1"
if (-not (Get-NetIPAddress -IPAddress $hostIp -ErrorAction SilentlyContinue)) {
    New-NetIPAddress -IPAddress $hostIp -PrefixLength 24 -InterfaceAlias "vEthernet ($LabSwitch)" | Out-Null
}
Write-Info "Host IP $hostIp on vEthernet ($LabSwitch)"
# Recreated VMs reuse the IPs with new MACs; stale ARP entries make them unreachable from Windows.
Get-NetNeighbor -IPAddress @($ips.Values) -ErrorAction SilentlyContinue |
    Remove-NetNeighbor -Confirm:$false -ErrorAction SilentlyContinue

# Stale <vm>.mshome.net records from deleted VMs make multipass hang on the new ones.
$ics = "$env:SystemRoot\System32\drivers\etc\hosts.ics"
if (Test-Path $ics) {
    $pattern = '\s(' + (($Nodes | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\.mshome\.net\b'
    $lines = @(Get-Content $ics)
    $kept  = @($lines | Where-Object { $_ -notmatch $pattern })
    if ($kept.Count -ne $lines.Count) {
        try {
            Set-Content -Path $ics -Value $kept -Encoding ascii
            ipconfig /flushdns | Out-Null
            Write-Info "Removed $($lines.Count - $kept.Count) stale mshome.net record(s) from hosts.ics"
        } catch {
            Write-Info "Could not clean hosts.ics ($($_.Exception.Message)) - continuing"
        }
    }
}

# ---------------------------------------------------------------------------
# 3. SSH keys
# ---------------------------------------------------------------------------
Write-Step "Preparing SSH keys"
New-Item -ItemType Directory -Force -Path (Split-Path $KeyPath) | Out-Null
if (-not (Test-Path "$KeyPath") -or -not (Test-Path "$KeyPath.pub")) {
    Remove-Item "$KeyPath", "$KeyPath.pub" -Force -ErrorAction SilentlyContinue
    New-SshKey -Path $KeyPath -Comment "cka-lab"
    Write-Info "Created key: $KeyPath"
} else {
    Write-Info "Key already exists: $KeyPath"
}
$winPub = (Get-Content "$KeyPath.pub" -Raw).Trim()

$tmpDir = Join-Path $env:TEMP "cka-lab-$PID"
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
$cpKey = Join-Path $tmpDir "cp_id_ed25519"
New-SshKey -Path $cpKey -Comment "cp-internal"
$cpPub  = (Get-Content "$cpKey.pub" -Raw).Trim()
$cpPriv = (Get-Content $cpKey -Raw) -replace "`r`n", "`n"
Write-Info "Generated fresh cp -> workers key"

# ---------------------------------------------------------------------------
# 4. Per-node cloud-init
# ---------------------------------------------------------------------------
Write-Step "Writing cloud-init files"
$hostsBlock = ($Nodes | ForEach-Object { "$($ips[$_]) $_" }) -join "`n"

# Brings the static NIC up now (netplan apply would re-DHCP eth0); netplan file covers reboots.
$provisionTpl = @'
#!/bin/bash
set -x
IF=$(ip -o link | awk -v m="__MAC__" 'tolower($0) ~ m {sub(":", "", $2); print $2}')
ip link set "$IF" up
ip addr replace __IP__/24 dev "$IF"
sed -i '/^127\.0\.1\.1 /d' /etc/hosts
cat >> /etc/hosts <<'EOF'
__HOSTS__
EOF
sudo -iu ubuntu bash -c 'git clone https://github.com/sandervanvugt/cka ~/cka && cd ~/cka && bash ./setup-container.sh; cd ~/cka && bash ./setup-kubetools.sh'
# Newer kubeadm packages no longer pull in cri-tools.
apt-get install -y cri-tools && crictl config --set runtime-endpoint=unix:///run/containerd/containerd.sock
echo "KUBELET_EXTRA_ARGS=--node-ip=__IP__" > /etc/default/kubelet
if systemctl is-active --quiet containerd && command -v kubeadm >/dev/null; then
  touch /var/lib/cka-setup.done
fi
'@

$ciFiles = @{}
foreach ($n in $Nodes) {
    $netplan = "network:`n  version: 2`n  ethernets:`n    cka0:`n      match:`n        macaddress: `"$($macs[$n])`"`n      addresses: [$($ips[$n])/24]"
    $provision = ($provisionTpl -replace "`r`n", "`n").Replace('__MAC__', $macs[$n]).Replace('__IP__', $ips[$n]).Replace('__HOSTS__', $hostsBlock)

    $ci = @(
        '#cloud-config'
        'ssh_authorized_keys:'
        "  - $winPub"
        "  - $cpPub"
        'write_files:'
        '  - path: /etc/netplan/60-cka-lab.yaml'
        "    permissions: '0600'"
        '    content: |'
        (Format-Indented $netplan 6)
        '  - path: /etc/apt/apt.conf.d/99-lock-timeout'
        '    content: |'
        '      DPkg::Lock::Timeout "600";'
        '  - path: /usr/local/sbin/cka-provision'
        "    permissions: '0755'"
        '    content: |'
        (Format-Indented $provision 6)
    )
    if ($n -eq $ControlPlane) {
        $ci += @(
            '  - path: /home/ubuntu/.ssh/id_ed25519'
            "    permissions: '0600'"
            '    owner: ubuntu:ubuntu'
            '    defer: true'
            '    content: |'
            (Format-Indented $cpPriv 6)
        )
    }
    $ci += @(
        'runcmd:'
        '  - [bash, -c, "/usr/local/sbin/cka-provision > /var/log/cka-provision.log 2>&1"]'
    )
    $ciFiles[$n] = Join-Path $tmpDir "cloud-init-$n.yaml"
    [IO.File]::WriteAllText($ciFiles[$n], (($ci -join "`n") + "`n"))
    Write-Info "$n -> $($ips[$n]) (mac $($macs[$n]))"
}

# ---------------------------------------------------------------------------
# 5. Launch VMs (in parallel)
# ---------------------------------------------------------------------------
Write-Step "Launching $($Nodes -join ', ') on Ubuntu $Image (container + kube tools install takes ~5-15 min)"
$jobs = foreach ($n in $Nodes) {
    $mem = if ($n -eq $ControlPlane) { $CpMemory } else { $WorkerMemory }
    Start-Job -Name "cka-$n" -ArgumentList $Image, $n, $Cpus, $mem, $Disk, $ciFiles[$n], $LabSwitch, $macs[$n] -ScriptBlock {
        param($Image, $n, $Cpus, $mem, $Disk, $ci, $sw, $mac)
        $out = multipass launch $Image --name $n --cpus $Cpus --memory $mem --disk $Disk `
            --cloud-init $ci --network "name=$sw,mode=manual,mac=$mac" --timeout 1800 2>&1
        [pscustomobject]@{ Node = $n; Exit = $LASTEXITCODE; Output = ($out | Out-String) }
    }
}
# multipass launch can keep waiting after cloud-init is done, so poll the nodes directly.
$sshArgs = @('-n', '-i', $KeyPath, '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=no',
             '-o', 'UserKnownHostsFile=NUL', '-o', 'ConnectTimeout=5', '-o', 'LogLevel=ERROR',
             '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=2')
$ready = @{}
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($ready.Count -lt $Nodes.Count -and $sw.Elapsed.TotalMinutes -lt 30) {
    Start-Sleep -Seconds 30
    Write-Info ("[{0:mm\:ss}] polling nodes (multipass launch jobs: {1})" -f $sw.Elapsed,
        (($jobs | ForEach-Object { "$($_.Name -replace '^cka-')=$($_.State)" }) -join ' '))
    foreach ($n in $Nodes | Where-Object { -not $ready[$_] }) {
        Write-Info "  $n ($($ips[$n])): checking..."
        $out = @(Invoke-Native { ssh @sshArgs "ubuntu@$($ips[$n])" 'test -f /var/lib/cka-setup.done && echo READY || { cloud-init status 2>&1 | head -n 1; sudo tail -n 1 /var/log/cka-provision.log 2>&1 | cut -c1-90; }' })
        $code = $LASTEXITCODE
        if ("$out" -match 'READY') {
            $ready[$n] = $true
            Write-Info "  $n ($($ips[$n])): READY"
        } else {
            $msg = if ($out.Count) { $out -join ' | ' } else { '(no output)' }
            Write-Info "  $n ($($ips[$n])): not ready, ssh exit $code - $msg"
        }
    }
    if (@($jobs | Where-Object State -eq 'Running').Count -eq 0) { Write-Info "All multipass launch jobs ended"; break }
}
if ($ready.Count -lt $Nodes.Count) {
    Write-Host "    Gave up waiting after $([int]$sw.Elapsed.TotalMinutes) min; not ready: $(($Nodes | Where-Object { -not $ready[$_] }) -join ', ')" -ForegroundColor Yellow
}
foreach ($r in ($jobs | Where-Object State -ne 'Running' | Receive-Job)) {
    if ($r.Exit -ne 0 -and -not $ready[$r.Node]) {
        Write-Host "    $($r.Node) launch reported exit $($r.Exit):" -ForegroundColor Yellow
        ($r.Output -split "`r?`n" | Where-Object { $_ -match '\w' } | Select-Object -Last 3) | ForEach-Object { Write-Info $_ }
    }
}
$jobs | Stop-Job -ErrorAction SilentlyContinue
$jobs | Remove-Job -Force
Remove-Item $tmpDir -Recurse -Force

# ---------------------------------------------------------------------------
# 6. Windows ~/.ssh/config aliases (static IPs)
# ---------------------------------------------------------------------------
Write-Step "Writing SSH host aliases to ~/.ssh/config"
# Fresh VMs have new host keys.
foreach ($n in $Nodes) {
    Invoke-Native { ssh-keygen -R $n } | Out-Null
    Invoke-Native { ssh-keygen -R $ips[$n] } | Out-Null
}
$sshConfig = "$env:USERPROFILE\.ssh\config"
$idFile    = ($KeyPath -replace [regex]::Escape($env:USERPROFILE), '~') -replace '\\', '/'
if (Test-Path $sshConfig) {
    # Strip any previous block this script wrote.
    $content = Get-Content $sshConfig -Raw
    $content = [regex]::Replace($content, "(?s)# >>> cka-lab >>>.*?# <<< cka-lab <<<\r?\n?", "")
    Set-Content -Encoding ascii $sshConfig $content
}
$block = "# >>> cka-lab >>>`n"
foreach ($n in $Nodes) {
    $block += "Host $n`n  HostName $($ips[$n])`n  User ubuntu`n  IdentityFile $idFile`n  StrictHostKeyChecking accept-new`n"
}
$block += "# <<< cka-lab <<<`n"
Add-Content -Encoding ascii $sshConfig $block
Write-Info "You can now: ssh $ControlPlane"

# ---------------------------------------------------------------------------
# 7. Verify
# ---------------------------------------------------------------------------
Write-Step "Verifying nodes"
$allOk = $true
foreach ($n in $Nodes) {
    $out = Invoke-Native { ssh -o BatchMode=yes -o ConnectTimeout=15 $n 'test -f /var/lib/cka-setup.done && echo READY $(kubeadm version -o short)' }
    if ("$out" -match 'READY') {
        Write-Info ("{0,-4} {1,-15} {2}" -f $n, $ips[$n], ("$out" -replace '.*READY\s*', 'ok, kubeadm '))
    } else {
        $allOk = $false
        Write-Host ("    {0,-4} {1,-15} NOT READY - see /var/log/cka-provision.log on the node" -f $n, $ips[$n]) -ForegroundColor Yellow
    }
}
$check = 'for h in {0}; do ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 $h hostname; done' -f ($workers -join ' ')
$reached = @(Invoke-Native { ssh -o BatchMode=yes $ControlPlane $check } | Where-Object { $workers -contains "$_".Trim() })
if ($reached.Count -eq $workers.Count) {
    Write-Info "$ControlPlane -> $($workers -join ', ') SSH ok"
} else {
    $allOk = $false
    Write-Host "    $ControlPlane -> workers SSH FAILED (reached: $($reached -join ', '))" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
if (-not $allOk) { throw 'Node verification failed; skipping control-plane initialization.' }

Write-Step "Initializing Kubernetes and installing tools on $ControlPlane"
$cpSetup = @'
#!/bin/bash
set -euo pipefail
echo '==> Cloning cluster-in-my-backpack into home directory'
git clone https://github.com/ovidiusteclaru/cluster-in-my-backpack.git ~/cluster-in-my-backpack
echo '==> kubeadm init'
sudo kubeadm init --apiserver-advertise-address=__CP_IP__ --pod-network-cidr=10.244.0.0/16
echo '==> Configuring kubeconfig on all nodes'
mkdir -p ~/.kube
chmod 700 ~/.kube
sudo cp /etc/kubernetes/admin.conf ~/.kube/config
sudo chown "$(id -u):$(id -g)" ~/.kube/config
chmod 600 ~/.kube/config
for worker in __WORKERS__; do
    ssh -n -o BatchMode=yes "$worker" 'mkdir -p ~/.kube && chmod 700 ~/.kube'
    scp ~/.kube/config "$worker":.kube/config
    ssh -n -o BatchMode=yes "$worker" 'chmod 600 ~/.kube/config'
done
echo '==> Enabling bash completion'
sudo apt-get install -y bash-completion
completion='source <(kubectl completion bash)'
grep -qxF "$completion" ~/.bashrc || printf '%s\n' "$completion" >> ~/.bashrc
source <(kubectl completion bash)
echo '==> Installing Calico'
curl -fLsS https://docs.projectcalico.org/manifests/calico.yaml -o ~/calico.yaml
kubectl apply --dry-run=client -f ~/calico.yaml -o json > ~/calico.json
python3 - <<'PY'
import json
from pathlib import Path
path = Path.home() / 'calico.json'
manifest = json.loads(path.read_text())
for item in manifest.get('items', [manifest]):
    if item.get('kind') == 'DaemonSet' and item['metadata']['name'] == 'calico-node':
        for container in item['spec']['template']['spec']['containers']:
            if container['name'] == 'calico-node':
                overrides = {'CALICO_IPV4POOL_CIDR': '10.244.0.0/16',
                             'IP_AUTODETECTION_METHOD': 'cidr=__LAB_PREFIX__.0/24'}
                env = container.setdefault('env', [])
                env[:] = [entry for entry in env if entry['name'] not in overrides]
                env.extend({'name': name, 'value': value} for name, value in overrides.items())
path.write_text(json.dumps(manifest))
PY
kubectl apply -f ~/calico.json
echo '==> Joining workers to the cluster'
join_command=$(sudo kubeadm token create --print-join-command)
for worker in __WORKERS__; do
    echo "Joining $worker"
    ssh -n -o BatchMode=yes "$worker" "sudo $join_command"
done
unset join_command
kubectl get nodes
echo '==> Installing k9s'
curl -fLsS https://webinstall.dev/k9s -o ~/install-k9s.sh
bash ~/install-k9s.sh
set +u
source ~/.bashrc
for worker in __WORKERS__; do
    echo "==> Installing k9s on $worker"
    ssh -o BatchMode=yes "$worker" 'bash -s' <<'WORKER'
set -eo pipefail
curl -fLsS https://webinstall.dev/k9s -o ~/install-k9s.sh
bash ~/install-k9s.sh
source ~/.bashrc
WORKER
done
echo '==> Installing Helm and k6 operator'
if ! command -v helm >/dev/null; then
    curl -fLsS https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 -o ~/install-helm.sh
    bash ~/install-helm.sh
fi
echo '==> Installing ingress-nginx'
helm upgrade --install ingress-nginx ingress-nginx \
    --repo https://kubernetes.github.io/ingress-nginx \
    --namespace ingress-nginx --create-namespace \
    --set controller.containerSecurityContext.appArmorProfile.type=Unconfined \
    --set controller.hostPort.enabled=true \
    --set controller.service.type=NodePort \
    --set controller.kind=DaemonSet \
    --set 'controller.tolerations[0].key=node-role.kubernetes.io/control-plane' \
    --set 'controller.tolerations[0].operator=Exists' \
    --set 'controller.tolerations[0].effect=NoSchedule'
helm repo add grafana https://grafana.github.io/helm-charts --force-update
helm repo update
kubectl delete namespace k6-operator-system --ignore-not-found --wait=true --timeout=120s
helm install k6-operator grafana/k6-operator \
    --namespace k6-operator-system --create-namespace --set namespace.create=false
echo '==> Checking k6 operator (pods may still be starting)'
kubectl get pods -n k6-operator-system
kubectl get crd testruns.k6.io
echo '==> Installing Metrics Server'
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system patch deploy metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
echo '==> Checking node metrics'
metrics_ready=false
for attempt in {1..6}; do
    if kubectl top nodes; then
        metrics_ready=true
        break
    fi
    sleep 10
done
if [ "$metrics_ready" = false ]; then
    echo 'Metrics not available yet; retry kubectl top nodes after Metrics Server is Running.'
    kubectl get pods -n kube-system -l k8s-app=metrics-server
fi
echo '==> Control plane and workers configured'
'@
$cpSetup = $cpSetup.Replace('__CP_IP__', $ips[$ControlPlane]).Replace('__WORKERS__', ($workers -join ' ')).Replace('__LAB_PREFIX__', $LabNetPrefix)
$cpSetupPath = Join-Path $WorkDir 'setup-control-plane.sh'
[IO.File]::WriteAllText($cpSetupPath, (($cpSetup -replace "`r`n", "`n") + "`n"))
scp $cpSetupPath "${ControlPlane}:/home/ubuntu/setup-control-plane.sh"
if ($LASTEXITCODE -ne 0) { throw 'Failed to transfer control-plane setup script.' }
ssh -n -o BatchMode=yes $ControlPlane 'bash /home/ubuntu/setup-control-plane.sh'
if ($LASTEXITCODE -ne 0) { throw 'Control-plane setup failed; see the command output above.' }

Write-Step $(if ($allOk) { "Lab ready" } else { "Lab finished with problems (see above)" })
Write-Host ""
foreach ($n in $Nodes) { Write-Host ("  {0,-4} {1}" -f $n, $ips[$n]) }
Write-Host ""
Write-Host "Connect: ssh $ControlPlane   (from ${ControlPlane}: ssh $($workers[0]))" -ForegroundColor Green
Write-Host ""
Write-Host "Static IPs survive VM/host restarts; kubelet --node-ip is already pinned to them." -ForegroundColor Yellow
Write-Host "Control plane initialized and workers joined." -ForegroundColor Yellow
Write-Host "Log: $logFile" -ForegroundColor DarkGray
Stop-Transcript | Out-Null
