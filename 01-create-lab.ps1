#Requires -RunAsAdministrator
<#
Cria a infraestrutura do lab isolado no Hyper-V:

  Internet -> host (Proton opcional) -> [wan-nat] -> vm-gateway -> [lab-net] -> vm-lab

  wan-nat : switch Internal + NAT (192.168.50.0/24). Host = 192.168.50.1
  lab-net : switch Private. O host NAO tem placa nessa rede, entao vm-lab nao alcanca o host.
  vm-gateway : 2 placas (wan-nat + lab-net). Faz WireGuard/Proton + kill switch.
  vm-lab     : 1 placa (lab-net). So sai pela vm-gateway.

Uso:
  .\01-create-lab.ps1 -IsoDebian 'D:\iso\debian-netinst.iso'
#>
param(
    [Parameter(Mandatory)][string]$IsoDebian,
    [string]$VmRoot = 'D:\HyperV'
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path $IsoDebian)) { throw "ISO nao encontrada: $IsoDebian" }

# ---------- Switches ----------
if (-not (Get-VMSwitch -Name 'wan-nat' -ErrorAction SilentlyContinue)) {
    New-VMSwitch -Name 'wan-nat' -SwitchType Internal | Out-Null
}
$alias = 'vEthernet (wan-nat)'
if (-not (Get-NetIPAddress -InterfaceAlias $alias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object IPAddress -eq '192.168.50.1')) {
    New-NetIPAddress -InterfaceAlias $alias -IPAddress 192.168.50.1 -PrefixLength 24 | Out-Null
}
if (-not (Get-NetNat -Name 'wan-nat' -ErrorAction SilentlyContinue)) {
    New-NetNat -Name 'wan-nat' -InternalIPInterfaceAddressPrefix 192.168.50.0/24 | Out-Null
}
if (-not (Get-VMSwitch -Name 'lab-net' -ErrorAction SilentlyContinue)) {
    New-VMSwitch -Name 'lab-net' -SwitchType Private | Out-Null
}

# Impede conexoes de entrada vindas da rede wan-nat para o host (ex.: o gateway tentando alcancar o Windows).
# Trafego roteado/NAT para a internet nao e afetado.
if (-not (Get-NetFirewallRule -DisplayName 'lab: bloquear wan-nat -> host' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName 'lab: bloquear wan-nat -> host' -Direction Inbound `
        -InterfaceAlias $alias -Action Block | Out-Null
}

# ---------- VMs ----------
function New-LabVM {
    param($Name, $MemGB, $Cpu, $DiskGB, $FirstSwitch)

    if (Get-VM -Name $Name -ErrorAction SilentlyContinue) { throw "VM '$Name' ja existe." }

    $dir = Join-Path $VmRoot $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    New-VM -Name $Name -Generation 2 -MemoryStartupBytes ($MemGB * 1GB) `
        -NewVHDPath (Join-Path $dir "$Name.vhdx") -NewVHDSizeBytes ($DiskGB * 1GB) `
        -Path $VmRoot -SwitchName $FirstSwitch | Out-Null

    Set-VMProcessor -VMName $Name -Count $Cpu
    Set-VMMemory -VMName $Name -DynamicMemoryEnabled $false
    Set-VM -Name $Name -AutomaticCheckpointsEnabled $false -CheckpointType Standard

    # Secure Boot com o template de CA UEFI (necessario para Linux)
    Set-VMFirmware -VMName $Name -EnableSecureBoot On -SecureBootTemplate 'MicrosoftUEFICertificateAuthority'

    # Servicos de integracao: remove os canais de troca com o host
    # Por GUID, pois os nomes sao traduzidos no Windows em portugues (Guest Service Interface, KVP, VSS)
    Get-VMIntegrationService -VMName $Name |
        Where-Object { $_.Id -match '6C09BB55-D683-4DA0-8931-C9BF705F6480|2A34B1C2-FD73-4043-8A5B-DD2159BC743F|5CED1297-4598-4915-A5FC-AD21BB4D02A4' } |
        Disable-VMIntegrationService

    $dvd = Add-VMDvdDrive -VMName $Name -Path $IsoDebian -Passthru
    Set-VMFirmware -VMName $Name -FirstBootDevice $dvd
}

# vm-gateway: leve, sem interface grafica
New-LabVM -Name 'vm-gateway' -MemGB 1 -Cpu 1 -DiskGB 8 -FirstSwitch 'wan-nat'
Add-VMNetworkAdapter -VMName 'vm-gateway' -SwitchName 'lab-net' -Name 'lab-net'

# vm-lab: desktop XFCE + navegador
New-LabVM -Name 'vm-lab' -MemGB 4 -Cpu 2 -DiskGB 60 -FirstSwitch 'lab-net'
# Impede que a VM se passe por servidor DHCP/roteador na rede do lab
Set-VMNetworkAdapter -VMName 'vm-lab' -DhcpGuard On -RouterGuard On

Write-Host "`nPronto. Proximos passos:"
Write-Host " 1. Instale o Debian na vm-gateway (ver README-lab.md)."
Write-Host " 2. Configure o WireGuard/kill switch com 02-gateway-setup.sh."
Write-Host " 3. So depois instale o Debian na vm-lab."
