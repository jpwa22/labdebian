#!/usr/bin/env bash
# Configura a vm-gateway (Debian): WireGuard (Proton) + NAT + kill switch via nftables.
#
# Antes de rodar:
#   - Copie o arquivo .conf baixado da Proton (Account > Downloads > WireGuard configuration)
#     para a VM, ex.: /root/proton.conf  (vale Platform = GNU/Linux)
#   - Confirme os nomes das interfaces com `ip -br a` e ajuste WAN_IF / LAB_IF abaixo.
#
# Uso (como root):  ./02-gateway-setup.sh /root/proton.conf
set -euo pipefail

WG_CONF_SRC="${1:?Informe o caminho do .conf da Proton}"
WAN_IF="eth0"            # placa na rede wan-nat  (192.168.50.2)
LAB_IF="eth1"            # placa na rede lab-net  (10.10.10.1)
WAN_IP="192.168.50.2/24"
WAN_GW="192.168.50.1"
LAB_IP="10.10.10.1/24"
HOST_IP="192.168.50.1"   # o Windows, usado so para SSH de administracao
LAB_NET="10.10.10.0/24"

[[ $EUID -eq 0 ]] || { echo "Rode como root."; exit 1; }
for i in "$WAN_IF" "$LAB_IF"; do
    ip link show "$i" >/dev/null 2>&1 || { echo "Interface $i nao existe. Veja 'ip -br link' e ajuste WAN_IF/LAB_IF."; ip -br link; exit 1; }
done
ip -br addr show "$WAN_IF" | grep -q '192.168.50.2/' || { echo "$WAN_IF nao tem 192.168.50.2: confira qual placa e a wan-nat."; ip -br addr; exit 1; }

# Pacotes (precisa de internet, ainda sem kill switch)
apt-get update
apt-get install -y wireguard-tools nftables curl

# ---------- Rede ----------
cat > /etc/network/interfaces.d/lab <<EOF
auto ${WAN_IF}
iface ${WAN_IF} inet static
    address ${WAN_IP}
    gateway ${WAN_GW}

auto ${LAB_IF}
iface ${LAB_IF} inet static
    address ${LAB_IP}
EOF

# O instalador grava a eth0 tambem em /etc/network/interfaces (duplicaria a config acima).
# Deixa ali so o loopback e o include.
cp -n /etc/network/interfaces /etc/network/interfaces.orig 2>/dev/null || true
cat > /etc/network/interfaces <<EOF
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback
EOF

cat > /etc/sysctl.d/99-gateway.conf <<EOF
net.ipv4.ip_forward = 1
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
EOF
sysctl --system >/dev/null

# ---------- WireGuard ----------
install -d -m 700 /etc/wireguard
install -m 600 "$WG_CONF_SRC" /etc/wireguard/wg0.conf
# Sem resolvconf: removemos DNS= e fixamos o DNS da Proton (acessivel pelo tunel)
sed -i '/^DNS/d' /etc/wireguard/wg0.conf
# IPv6 esta desativado nesta VM: remove o endereco e a rota IPv6 do .conf (senao o wg-quick falha)
sed -i -E '/^Address/ s/, *[0-9a-fA-F:]+\/128//; /^AllowedIPs/ s/, *::\/0//' /etc/wireguard/wg0.conf
echo "nameserver 10.2.0.1" > /etc/resolv.conf

ENDPOINT_IP=$(awk -F'[ =:]+' '/^Endpoint/ {print $2}' /etc/wireguard/wg0.conf)
ENDPOINT_PORT=$(awk -F'[ =:]+' '/^Endpoint/ {print $3}' /etc/wireguard/wg0.conf)
[[ -n "$ENDPOINT_IP" && -n "$ENDPOINT_PORT" ]] || { echo "Endpoint nao encontrado no .conf"; exit 1; }

# ---------- Firewall / kill switch ----------
cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
flush ruleset

table inet filter {
    chain input {
        type filter hook input priority 0; policy drop;
        iif lo accept
        ct state established,related accept
        # SSH de administracao somente a partir do host Windows
        iifname "${WAN_IF}" ip saddr ${HOST_IP} tcp dport 22 accept
        # ping vindo do lab (diagnostico), somente para o IP da gateway na lab-net
        iifname "${LAB_IF}" ip daddr ${LAB_IP%/*} icmp type echo-request accept
    }

    chain forward {
        type filter hook forward priority 0; policy drop;
        ct state established,related accept
        # MSS ajustado ao MTU do tunel
        oifname "wg0" tcp flags syn tcp option maxseg size set rt mtu
        # O lab so pode sair pelo tunel. Nunca por ${WAN_IF}.
        iifname "${LAB_IF}" oifname "wg0" accept
    }

    chain output {
        type filter hook output priority 0; policy drop;
        oif lo accept
        ct state established,related accept
        oifname "wg0" accept
        # Unica saida permitida fora do tunel: handshake WireGuard ate o servidor da Proton
        oifname "${WAN_IF}" ip daddr ${ENDPOINT_IP} udp dport ${ENDPOINT_PORT} accept
    }
}

table ip nat {
    chain postrouting {
        type nat hook postrouting priority 100;
        oifname "wg0" ip saddr ${LAB_NET} masquerade
    }
}
EOF

systemctl enable nftables
systemctl enable wg-quick@wg0

echo
echo "Configuracao gravada. Reinicie a VM (reboot) para aplicar rede, firewall e tunel."
echo "Depois do reboot, teste:"
echo "  wg show                       # deve mostrar handshake recente"
echo "  curl -s https://ipinfo.io/ip  # deve mostrar o IP da Proton"
echo "  systemctl stop wg-quick@wg0 ; curl -m5 https://ipinfo.io/ip   # deve FALHAR (kill switch)"
echo "  systemctl start wg-quick@wg0"
