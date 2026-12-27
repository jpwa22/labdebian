# hyperv-lab

Lab isolado no Hyper-V (Windows 11 Pro) para **baixar arquivos de procedência desconhecida sem expor o
host nem o IP real**. A VM que baixa só acessa a internet por uma VPN (WireGuard) que roda em uma VM
gateway com kill switch. Os arquivos são abertos em uma terceira VM, **sem rede nenhuma**.

Não é um ambiente de análise de malware: protege contra arquivos maliciosos comuns, não contra fuga do
hipervisor nem contra dados que você mesmo coloque nas VMs.

## Arquitetura

```
Internet
   │
 host Windows (192.168.50.1)
   │  switch "wan-nat" (Internal + NAT 192.168.50.0/24)
   │
 vm-gateway    eth0 = 192.168.50.2   eth1 = 10.10.10.1   wg0 = túnel VPN
   │  switch "lab-net" (Private: o host NÃO tem placa nessa rede)
   │
 vm-lab        10.10.10.2/24, gw 10.10.10.1, DNS 10.2.0.1   (desktop, baixa os arquivos)

 vm-lab-abrir  sem rede depois de instalada (abre os arquivos)

 inbox.vhdx    disco de trânsito vm-lab → vm-lab-abrir (nunca nas duas ao mesmo tempo)
 SSD USB       storage permanente da vm-lab-abrir, por pass-through (opcional)
```

- A vm-lab só sai pela `wg0`. Se o túnel cair, nada sai pela placa física (kill switch em nftables).
- A vm-lab não alcança o host nem a interface WAN da gateway.
- IPv6 desativado na gateway e na vm-lab.
- Uma regra de firewall no Windows bloqueia conexões de entrada vindas da `wan-nat`.
- VMs Geração 2 com Secure Boot, sem checkpoints automáticos e com os serviços de integração Guest
  Service Interface, KVP e VSS desativados. DhcpGuard/RouterGuard na lab-net.

## Requisitos

- Windows 11 Pro com Hyper-V.
- PowerShell **como administrador** (ou usuário no grupo "Administradores do Hyper-V").
- ISO do Debian netinst (testado com Debian 13 trixie, amd64).
- Um arquivo de configuração WireGuard do seu provedor de VPN (testado com Proton VPN, plataforma
  GNU/Linux).
- Cerca de 110 GB livres para as três VMs, mais o tamanho do inbox.
- **Desligue a VPN do próprio Windows** enquanto usa o lab: ela costuma capturar todo o tráfego do host,
  inclusive o NAT da `wan-nat`, e cria uma VPN dentro da outra (mais lenta e com MTU menor).

## Scripts

| Arquivo | Onde roda | Função |
|---|---|---|
| `01-create-lab.ps1` | host (admin) | Cria os switches `wan-nat`/`lab-net`, o NAT, a regra de firewall e as VMs `vm-gateway` (1 GB, 1 vCPU, 8 GB) e `vm-lab` (4 GB, 2 vCPUs, 60 GB). Reaproveita os switches que já existirem. Parâmetros: `-IsoDebian` (obrigatório), `-VmRoot` (padrão `D:\HyperV`). |
| `02-gateway-setup.sh` | vm-gateway (root) | Rede estática, `ip_forward`, IPv6 desligado, `wg0.conf` (remove DNS e IPv6 do arquivo do provedor), nftables com kill switch, NAT da lab-net pelo túnel e ICMP restrito ao IP da gateway. Uso: `bash 02-gateway-setup.sh /caminho/vpn.conf`. |
| `03-abrir-e-discos.ps1` | host (admin) | Ações `Prepare`, `CreateAbrir`, `Seal`, `CreateInbox`, `AttachInbox`, `DetachInbox`, `AttachSsd`, `DetachSsd`, `Reset` (detalhes no cabeçalho do script). |

Os nomes de VM, IPs e caminhos estão fixos nos scripts. Ajuste-os se o seu ambiente for diferente.

## Montagem

### 1. Switches e VMs

```powershell
.\01-create-lab.ps1 -IsoDebian 'D:\iso\debian-13-amd64-netinst.iso'
```

### 2. vm-gateway

- Instale um Debian mínimo (só **servidor SSH** e **utilitários padrão**). Configure a `eth0` à mão:
  IP `192.168.50.2/24`, gateway `192.168.50.1`, DNS `1.1.1.1` (só para o instalador).
- Copie o `.conf` do provedor e o script para a VM (`scp vpn.conf 02-gateway-setup.sh usuario@192.168.50.2:`).
- Como root (`su -`): `bash /home/usuario/02-gateway-setup.sh /home/usuario/vpn.conf` e `reboot`.
- Valide:
  ```bash
  wg show                                              # handshake recente
  curl -s https://ipinfo.io/ip                         # IP da VPN
  systemctl stop wg-quick@wg0; curl -m5 https://ipinfo.io/ip   # deve FALHAR (kill switch)
  systemctl start wg-quick@wg0
  ```
- Apague o `.conf` do Windows e do home da VM. A cópia usada fica em `/etc/wireguard/wg0.conf` (600).
  **Ele contém a chave privada: nunca o publique nem cole em chats.**

### 3. vm-lab

- Instale o Debian com desktop (ex.: XFCE), com a gateway ligada. IP `10.10.10.2/24`, gw `10.10.10.1`,
  DNS `10.2.0.1` (DNS da Proton dentro do túnel; troque pelo do seu provedor).
- Como root: `apt-get install -y curl` e desative o IPv6:
  ```bash
  printf 'net.ipv6.conf.all.disable_ipv6 = 1\nnet.ipv6.conf.default.disable_ipv6 = 1\n' \
    > /etc/sysctl.d/99-noipv6.conf && sysctl --system
  ```
- Valide: `ping 10.10.10.1` responde; `ping 192.168.50.1` e `ping 192.168.50.2` **falham**;
  `curl -s https://ipinfo.io/ip` mostra o IP da VPN; um teste de vazamento de DNS não mostra o seu provedor.
- **Kill switch visto da vm-lab:** pare o túnel na gateway; `curl -m5 -s https://ipinfo.io/ip` na vm-lab
  deve falhar. Religue.

### 4. Checkpoints limpos

Desligue a vm-lab e depois a gateway, **sem o inbox conectado** (senão ele entra na cadeia de checkpoint):

```powershell
.\03-abrir-e-discos.ps1 -Action Prepare   # ejeta as ISOs, cria 'lab-limpo' e 'gateway-ok'
```

### 5. vm-lab-abrir

```powershell
.\03-abrir-e-discos.ps1 -Action CreateAbrir -IsoDebian 'D:\iso\debian-13-amd64-netinst.iso'
```

Instale o Debian com a gateway ligada (IP `10.10.10.3/24`, gw `10.10.10.1`), instale o que for precisar
(não haverá rede depois), desligue e sele:

```powershell
.\03-abrir-e-discos.ps1 -Action Seal      # remove a placa de rede e a ISO, cria 'abrir-limpo'
```

Para mudar algo depois do Seal: desconecte inbox e SSD, faça a mudança, desligue, apague o checkpoint
(`Remove-VMCheckpoint -VMName vm-lab-abrir -Name abrir-limpo`) e rode o `Seal` de novo.

### 6. Discos

- **Inbox:** `-Action CreateInbox` (100 GB dinâmico). Conecte à vm-lab (`-Action AttachInbox -Vm vm-lab`),
  formate uma vez em ext4 com label (`mkfs.ext4 -L inbox /dev/sdX`, conferindo o disco com `lsblk`) e
  monte pelo label: `mkdir -p /mnt/inbox; mount LABEL=inbox /mnt/inbox`. Os nomes `/dev/sdX` mudam
  entre boots e entre VMs.
- **SSD USB (opcional):** `Get-Disk` para achar o número, depois
  `.\03-abrir-e-discos.ps1 -Action AttachSsd -DiskNumber N -SetOffline`. O script recusa disco que não
  seja USB ou que seja de sistema/boot. Formate dentro da vm-lab-abrir (apaga o conteúdo). Pass-through
  não entra em checkpoint, então reverter a VM não apaga o storage.

## Uso diário

1. Ligue a vm-gateway e confira o túnel (`wg show`, `curl -s https://ipinfo.io/ip`).
2. Ligue a vm-lab com o inbox conectado e baixe os arquivos. Opcional: escaneie com ClamAV antes de
   copiar para o inbox (`clamscan -r -i --max-filesize=2000M --max-scansize=2000M --alert-exceeds-max=yes`).
3. `umount /mnt/inbox`, desligue a vm-lab, `DetachInbox`, `AttachInbox -Vm vm-lab-abrir`.
4. Na vm-lab-abrir, copie para o storage e abra os arquivos lá.
5. Ao terminar, desligue tudo e volte aos checkpoints limpos:
   ```powershell
   .\03-abrir-e-discos.ps1 -Action Reset -Vm vm-lab
   .\03-abrir-e-discos.ps1 -Action Reset -Vm vm-lab-abrir
   ```

Arquivos `.exe`/`.msi`: use o **Windows Sandbox** com `<Networking>Disable</Networking>` no `.wsb`.

## Regras de isolamento

- vm-lab e vm-lab-abrir nunca em switch External; vm-lab-abrir sem placa de rede.
- Sem pastas compartilhadas, área de transferência ou sessão avançada.
- Sem contas pessoais, chaves SSH ou tokens nas VMs do lab.
- Teste o kill switch depois de qualquer mudança na gateway.
- Nunca desligue uma VM à força com o inbox montado (corrompe o ext4). Nunca monte o inbox no Windows.

## Problemas conhecidos

1. **`/etc/network/interfaces` duplicado** pelo instalador: o script 02 deixa ali só o loopback e o include.
2. **IPv6 no `.conf` do provedor** faz o `wg-quick` falhar com o IPv6 desativado: o script 02 remove o
   endereço IPv6 e a rota `::/0`.
3. **Sem `sudo`** quando se define senha de root no instalador: use `su -`.
4. **Senha esquecida por layout de teclado** (instalador, GRUB e console divergem): use senhas só com
   letras e números. Recuperação pelo GRUB com `init=/bin/bash`, `mount -o remount,rw /`, `passwd`.
5. **Nomes dos serviços de integração** variam com o idioma do Windows: os scripts filtram por GUID.
6. **`Get-VM` sem `-Name` falha** se alguma VM registrada estiver com o disco desconectado: o script 03
   lê cada VM pelo nome e pula a inacessível.
7. VHDX dinâmico não encolhe sozinho: `fstrim -av` na VM e `Optimize-VHD -Path ... -Mode Full` no host,
   com a VM desligada.
