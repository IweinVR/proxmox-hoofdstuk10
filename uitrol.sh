#!/usr/bin/env bash
# =============================================================================
#  uitrol.sh
#
#  Rolt vanuit één Ubuntu 26.04-template een opgegeven aantal VM's uit op
#  Proxmox VE 9. Via cloud-init krijgt elke VM een hostnaam, een statisch IP,
#  DNS-instellingen, een gebruiker en een SSH-sleutel (en optioneel een
#  wachtwoord). De VM's starten meteen en ook automatisch bij elke opstart van
#  de host.
#
#  Fasen:
#    0. opties lezen, eventueel wachtwoord vragen, logbestand openen
#    1. controles vooraf: zolang één controle faalt, wordt niets gewijzigd
#    2. per VM: full clone + cloud-init- en hardware-instellingen
#    3. alle VM's starten
#    4. per VM wachten op de guest agent en cloud-init, services controleren
#    5. overzicht tonen
#
#  Gebruik:  ./uitrol.sh -n 2 [opties]          (uitleg: ./uitrol.sh --help)
# =============================================================================
set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Standaardwaarden. Elke waarde kun je met een optie aanpassen (zie --help).
# -----------------------------------------------------------------------------
AANTAL=""                       # verplicht: aantal VM's
PREFIX="ubu-h10"                # hostnaam = <prefix>-<volgnummer>, bv. ubu-h10-01
START_NR=1                      # eerste volgnummer in de hostnaam
START_ID=301                    # eerste VMID
START_IP="172.30.18.101"        # eerste IP-adres
MASKER=16                       # netmasker (prefixlengte)
GATEWAY="172.30.255.254"
DNS="172.30.255.254"
DOMEIN="test.internal"          # searchdomain; FQDN = hostnaam.domein
TEMPLATE=9000                   # VMID van de template
STORAGE="local-virtmach"        # storage voor de klonen
GEBRUIKER="student"             # cloud-init-gebruiker
SSHKEY=""                       # bestand met publieke sleutel(s)
WACHTWOORD_VRAGEN=0             # 1 = wachtwoord interactief vragen
GEHEUGEN=""                     # leeg = zoals in de template
CORES=""                        # leeg = zoals in de template
CPU="host"                      # CPU-type; host is nodig in deze geneste omgeving
SCHIJF=""                       # leeg = zoals in de template, anders bv. 20G
UPGRADE=0                       # 1 = apt upgrade bij de eerste opstart
TIMEOUT=600                     # seconden wachten op guest agent + cloud-init
TAG="h10-uitrol"                # tag waaraan verwijder.sh de VM's herkent
LOG_DIR="/var/log/h10-uitrol"
LOCKBESTAND="/run/lock/h10-uitrol.lock"
DRY_RUN=0

WW_HASH=""                      # intern: SHA-512-hash van het wachtwoord
AANGEMAAKT=()                   # intern: VMID's die dit script al aanmaakte

# -----------------------------------------------------------------------------
# Hulpfuncties voor uitvoer en foutafhandeling
# -----------------------------------------------------------------------------
tijd()      { date '+%Y-%m-%d %H:%M:%S'; }
info()      { printf '%s [INFO]    %s\n' "$(tijd)" "$*"; }
waarschuw() { printf '%s [LET OP]  %s\n' "$(tijd)" "$*" >&2; }
stop_fout() { printf '%s [FOUT]    %s\n' "$(tijd)" "$*" >&2; exit 1; }
stap()      { printf '\n========== %s ==========\n' "$*"; }

# Maakt een leesbare weergave van een commando, die je ook letterlijk kunt
# kopiëren: argumenten met spaties of speciale tekens krijgen aanhalingstekens.
toon_commando() {
    local arg uit=""
    for arg in "$@"; do
        if [[ $arg =~ ^[A-Za-z0-9_./:=,@%+-]+$ ]]; then uit+="$arg "; else uit+="${arg@Q} "; fi
    done
    printf '%s' "${uit% }"
}

# Toont een commando en voert het uit (bij --dry-run: alleen tonen).
# De waarde na --cipassword wordt nooit getoond of gelogd.
voer_uit() {
    local toon=() vorige="" arg
    for arg in "$@"; do
        if [[ $vorige == "--cipassword" ]]; then toon+=("********"); else toon+=("$arg"); fi
        vorige=$arg
    done
    if (( DRY_RUN )); then
        printf '%s [DRY-RUN] %s\n' "$(tijd)" "$(toon_commando "${toon[@]}")"
    else
        printf '%s [UITVOER] %s\n' "$(tijd)" "$(toon_commando "${toon[@]}")"
        "$@"
    fi
}

bij_fout() {
    printf '%s [FOUT]    Regel %s: "%s" mislukte (exitcode %s).\n' \
        "$(tijd)" "$2" "$3" "$1" >&2
}
trap 'bij_fout "$?" "$LINENO" "$BASH_COMMAND"' ERR

# Bij een onderbroken uitrol: tonen welke VM's al bestaan en hoe je opruimt.
na_afloop() {
    local code=$?
    if (( code != 0 && code != 2 && ${#AANGEMAAKT[@]} > 0 )); then
        waarschuw "De uitrol is onderbroken. Al aangemaakte VM's: ${AANGEMAAKT[*]}"
        waarschuw "Opruimen: ./verwijder.sh --van ${AANGEMAAKT[0]} --tot ${AANGEMAAKT[-1]}"
    fi
}
trap na_afloop EXIT

toon_hulp() {
    cat <<EOF
Gebruik: $0 -n AANTAL [opties]

Rolt AANTAL VM's uit vanuit een cloud-init-template, met hostnaam, statisch IP,
DNS, gebruiker en SSH-sleutel. De VM's starten meteen en bij elke hostboot.

Verplicht:
  -n, --aantal N         aantal VM's (1-50)

Naamgeving, ID's en netwerk:
  -p, --prefix TEKST     hostnaamprefix                  (standaard: $PREFIX)
      --start-nr N       eerste volgnummer               (standaard: $START_NR)
  -i, --start-id ID      eerste VMID                     (standaard: $START_ID)
  -a, --start-ip IP      eerste IP-adres                 (standaard: $START_IP)
      --masker N         prefixlengte                    (standaard: $MASKER)
      --gateway IP       gateway                         (standaard: $GATEWAY)
      --dns IP           DNS-server                      (standaard: $DNS)
      --domein NAAM      searchdomain                    (standaard: $DOMEIN)

Template en hardware:
  -t, --template ID      VMID van de template            (standaard: $TEMPLATE)
  -s, --storage NAAM     storage voor de klonen          (standaard: $STORAGE)
      --geheugen MIB     RAM per VM (standaard: zoals de template)
      --cores N          vCPU's per VM (standaard: zoals de template)
      --cpu TYPE         CPU-type per VM                 (standaard: $CPU)
      --schijf GROOTTE   systeemschijf vergroten, bv. 20G

Toegang:
  -u, --gebruiker NAAM   gebruiker in de VM              (standaard: $GEBRUIKER)
  -k, --sshkey BESTAND   publieke SSH-sleutel(s). Zonder deze optie wordt
                         /root/.ssh/id_ed25519.pub of id_rsa.pub gebruikt.
  -w, --wachtwoord-vragen
                         wachtwoord interactief vragen (voor console-login).
                         Niet-interactief kan via de omgevingsvariabele
                         CI_PASSWORD. Een wachtwoord als optie bestaat bewust
                         niet: dat zou in ps, de history en de log komen.

Overige:
      --upgrade          apt upgrade bij de eerste opstart (trager)
      --timeout SEC      max. wachttijd op agent en cloud-init (standaard: $TIMEOUT)
      --dry-run          alles controleren en tonen, maar niets wijzigen
  -h, --help             deze hulp tonen

Voorbeelden:
  $0 -n 2 --dry-run
  $0 -n 2 --wachtwoord-vragen
  $0 -n 3 --prefix web --start-id 310 --start-ip 172.30.18.110 --sshkey ~/sleutels.pub
EOF
}

vereis_waarde() {
    if [[ -z ${2:-} || ${2:0:1} == "-" ]]; then
        stop_fout "Optie $1 verwacht een waarde (zie --help)."
    fi
}

# --- IP-hulpfuncties: een IPv4-adres omzetten naar een getal en terug --------
geldig_ip() {
    local deel
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for deel in "${BASH_REMATCH[@]:1}"; do
        (( 10#$deel <= 255 )) || return 1
    done
}
ip_naar_getal() {
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    echo $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
}
getal_naar_ip() {
    local n=$1
    echo "$(( (n >> 24) & 255 )).$(( (n >> 16) & 255 )).$(( (n >> 8) & 255 )).$(( n & 255 ))"
}

# --- Controles op bestaande VM's en IP's -------------------------------------
# VMID vrij in de hele cluster (VM's én containers)?
vmid_vrij() { pvesh get /cluster/nextid --vmid "$1" >/dev/null 2>&1; }

# Staat het IP al in de configuratie van een VM of container (ook gestopte)?
ip_in_config() {
    local regex=${1//./\\.}
    grep -rlE --include='*.conf' "ip=${regex}/" /etc/pve/nodes 2>/dev/null || true
}

# Antwoordt er al iets op het IP? Eerst ping; een toestel dat ping blokkeert,
# beantwoordt meestal nog wel ARP en staat dan als REACHABLE in de buurtabel.
ip_antwoordt() {
    if ping -c 1 -W 1 "$1" >/dev/null 2>&1; then return 0; fi
    ip neigh show "$1" 2>/dev/null | grep -qw REACHABLE
}

# --- Guest agent ---------------------------------------------------------------
# Wacht tot de QEMU guest agent in de VM antwoordt (of tot de deadline).
wacht_op_agent() {
    until qm guest cmd "$1" ping >/dev/null 2>&1; do
        if (( $(date +%s) >= DEADLINE )); then return 1; fi
        sleep 5
    done
}

# Voert een commando uit in de VM via de guest agent; geeft JSON terug.
gast_exec() {
    local id=$1 wacht=$2
    shift 2
    qm guest exec "$id" --timeout "$wacht" -- "$@" 2>/dev/null || true
}

# Haalt een getal (bv. exitcode) uit de JSON van 'qm guest exec'.
json_getal() {
    grep -oE "\"$2\" *: *-?[0-9]+" <<<"$1" | grep -oE -- '-?[0-9]+$' | head -n 1 || true
}

# Haalt de standaarduitvoer (out-data) uit de JSON; \n wordt een spatie.
json_uitvoer() {
    local s
    s=$(grep -o '"out-data" *: *"[^"]*"' <<<"$1" | sed 's/^"out-data" *: *"//; s/"$//' || true)
    s=${s//\\n/ }
    printf '%s' "${s% }"
}

# Eerste IPv4-adres (geen 127.x) dat de guest agent meldt.
agent_ip() {
    qm guest cmd "$1" network-get-interfaces 2>/dev/null \
        | grep -oE '"ip-address" *: *"([0-9]{1,3}\.){3}[0-9]{1,3}"' \
        | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' \
        | grep -v '^127\.' | head -n 1 || true
}

# =============================================================================
# 0. Opties lezen
# =============================================================================
while (( $# > 0 )); do
    case $1 in
        -n|--aantal)    vereis_waarde "$1" "${2:-}"; AANTAL=$2;    shift 2 ;;
        -p|--prefix)    vereis_waarde "$1" "${2:-}"; PREFIX=$2;    shift 2 ;;
        --start-nr)     vereis_waarde "$1" "${2:-}"; START_NR=$2;  shift 2 ;;
        -i|--start-id)  vereis_waarde "$1" "${2:-}"; START_ID=$2;  shift 2 ;;
        -a|--start-ip)  vereis_waarde "$1" "${2:-}"; START_IP=$2;  shift 2 ;;
        --masker)       vereis_waarde "$1" "${2:-}"; MASKER=$2;    shift 2 ;;
        --gateway)      vereis_waarde "$1" "${2:-}"; GATEWAY=$2;   shift 2 ;;
        --dns)          vereis_waarde "$1" "${2:-}"; DNS=$2;       shift 2 ;;
        --domein)       vereis_waarde "$1" "${2:-}"; DOMEIN=$2;    shift 2 ;;
        -t|--template)  vereis_waarde "$1" "${2:-}"; TEMPLATE=$2;  shift 2 ;;
        -s|--storage)   vereis_waarde "$1" "${2:-}"; STORAGE=$2;   shift 2 ;;
        --geheugen)     vereis_waarde "$1" "${2:-}"; GEHEUGEN=$2;  shift 2 ;;
        --cores)        vereis_waarde "$1" "${2:-}"; CORES=$2;     shift 2 ;;
        --cpu)          vereis_waarde "$1" "${2:-}"; CPU=$2;       shift 2 ;;
        --schijf)       vereis_waarde "$1" "${2:-}"; SCHIJF=$2;    shift 2 ;;
        -u|--gebruiker) vereis_waarde "$1" "${2:-}"; GEBRUIKER=$2; shift 2 ;;
        -k|--sshkey)    vereis_waarde "$1" "${2:-}"; SSHKEY=$2;    shift 2 ;;
        -w|--wachtwoord-vragen) WACHTWOORD_VRAGEN=1; shift ;;
        --upgrade)      UPGRADE=1; shift ;;
        --timeout)      vereis_waarde "$1" "${2:-}"; TIMEOUT=$2;   shift 2 ;;
        --dry-run)      DRY_RUN=1; shift ;;
        -h|--help)      toon_hulp; exit 0 ;;
        *)              stop_fout "Onbekende optie: $1 (zie --help)." ;;
    esac
done

# --- Syntaxcontrole van de opties (nog zonder Proxmox te raadplegen) --------
[[ -n $AANTAL ]] || stop_fout "Geef het aantal VM's op met -n (zie --help)."
for var in AANTAL START_NR START_ID MASKER TEMPLATE TIMEOUT; do
    [[ ${!var} =~ ^[0-9]+$ ]] || stop_fout "$var moet een positief geheel getal zijn (nu: '${!var}')."
done
if (( AANTAL < 1 || AANTAL > 50 )); then stop_fout "Aantal moet tussen 1 en 50 liggen."; fi
if (( START_ID < 100 )); then stop_fout "VMID's beginnen in Proxmox bij 100."; fi
if (( MASKER < 8 || MASKER > 30 )); then stop_fout "Masker moet tussen 8 en 30 liggen."; fi
PREFIX=${PREFIX,,}                              # hostnamen in kleine letters
for ip_var in START_IP GATEWAY DNS; do
    geldig_ip "${!ip_var}" || stop_fout "$ip_var '${!ip_var}' is geen geldig IPv4-adres."
done
if [[ -n $GEHEUGEN && ! $GEHEUGEN =~ ^[0-9]+$ ]]; then stop_fout "Geheugen moet een getal (MiB) zijn."; fi
if [[ -n $CORES && ! $CORES =~ ^[0-9]+$ ]]; then stop_fout "Cores moet een getal zijn."; fi
if [[ -n $SCHIJF && ! $SCHIJF =~ ^[0-9]+G$ ]]; then stop_fout "Schijfgrootte moet in de vorm 20G staan."; fi
[[ $GEBRUIKER =~ ^[a-z_][a-z0-9_-]*$ ]] || stop_fout "Gebruikersnaam '$GEBRUIKER' is ongeldig."
[[ $DOMEIN =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || stop_fout "Domein '$DOMEIN' is ongeldig."

(( EUID == 0 )) || stop_fout "Start dit script als root op de Proxmox-host."

# --- Wachtwoord (vóór het logbestand, zodat er niets van in de log komt) ----
# We maken zelf een SHA-512-hash met openssl; Proxmox aanvaardt een hash bij
# --cipassword en zet die ongewijzigd in de cloud-init-gegevens. Zo staat het
# leesbare wachtwoord nergens: niet in ps, niet in de history, niet in de log.
if (( WACHTWOORD_VRAGEN )); then
    [[ -t 0 ]] || stop_fout "--wachtwoord-vragen werkt alleen in een terminal. Gebruik anders CI_PASSWORD."
    read -rsp "Wachtwoord voor gebruiker '$GEBRUIKER': " WW1; echo
    read -rsp "Herhaal het wachtwoord: " WW2; echo
    [[ $WW1 == "$WW2" ]] || stop_fout "De wachtwoorden zijn niet gelijk."
    (( ${#WW1} >= 8 )) || stop_fout "Gebruik minstens 8 tekens."
    WW_HASH=$(printf '%s\n' "$WW1" | openssl passwd -6 -stdin)
    unset WW1 WW2
elif [[ -n ${CI_PASSWORD:-} ]]; then
    WW_HASH=$(printf '%s\n' "$CI_PASSWORD" | openssl passwd -6 -stdin)
fi

# --- SSH-sleutel ---------------------------------------------------------------
if [[ -z $SSHKEY ]]; then
    for kandidaat in /root/.ssh/id_ed25519.pub /root/.ssh/id_rsa.pub; do
        if [[ -f $kandidaat ]]; then SSHKEY=$kandidaat; break; fi
    done
fi
if [[ -n $SSHKEY ]]; then
    [[ -f $SSHKEY ]] || stop_fout "SSH-sleutelbestand '$SSHKEY' bestaat niet."
    grep -qE '^(ssh-(ed25519|rsa)|ecdsa-sha2-|sk-)' "$SSHKEY" \
        || stop_fout "'$SSHKEY' bevat geen publieke SSH-sleutel."
fi
if [[ -z $SSHKEY && -z $WW_HASH ]]; then
    stop_fout "Geen SSH-sleutel en geen wachtwoord: je zou niet kunnen inloggen. Gebruik --sshkey of --wachtwoord-vragen."
fi

# --- Logbestand en vergrendeling -----------------------------------------------
mkdir -p "$LOG_DIR"
LOGBESTAND="$LOG_DIR/uitrol-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOGBESTAND") 2>&1
info "Logbestand: $LOGBESTAND"
if (( DRY_RUN )); then info "DRY-RUN: er wordt niets gewijzigd."; fi

# Voorkomt dat twee uitrol- of verwijderscripts tegelijk lopen.
exec 9>"$LOCKBESTAND"
flock -n 9 || stop_fout "Er loopt al een uitrol.sh of verwijder.sh."

# =============================================================================
stap "1/5 Controles vooraf"
# =============================================================================
for cmd in qm pvesh pvesm ping ip openssl flock; do
    command -v "$cmd" >/dev/null 2>&1 \
        || stop_fout "Commando '$cmd' ontbreekt. Draai je dit wel op de Proxmox-host?"
done

# Template: moet bestaan op deze node, een template zijn en een cloud-init-drive
# hebben. Bij --dry-run mag de template nog ontbreken: dan lopen de andere
# controles (VMID's, namen, IP's) toch, zodat je ze vooraf kunt testen.
if TPL_CONFIG=$(qm config "$TEMPLATE" 2>/dev/null); then
    grep -qx 'template: 1' <<<"$TPL_CONFIG" || stop_fout "VM $TEMPLATE is geen template."
    grep -qE '^(ide|scsi|sata)[0-9]+:.*cloudinit' <<<"$TPL_CONFIG" \
        || stop_fout "Template $TEMPLATE heeft geen cloud-init-drive."
    if ! grep -q '^agent:.*1' <<<"$TPL_CONFIG"; then
        waarschuw "In template $TEMPLATE staat de guest agent niet aan; uitrol.sh zet hem aan per VM."
    fi
    info "Template $TEMPLATE is in orde ($(sed -n 's/^name: //p' <<<"$TPL_CONFIG"))."
elif (( DRY_RUN )); then
    waarschuw "Template $TEMPLATE bestaat (nog) niet. Een echte uitrol stopt hier; de dry-run gaat verder."
else
    stop_fout "Template $TEMPLATE bestaat niet op deze node. Bouw ze eerst met bouw-template.sh."
fi

# Storage: alleen de gekozen storage bevragen (configuratie, daarna status).
STORAGE_CONFIG=$(pvesh get "/storage/$STORAGE" --output-format json 2>/dev/null) \
    || stop_fout "Storage '$STORAGE' bestaat niet."
grep -qE '"content" *: *"[^"]*images' <<<"$STORAGE_CONFIG" \
    || stop_fout "Storage '$STORAGE' aanvaardt geen VM-schijven (content 'images')."
STORAGE_STATUS=$(pvesm status --storage "$STORAGE" 2>/dev/null | awk 'NR > 1 {print $3}' || true)
[[ $STORAGE_STATUS == "active" ]] \
    || stop_fout "Storage '$STORAGE' is niet actief (status: ${STORAGE_STATUS:-onbekend})."
info "Storage '$STORAGE' is actief en aanvaardt VM-schijven."

if [[ -n $SSHKEY ]]; then info "SSH-sleutel: $SSHKEY"; else waarschuw "Geen SSH-sleutel: alleen inloggen met wachtwoord (console)."; fi
if [[ -n $WW_HASH ]]; then info "Wachtwoord: ingesteld (alleen als hash doorgegeven)."; fi

# Netwerkberekeningen
MASKER_GETAL=$(( (0xFFFFFFFF << (32 - MASKER)) & 0xFFFFFFFF ))
NETWERK=$(( $(ip_naar_getal "$GATEWAY") & MASKER_GETAL ))
BROADCAST=$(( NETWERK | (~MASKER_GETAL & 0xFFFFFFFF) ))
START_IP_GETAL=$(ip_naar_getal "$START_IP")
GW_GETAL=$(ip_naar_getal "$GATEWAY")
HOST_IPS=$(ip -4 -o addr show | awk '{split($4, a, "/"); print a[1]}')
BESTAANDE_NAMEN=$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null \
    | grep -oE '"name" *: *"[^"]*"' | sed 's/.*: *"//; s/"$//' || true)

IDS=(); NAMEN=(); IPS=(); PROBLEMEN=()
for (( i = 0; i < AANTAL; i++ )); do
    id=$(( START_ID + i ))
    naam=$(printf '%s-%02d' "$PREFIX" $(( START_NR + i )))
    ip_getal=$(( START_IP_GETAL + i ))
    ip=$(getal_naar_ip "$ip_getal")
    IDS+=("$id"); NAMEN+=("$naam"); IPS+=("$ip")

    # VMID
    if ! vmid_vrij "$id"; then PROBLEMEN+=("VMID $id is al in gebruik."); fi
    # Hostnaam: geldige DNS-naam en nog niet in gebruik
    if [[ ! $naam =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        PROBLEMEN+=("Hostnaam '$naam' is geen geldige DNS-naam.")
    fi
    if grep -qx -- "$naam" <<<"$BESTAANDE_NAMEN"; then
        PROBLEMEN+=("Er bestaat al een VM met de naam '$naam'.")
    fi
    # IP: binnen het subnet, geen netwerk-/broadcastadres, geen gateway of host-IP
    if (( (ip_getal & MASKER_GETAL) != NETWERK )); then
        PROBLEMEN+=("IP $ip valt buiten het subnet van gateway $GATEWAY/$MASKER.")
    elif (( ip_getal == NETWERK || ip_getal == BROADCAST )); then
        PROBLEMEN+=("IP $ip is het netwerk- of broadcastadres.")
    elif (( ip_getal == GW_GETAL )); then
        PROBLEMEN+=("IP $ip is het adres van de gateway.")
    fi
    if grep -qx -- "$ip" <<<"$HOST_IPS"; then
        PROBLEMEN+=("IP $ip is een adres van deze Proxmox-host.")
    fi
    gevonden=$(ip_in_config "$ip")
    if [[ -n $gevonden ]]; then
        PROBLEMEN+=("IP $ip staat al in de configuratie van: $(tr '\n' ' ' <<<"$gevonden")")
    fi
    if ip_antwoordt "$ip"; then
        PROBLEMEN+=("IP $ip antwoordt al op het netwerk (ping/ARP).")
    fi
    info "Gepland: VM $id  $naam.$DOMEIN  $ip/$MASKER"
done

if (( ${#PROBLEMEN[@]} > 0 )); then
    for p in "${PROBLEMEN[@]}"; do waarschuw "$p"; done
    stop_fout "${#PROBLEMEN[@]} probleem/problemen gevonden. Er is niets gewijzigd."
fi
info "Alle controles geslaagd."

# =============================================================================
stap "2/5 Klonen en configureren"
# =============================================================================
BESCHRIJVING="Uitgerold met uitrol.sh op $(date '+%Y-%m-%d %H:%M') vanuit template $TEMPLATE."
for (( i = 0; i < AANTAL; i++ )); do
    id=${IDS[i]}; naam=${NAMEN[i]}; ip=${IPS[i]}
    info "VM $id ($naam, $ip): full clone van template $TEMPLATE"

    # Full clone: een volledig onafhankelijke kopie van de schijf (geen linked
    # clone), zodat de VM los van de template blijft werken.
    voer_uit qm clone "$TEMPLATE" "$id" --name "$naam" --full 1 --storage "$STORAGE"
    if (( ! DRY_RUN )); then AANGEMAAKT+=("$id"); fi

    # Cloud-init en hardware. Proxmox gebruikt de VM-naam als hostnaam;
    # met het searchdomain wordt de FQDN bv. ubu-h10-01.test.internal.
    instellingen=(
        --ipconfig0 "ip=$ip/$MASKER,gw=$GATEWAY"   # statisch IP + gateway
        --nameserver "$DNS"
        --searchdomain "$DOMEIN"
        --ciuser "$GEBRUIKER"
        --ciupgrade "$UPGRADE"
        --cpu "$CPU"                               # host: nodig in geneste omgeving
        --agent enabled=1                          # QEMU guest agent
        --onboot 1                                 # automatisch starten bij hostboot
        --tags "$TAG"
        --description "$BESCHRIJVING"
    )
    if [[ -n $SSHKEY ]];   then instellingen+=(--sshkeys "$SSHKEY"); fi
    if [[ -n $WW_HASH ]];  then instellingen+=(--cipassword "$WW_HASH"); fi
    if [[ -n $GEHEUGEN ]]; then instellingen+=(--memory "$GEHEUGEN"); fi
    if [[ -n $CORES ]];    then instellingen+=(--cores "$CORES"); fi
    voer_uit qm set "$id" "${instellingen[@]}"

    if [[ -n $SCHIJF ]]; then
        voer_uit qm disk resize "$id" scsi0 "$SCHIJF"
    fi
done

# =============================================================================
stap "3/5 Starten"
# =============================================================================
for id in "${IDS[@]}"; do
    voer_uit qm start "$id"
done

if (( DRY_RUN )); then
    info "DRY-RUN klaar: er is niets aangemaakt of gestart."
    exit 0
fi

# =============================================================================
stap "4/5 Wachten op guest agent en cloud-init"
# =============================================================================
DEADLINE=$(( $(date +%s) + TIMEOUT ))
RES_IP=(); RES_FQDN=(); RES_CI=(); RES_SVC=()
FOUT_AANTAL=0
for (( i = 0; i < AANTAL; i++ )); do
    id=${IDS[i]}
    ag_ip="-"; fqdn="-"; ci="-"; svc="-"
    info "VM $id: wachten op de QEMU guest agent ..."
    if wacht_op_agent "$id"; then
        info "VM $id: guest agent antwoordt."

        # cloud-init status --wait blokkeert tot cloud-init klaar is.
        rest=$(( DEADLINE - $(date +%s) ))
        if (( rest < 30 )); then rest=30; fi
        uit=$(gast_exec "$id" "$rest" cloud-init status --wait)
        ci=$(json_uitvoer "$uit" | grep -oE 'status: [a-z]+' | cut -d' ' -f2 || true)
        ci=${ci:-onbekend}

        # Draaien de voorgeïnstalleerde services?
        uit=$(gast_exec "$id" 30 systemctl is-active apache2 named smbd)
        svc=$(json_uitvoer "$uit")
        svc=${svc// //}
        uit=$(gast_exec "$id" 30 hostname --fqdn)
        fqdn=$(json_uitvoer "$uit")
        ag_ip=$(agent_ip "$id")
        info "VM $id: cloud-init=$ci, services=$svc, fqdn=$fqdn, ip=$ag_ip"
    else
        waarschuw "VM $id: geen antwoord van de guest agent binnen $TIMEOUT seconden."
    fi
    if [[ $ci != "done" || $svc != "active/active/active" || $ag_ip != "${IPS[i]}" ]]; then
        FOUT_AANTAL=$(( FOUT_AANTAL + 1 ))
    fi
    RES_IP+=("$ag_ip"); RES_FQDN+=("${fqdn:--}"); RES_CI+=("$ci"); RES_SVC+=("$svc")
done

# =============================================================================
stap "5/5 Overzicht"
# =============================================================================
printf '%-6s %-12s %-16s %-16s %-28s %-10s %s\n' \
    VMID NAAM "IP (config)" "IP (agent)" FQDN cloud-init "apache2/named/smbd"
for (( i = 0; i < AANTAL; i++ )); do
    printf '%-6s %-12s %-16s %-16s %-28s %-10s %s\n' \
        "${IDS[i]}" "${NAMEN[i]}" "${IPS[i]}" "${RES_IP[i]}" "${RES_FQDN[i]}" "${RES_CI[i]}" "${RES_SVC[i]}"
done

echo
if (( FOUT_AANTAL > 0 )); then
    waarschuw "$FOUT_AANTAL VM('s) zijn niet volledig in orde. Bekijk de console in Proxmox of $LOGBESTAND."
    exit 2
fi
info "Uitrol geslaagd. Inloggen: ssh $GEBRUIKER@${IPS[0]}"
info "Verwijderen: ./verwijder.sh --van ${IDS[0]} --tot ${IDS[-1]}"
