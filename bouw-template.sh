#!/usr/bin/env bash
# =============================================================================
#  bouw-template.sh
#
#  Bouwt op een Proxmox VE 9-host een Ubuntu Server 26.04 LTS-template met
#  cloud-init, de QEMU guest agent en de voorgeïnstalleerde packages bind9,
#  apache2 en samba.
#
#  Stappen:
#    1. controles: root, Proxmox-commando's, storage, bridge en vrije VMID
#    2. het officiële Ubuntu 26.04 cloud image downloaden en de SHA256 controleren
#    3. een werkkopie maken, vergroten en offline aanpassen met virt-customize
#    4. een VM aanmaken met die schijf, een cloud-init-drive, een seriële
#       console en de guest agent
#    5. de VM omzetten naar een template
#
#  Gebruik:  ./bouw-template.sh [opties]        (uitleg: ./bouw-template.sh --help)
#  Vereist:  root op de Proxmox-host, internettoegang en het pakket
#            libguestfs-tools (voor virt-customize)
# =============================================================================
set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Standaardwaarden. Elke waarde kun je met een optie aanpassen (zie --help).
# -----------------------------------------------------------------------------
VMID=9000                                   # ID van de template
NAAM="ubuntu-2604-template"                 # naam van de template in Proxmox
STORAGE="local-virtmach"                    # storage voor de VM-schijven
BRIDGE="vmbr0"                              # netwerkbridge
SCHIJF="10G"                                # grootte van de systeemschijf
GEHEUGEN=2048                               # RAM in MiB
CORES=2                                     # aantal vCPU's
CPU="host"                                  # CPU-type; host is nodig in deze geneste omgeving
GEBRUIKER="student"                         # standaardgebruiker voor cloud-init
IMAGE_DIR="/root/h10-images"                # map voor het gedownloade image
IMAGE_URL="https://cloud-images.ubuntu.com/releases/resolute/release"
IMAGE_BESTAND="ubuntu-26.04-server-cloudimg-amd64.img"
PACKAGES="qemu-guest-agent,bind9,apache2,samba"
TIJDZONE="Europe/Brussels"
TAG="h10-template"                          # Proxmox-tag waaraan je de template herkent
LOG_DIR="/var/log/h10-uitrol"               # map voor de logbestanden
DRY_RUN=0                                   # 1 = alleen tonen, niets uitvoeren
VERVANG=0                                   # 1 = bestaande h10-template vervangen
VERWIJDER_OUD=0                             # intern: oude template verwijderen?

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

# Voert een commando uit en toont het eerst. Bij --dry-run wordt het alleen
# getoond.
voer_uit() {
    if (( DRY_RUN )); then
        printf '%s [DRY-RUN] %s\n' "$(tijd)" "$(toon_commando "$@")"
    else
        printf '%s [UITVOER] %s\n' "$(tijd)" "$(toon_commando "$@")"
        "$@"
    fi
}

# Wordt automatisch aangeroepen als een commando onverwacht mislukt (set -e).
bij_fout() {
    printf '%s [FOUT]    Regel %s: "%s" mislukte (exitcode %s).\n' \
        "$(tijd)" "$2" "$3" "$1" >&2
}
trap 'bij_fout "$?" "$LINENO" "$BASH_COMMAND"' ERR

toon_hulp() {
    cat <<EOF
Gebruik: $0 [opties]

Bouwt een Ubuntu Server 26.04 LTS-template (cloud-init, QEMU guest agent,
bind9, apache2, samba) op deze Proxmox-host.

Opties:
  --vmid ID          ID van de template                (standaard: $VMID)
  --naam NAAM        naam van de template              (standaard: $NAAM)
  --storage NAAM     storage voor de schijven          (standaard: $STORAGE)
  --bridge NAAM      netwerkbridge                     (standaard: $BRIDGE)
  --schijf GROOTTE   grootte systeemschijf, bv. 10G    (standaard: $SCHIJF)
  --geheugen MIB     RAM in MiB                        (standaard: $GEHEUGEN)
  --cores AANTAL     aantal vCPU's                     (standaard: $CORES)
  --cpu TYPE         CPU-type                          (standaard: $CPU)
  --gebruiker NAAM   standaard cloud-init-gebruiker    (standaard: $GEBRUIKER)
  --image-url URL    map met het cloud image en SHA256SUMS
                     (standaard: $IMAGE_URL)
  --vervang          bestaande template met dezelfde VMID vervangen
                     (alleen als die template de tag '$TAG' heeft)
  --dry-run          alles controleren en tonen, maar niets wijzigen
  -h, --help         deze hulp tonen

Voorbeelden:
  $0 --dry-run
  $0
  $0 --vmid 9001 --schijf 16G
EOF
}

# Controleert of een optie die een waarde nodig heeft er ook een kreeg.
vereis_waarde() {
    if [[ -z ${2:-} || ${2:0:1} == "-" ]]; then
        stop_fout "Optie $1 verwacht een waarde (zie --help)."
    fi
}

# -----------------------------------------------------------------------------
# Opties lezen
# -----------------------------------------------------------------------------
while (( $# > 0 )); do
    case $1 in
        --vmid)      vereis_waarde "$1" "${2:-}"; VMID=$2;      shift 2 ;;
        --naam)      vereis_waarde "$1" "${2:-}"; NAAM=$2;      shift 2 ;;
        --storage)   vereis_waarde "$1" "${2:-}"; STORAGE=$2;   shift 2 ;;
        --bridge)    vereis_waarde "$1" "${2:-}"; BRIDGE=$2;    shift 2 ;;
        --schijf)    vereis_waarde "$1" "${2:-}"; SCHIJF=$2;    shift 2 ;;
        --geheugen)  vereis_waarde "$1" "${2:-}"; GEHEUGEN=$2;  shift 2 ;;
        --cores)     vereis_waarde "$1" "${2:-}"; CORES=$2;     shift 2 ;;
        --cpu)       vereis_waarde "$1" "${2:-}"; CPU=$2;       shift 2 ;;
        --gebruiker) vereis_waarde "$1" "${2:-}"; GEBRUIKER=$2; shift 2 ;;
        --image-url) vereis_waarde "$1" "${2:-}"; IMAGE_URL=$2; shift 2 ;;
        --vervang)   VERVANG=1; shift ;;
        --dry-run)   DRY_RUN=1; shift ;;
        -h|--help)   toon_hulp; exit 0 ;;
        *)           stop_fout "Onbekende optie: $1 (zie --help)." ;;
    esac
done

# Eenvoudige controle van de opgegeven waarden
if [[ ! $VMID =~ ^[0-9]+$ ]] || (( VMID < 100 )); then
    stop_fout "VMID moet een getal vanaf 100 zijn."
fi
[[ $NAAM =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || stop_fout "Naam '$NAAM' is geen geldige DNS-naam (kleine letters, cijfers, koppelteken)."
[[ $SCHIJF =~ ^[0-9]+G$ ]] || stop_fout "Schijfgrootte moet in de vorm 10G staan."
[[ $GEHEUGEN =~ ^[0-9]+$ ]] || stop_fout "Geheugen moet een getal (MiB) zijn."
[[ $CORES =~ ^[0-9]+$ ]] || stop_fout "Cores moet een getal zijn."

# -----------------------------------------------------------------------------
# Root en logbestand. Vanaf hier gaat alle uitvoer ook naar het logbestand.
# -----------------------------------------------------------------------------
(( EUID == 0 )) || stop_fout "Start dit script als root op de Proxmox-host."
mkdir -p "$LOG_DIR"
LOGBESTAND="$LOG_DIR/bouw-template-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOGBESTAND") 2>&1
info "Logbestand: $LOGBESTAND"
if (( DRY_RUN )); then info "DRY-RUN: er wordt niets gewijzigd."; fi

# -----------------------------------------------------------------------------
stap "1/5 Controles"
# -----------------------------------------------------------------------------
for cmd in qm pvesm pvesh qemu-img sha256sum curl ip; do
    command -v "$cmd" >/dev/null 2>&1 \
        || stop_fout "Commando '$cmd' ontbreekt. Draai je dit wel op de Proxmox-host?"
done

if ! command -v virt-customize >/dev/null 2>&1; then
    if (( DRY_RUN )); then
        waarschuw "virt-customize ontbreekt (apt install libguestfs-tools). Een echte run stopt hier."
    else
        stop_fout "virt-customize ontbreekt. Installeer het eerst: apt install libguestfs-tools"
    fi
fi

# Storage: we bevragen alleen de gekozen storage (andere storages, zoals een
# SAN of NFS-share, blijven buiten schot). Eerst de configuratie: bestaat ze
# en aanvaardt ze VM-schijven ('images')? Daarna haar status.
STORAGE_CONFIG=$(pvesh get "/storage/$STORAGE" --output-format json 2>/dev/null) \
    || stop_fout "Storage '$STORAGE' bestaat niet."
grep -qE '"content" *: *"[^"]*images' <<<"$STORAGE_CONFIG" \
    || stop_fout "Storage '$STORAGE' aanvaardt geen VM-schijven (content 'images')."
STORAGE_STATUS=$(pvesm status --storage "$STORAGE" 2>/dev/null | awk 'NR > 1 {print $3}' || true)
[[ $STORAGE_STATUS == "active" ]] \
    || stop_fout "Storage '$STORAGE' is niet actief (status: ${STORAGE_STATUS:-onbekend})."
info "Storage '$STORAGE' is actief en aanvaardt VM-schijven."

ip link show "$BRIDGE" >/dev/null 2>&1 || stop_fout "Bridge '$BRIDGE' bestaat niet."
info "Bridge '$BRIDGE' bestaat."

# VMID: pvesh /cluster/nextid geeft een fout als het ID al ergens in de
# cluster gebruikt wordt (VM of container).
if pvesh get /cluster/nextid --vmid "$VMID" >/dev/null 2>&1; then
    info "VMID $VMID is vrij."
elif (( VERVANG )); then
    CONFIG=$(qm config "$VMID" 2>/dev/null) \
        || stop_fout "VMID $VMID is in gebruik, maar niet als VM op deze node."
    grep -qx 'template: 1' <<<"$CONFIG" \
        || stop_fout "VMID $VMID is geen template: --vervang weigert."
    TAGS=$(sed -n 's/^tags: //p' <<<"$CONFIG" | tr ';, ' '\n')
    grep -qx -- "$TAG" <<<"$TAGS" \
        || stop_fout "Template $VMID heeft de tag '$TAG' niet: --vervang weigert."
    waarschuw "De bestaande template $VMID wordt vervangen zodra het nieuwe image klaar is."
    VERWIJDER_OUD=1
else
    stop_fout "VMID $VMID bestaat al. Kies een ander ID met --vmid, of gebruik --vervang (alleen voor een eerder gebouwde h10-template)."
fi

# -----------------------------------------------------------------------------
stap "2/5 Ubuntu 26.04 cloud image downloaden"
# -----------------------------------------------------------------------------
IMAGE_PAD="$IMAGE_DIR/$IMAGE_BESTAND"
if (( DRY_RUN )); then
    if curl -fsSI "$IMAGE_URL/$IMAGE_BESTAND" >/dev/null; then
        info "Image is bereikbaar: $IMAGE_URL/$IMAGE_BESTAND"
    else
        waarschuw "Image is NIET bereikbaar: $IMAGE_URL/$IMAGE_BESTAND"
    fi
else
    mkdir -p "$IMAGE_DIR"
    curl -fsSL -o "$IMAGE_DIR/SHA256SUMS" "$IMAGE_URL/SHA256SUMS"
    # Een regel in SHA256SUMS ziet eruit als: <hash> *<bestandsnaam>
    VERWACHT=$(awk -v f="$IMAGE_BESTAND" '$2 == f || $2 == "*" f {print $1}' "$IMAGE_DIR/SHA256SUMS")
    [[ -n $VERWACHT ]] || stop_fout "Geen checksum gevonden voor $IMAGE_BESTAND in SHA256SUMS."

    if [[ -f $IMAGE_PAD ]] && sha256sum --check --status <<<"$VERWACHT  $IMAGE_PAD"; then
        info "Image staat al lokaal en de checksum klopt: download overgeslagen."
    else
        info "Downloaden: $IMAGE_URL/$IMAGE_BESTAND"
        curl -fL --progress-bar -o "$IMAGE_PAD.part" "$IMAGE_URL/$IMAGE_BESTAND"
        sha256sum --check --status <<<"$VERWACHT  $IMAGE_PAD.part" \
            || stop_fout "De checksum van de download klopt niet: bestand beschadigd."
        mv "$IMAGE_PAD.part" "$IMAGE_PAD"
        info "Download klaar, checksum klopt."
    fi
fi

# -----------------------------------------------------------------------------
stap "3/5 Image aanpassen met virt-customize"
# -----------------------------------------------------------------------------
# We werken op een kopie, zodat het originele image herbruikbaar blijft.
WERK_IMG="$IMAGE_DIR/h10-template-werk.qcow2"
voer_uit cp --sparse=always "$IMAGE_PAD" "$WERK_IMG"

# De schijf van het cloud image is maar 3,5 GB. We vergroten ze eerst, zodat de
# packages zeker passen. growpart vergroot daarna partitie 1 (de rootpartitie,
# die achteraan op de schijf staat) en resize2fs het bestandssysteem.
voer_uit qemu-img resize -f qcow2 "$WERK_IMG" "$SCHIJF"

# virt-customize start een kleine hulp-VM (libguestfs) en voert de opdrachten
# uit op de schijf, zonder het Ubuntu-systeem zelf op te starten:
#   --install      packages installeren (apt-get update + install)
#   --run-command  willekeurig commando in het Ubuntu-systeem
#   --timezone     tijdzone instellen
#   --write        een bestand schrijven (info over de build)
#   --truncate     /etc/machine-id leegmaken: elke kloon krijgt bij de eerste
#                  opstart een eigen, unieke machine-id
# growpart geeft exitcode 1 als er niets te vergroten valt; dat is geen fout.
# shellcheck disable=SC2016  # $rc moet in het Ubuntu-systeem uitgewerkt worden
voer_uit virt-customize -a "$WERK_IMG" \
    --run-command 'growpart /dev/sda 1; rc=$?; [ "$rc" -le 1 ] && resize2fs /dev/sda1' \
    --install "$PACKAGES" \
    --run-command 'systemctl enable apache2 named smbd' \
    --timezone "$TIJDZONE" \
    --write "/etc/h10-template:Gebouwd door bouw-template.sh op $(date '+%Y-%m-%d %H:%M')" \
    --run-command 'apt-get clean && rm -rf /var/lib/apt/lists/*' \
    --truncate /etc/machine-id

# -----------------------------------------------------------------------------
stap "4/5 VM $VMID aanmaken"
# -----------------------------------------------------------------------------
if (( VERWIJDER_OUD )); then
    voer_uit qm destroy "$VMID" --purge 1
fi

# Uitleg van de belangrijkste opties:
#   --scsi0 ...import-from=   importeert het aangepaste image als systeemschijf
#   --ide2 STORAGE:cloudinit  cloud-init-drive: Proxmox zet hier hostnaam, IP,
#                             gebruiker en SSH-sleutel op voor de VM
#   --cpu host                de VM ziet de CPU van de host. Nodig in deze geneste
#                             omgeving: met de standaardtypes start de VM niet
#                             (fout over de CPU-feature cmp-legacy).
#   --serial0/--vga serial0   seriële console (cloud images verwachten die)
#   --agent enabled=1         Proxmox praat met de QEMU guest agent in de VM
#   --ciupgrade 0             geen automatische 'apt upgrade' bij de eerste
#                             opstart (maakt de uitrol veel sneller)
voer_uit qm create "$VMID" \
    --name "$NAAM" \
    --description "Ubuntu Server 26.04 LTS-template (cloud-init, guest agent, bind9, apache2, samba). Gebouwd met bouw-template.sh op $(date '+%Y-%m-%d')." \
    --ostype l26 \
    --cpu "$CPU" --cores "$CORES" --memory "$GEHEUGEN" \
    --scsihw virtio-scsi-single \
    --scsi0 "$STORAGE:0,import-from=$WERK_IMG,discard=on,ssd=1,iothread=1" \
    --ide2 "$STORAGE:cloudinit" \
    --boot order=scsi0 \
    --net0 "virtio,bridge=$BRIDGE" \
    --serial0 socket --vga serial0 \
    --agent enabled=1,fstrim_cloned_disks=1 \
    --ciuser "$GEBRUIKER" --ciupgrade 0 \
    --tags "$TAG"

# -----------------------------------------------------------------------------
stap "5/5 Omzetten naar template"
# -----------------------------------------------------------------------------
# Een template kan niet meer starten; je kunt er alleen klonen van maken.
voer_uit qm template "$VMID"
voer_uit rm -f "$WERK_IMG"

if (( ! DRY_RUN )); then
    info "Configuratie van template $VMID:"
    qm config "$VMID"
fi
info "Klaar. Rol nu VM's uit met: ./uitrol.sh -n 2"
