#Requires -RunAsAdministrator
<#
Gerencia a vm-lab-abrir (sem rede), o disco de transito inbox.vhdx e o SSD USB (pass-through).

Acoes (-Action):
  Prepare     Fecha a base: remove a ISO das VMs, exige VMs desligadas e cria os checkpoints
              'lab-limpo' (vm-lab) e 'gateway-ok' (vm-gateway) se ainda nao existirem.
  CreateAbrir Cria a vm-lab-abrir (ligada TEMPORARIAMENTE a lab-net, para instalar o Debian).
              Requer -IsoDebian. Instale com IP 10.10.10.3/24, gw 10.10.10.1, DNS 10.2.0.1.
  Seal        Com a vm-lab-abrir desligada: remove a placa de rede, ejeta a ISO e cria o
              checkpoint 'abrir-limpo'. Rode ANTES de conectar o SSD (pass-through impede checkpoint).
  CreateInbox Cria o inbox.vhdx (dinamico, -InboxGB, padrao 100).
  AttachInbox Conecta o inbox a -Vm (vm-lab ou vm-lab-abrir). Recusa se ja estiver em outra VM.
  DetachInbox Desconecta o inbox de quem o estiver usando (VM precisa estar desligada).
  AttachSsd   Pass-through do SSD USB (-DiskNumber) na vm-lab-abrir. Valida USB, nao-sistema, offline.
  DetachSsd   Remove os discos fisicos da vm-lab-abrir (VM desligada).
  Reset       Desconecta inbox e SSD e reverte -Vm ao checkpoint limpo (vm-lab: 'lab-limpo';
              vm-lab-abrir: 'abrir-limpo').

Exemplos:
  .\03-abrir-e-discos.ps1 -Action Prepare
  .\03-abrir-e-discos.ps1 -Action CreateAbrir -IsoDebian 'D:\iso\debian-13.7.0-amd64-netinst.iso'
  .\03-abrir-e-discos.ps1 -Action Seal
  .\03-abrir-e-discos.ps1 -Action AttachInbox -Vm vm-lab
  .\03-abrir-e-discos.ps1 -Action AttachSsd -DiskNumber 2 -SetOffline
  .\03-abrir-e-discos.ps1 -Action Reset -Vm vm-lab
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('Prepare', 'CreateAbrir', 'Seal', 'CreateInbox', 'AttachInbox', 'DetachInbox',
                 'AttachSsd', 'DetachSsd', 'Reset')]
    [string]$Action,
    [string]$IsoDebian,
    [ValidateSet('vm-lab', 'vm-lab-abrir')][string]$Vm,
    [int]$DiskNumber = -1,
    [switch]$SetOffline,
    [int]$InboxGB = 100,
    [string]$VmRoot = 'D:\HyperV'
)

$ErrorActionPreference = 'Stop'
$Abrir = 'vm-lab-abrir'
$InboxPath = Join-Path $VmRoot 'inbox.vhdx'

function Assert-Off($Name) {
    $vm = Get-VM -Name $Name
    if ($vm.State -ne 'Off') { throw "A VM '$Name' precisa estar desligada (estado: $($vm.State))." }
}

# Get-VM sem -Name falha inteiro se alguma VM tiver a configuracao inacessivel (ex.: a VM 'debian' com o E:
# desconectado). Aqui cada VM e lida pelo nome; as que nao abrirem sao avisadas e puladas.
function Get-AllVMsSafe {
    $nomes = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem |
        Where-Object { $_.Name -ne $env:COMPUTERNAME -and $_.Name -match '^[0-9A-Fa-f-]{36}$' } |
        Select-Object -ExpandProperty ElementName
    foreach ($n in $nomes) {
        $v = Get-VM -Name $n -ErrorAction SilentlyContinue
        if ($v) { $v } else { Write-Warning "VM '$n' inacessivel; ignorada nesta verificacao." }
    }
}

function Get-InboxOwner {
    Get-AllVMsSafe | Where-Object {
        $_.HardDrives | Where-Object { $_.Path -eq $InboxPath }
    }
}

function Remove-Inbox($Name) {
    Get-VMHardDiskDrive -VMName $Name | Where-Object Path -eq $InboxPath | Remove-VMHardDiskDrive
}

function Remove-PhysicalDisks($Name) {
    Get-VMHardDiskDrive -VMName $Name | Where-Object { $_.DiskNumber -ne $null } | Remove-VMHardDiskDrive
}

switch ($Action) {

    'Prepare' {
        foreach ($n in 'vm-lab', 'vm-gateway') {
            Assert-Off $n
            Get-VMDvdDrive -VMName $n | Set-VMDvdDrive -Path $null
        }
        if (-not (Get-VMCheckpoint -VMName 'vm-lab' -Name 'lab-limpo' -ErrorAction SilentlyContinue)) {
            Checkpoint-VM -Name 'vm-lab' -SnapshotName 'lab-limpo'
        }
        if (-not (Get-VMCheckpoint -VMName 'vm-gateway' -Name 'gateway-ok' -ErrorAction SilentlyContinue)) {
            Checkpoint-VM -Name 'vm-gateway' -SnapshotName 'gateway-ok'
        }
        Get-VMCheckpoint -VMName 'vm-lab', 'vm-gateway' | Format-Table VMName, Name, CreationTime
        Write-Host 'Lembrete: so faz sentido depois das validacoes dos passos 2 e 3 do README (tunel, kill switch, IPv6, DNS).'
    }

    'CreateAbrir' {
        if (-not $IsoDebian -or -not (Test-Path $IsoDebian)) { throw 'Informe -IsoDebian com um caminho valido.' }
        if (Get-VM -Name $Abrir -ErrorAction SilentlyContinue) { throw "VM '$Abrir' ja existe." }
        if (-not (Get-VMSwitch -Name 'lab-net' -ErrorAction SilentlyContinue)) { throw "Switch 'lab-net' nao existe. Rode 01-create-lab.ps1." }

        $dir = Join-Path $VmRoot $Abrir
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        New-VM -Name $Abrir -Generation 2 -MemoryStartupBytes 4GB `
            -NewVHDPath (Join-Path $dir "$Abrir.vhdx") -NewVHDSizeBytes 40GB `
            -Path $VmRoot -SwitchName 'lab-net' | Out-Null
        Set-VMProcessor -VMName $Abrir -Count 2
        Set-VMMemory -VMName $Abrir -DynamicMemoryEnabled $false
        Set-VM -Name $Abrir -AutomaticCheckpointsEnabled $false -CheckpointType Standard
        Set-VMFirmware -VMName $Abrir -EnableSecureBoot On -SecureBootTemplate 'MicrosoftUEFICertificateAuthority'
        # Por GUID, pois os nomes sao traduzidos no Windows em portugues (Guest Service Interface, KVP, VSS)
        Get-VMIntegrationService -VMName $Abrir |
            Where-Object { $_.Id -match '6C09BB55-D683-4DA0-8931-C9BF705F6480|2A34B1C2-FD73-4043-8A5B-DD2159BC743F|5CED1297-4598-4915-A5FC-AD21BB4D02A4' } |
            Disable-VMIntegrationService
        Set-VMNetworkAdapter -VMName $Abrir -DhcpGuard On -RouterGuard On
        $dvd = Add-VMDvdDrive -VMName $Abrir -Path $IsoDebian -Passthru
        Set-VMFirmware -VMName $Abrir -FirstBootDevice $dvd

        Write-Host "`n'$Abrir' criada com placa na lab-net (TEMPORARIA)."
        Write-Host 'Instale o Debian XFCE (IP 10.10.10.3/24, gw 10.10.10.1, DNS 10.2.0.1) com a vm-gateway ligada.'
        Write-Host 'Desligue a VM e rode -Action Seal.'
    }

    'Seal' {
        Assert-Off $Abrir
        Get-VMDvdDrive -VMName $Abrir | Set-VMDvdDrive -Path $null
        Get-VMNetworkAdapter -VMName $Abrir | Remove-VMNetworkAdapter
        if (Get-VMNetworkAdapter -VMName $Abrir) { throw 'Ainda ha placa de rede na vm-lab-abrir.' }
        if (Get-VMHardDiskDrive -VMName $Abrir | Where-Object { $_.DiskNumber -ne $null }) {
            throw 'Ha disco fisico conectado; remova (DetachSsd) antes de criar o checkpoint.'
        }
        if (Get-VMCheckpoint -VMName $Abrir -Name 'abrir-limpo' -ErrorAction SilentlyContinue) {
            Write-Host "Checkpoint 'abrir-limpo' ja existe; mantido."
        } else {
            Checkpoint-VM -Name $Abrir -SnapshotName 'abrir-limpo'
        }
        Write-Host "'$Abrir' selada: sem rede, checkpoint 'abrir-limpo' criado."
    }

    'CreateInbox' {
        if (Test-Path $InboxPath) { throw "Ja existe: $InboxPath" }
        New-VHD -Path $InboxPath -SizeBytes ($InboxGB * 1GB) -Dynamic | Out-Null
        Write-Host "Criado $InboxPath ($InboxGB GB, dinamico). Formate em ext4 dentro da primeira VM que o usar."
    }

    'AttachInbox' {
        if (-not $Vm) { throw 'Informe -Vm (vm-lab ou vm-lab-abrir).' }
        if (-not (Test-Path $InboxPath)) { throw "Inbox nao existe. Rode -Action CreateInbox." }
        Assert-Off $Vm
        $owner = Get-InboxOwner
        if ($owner) { throw "O inbox ja esta conectado a '$($owner.Name)'. Desconecte antes (DetachInbox)." }
        Add-VMHardDiskDrive -VMName $Vm -Path $InboxPath
        Write-Host "Inbox conectado a $Vm."
    }

    'DetachInbox' {
        foreach ($o in @(Get-InboxOwner)) {
            Assert-Off $o.Name
            Remove-Inbox $o.Name
            Write-Host "Inbox desconectado de $($o.Name)."
        }
    }

    'AttachSsd' {
        if ($DiskNumber -lt 0) { throw 'Informe -DiskNumber (veja Get-Disk).' }
        Assert-Off $Abrir
        $d = Get-Disk -Number $DiskNumber
        if ($d.BusType -ne 'USB') { throw "Disco $DiskNumber nao e USB (BusType=$($d.BusType))." }
        if ($d.IsSystem -or $d.IsBoot) { throw "Disco $DiskNumber e disco de sistema/boot. Abortado." }
        $d | Format-List Number, FriendlyName, BusType, @{n = 'GB'; e = { [int]($_.Size / 1GB) } }, OperationalStatus, PartitionStyle
        if (-not $d.IsOffline) {
            if (-not $SetOffline) { throw "Disco $DiskNumber esta online. Confira os dados acima e repita com -SetOffline." }
            Set-Disk -Number $DiskNumber -IsOffline $true
        }
        # Nunca em duas VMs ao mesmo tempo
        $emUso = Get-AllVMsSafe | Where-Object { $_.Name -ne $Abrir } |
            Where-Object { Get-VMHardDiskDrive -VMName $_.Name | Where-Object DiskNumber -eq $DiskNumber }
        if ($emUso) { throw "Disco $DiskNumber ja esta conectado a '$($emUso.Name)'." }
        Add-VMHardDiskDrive -VMName $Abrir -DiskNumber $DiskNumber
        Write-Host "Disco $DiskNumber conectado a $Abrir por pass-through. Formate (ext4/LUKS) dentro da VM."
    }

    'DetachSsd' {
        Assert-Off $Abrir
        Remove-PhysicalDisks $Abrir
        Write-Host 'Discos fisicos removidos da vm-lab-abrir.'
    }

    'Reset' {
        if (-not $Vm) { throw 'Informe -Vm (vm-lab ou vm-lab-abrir).' }
        Assert-Off $Vm
        $snap = if ($Vm -eq 'vm-lab') { 'lab-limpo' } else { 'abrir-limpo' }
        if (-not (Get-VMCheckpoint -VMName $Vm -Name $snap -ErrorAction SilentlyContinue)) {
            throw "Checkpoint '$snap' nao existe para $Vm."
        }
        Remove-Inbox $Vm
        Remove-PhysicalDisks $Vm
        Restore-VMCheckpoint -VMName $Vm -Name $snap -Confirm:$false
        Write-Host "$Vm revertida para '$snap'."
    }
}
