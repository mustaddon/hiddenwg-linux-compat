#!/bin/bash

# Secure WireGuard server installer
# https://github.com/mustaddon/hiddenwg-linux-compat
# Based on https://github.com/angristan/wireguard-install

RED='\033[0;31m'
ORANGE='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m'

function installPackages() {
	if ! "$@"; then
		echo -e "${RED}Failed to install packages.${NC}"
		echo "Please check your internet connection and package sources."
		exit 1
	fi
}

function isRoot() {
	if [ "${EUID}" -ne 0 ]; then
		echo "You need to run this script as root"
		exit 1
	fi
}

function checkVirt() {
	if command -v virt-what &>/dev/null; then
		VIRT=$(virt-what)
	else
		VIRT=$(systemd-detect-virt)
	fi
	if [[ ${VIRT} == "openvz" ]]; then
		echo "OpenVZ is not supported"
		exit 1
	fi
	if [[ ${VIRT} == "lxc" ]]; then
		echo "LXC is not supported (yet)."
		echo "WireGuard can technically run in an LXC container,"
		echo "but the kernel module has to be installed on the host,"
		echo "the container has to be run with some specific parameters"
		echo "and only the tools need to be installed in the container."
		exit 1
	fi
}

function checkOS() {
	source /etc/os-release
	OS="${ID}"
	if [[ ${OS} == "debian" || ${OS} == "raspbian" ]]; then
		if [[ ${VERSION_ID} -lt 11 ]]; then
			echo "Your version of Debian (${VERSION_ID}) is not supported. Please use Debian 11 or later"
			exit 1
		fi
		OS=debian # overwrite if raspbian
	elif [[ ${OS} == "ubuntu" ]]; then
		RELEASE_YEAR=$(echo "${VERSION_ID}" | cut -d'.' -f1)
		if [[ ${RELEASE_YEAR} -lt 18 ]]; then
			echo "Your version of Ubuntu (${VERSION_ID}) is not supported. Please use Ubuntu 18.04 or later"
			exit 1
		fi
	elif [[ ${OS} == "fedora" ]]; then
		if [[ ${VERSION_ID} -lt 32 ]]; then
			echo "Your version of Fedora (${VERSION_ID}) is not supported. Please use Fedora 32 or later"
			exit 1
		fi
	elif [[ ${OS} == 'centos' ]] || [[ ${OS} == 'almalinux' ]] || [[ ${OS} == 'rocky' ]]; then
		if [[ ${VERSION_ID} == 7* ]]; then
			echo "Your version of CentOS (${VERSION_ID}) is not supported. Please use CentOS 8 or later"
			exit 1
		fi
	elif [[ -e /etc/oracle-release ]]; then
		if [[ ${VERSION_ID%%.*} != 8 ]]; then
			echo "Oracle Linux ${VERSION_ID} is not supported. Please use Oracle Linux 8"
			exit 1
		fi
		OS=oracle
	elif [[ -e /etc/arch-release ]]; then
		OS=arch
	elif [[ -e /etc/alpine-release ]]; then
		OS=alpine
		if ! command -v virt-what &>/dev/null; then
			if ! (apk update && apk add virt-what); then
				echo -e "${RED}Failed to install virt-what. Continuing without virtualization check.${NC}"
			fi
		fi
	else
		echo "Looks like you aren't running this installer on a Debian, Ubuntu, Fedora, CentOS, AlmaLinux, Oracle or Arch Linux system"
		exit 1
	fi
}

function getHomeDirForClient() {
	local CLIENT_NAME=$1

	if [ -z "${CLIENT_NAME}" ]; then
		echo "Error: getHomeDirForClient() requires a client name as argument"
		exit 1
	fi

	# Home directory of the user, where the client configuration will be written
	if [ -e "/home/${CLIENT_NAME}" ]; then
		# if $1 is a user name
		HOME_DIR="/home/${CLIENT_NAME}"
	elif [ "${SUDO_USER}" ]; then
		# if not, use SUDO_USER
		if [ "${SUDO_USER}" == "root" ]; then
			# If running sudo as root
			HOME_DIR="/root"
		else
			HOME_DIR="/home/${SUDO_USER}"
		fi
	else
		# if not SUDO_USER, use /root
		HOME_DIR="/root"
	fi

	echo "$HOME_DIR"
}

function initialCheck() {
	isRoot
	checkOS
	checkVirt
}

function getIpv4ForDotIp() {
	local DOT=$1
	echo "${SERVER_WG_IPV4%.*}.${DOT}"
}

function getIpv6ForDotIp() {
	local DOT=$1
	local last="${SERVER_WG_IPV6##*:}"
	local prefix="${SERVER_WG_IPV6%:*}"
	local host=$(( (16#${last:-0} / 256) * 256 + DOT ))
	printf "%s:%x" "$prefix" "$host"
}

function installQuestions() {
	echo "Welcome to the WireGuard installer!"
	echo "The git repository is available at: https://github.com/mustaddon/hiddenwg-linux-compat"
	echo ""
	echo "I need to ask you a few questions before starting the setup."
	echo "You can keep the default options and just press enter if you are ok with them."
	echo ""

	# Detect public IPv4 or IPv6 address and pre-fill for the user
	SERVER_PUB_IP=$(ip -4 addr | sed -ne 's|^.* inet \([^/]*\)/.* scope global.*$|\1|p' | awk '{print $1}' | head -1)
	if [[ -z ${SERVER_PUB_IP} ]]; then
		# Detect public IPv6 address
		SERVER_PUB_IP=$(ip -6 addr | sed -ne 's|^.* inet6 \([^/]*\)/.* scope global.*$|\1|p' | head -1)
	fi
	read -rp "IPv4 or IPv6 public address: " -e -i "${SERVER_PUB_IP}" SERVER_PUB_IP

	# Detect public interfaces separately for IPv4 and IPv6
	SERVER_NIC_4="$(ip -4 route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "dev") {print $(i+1); exit}}')"
	SERVER_NIC_6="$(ip -6 route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "dev") {print $(i+1); exit}}')"

	until [[ ${SERVER_PUB_NIC} =~ ^[a-zA-Z0-9_.-]+$ ]]; do
		read -rp "Public IPv4 interface: " -e -i "${SERVER_NIC_4}" SERVER_PUB_NIC
	done

	SERVER_PUB_NIC6="${SERVER_NIC_6}"
	read -rp "Public IPv6 interface (leave empty if IPv6 is unavailable): " -e -i "${SERVER_NIC_6}" SERVER_PUB_NIC6
	until [[ -z ${SERVER_PUB_NIC6} || ${SERVER_PUB_NIC6} =~ ^[a-zA-Z0-9_.-]+$ ]]; do
		read -rp "Public IPv6 interface (leave empty if IPv6 is unavailable): " -e -i "${SERVER_NIC_6}" SERVER_PUB_NIC6
	done

	until [[ ${SERVER_WG_NIC} =~ ^[a-zA-Z0-9_]+$ && ${#SERVER_WG_NIC} -lt 16 ]]; do
		read -rp "WireGuard interface name: " -e -i wg0 SERVER_WG_NIC
	done

	until [[ ${SERVER_WG_IPV4} =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; do
		read -rp "Server WireGuard IPv4: " -e -i "192.168.$(shuf -i 104-254 -n 1).1" SERVER_WG_IPV4
	done

	until [[ ${SERVER_WG_IPV6} =~ ^([0-9a-fA-F]{0,4}:){1,7}[0-9a-fA-F]{1,4}$ ]]; do
		read -rp "Server WireGuard IPv6: " -e -i "$(echo "${SERVER_WG_IPV4}" | awk -F. '{printf "64:ff9b::%02x%02x:%02x%02x", $1, $2, $3, $4}')" SERVER_WG_IPV6
	done

	# Generate random number within private ports range
	# RANDOM_PORT=$(shuf -i4000-9999 -n1)
	until [[ ${SERVER_PORT} =~ ^[0-9]+$ ]] && [ "${SERVER_PORT}" -ge 1 ] && [ "${SERVER_PORT}" -le 65535 ]; do
		read -rp "Server WireGuard port [1-65535]: " -e -i 443 SERVER_PORT
	done

	# Cloudflare DNS by default
	until [[ ${CLIENT_DNS_1} =~ ^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$ ]]; do
		read -rp "First DNS resolver to use for the clients: " -e -i 1.1.1.1 CLIENT_DNS_1
	done
	until [[ ${CLIENT_DNS_2} =~ ^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$ ]]; do
		read -rp "Second DNS resolver to use for the clients (optional): " -e -i 8.8.8.8 CLIENT_DNS_2
		if [[ ${CLIENT_DNS_2} == "" ]]; then
			CLIENT_DNS_2="${CLIENT_DNS_1}"
		fi
	done

	until [[ ${ALLOWED_IPS} =~ ^.+$ ]]; do
		echo -e "\nWireGuard uses a parameter called AllowedIPs to determine what is routed over the VPN."
		read -rp "Allowed IPs list for generated clients (leave default to route everything): " -e -i '0.0.0.0/0,::/0' ALLOWED_IPS
		if [[ ${ALLOWED_IPS} == "" ]]; then
			ALLOWED_IPS="0.0.0.0/0,::/0"
		fi
	done

	echo ""
	echo "Okay, that was all I needed. We are ready to setup your WireGuard server now."
	echo "You will be able to generate a client at the end of the installation."
	read -n1 -r -p "Press any key to continue..."
}

function calcAdditionalParams() {
	WG_IPV4_NET="$(getIpv4ForDotIp "0")/24"
	WG_IPV6_NET="$(getIpv6ForDotIp "0")/120"
}

function defaultPostRules() {
	IP6_POSTUP=""
	IP6_POSTDOWN=""
	IP6_FIREWALL_POSTUP=""
	IP6_FIREWALL_POSTDOWN=""
	if [[ -n ${SERVER_PUB_NIC6:-} ]]; then
		IP6_POSTUP="PostUp = ip6tables -I FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostUp = ip6tables -t nat -A POSTROUTING -o ${SERVER_PUB_NIC6} -j MASQUERADE"
		IP6_POSTDOWN="PostDown = ip6tables -D FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostDown = ip6tables -t nat -D POSTROUTING -o ${SERVER_PUB_NIC6} -j MASQUERADE"
		IP6_FIREWALL_POSTUP=" && firewall-cmd --add-rich-rule='rule family=ipv6 source address=${WG_IPV6_NET} masquerade'"
		IP6_FIREWALL_POSTDOWN=" && firewall-cmd --remove-rich-rule='rule family=ipv6 source address=${WG_IPV6_NET} masquerade'"
	fi

	if pgrep firewalld >/dev/null; then
		echo "PostUp = firewall-cmd --zone=public --add-interface=${SERVER_WG_NIC} && firewall-cmd --add-port ${SERVER_PORT}/udp && firewall-cmd --add-rich-rule='rule family=ipv4 source address=${WG_IPV4_NET} masquerade'${IP6_FIREWALL_POSTUP}
PostDown = firewall-cmd --zone=public --remove-interface=${SERVER_WG_NIC}${IP6_FIREWALL_POSTDOWN}"
	else
		echo "PostUp = iptables -I INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT
PostUp = iptables -I FORWARD -i ${SERVER_PUB_NIC} -o ${SERVER_WG_NIC} -j ACCEPT
PostUp = iptables -I FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostUp = iptables -t nat -A POSTROUTING -o ${SERVER_PUB_NIC} -j MASQUERADE
${IP6_POSTUP}
PostDown = iptables -D INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT
PostDown = iptables -D FORWARD -i ${SERVER_PUB_NIC} -o ${SERVER_WG_NIC} -j ACCEPT
PostDown = iptables -D FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -o ${SERVER_PUB_NIC} -j MASQUERADE
${IP6_POSTDOWN}"
	fi
}

function installWireGuard() {
	# Run setup questions first
	installQuestions
	calcAdditionalParams

	# Install WireGuard tools and module
	if [[ ${OS} == 'ubuntu' ]] || [[ ${OS} == 'debian' ]]; then
		apt-get update
		installPackages apt-get install -y wireguard-tools iptables qrencode
		if ! command -v resolvectl >/dev/null 2>&1; then
			installPackages apt-get install -y openresolv
		fi
	elif [[ ${OS} == 'fedora' ]]; then
		if [[ ${VERSION_ID} -lt 32 ]]; then
			installPackages dnf install -y dnf-plugins-core
			dnf copr enable -y jdoss/wireguard
			installPackages dnf install -y wireguard-dkms
		fi
		installPackages dnf install -y wireguard-tools iptables qrencode
	elif [[ ${OS} == 'centos' ]] || [[ ${OS} == 'almalinux' ]] || [[ ${OS} == 'rocky' ]]; then
		if [[ ${VERSION_ID} == 8* ]]; then
			installPackages yum install -y epel-release elrepo-release
			installPackages yum install -y kmod-wireguard
			yum install -y qrencode || true # not available on release 9
		fi
		installPackages yum install -y wireguard-tools iptables
	elif [[ ${OS} == 'oracle' ]]; then
		installPackages dnf install -y oraclelinux-developer-release-el8
		dnf config-manager --disable -y ol8_developer
		dnf config-manager --enable -y ol8_developer_UEKR6
		dnf config-manager --save -y --setopt=ol8_developer_UEKR6.includepkgs='wireguard-tools*'
		installPackages dnf install -y wireguard-tools qrencode iptables
	elif [[ ${OS} == 'arch' ]]; then
		installPackages pacman -S --needed --noconfirm wireguard-tools iptables qrencode
	elif [[ ${OS} == 'alpine' ]]; then
		apk update
		installPackages apk add wireguard-tools wireguard-tools-openrc iptables libqrencode-tools
	fi

	# Verify WireGuard installation
	if ! command -v wg &>/dev/null; then
		echo -e "${RED}WireGuard installation failed. The 'wg' command was not found.${NC}"
		echo "Please check the installation output above for errors."
		exit 1
	fi

	# Fix AppArmor restrictions on Ubuntu (24.10 / 26.04+) for privileged ports (< 1024) and custom PostUp rules
	if [[ ${OS} == 'ubuntu' || ${OS} == 'debian' ]] && [[ -f /etc/apparmor.d/wg-quick ]]; then
		if [[ ${SERVER_PORT} -lt 1024 ]]; then
			mkdir -p /etc/apparmor.d/force-complain
			ln -sf /etc/apparmor.d/wg-quick /etc/apparmor.d/force-complain/wg-quick
			apparmor_parser -r -C /etc/apparmor.d/wg-quick 2>/dev/null || true
		elif [[ -L /etc/apparmor.d/force-complain/wg-quick ]]; then
			rm -f /etc/apparmor.d/force-complain/wg-quick
			apparmor_parser -r /etc/apparmor.d/wg-quick 2>/dev/null || true
		fi
	fi

	# Make sure the directory exists (this does not seem the be the case on fedora)
	mkdir /etc/wireguard >/dev/null 2>&1

	chmod 600 -R /etc/wireguard/

	SERVER_PRIV_KEY=$(wg genkey)
	SERVER_PUB_KEY=$(echo "${SERVER_PRIV_KEY}" | wg pubkey)

	# Save WireGuard settings
	echo "SERVER_PUB_IP=${SERVER_PUB_IP}
SERVER_PUB_NIC=${SERVER_PUB_NIC}
SERVER_PUB_NIC6=${SERVER_PUB_NIC6}
SERVER_WG_NIC=${SERVER_WG_NIC}
SERVER_WG_IPV4=${SERVER_WG_IPV4}
SERVER_WG_IPV6=${SERVER_WG_IPV6}
SERVER_PORT=${SERVER_PORT}
SERVER_PRIV_KEY=${SERVER_PRIV_KEY}
SERVER_PUB_KEY=${SERVER_PUB_KEY}
CLIENT_DNS_1=${CLIENT_DNS_1}
CLIENT_DNS_2=${CLIENT_DNS_2}
ALLOWED_IPS=${ALLOWED_IPS}" >/etc/wireguard/params

	# Add server interface
	echo "[Interface]
Address = ${SERVER_WG_IPV4}/24,${SERVER_WG_IPV6}/120
ListenPort = ${SERVER_PORT}
PrivateKey = ${SERVER_PRIV_KEY}" >"/etc/wireguard/${SERVER_WG_NIC}.conf"

	defaultPostRules >>"/etc/wireguard/${SERVER_WG_NIC}.conf"

	# Enable routing on the server
	echo "net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv4.conf.all.rp_filter=2
net.ipv4.conf.default.rp_filter=2
net.ipv4.conf.${SERVER_PUB_NIC}.rp_filter=2" >/etc/sysctl.d/wg.conf

	if [[ ${OS} == 'fedora' ]]; then
		chmod -v 700 /etc/wireguard
		chmod -v 600 /etc/wireguard/*
	fi

	if [[ ${OS} == 'alpine' ]]; then
		sysctl -p /etc/sysctl.d/wg.conf
		rc-update add sysctl
		ln -s /etc/init.d/wg-quick "/etc/init.d/wg-quick.${SERVER_WG_NIC}"
		rc-service "wg-quick.${SERVER_WG_NIC}" start
		rc-update add "wg-quick.${SERVER_WG_NIC}"
	else
		sysctl --system

		systemctl start "wg-quick@${SERVER_WG_NIC}"
		systemctl enable "wg-quick@${SERVER_WG_NIC}"
	fi

	newClient
	echo -e "${GREEN}If you want to add more clients, you simply need to run this script another time!${NC}"

	# Check if WireGuard is running
	if [[ ${OS} == 'alpine' ]]; then
		rc-service --quiet "wg-quick.${SERVER_WG_NIC}" status
	else
		systemctl is-active --quiet "wg-quick@${SERVER_WG_NIC}"
	fi
	WG_RUNNING=$?

	# WireGuard might not work if we updated the kernel. Tell the user to reboot
	if [[ ${WG_RUNNING} -ne 0 ]]; then
		echo -e "\n${RED}WARNING: WireGuard does not seem to be running.${NC}"
		if [[ ${OS} == 'alpine' ]]; then
			echo -e "${ORANGE}You can check if WireGuard is running with: rc-service wg-quick.${SERVER_WG_NIC} status${NC}"
		else
			echo -e "${ORANGE}You can check if WireGuard is running with: systemctl status wg-quick@${SERVER_WG_NIC}${NC}"
		fi
		echo -e "${ORANGE}If you get something like \"Cannot find device ${SERVER_WG_NIC}\", please reboot!${NC}"
	else # WireGuard is running
		echo -e "\n${GREEN}WireGuard is running.${NC}"
		if [[ ${OS} == 'alpine' ]]; then
			echo -e "${GREEN}You can check the status of WireGuard with: rc-service wg-quick.${SERVER_WG_NIC} status\n\n${NC}"
		else
			echo -e "${GREEN}You can check the status of WireGuard with: systemctl status wg-quick@${SERVER_WG_NIC}\n\n${NC}"
		fi
		echo -e "${ORANGE}If you don't have internet connectivity from your client, try to reboot the server.${NC}"
	fi
}

function newClient() {
	# If SERVER_PUB_IP is IPv6, add brackets if missing
	if [[ ${SERVER_PUB_IP} =~ .*:.* ]]; then
		if [[ ${SERVER_PUB_IP} != *"["* ]] || [[ ${SERVER_PUB_IP} != *"]"* ]]; then
			SERVER_PUB_IP="[${SERVER_PUB_IP}]"
		fi
	fi
	ENDPOINT="${SERVER_PUB_IP}:${SERVER_PORT}"
	CLIENT_EXISTS=1
	IPV4_EXISTS=1
	IPV6_EXISTS=1

	echo ""
	echo "Client configuration"
	echo ""
	echo "The client name must consist of alphanumeric character(s). It may also include underscores or dashes and can't exceed 15 chars."

	until [[ ${CLIENT_NAME} =~ ^[a-zA-Z0-9_-]+$ && ${CLIENT_EXISTS} == '0' && ${#CLIENT_NAME} -lt 16 ]]; do
		read -rp "Client name: " -e CLIENT_NAME
		CLIENT_EXISTS=$(grep -c -E "^### Client ${CLIENT_NAME}\$" "/etc/wireguard/${SERVER_WG_NIC}.conf")

		if [[ ${CLIENT_EXISTS} != 0 ]]; then
			echo ""
			echo -e "${ORANGE}A client with the specified name was already created, please choose another name.${NC}"
			echo ""
		fi
	done

	for DOT_IP in {2..254}; do
		DOT_EXISTS=$(grep -c "$(getIpv4ForDotIp "${DOT_IP}")/32" "/etc/wireguard/${SERVER_WG_NIC}.conf")
		if [[ ${DOT_EXISTS} == '0' ]]; then
			break
		fi
	done

	if [[ ${DOT_EXISTS} == '1' ]]; then
		echo ""
		echo "The subnet configured supports only 253 clients."
		exit 1
	fi

	DEFAULT_IPV4="$(getIpv4ForDotIp "${DOT_IP}")"
	until [[ ${IPV4_EXISTS} == '0' ]]; do
		read -rp "Client WireGuard IPv4: " -e -i "${DEFAULT_IPV4}" CLIENT_WG_IPV4
		IPV4_EXISTS=$(grep -c "$CLIENT_WG_IPV4/32" "/etc/wireguard/${SERVER_WG_NIC}.conf")

		if [[ ${IPV4_EXISTS} != 0 ]]; then
			echo ""
			echo -e "${ORANGE}A client with the specified IPv4 was already created, please choose another IPv4.${NC}"
			echo ""
		fi
	done

	DEFAULT_IPV6=$(getIpv6ForDotIp "${DOT_IP}")
	until [[ ${IPV6_EXISTS} == '0' ]]; do
		read -rp "Client WireGuard IPv6: " -e -i "${DEFAULT_IPV6}" CLIENT_WG_IPV6
		IPV6_EXISTS=$(grep -c "${CLIENT_WG_IPV6}/128" "/etc/wireguard/${SERVER_WG_NIC}.conf")

		if [[ ${IPV6_EXISTS} != 0 ]]; then
			echo ""
			echo -e "${ORANGE}A client with the specified IPv6 was already created, please choose another IPv6.${NC}"
			echo ""
		fi
	done

	# Generate key pair for the client
	CLIENT_PRIV_KEY=$(wg genkey)
	CLIENT_PUB_KEY=$(echo "${CLIENT_PRIV_KEY}" | wg pubkey)
	CLIENT_PRE_SHARED_KEY=$(wg genpsk)

	HOME_DIR=$(getHomeDirForClient "${CLIENT_NAME}")

	# Create client file and add the server as a peer
	echo "[Interface]
PrivateKey = ${CLIENT_PRIV_KEY}
Address = ${CLIENT_WG_IPV4}/32,${CLIENT_WG_IPV6}/128
DNS = ${CLIENT_DNS_1},${CLIENT_DNS_2}

[Peer]
PublicKey = ${SERVER_PUB_KEY}
PresharedKey = ${CLIENT_PRE_SHARED_KEY}
Endpoint = ${ENDPOINT}
AllowedIPs = ${ALLOWED_IPS}" >"${HOME_DIR}/${SERVER_WG_NIC}-client-${CLIENT_NAME}.conf"

	# Add the client as a peer to the server
	echo -e "\n### Client ${CLIENT_NAME}
[Peer]
PublicKey = ${CLIENT_PUB_KEY}
PresharedKey = ${CLIENT_PRE_SHARED_KEY}
AllowedIPs = ${CLIENT_WG_IPV4}/32,${CLIENT_WG_IPV6}/128\n" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"

	wg syncconf "${SERVER_WG_NIC}" <(wg-quick strip "${SERVER_WG_NIC}")

	# Generate QR code if qrencode is installed
	if command -v qrencode &>/dev/null; then
		echo -e "${GREEN}\nHere is your client config file as a QR Code:\n${NC}"
		qrencode -t ansiutf8 -l L <"${HOME_DIR}/${SERVER_WG_NIC}-client-${CLIENT_NAME}.conf"
		echo ""
	fi

	echo -e "${GREEN}Your client config file is in ${HOME_DIR}/${SERVER_WG_NIC}-client-${CLIENT_NAME}.conf${NC}"
}

function listClients() {
	NUMBER_OF_CLIENTS=$(grep -c -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf")
	if [[ ${NUMBER_OF_CLIENTS} -eq 0 ]]; then
		echo ""
		echo "You have no existing clients!"
		exit 1
	fi

	grep -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf" | cut -d ' ' -f 3 | nl -s ') '
}

function revokeClient() {
	NUMBER_OF_CLIENTS=$(grep -c -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf")
	if [[ ${NUMBER_OF_CLIENTS} == '0' ]]; then
		echo ""
		echo "You have no existing clients!"
		exit 1
	fi

	echo ""
	echo "Select the existing client you want to revoke"
	grep -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf" | cut -d ' ' -f 3 | nl -s ') '
	until [[ ${CLIENT_NUMBER} -ge 1 && ${CLIENT_NUMBER} -le ${NUMBER_OF_CLIENTS} ]]; do
		if [[ ${CLIENT_NUMBER} == '1' ]]; then
			read -rp "Select one client [1]: " CLIENT_NUMBER
		else
			read -rp "Select one client [1-${NUMBER_OF_CLIENTS}]: " CLIENT_NUMBER
		fi
	done

	# match the selected number to a client name
	CLIENT_NAME=$(grep -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf" | cut -d ' ' -f 3 | sed -n "${CLIENT_NUMBER}"p)

	# remove [Peer] block matching $CLIENT_NAME
	sed -i "/^### Client ${CLIENT_NAME}\$/,/^$/d" "/etc/wireguard/${SERVER_WG_NIC}.conf"

	# remove generated client file
	HOME_DIR=$(getHomeDirForClient "${CLIENT_NAME}")
	rm -f "${HOME_DIR}/${SERVER_WG_NIC}-client-${CLIENT_NAME}.conf"

	# restart wireguard to apply changes
	wg syncconf "${SERVER_WG_NIC}" <(wg-quick strip "${SERVER_WG_NIC}")
}

function wgStop() {
	if [[ ${OS} == 'alpine' ]]; then
		rc-service "wg-quick.${SERVER_WG_NIC}" stop
	else
		systemctl stop "wg-quick@${SERVER_WG_NIC}"
	fi
}

function wgStart() {
	if [[ ${OS} == 'alpine' ]]; then
		rc-service "wg-quick.${SERVER_WG_NIC}" start
	else
		systemctl start "wg-quick@${SERVER_WG_NIC}" || systemctl status "wg-quick@${SERVER_WG_NIC}" --no-pager
	fi
}

CONF_RULES_RE='/^(PostUp|PostDown|Table|FwMark)\s*=/d'

function insertRulesIntoWgConf() {
	local rules="$1"
	local conf="$2"
	local tmp_conf

	tmp_conf=$(mktemp "${conf}.tmp.XXXXXX") || return 1
	if ! awk -v rules="$rules" '
!inserted && (/^### (Client|Gateway)/ || /^\[Peer\]/) {
	print rules ""
	inserted = 1
}
{ print }
END {
	if (!inserted) print rules
}
' "$conf" > "$tmp_conf"; then
		rm -f -- "$tmp_conf"
		return 1
	fi
	chmod 600 "$tmp_conf" || { rm -f -- "$tmp_conf"; return 1; }
	mv -f -- "$tmp_conf" "$conf"
}

function addGateway() {
	# If SERVER_PUB_IP is IPv6, add brackets if missing
	if [[ ${SERVER_PUB_IP} =~ .*:.* ]]; then
		if [[ ${SERVER_PUB_IP} != *"["* ]] || [[ ${SERVER_PUB_IP} != *"]"* ]]; then
			SERVER_PUB_IP="[${SERVER_PUB_IP}]"
		fi
	fi
	ENDPOINT="${SERVER_PUB_IP}:${SERVER_PORT}"

	echo ""
	echo "Gateway peer configuration"
	echo ""
	
	for DOT_IP in {2..254}; do
		DOT_EXISTS=$(grep -c "$(getIpv4ForDotIp "${DOT_IP}")/32" "/etc/wireguard/${SERVER_WG_NIC}.conf")
		if [[ ${DOT_EXISTS} == '0' ]]; then
			break
		fi
	done

	if [[ ${DOT_EXISTS} == '1' ]]; then
		echo ""
		echo "The subnet configured supports only 253 clients."
		exit 1
	fi

	DEFAULT_IPV4="$(getIpv4ForDotIp "${DOT_IP}")"
	IPV4_EXISTS=${IPV4_EXISTS:-1}
	until [[ ${IPV4_EXISTS} == '0' ]]; do
		read -rp "Client WireGuard IPv4: " -e -i "${DEFAULT_IPV4}" CLIENT_WG_IPV4
		IPV4_EXISTS=$(grep -c "$CLIENT_WG_IPV4/32" "/etc/wireguard/${SERVER_WG_NIC}.conf")

		if [[ ${IPV4_EXISTS} != 0 ]]; then
			echo ""
			echo -e "${ORANGE}A client with the specified IPv4 was already created, please choose another IPv4.${NC}"
			echo ""
		fi
	done

	DEFAULT_IPV6=$(getIpv6ForDotIp "${DOT_IP}")
	IPV6_EXISTS=${IPV6_EXISTS:-1}
	until [[ ${IPV6_EXISTS} == '0' ]]; do
		read -rp "Client WireGuard IPv6: " -e -i "${DEFAULT_IPV6}" CLIENT_WG_IPV6
		IPV6_EXISTS=$(grep -c "${CLIENT_WG_IPV6}/128" "/etc/wireguard/${SERVER_WG_NIC}.conf")

		if [[ ${IPV6_EXISTS} != 0 ]]; then
			echo ""
			echo -e "${ORANGE}A client with the specified IPv6 was already created, please choose another IPv6.${NC}"
			echo ""
		fi
	done

	# Generate key pair for the client
	CLIENT_PRIV_KEY=$(wg genkey)
	CLIENT_PUB_KEY=$(echo "${CLIENT_PRIV_KEY}" | wg pubkey)
	CLIENT_PRE_SHARED_KEY=$(wg genpsk)

	HOME_DIR=$(getHomeDirForClient "-")

	# Create gateway peer config file
	echo "[Interface]
PrivateKey = ${CLIENT_PRIV_KEY}
Address = ${CLIENT_WG_IPV4}/24,${CLIENT_WG_IPV6}/120
PostUp = [ \"\$(sysctl -n net.ipv4.ip_forward 2>/dev/null)\" = \"1\" ] || sysctl -w net.ipv4.ip_forward=1 >/dev/null
PostUp = [ \"\$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null)\" = \"1\" ] || sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
PostUp = iptables -I FORWARD -i %i -j ACCEPT; iptables -I FORWARD -o %i -j ACCEPT; IF4=\$(ip -4 route show default | awk '{print \$5; exit}'); [ -n \"\$IF4\" ] && { iptables -t nat -A POSTROUTING -o \"\$IF4\" -j MASQUERADE; } || true
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -j ACCEPT; IF4=\$(ip -4 route show default | awk '{print \$5; exit}'); [ -n \"\$IF4\" ] && { iptables -t nat -D POSTROUTING -o \"\$IF4\" -j MASQUERADE; } || true
PostUp = IF6=\$(ip -6 route show default | awk '{print \$5; exit}'); [ -n \"\$IF6\" ] && { sysctl -w \"net.ipv6.conf.\$IF6.accept_ra=2\" >/dev/null 2>&1 || true; ip6tables -I FORWARD -i %i -j ACCEPT; ip6tables -I FORWARD -o %i -j ACCEPT; ip6tables -t nat -A POSTROUTING -o \"\$IF6\" -j MASQUERADE; } || true
PostDown = IF6=\$(ip -6 route show default | awk '{print \$5; exit}'); [ -n \"\$IF6\" ] && { ip6tables -D FORWARD -i %i -j ACCEPT; ip6tables -D FORWARD -o %i -j ACCEPT; ip6tables -t nat -D POSTROUTING -o \"\$IF6\" -j MASQUERADE; } || true

[Peer]
PublicKey = ${SERVER_PUB_KEY}
PresharedKey = ${CLIENT_PRE_SHARED_KEY}
Endpoint = ${ENDPOINT}
AllowedIPs = ${WG_IPV4_NET},${WG_IPV6_NET}
PersistentKeepalive = 25
">"${HOME_DIR}/${SERVER_WG_NIC}-gateway-peer.conf"

	# Add the gateway as a peer to the server
	echo -e "\n### Gateway
[Peer]
PublicKey = ${CLIENT_PUB_KEY}
PresharedKey = ${CLIENT_PRE_SHARED_KEY}
AllowedIPs = ${CLIENT_WG_IPV4}/32,${CLIENT_WG_IPV6}/128,0.0.0.0/0,::/0\n" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"

	wgStop

	sed -i -E "${CONF_RULES_RE}" "/etc/wireguard/${SERVER_WG_NIC}.conf"

	# Custom iptables/ip6tables rules require AppArmor complain mode on modern Ubuntu.
	if [[ ${OS} == 'ubuntu' || ${OS} == 'debian' ]] && [[ -f /etc/apparmor.d/wg-quick ]]; then
		mkdir -p /etc/apparmor.d/force-complain
		ln -sf /etc/apparmor.d/wg-quick /etc/apparmor.d/force-complain/wg-quick
		apparmor_parser -r -C /etc/apparmor.d/wg-quick 2>/dev/null || true
	fi

	CONNTRACK_IPV4_POSTUP=""
	CONNTRACK_IPV4_POSTDOWN=""
	CONNTRACK_IPV6_POSTUP=""
	CONNTRACK_IPV6_POSTDOWN=""

	modprobe nf_conntrack 2>/dev/null || true
	iptables -t mangle -C PREROUTING -m conntrack --ctstate NEW 2>/dev/null || true
	ip6tables -t mangle -C PREROUTING -m conntrack --ctstate NEW 2>/dev/null || true

	if [ -d /sys/module/nf_conntrack ] || [ -r /proc/net/nf_conntrack ] || [ -r /proc/net/stat/nf_conntrack ] || grep -q '^nf_conntrack ' /proc/modules 2>/dev/null; then
		CONNTRACK_IPV4_POSTUP="PostUp = ip rule add fwmark 0x574701 lookup main priority 85
PostUp = iptables -t mangle -A PREROUTING -j CONNMARK --restore-mark
PostUp = iptables -t mangle -A PREROUTING -i ${SERVER_PUB_NIC} -m conntrack --ctstate NEW -j CONNMARK --set-mark 0x574701
PostUp = iptables -t mangle -A OUTPUT -j CONNMARK --restore-mark"
		CONNTRACK_IPV4_POSTDOWN="PostDown = while ip rule del fwmark 0x574701 lookup main priority 85 2>/dev/null; do :; done
PostDown = while iptables -t mangle -D PREROUTING -i ${SERVER_PUB_NIC} -m conntrack --ctstate NEW -j CONNMARK --set-mark 0x574701 2>/dev/null; do :; done
PostDown = while iptables -t mangle -D OUTPUT -j CONNMARK --restore-mark 2>/dev/null; do :; done
PostDown = while iptables -t mangle -D PREROUTING -j CONNMARK --restore-mark 2>/dev/null; do :; done"

		if [[ -n ${SERVER_WG_IPV6:-} ]]; then
			CONNTRACK_IPV6_PREROUTING_MARK=""
			CONNTRACK_IPV6_PREROUTING_DEL=""
			if [[ -n ${SERVER_PUB_NIC6:-} ]]; then
				CONNTRACK_IPV6_PREROUTING_MARK="PostUp = ip6tables -t mangle -A PREROUTING -i ${SERVER_PUB_NIC6} -m conntrack --ctstate NEW -j CONNMARK --set-mark 0x574701"
				CONNTRACK_IPV6_PREROUTING_DEL="PostDown = while ip6tables -t mangle -D PREROUTING -i ${SERVER_PUB_NIC6} -m conntrack --ctstate NEW -j CONNMARK --set-mark 0x574701 2>/dev/null; do :; done"
			fi
			CONNTRACK_IPV6_POSTUP="PostUp = ip -6 rule add fwmark 0x574701 lookup main priority 85
PostUp = ip6tables -t mangle -A PREROUTING -j CONNMARK --restore-mark
${CONNTRACK_IPV6_PREROUTING_MARK}
PostUp = ip6tables -t mangle -A OUTPUT -j CONNMARK --restore-mark"
			CONNTRACK_IPV6_POSTDOWN="PostDown = while ip -6 rule del fwmark 0x574701 lookup main priority 85 2>/dev/null; do :; done
${CONNTRACK_IPV6_PREROUTING_DEL}
PostDown = while ip6tables -t mangle -D OUTPUT -j CONNMARK --restore-mark 2>/dev/null; do :; done
PostDown = while ip6tables -t mangle -D PREROUTING -j CONNMARK --restore-mark 2>/dev/null; do :; done"
		fi
	else
		echo -e "${ORANGE}nf_conntrack state interface was not found; optional CONNMARK rules will be skipped. Gateway policy routing remains active.${NC}" >&2
	fi

	IP6_GATEWAY_POSTUP=""
	IP6_GATEWAY_POSTDOWN=""
	if [[ -n ${SERVER_WG_IPV6:-} ]]; then
		IP6_GATEWAY_POSTUP="PostUp = ip6tables -I FORWARD -i %i -j ACCEPT
${CONNTRACK_IPV6_POSTUP}
PostUp = ip -6 rule add from ${CLIENT_WG_IPV6} lookup main priority 80
PostUp = ip -6 rule add fwmark 0x574702 lookup main priority 86
PostUp = ip -6 rule add from all lookup 100 priority 105
PostUp = ip -6 rule add from ${WG_IPV6_NET} lookup 100 priority 100
PostUp = ip -6 route add default via ${CLIENT_WG_IPV6} dev %i table 100
PostUp = ip6tables -t nat -A POSTROUTING -o %i -j MASQUERADE"
		IP6_GATEWAY_POSTDOWN="PostDown = while ip6tables -D FORWARD -i %i -j ACCEPT 2>/dev/null; do :; done
${CONNTRACK_IPV6_POSTDOWN}
PostDown = while ip -6 rule del from ${CLIENT_WG_IPV6} lookup main priority 80 2>/dev/null; do :; done
PostDown = while ip -6 rule del fwmark 0x574702 lookup main priority 86 2>/dev/null; do :; done
PostDown = while ip -6 rule del from all lookup 100 priority 105 2>/dev/null; do :; done
PostDown = while ip -6 rule del from ${WG_IPV6_NET} lookup 100 priority 100 2>/dev/null; do :; done
PostDown = ip -6 route flush table 100 || true
PostDown = while ip6tables -t nat -D POSTROUTING -o %i -j MASQUERADE 2>/dev/null; do :; done"
	fi

	RULES="Table = off
FwMark = 0x574702
PostUp = iptables -I INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT
PostUp = iptables -I FORWARD -i %i -j ACCEPT
PostUp = ip rule add from ${CLIENT_WG_IPV4} lookup main priority 80
PostUp = ip rule add fwmark 0x574702 lookup main priority 86
${CONNTRACK_IPV4_POSTUP}
PostUp = ip rule add from all lookup 100 priority 105
PostUp = ip rule add from ${WG_IPV4_NET} lookup 100 priority 100
PostUp = ip route add default via ${CLIENT_WG_IPV4} dev %i table 100
PostUp = iptables -t nat -A POSTROUTING -o %i -j MASQUERADE
${IP6_GATEWAY_POSTUP}
PostDown = while iptables -D INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT 2>/dev/null; do :; done
PostDown = while iptables -D FORWARD -i %i -j ACCEPT 2>/dev/null; do :; done
PostDown = while ip rule del from ${CLIENT_WG_IPV4} lookup main priority 80 2>/dev/null; do :; done
PostDown = while ip rule del fwmark 0x574702 lookup main priority 86 2>/dev/null; do :; done
${CONNTRACK_IPV4_POSTDOWN}
PostDown = while ip rule del from all lookup 100 priority 105 2>/dev/null; do :; done
PostDown = while ip rule del from ${WG_IPV4_NET} lookup 100 priority 100 2>/dev/null; do :; done
PostDown = ip route flush table 100 || true
PostDown = while iptables -t nat -D POSTROUTING -o %i -j MASQUERADE 2>/dev/null; do :; done
${IP6_GATEWAY_POSTDOWN}"

	insertRulesIntoWgConf "$RULES" "/etc/wireguard/${SERVER_WG_NIC}.conf" || {
		echo -e "${RED}Could not update gateway rules.${NC}" >&2
		wgStart
		exit 1
	}

	wgStart

	GW_CONF_FILE="${HOME_DIR}/${SERVER_WG_NIC}-gateway-peer.conf"
	GW_CONF_ESCAPED=$(sed "s/'/'\\\\''/g" "${GW_CONF_FILE}")

	echo ""
	echo -e "${ORANGE}Run these commands on your gateway server:${NC}"
	echo ""
	printf "wget --no-cache -O wg-client.sh https://raw.githubusercontent.com/mustaddon/hiddenwg-linux-compat/refs/heads/master/scripts/install-client.sh && sudo bash wg-client.sh '%s'\n" "${GW_CONF_ESCAPED}"
	echo ""
	echo -e "${ORANGE}Run the commands above on your gateway server.${NC}"
	echo ""
	echo -e "${GREEN}Your gateway peer config file is in ${GW_CONF_FILE}${NC}"
}

function revokeGateway() {
	echo ""
	read -rp "Do you really want to remove gateway peer? [y/n]: " -e REMOVE
	if [[ ${REMOVE,,} != 'y' ]]; then
		echo ""
		echo "Removal aborted!"
		exit 0
	fi
	
	wgStop

	sed -i "/^### Gateway\$/,/^$/d" "/etc/wireguard/${SERVER_WG_NIC}.conf"
	sed -i -E "${CONF_RULES_RE}" "/etc/wireguard/${SERVER_WG_NIC}.conf"

	insertRulesIntoWgConf "$(defaultPostRules)" "/etc/wireguard/${SERVER_WG_NIC}.conf" || {
		echo -e "${RED}Could not restore default rules.${NC}" >&2
		wgStart
		exit 1
	}

	wgStart

	# remove generated file
	HOME_DIR=$(getHomeDirForClient "-")
	rm -f "${HOME_DIR}/${SERVER_WG_NIC}-gateway-peer.conf"
	
	echo ""
	echo "Gateway peer removed."
}

function uninstallWg() {
	echo ""
	echo -e "\n${RED}WARNING: This will remove WireGuard configuration files!${NC}"
	echo -e "${ORANGE}Please backup the /etc/wireguard directory if you want to keep your configuration files.\n${NC}"
	read -rp "Do you really want to remove? [y/n]: " -e REMOVE
	REMOVE=${REMOVE:-n}
	if [[ ${REMOVE,,} == 'y' ]]; then
		checkOS

		if [[ ${OS} == 'alpine' ]]; then
			rc-service "wg-quick.${SERVER_WG_NIC}" stop
			rc-update del "wg-quick.${SERVER_WG_NIC}"
			unlink "/etc/init.d/wg-quick.${SERVER_WG_NIC}"
			rc-update del sysctl
		else
			systemctl stop "wg-quick@${SERVER_WG_NIC}"
			systemctl disable "wg-quick@${SERVER_WG_NIC}"
		fi

		rm -f /etc/wireguard/params
		rm -f "/etc/wireguard/${SERVER_WG_NIC}.conf"
		rm -f /etc/sysctl.d/wg.conf

		if [[ -L /etc/apparmor.d/force-complain/wg-quick ]]; then
			rm -f /etc/apparmor.d/force-complain/wg-quick
			apparmor_parser -r /etc/apparmor.d/wg-quick 2>/dev/null || true
		fi

		if [[ ${OS} == 'alpine' ]]; then
			rc-service --quiet "wg-quick.${SERVER_WG_NIC}" status &>/dev/null
		else
			# Reload sysctl
			sysctl --system

			# Check if WireGuard is running
			systemctl is-active --quiet "wg-quick@${SERVER_WG_NIC}"
		fi
		WG_RUNNING=$?

		if [[ ${WG_RUNNING} -eq 0 ]]; then
			echo "WireGuard failed to uninstall properly."
			exit 1
		else
			echo "WireGuard uninstalled successfully."
			exit 0
		fi
	else
		echo ""
		echo "Removal aborted!"
	fi
}

function manageMenu() {
	GW_EXISTS=$(grep -c -E "^### Gateway\$" "/etc/wireguard/${SERVER_WG_NIC}.conf")
	echo "Welcome to WireGuard server manager!"
	echo "The git repository is available at: https://github.com/mustaddon/hiddenwg-linux-compat"
	echo ""
	echo "Interface: ${SERVER_WG_NIC}"
	echo "Endpoint: ${SERVER_PUB_IP}:${SERVER_PORT}"
	echo ""
	echo "What do you want to do?"
	echo "   1) Add a new user"
	echo "   2) List all users"
	echo "   3) Revoke existing user"
	echo "   4) $( ((GW_EXISTS)) && echo "Remove gateway peer (restore direct server routing)" || echo "Add gateway peer (route all server traffic through it)" )"
	echo "   5) Remove '${SERVER_WG_NIC}' interface"
	echo "   6) Exit"
	until [[ ${MENU_OPTION} =~ ^[1-6]$ ]]; do
		read -rp "Select an option [1-6]: " MENU_OPTION
	done
	case "${MENU_OPTION}" in
	1)
		newClient
		;;
	2)
		listClients
		;;
	3)
		revokeClient
		;;
	4)
		[[ ${GW_EXISTS} != 0 ]] && revokeGateway || addGateway
		;;
	5)
		uninstallWg
		;;
	6)
		exit 0
		;;
	esac
}

# Check for root, virt, OS...
initialCheck

# Check if WireGuard is already installed and load params
if [[ -e /etc/wireguard/params ]]; then
	source /etc/wireguard/params
	if ! grep -q '^SERVER_PUB_NIC6=' /etc/wireguard/params; then
		SERVER_PUB_NIC6="$SERVER_PUB_NIC"
	fi
	calcAdditionalParams
	manageMenu
else
	installWireGuard
fi
