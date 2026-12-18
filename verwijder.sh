#!/usr/bin/env bash
# =============================================================================
#  verwijder.sh
#
#  Stopt en verwijdert de VM's die met uitrol.sh zijn uitgerold.
#
#  Veiligheid: een VM wordt alleen verwijderd als ze
#    - binnen het opgegeven ID-bereik en/of bij de opgegeven prefix past,
#    - de tag 'h10-uitrol' heeft (die zet uitrol.sh),
#    - geen template is,
#    - geen bescherming ('protection') heeft, en
#    - niet in de lijst BESCHERMD hieronder staat.
#  Eerst toont het script de lijst en vraagt het een bevestiging
#  (overslaan met --yes).
#
#  Gebruik:  ./verwijder.sh --van 301 --tot 302 [opties]    (uitleg: --help)
# =============================================================================
set -Eeuo pipefail

VAN=""                          # laagste VMID van het bereik
TOT=""                          # hoogste VMID van het bereik
PREFIX=""                       # hostnaamprefix, bv. ubu-h10
TAG="h10-uitrol"                # alleen VM's met deze tag
JA=0                            # 1 = niet om bevestiging vragen
DRY_RUN=0
BESCHERMD=(200 201 202)         # handmatig geïnstalleerde VM's: nooit verwijderen
LOG_DIR="/var/log/h10-uitrol"
LOCKBESTAND="/run/lock/h10-uitrol.lock"

tijd()      { date '+%Y-%m-%d %H:%M:%S'; }
info()      { printf '%s [INFO]    %s\n' "$(tijd)" "$*"; }
waarschuw() { printf '%s [LET OP]  %s\n' "$(tijd)" "$*" >&2; }
stop_fout() { printf '%s [FOUT]    %s\n' "$(tijd)" "$*" >&2; exit 1; }

# Maakt een leesbare weergave van een commando, die je ook letterlijk kunt
# kopiëren: argumenten met spaties of speciale tekens krijgen aanhalingstekens.
toon_commando() {
    local arg uit=""
    for arg in "$@"; do
        if [[ $arg =~ ^[A-Za-z0-9_./:=,@%+-]+$ ]]; then uit+="$arg "; else uit+="${arg@Q} "; fi
    done
    printf '%s' "${uit% }"
}

voer_uit() {
    if (( DRY_RUN )); then
        printf '%s [DRY-RUN] %s\n' "$(tijd)" "$(toon_commando "$@")"
    else
        printf '%s [UITVOER] %s\n' "$(tijd)" "$(toon_commando "$@")"
        "$@"
    fi
}

bij_fout() {
    printf '%s [FOUT]    Regel %s: "%s" mislukte (exitcode %s).\n' \
        "$(tijd)" "$2" "$3" "$1" >&2
}
trap 'bij_fout "$?" "$LINENO" "$BASH_COMMAND"' ERR

toon_hulp() {
    cat <<EOF
Gebruik: $0 [--van ID --tot ID] [--prefix TEKST] [opties]

Stopt en verwijdert VM's die met uitrol.sh zijn uitgerold. Geef minstens een
ID-bereik of een prefix op. Alleen VM's met de tag '$TAG' komen in aanmerking;
templates en de VM's ${BESCHERMD[*]} worden nooit verwijderd.

Selectie:
      --van ID           laagste VMID van het bereik
      --tot ID           hoogste VMID van het bereik
  -p, --prefix TEKST     alleen VM's waarvan de naam begint met TEKST-
      --tag TAG          vereiste tag                    (standaard: $TAG)

Overige:
  -y, --yes              niet om bevestiging vragen
      --dry-run          tonen wat er zou gebeuren, maar niets wijzigen
  -h, --help             deze hulp tonen

Voorbeelden:
  $0 --van 301 --tot 302 --dry-run
  $0 --van 301 --tot 302
  $0 --prefix ubu-h10 --yes
EOF
}

vereis_waarde() {
    if [[ -z ${2:-} || ${2:0:1} == "-" ]]; then
        stop_fout "Optie $1 verwacht een waarde (zie --help)."
    fi
}

is_beschermd() {
    local b
    for b in "${BESCHERMD[@]}"; do
        if [[ $1 == "$b" ]]; then return 0; fi
    done
    return 1
}

# Heeft de VM-configuratie ($1) de vereiste tag? Tags staan op één regel,
# gescheiden door ; (bv. "tags: h10-uitrol;demo").
heeft_tag() {
    local tags
    tags=$(sed -n 's/^tags: //p' <<<"$1" | tr ';, ' '\n')
    grep -qx -- "$TAG" <<<"$tags"
}

# -----------------------------------------------------------------------------
# Opties lezen en controleren
# -----------------------------------------------------------------------------
while (( $# > 0 )); do
    case $1 in
        --van)       vereis_waarde "$1" "${2:-}"; VAN=$2;    shift 2 ;;
        --tot)       vereis_waarde "$1" "${2:-}"; TOT=$2;    shift 2 ;;
        -p|--prefix) vereis_waarde "$1" "${2:-}"; PREFIX=$2; shift 2 ;;
        --tag)       vereis_waarde "$1" "${2:-}"; TAG=$2;    shift 2 ;;
        -y|--yes)    JA=1; shift ;;
        --dry-run)   DRY_RUN=1; shift ;;
        -h|--help)   toon_hulp; exit 0 ;;
        *)           stop_fout "Onbekende optie: $1 (zie --help)." ;;
    esac
done

if [[ -z $VAN && -z $TOT && -z $PREFIX ]]; then
    stop_fout "Geef een ID-bereik (--van/--tot) en/of een prefix (--prefix) op."
fi
if [[ -n $VAN || -n $TOT ]]; then
    [[ $VAN =~ ^[0-9]+$ && $TOT =~ ^[0-9]+$ ]] || stop_fout "--van en --tot moeten allebei een getal zijn."
    if (( VAN > TOT )); then stop_fout "--van ($VAN) is groter dan --tot ($TOT)."; fi
fi
PREFIX=${PREFIX,,}

(( EUID == 0 )) || stop_fout "Start dit script als root op de Proxmox-host."

mkdir -p "$LOG_DIR"
LOGBESTAND="$LOG_DIR/verwijder-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOGBESTAND") 2>&1
info "Logbestand: $LOGBESTAND"
if (( DRY_RUN )); then info "DRY-RUN: er wordt niets gewijzigd."; fi

exec 9>"$LOCKBESTAND"
flock -n 9 || stop_fout "Er loopt al een uitrol.sh of verwijder.sh."

# -----------------------------------------------------------------------------
# Selectie: alle VM's op deze node overlopen
# -----------------------------------------------------------------------------
LIJST=$(qm list | awk 'NR > 1 {print $1, $2, $3}')
SEL_ID=(); SEL_NAAM=(); SEL_STATUS=()
while read -r id naam status; do
    [[ -n ${id:-} ]] || continue
    # 1. past de VM bij het bereik en/of de prefix?
    if [[ -n $VAN ]] && (( id < VAN || id > TOT )); then continue; fi
    if [[ -n $PREFIX && $naam != "$PREFIX"-* ]]; then continue; fi

    # 2. veiligheidscontroles
    if is_beschermd "$id"; then
        waarschuw "VM $id ($naam) staat in de beschermde lijst: overgeslagen."
        continue
    fi
    config=$(qm config "$id")
    if grep -qx 'template: 1' <<<"$config"; then
        waarschuw "VM $id ($naam) is een template: overgeslagen."
        continue
    fi
    if ! heeft_tag "$config"; then
        waarschuw "VM $id ($naam) heeft de tag '$TAG' niet: overgeslagen."
        continue
    fi
    if grep -qx 'protection: 1' <<<"$config"; then
        waarschuw "VM $id ($naam) heeft bescherming (protection) aan: overgeslagen."
        continue
    fi
    SEL_ID+=("$id"); SEL_NAAM+=("$naam"); SEL_STATUS+=("$status")
done <<<"$LIJST"

if (( ${#SEL_ID[@]} == 0 )); then
    info "Geen VM's gevonden die aan alle voorwaarden voldoen. Er is niets gewijzigd."
    exit 0
fi

echo
printf '%-6s %-20s %s\n' VMID NAAM STATUS
for i in "${!SEL_ID[@]}"; do
    printf '%-6s %-20s %s\n' "${SEL_ID[i]}" "${SEL_NAAM[i]}" "${SEL_STATUS[i]}"
done
echo

# -----------------------------------------------------------------------------
# Bevestiging
# -----------------------------------------------------------------------------
if (( ! JA && ! DRY_RUN )); then
    [[ -t 0 ]] || stop_fout "Geen terminal om de bevestiging te vragen: gebruik --yes."
    read -rp "Typ 'ja' om deze ${#SEL_ID[@]} VM('s) definitief te verwijderen: " ANTWOORD
    if [[ $ANTWOORD != "ja" ]]; then
        info "Afgebroken: er is niets verwijderd."
        exit 0
    fi
fi

# -----------------------------------------------------------------------------
# Stoppen en verwijderen
# -----------------------------------------------------------------------------
# qm stop       zet de VM meteen uit (zoals de stekker eruit trekken);
#               netjes afsluiten is niet nodig, want de VM verdwijnt toch.
# qm destroy    verwijdert de VM en haar schijven;
#   --purge 1   haalt de VM ook uit back-up-, replicatie- en HA-instellingen;
#   --destroy-unreferenced-disks 1  ruimt ook losse schijven met dit VMID op.
FOUTEN=0
for i in "${!SEL_ID[@]}"; do
    id=${SEL_ID[i]}
    status=$(qm status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ $status == "running" ]]; then
        if ! voer_uit qm stop "$id" --timeout 60; then
            waarschuw "VM $id kon niet gestopt worden."
            FOUTEN=$(( FOUTEN + 1 ))
            continue
        fi
    fi
    if voer_uit qm destroy "$id" --purge 1 --destroy-unreferenced-disks 1; then
        if (( ! DRY_RUN )); then info "VM $id (${SEL_NAAM[i]}) is verwijderd."; fi
    else
        waarschuw "VM $id kon niet verwijderd worden."
        FOUTEN=$(( FOUTEN + 1 ))
    fi
done

if (( FOUTEN > 0 )); then
    stop_fout "$FOUTEN VM('s) konden niet verwijderd worden. Zie $LOGBESTAND."
fi
if (( DRY_RUN )); then
    info "DRY-RUN klaar: er is niets verwijderd."
else
    info "Klaar: ${#SEL_ID[@]} VM('s) verwijderd."
fi
