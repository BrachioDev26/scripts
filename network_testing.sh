#!/bin/bash
#
# Einfaches Netzwerk-Troubleshooting-Tool fuer RHEL
# Deckt die haeufigsten Daily-Business-Faelle ab:
#   - Interface / IP-Konfiguration
#   - Default Gateway erreichbar?
#   - DNS funktioniert?
#   - Ping zu einer IP (Routing-Problem?)
#   - Lauscht ein Dienst lokal auf einem Port?
#   - Ist ein Port bei einem entfernten Host erreichbar?
#   - Ist ein Port in firewalld freigegeben?
#   - Blockiert SELinux etwas? (letzte Denials anzeigen)
#
# Aufbau: jede Pruefung ist eine eigene Funktion (Baustein-Prinzip).
# Das macht es leicht, dem Azubi einzelne Teile zu erklaeren oder
# spaeter weitere Checks zu ergaenzen.
 
# ---------- Farben / Hilfsfunktionen fuer schoene Ausgabe ----------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
RESET='\033[0m'
 
header() {
    echo -e "\n${BLUE}${BOLD}==> $1${RESET}"
}
 
ok()   { echo -e "  ${GREEN}[OK]${RESET}   $1"; }
fail() { echo -e "  ${RED}[FEHLER]${RESET} $1"; }
warn() { echo -e "  ${YELLOW}[WARN]${RESET} $1"; }
info() { echo -e "  [INFO]  $1"; }
 
# ---------- Root-Check ----------
# firewall-cmd / ausearch brauchen teilweise root-Rechte
if [[ $EUID -ne 0 ]]; then
    warn "Script laeuft ohne root. Firewall- und SELinux-Checks koennen unvollstaendig sein."
fi
 
# ==================================================================
# 1) Interfaces und IP-Konfiguration anzeigen
# ==================================================================
check_interfaces() {
    header "Netzwerk-Interfaces"
    ip -brief addr show
}
 
# ==================================================================
# 2) Default Gateway ermitteln und anpingen
# ==================================================================
check_gateway() {
    header "Default Gateway"
    local gw
    gw=$(ip route show default | awk '/default/ {print $3; exit}')
 
    if [[ -z "$gw" ]]; then
        fail "Kein Default Gateway in der Routing-Tabelle gefunden."
        return
    fi
 
    info "Gefundenes Gateway: $gw"
    if ping -c 2 -W 2 "$gw" &>/dev/null; then
        ok "Gateway $gw antwortet auf Ping."
    else
        fail "Gateway $gw antwortet NICHT. Pruefe Kabel/Switchport/VLAN."
    fi
}
 
# ==================================================================
# 3) DNS-Aufloesung testen
# ==================================================================
check_dns() {
    header "DNS-Aufloesung"
    local testhost="redhat.com"
 
    info "Konfigurierte Nameserver (/etc/resolv.conf):"
    grep '^nameserver' /etc/resolv.conf 2>/dev/null | sed 's/^/          /'
 
    if getent hosts "$testhost" &>/dev/null; then
        ok "DNS-Aufloesung fuer $testhost funktioniert."
    else
        fail "DNS-Aufloesung fuer $testhost fehlgeschlagen. Nameserver erreichbar? /etc/resolv.conf pruefen."
    fi
}
 
# ==================================================================
# 4) Ping zu einer frei waehlbaren IP/Hostname (Routing-Problem?)
# ==================================================================
check_ping() {
    local target="$1"
    header "Ping-Test zu $target"
 
    if ping -c 3 -W 2 "$target" &>/dev/null; then
        ok "$target ist per Ping erreichbar."
    else
        fail "$target antwortet NICHT auf Ping."
        info "Pruefe Route zum Ziel:"
        ip route get "$target" 2>&1 | sed 's/^/          /'
        info "Hinweis: Manche Hosts blocken ICMP (Ping) bewusst per Firewall - ist kein 100%iger Beweis fuer 'kein Netz'."
    fi
}
 
# ==================================================================
# 5) Lauscht ein Dienst lokal auf einem Port? (z.B. Apache auf 80)
# ==================================================================
check_local_port() {
    local port="$1"
    header "Lokaler Port-Check: Port $port"
 
    local result
    result=$(ss -tulpn 2>/dev/null | awk -v p=":$port" '$5 ~ p"$"')
 
    if [[ -n "$result" ]]; then
        ok "Es lauscht ein Prozess auf Port $port:"
        echo "$result" | sed 's/^/          /'
    else
        fail "Kein Prozess lauscht lokal auf Port $port. (Dienst gestartet? systemctl status <dienst>)"
    fi
}
 
# ==================================================================
# 6) Ist ein Port bei einem entfernten Host erreichbar? (TCP-Connect)
# ==================================================================
check_remote_port() {
    local target="$1"
    local port="$2"
    header "Remote Port-Check: $target:$port"
 
    if command -v nc &>/dev/null; then
        if nc -z -w 3 "$target" "$port" &>/dev/null; then
            ok "TCP-Verbindung zu $target:$port erfolgreich."
        else
            fail "TCP-Verbindung zu $target:$port fehlgeschlagen."
            info "Moegliche Ursachen: Dienst laeuft nicht, Firewall (lokal oder remote) blockt, falsche Route."
        fi
    else
        warn "'nc' (ncat/nmap-ncat) ist nicht installiert. 'dnf install nmap-ncat' fuer diesen Check."
    fi
}
 
# ==================================================================
# 7) firewalld-Status und ob ein Port freigegeben ist
# ==================================================================
check_firewalld() {
    local port="$1"
    header "firewalld-Status"
 
    if ! systemctl is-active --quiet firewalld; then
        fail "firewalld laeuft NICHT. (sollte laut Vorgabe aktiv sein!)"
        return
    fi
    ok "firewalld ist aktiv."
 
    local default_zone
    default_zone=$(firewall-cmd --get-default-zone 2>/dev/null)
    info "Default Zone: $default_zone"
 
    # --get-active-zones liefert z.B.:
    # public
    #   interfaces: eth0
    # internal
    #   sources: 10.0.0.0/8
    # Zonennamen stehen ohne fuehrendes Leerzeichen, Details darunter eingerueckt.
    local active_zones
    active_zones=$(firewall-cmd --get-active-zones 2>/dev/null | grep -v '^\s')
 
    if [[ -z "$active_zones" ]]; then
        warn "Keine aktiven Zonen gefunden (kein Interface einer Zone zugeordnet?)."
        return
    fi
 
    info "Aktive Zonen:"
    echo "$active_zones" | sed 's/^/          - /'
 
    local port_found_in=""
 
    # Jede aktive Zone einzeln durchgehen und Details anzeigen
    while read -r zone; do
        [[ -z "$zone" ]] && continue
        echo ""
        info "Zone '$zone' - zugeordnete Interfaces/Quellen:"
        firewall-cmd --info-zone="$zone" 2>/dev/null | grep -E 'interfaces:|sources:' | sed 's/^/          /'
 
        info "Zone '$zone' - offene Ports/Services:"
        firewall-cmd --zone="$zone" --list-ports --list-services 2>/dev/null | sed 's/^/          /'
 
        if [[ -n "$port" ]]; then
            if firewall-cmd --zone="$zone" --query-port="${port}/tcp" &>/dev/null; then
                ok "Port $port/tcp ist in Zone '$zone' freigegeben."
                port_found_in="$port_found_in $zone"
            fi
        fi
    done <<< "$active_zones"
 
    # Zusammenfassung fuer den gesuchten Port ueber alle Zonen
    if [[ -n "$port" ]]; then
        echo ""
        if [[ -n "$port_found_in" ]]; then
            ok "Port $port/tcp ist freigegeben in Zone(n):$port_found_in"
        else
            fail "Port $port/tcp ist in KEINER aktiven Zone freigegeben."
            info "Freigeben mit: firewall-cmd --zone=<zone> --add-port=${port}/tcp --permanent && firewall-cmd --reload"
        fi
    fi
}
 
# ==================================================================
# 8) SELinux-Status und letzte Denials
# ==================================================================
check_selinux() {
    header "SELinux-Status"
 
    local mode
    mode=$(getenforce 2>/dev/null)
    info "Modus: $mode"
 
    if [[ "$mode" == "Disabled" ]]; then
        warn "SELinux ist deaktiviert. (sollte laut Vorgabe aktiv sein!)"
        return
    fi
 
    info "Letzte SELinux-Denials (falls vorhanden):"
    if command -v ausearch &>/dev/null && [[ $EUID -eq 0 ]]; then
        local denials
        denials=$(ausearch -m avc -ts recent 2>/dev/null | grep 'denied' | tail -5)
        if [[ -n "$denials" ]]; then
            warn "Es gibt aktuelle Denials - moegliche Ursache fuer 'Verbindung geht nicht':"
            echo "$denials" | sed 's/^/          /'
            info "Analyse mit: sealert -a /var/log/audit/audit.log"
        else
            ok "Keine aktuellen SELinux-Denials gefunden."
        fi
    else
        warn "ausearch nicht verfuegbar oder kein root - Denials koennen nicht geprueft werden."
    fi
}
 
# ==================================================================
# 9b) Alle lokal offenen (lauschenden) Ports mit Dienstname anzeigen
# ==================================================================
list_all_ports() {
    header "Alle offenen (lauschenden) Ports lokal"
 
    printf "  %-6s %-10s %-22s %-20s\n" "Proto" "Port" "Dienst (/etc/services)" "Prozess"
    printf "  %-6s %-10s %-22s %-20s\n" "-----" "----" "----------------------" "-------"
 
    # ss -tulpn: t=TCP, u=UDP, l=lauschend, p=Prozess, n=numerisch
    ss -tulpn 2>/dev/null | tail -n +2 | while read -r line; do
        proto=$(awk '{print $1}' <<< "$line")
        local_addr=$(awk '{print $5}' <<< "$line")
        port=${local_addr##*:}
 
        # Dienstname aus /etc/services nachschlagen (z.B. 22 -> ssh)
        service=$(getent services "${port}/${proto}" 2>/dev/null | awk '{print $1}')
        [[ -z "$service" ]] && service="-"
 
        # Prozessname aus der ss-Ausgabe extrahieren, z.B. users:(("sshd",pid=...))
        process=$(grep -oP '(?<=users:\(\(")[^"]+' <<< "$line")
        [[ -z "$process" ]] && process="-"
 
        printf "  %-6s %-10s %-22s %-20s\n" "$proto" "$port" "$service" "$process"
    done
 
    if [[ $EUID -ne 0 ]]; then
        warn "Ohne root sieht man ggf. nicht alle Prozessnamen (nur root sieht fremde PIDs)."
    fi
}
 
# ==================================================================
# 9) Komplett-Check: alle Pruefungen nacheinander, EIN Report
# ==================================================================
check_all() {
    local target="$1"
    local port="$2"
 
    echo -e "\n${BOLD}########## KOMPLETT-CHECK gestartet: $(date) ##########${RESET}"
 
    check_interfaces
    check_gateway
    check_dns
    list_all_ports
 
    if [[ -n "$target" ]]; then
        check_ping "$target"
    else
        warn "Kein Ziel angegeben - Ping-Test uebersprungen."
    fi
 
    if [[ -n "$port" ]]; then
        check_local_port "$port"
    else
        warn "Kein Port angegeben - lokaler Port-Check uebersprungen."
    fi
 
    if [[ -n "$target" && -n "$port" ]]; then
        check_remote_port "$target" "$port"
    else
        warn "Kein Ziel/Port angegeben - Remote-Port-Check uebersprungen."
    fi
 
    check_firewalld "$port"
    check_selinux
 
    echo -e "\n${BOLD}########## KOMPLETT-CHECK beendet ##########${RESET}"
}
 
# ==================================================================
# Menu
# ==================================================================
show_menu() {
    echo -e "\n${BOLD}===== netcheck.sh - Netzwerk-Troubleshooting =====${RESET}"
    echo " 1) Interfaces anzeigen"
    echo " 2) Gateway pruefen"
    echo " 3) DNS pruefen"
    echo " 4) Ping zu IP/Host"
    echo " 5) Lokalen Port pruefen (laeuft hier ein Dienst?)"
    echo " 6) Entfernten Port pruefen (TCP-Connect zu IP:Port)"
    echo " 7) firewalld pruefen (optional mit Port)"
    echo " 8) SELinux pruefen"
    echo " 9) Alles pruefen (Quick-Check ohne Ziel-IP/Port)"
    echo "10) KOMPLETT-Check (alles, mit Ziel-IP/Port, ein Report)"
    echo " 0) Beenden"
    echo -n "Auswahl: "
}
 
# ==================================================================
# Hauptprogramm
# ==================================================================
# Aufruf-Varianten:
#   ./netcheck.sh            -> keine Flag: fuehrt direkt den Komplett-Check
#                                aus (Ziel-IP und Port leer, diese Checks
#                                werden dann uebersprungen). Praktisch fuer
#                                Cronjobs/Quick-Check ohne Nachfragen.
#   ./netcheck.sh --menu     -> interaktives Einzelmenue (wie bisher)
#   ./netcheck.sh -m         -> Kurzform fuer --menu
 
if [[ "$1" == "--menu" || "$1" == "-m" ]]; then
    while true; do
        show_menu
        read -r choice
        case "$choice" in
            1) check_interfaces ;;
            2) check_gateway ;;
            3) check_dns ;;
            4) read -rp "Ziel-IP/Hostname: " t; check_ping "$t" ;;
            5) read -rp "Port: " p; check_local_port "$p" ;;
            6) read -rp "Ziel-IP/Hostname: " t; read -rp "Port: " p; check_remote_port "$t" "$p" ;;
            7) read -rp "Port (leer = nur Status): " p; check_firewalld "$p" ;;
            8) check_selinux ;;
            9) check_interfaces; check_gateway; check_dns; list_all_ports; check_firewalld; check_selinux ;;
            10)
                read -rp "Ziel-IP/Hostname (leer = ueberspringen): " t
                read -rp "Port (leer = ueberspringen): " p
                read -rp "Report zusaetzlich in Datei speichern? (j/N): " save
                if [[ "$save" =~ ^[jJ]$ ]]; then
                    logfile="/tmp/netcheck_$(date +%Y%m%d_%H%M%S).log"
                    check_all "$t" "$p" | tee "$logfile"
                    echo -e "\nReport gespeichert unter: $logfile"
                else
                    check_all "$t" "$p"
                fi
                ;;
            0) echo "Tschuess!"; exit 0 ;;
            *) echo "Ungueltige Auswahl." ;;
        esac
    done
else
    # Kein Flag gesetzt -> einfach alles ausfuehren, ohne Rueckfragen
    check_all "" ""
fi
 
