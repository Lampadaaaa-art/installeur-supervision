#!/usr/bin/env bash
# =============================================================================
#  install.sh · Installeur supervision : Zabbix · Grafana · Wazuh
#
#  Usage
#    sudo bash install.sh                  installation (en root)
#    bash install.sh --simulation          parcours complet, rien n'est installé
#    bash install.sh --aide                toutes les options
#
#  Distributions : Debian, Ubuntu, Rocky Linux, AlmaLinux (accès Internet requis)
# =============================================================================

set -uo pipefail

# -----------------------------------------------------------------------------
#  Versions et compatibilité : tout ce qui change avec le temps est ici
# -----------------------------------------------------------------------------
readonly APP_VERSION="1.0"

ZBX_VERSION="8.0"                                    # Zabbix LTS (sortie le 2026-11-05)
WAZUH_SCRIPT_URL="https://packages.wazuh.com/4.14/wazuh-install.sh"

# Versions de distribution acceptées, par outil (Ubuntu : version complète).
#  - Zabbix 8.0 demande PHP 8.2+ et MariaDB 10.11+ : Ubuntu 22.04 est trop ancien.
#  - Wazuh ne cite pas Debian dans sa documentation : le programme propose
#    quand même d'essayer (son script ne fait qu'avertir).
declare -A SUPPORT=(
  [zabbix:debian]="12 13"         [zabbix:ubuntu]="24.04 26.04"
  [zabbix:rocky]="8 9 10"         [zabbix:almalinux]="8 9 10"
  [grafana:debian]="12 13"        [grafana:ubuntu]="22.04 24.04 26.04"
  [grafana:rocky]="8 9 10"        [grafana:almalinux]="8 9 10"
  [wazuh:debian]=""               [wazuh:ubuntu]="22.04 24.04 26.04"
  [wazuh:rocky]="8 9 10"          [wazuh:almalinux]="8 9 10"
)
# Versions connues de chaque distribution (choix manuel de la version)
declare -A KNOWN_VERSIONS=(
  [debian]="12 13" [ubuntu]="22.04 24.04 26.04" [rocky]="8 9 10" [almalinux]="8 9 10"
)

# -----------------------------------------------------------------------------
#  Emplacements
# -----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"
STATE_DIR="/var/lib/installeur-supervision"
OUT_DIR=""
LOG_FILE="/dev/null"
RECAP_FILE=""

# -----------------------------------------------------------------------------
#  État global
# -----------------------------------------------------------------------------
SIMULATION=0
FORCE_DISTRO=""
FORCE_VER=""
ASCII=0
declare -A SIM_DONE=()

DISTRO="" FAMILY="" DIST_VER="" DIST_LABEL=""
OS_ID="" OS_VER="" OS_PRETTY="" OS_CODENAME=""
HOST_NAME="" HOST_IP="" MEM_MB=0 DISK_GB=""

STEPS=()
SIM_CMDS=()
SECRETS=()
STEP_PID=""
RECAP_ROWS=()
RECAP_NOTES=()
REPLY_VAL=""
REPLY_SECRET=""
readonly LABEL_W=46

# =============================================================================
#  Options de la ligne de commande
# =============================================================================
usage() {
  cat <<'EOF'
Installeur supervision : Zabbix · Grafana · Wazuh

Usage :
  sudo bash install.sh                   lance l'installation
  bash install.sh --simulation           parcours complet, rien n'est installé
  bash install.sh --simulation --distro rocky
                                         simulation pour une autre distribution
                                         (debian, ubuntu, rocky, almalinux),
                                         version possible : --distro ubuntu:26.04
  bash install.sh --simulation --deja-installe grafana
                                         simulation d'un serveur où Grafana
                                         est déjà présent (zabbix, grafana, wazuh)
  bash install.sh --simulation --simuler-blocage
                                         simulation d'un réseau qui bloque les
                                         dépôts, pour voir la réparation automatique
  bash install.sh --ascii                affichage sans caractères spéciaux
  bash install.sh --aide                 cette aide
EOF
}

parse_args() {
  local t
  while (($#)); do
    case "$1" in
      -s|--simulation) SIMULATION=1 ;;
      --distro) FORCE_DISTRO="${2:-}"; shift ;;
      --deja-installe)
        IFS=',' read -ra _deja <<<"${2:-}"
        for t in "${_deja[@]}"; do SIM_DONE[$t]=1; done
        shift ;;
      --simuler-blocage) SIM_BLOCK=1 ;;
      --ascii) ASCII=1 ;;
      -h|--aide|--help) usage; exit 0 ;;
      -v|--version) printf '%s\n' "$APP_VERSION"; exit 0 ;;
      *) printf 'Option inconnue : %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  if [[ "$FORCE_DISTRO" == *:* ]]; then
    FORCE_VER="${FORCE_DISTRO#*:}"
    FORCE_DISTRO="${FORCE_DISTRO%%:*}"
  fi
  case "$FORCE_DISTRO" in
    ""|debian|ubuntu|rocky|almalinux) ;;
    alma) FORCE_DISTRO="almalinux" ;;
    *) printf 'Distribution inconnue : %s (debian, ubuntu, rocky, almalinux)\n' "$FORCE_DISTRO" >&2; exit 2 ;;
  esac
}

# =============================================================================
#  Apparence : couleurs et symboles
# =============================================================================
setup_style() {
  if (( ASCII )) || [[ "${TERM:-}" == "linux" ]]; then
    G_OK='+' G_ERR='x' G_INFO='*' G_WARN='!' G_ARROW='>' G_PROMPT='>' G_DOT='.' G_MID='-' G_MASK='********'
    BX_TL='+' BX_TR='+' BX_BL='+' BX_BR='+' BX_H='-' BX_V='|' G_HEAVY='='
    SPIN=('|' '/' '-' '\')
  else
    G_OK='✔' G_ERR='✖' G_INFO='◆' G_WARN='▲' G_ARROW='→' G_PROMPT='›' G_DOT='·' G_MID='·' G_MASK='••••••••'
    BX_TL='╭' BX_TR='╮' BX_BL='╰' BX_BR='╯' BX_H='─' BX_V='│' G_HEAVY='━'
    SPIN=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  fi
  if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C0=$'\e[0m' WHITE=$'\e[1;97m' DIM=$'\e[38;5;245m' RULE=$'\e[38;5;240m'
    ACC=$'\e[38;5;141m' OK=$'\e[38;5;114m' WARN=$'\e[38;5;221m' ERR=$'\e[38;5;203m'
    BLUE=$'\e[38;5;75m' ANS=$'\e[1;38;5;75m'
    RED=$'\e[1;38;5;203m' ORANGE=$'\e[1;38;5;215m' WBLUE=$'\e[1;38;5;75m'
    BADGE=$'\e[1;48;5;141;38;5;16m' B_L=' ' B_R=' '
    HIDE=$'\e[?25l' SHOW=$'\e[?25h' CLR=$'\r\e[K'
    TTY_OUT=1
  else
    C0='' WHITE='' DIM='' RULE='' ACC='' OK='' WARN='' ERR='' BLUE='' ANS=''
    RED='' ORANGE='' WBLUE='' BADGE='' B_L='[' B_R=']'
    HIDE='' SHOW='' CLR=''
    TTY_OUT=0
  fi
}

# =============================================================================
#  Petits outils
# =============================================================================
rep()  { local out="" i; for ((i = 0; i < $2; i++)); do out+="$1"; done; printf '%s' "$out"; }
# Longueur affichée d'un texte (compte les caractères UTF-8, quelle que soit la locale)
vlen() { local n; n=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c); printf '%d' "$((n))"; }
pad()  { local n; n=$(vlen "$1"); printf '%s%*s' "$1" $(( $2 > n ? $2 - n : 0 )) ''; }
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
fmt_dur() {
  if (( $1 < 60 )); then printf '%d s' "$1"; else printf '%d min %02d s' $(( $1 / 60 )) $(( $1 % 60 )); fi
}
gen_pw() {
  local p=""
  while (( ${#p} < $1 )); do p+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-HJ-NP-Za-km-z2-9'); done
  printf '%s' "${p:0:$1}"
}
sql_escape()  { local s="${1//\\/\\\\}"; printf '%s' "${s//\'/\\\'}"; }
php_escape()  { local s="${1//\\/\\\\}"; printf '%s' "${s//\'/\\\'}"; }
json_escape() { local s="${1//\\/\\\\}"; printf '%s' "${s//\"/\\\"}"; }
add_secret()  { [[ -n "$1" ]] && SECRETS+=("$1"); return 0; }
mask() {
  local s="$1" p
  for p in "${SECRETS[@]}"; do s="${s//"$p"/****}"; done
  printf '%s' "$s"
}
log() {
  if [[ "$LOG_FILE" != "/dev/null" ]]; then
    printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$(mask "$*")" >>"$LOG_FILE"
  fi
  return 0
}

# =============================================================================
#  Affichage
# =============================================================================
blank()     { printf '\n'; }
title()     { printf '  %s%s%s\n' "$WHITE" "$1" "$C0"; }
note()      { printf '     %s%s%s\n' "$DIM" "$1" "$C0"; }
retry()     { printf '     %s%s%s\n' "$WARN" "$1" "$C0"; }
ok_line()   { printf '  %s%s%s  %s\n' "$OK" "$G_OK" "$C0" "$1"; }
ok_kv()     { printf '  %s%s%s  %s%s\n' "$OK" "$G_OK" "$C0" "$(pad "$1" 16)" "$2"; }
info_line() { printf '  %s%s%s  %s\n' "$BLUE" "$G_INFO" "$C0" "$1"; }
info_kv()   { printf '  %s%s%s  %s%s%s%s\n' "$BLUE" "$G_INFO" "$C0" "$(pad "$1" 16)" "$WHITE" "$2" "$C0"; }
warn_line() { printf '  %s%s  %s%s\n' "$WARN" "$G_WARN" "$1" "$C0"; }
err_line()  { printf '  %s%s  %s%s\n' "$ERR" "$G_ERR" "$1" "$C0"; }
kv()        { printf '     %s%s%s%s\n' "$DIM" "$(pad "$1" 16)" "$C0" "$2"; }
cancelled() { info_line "Installation annulée. Rien n'a été modifié."; }

section() {
  local n; n=$(vlen "$1")
  blank
  printf '  %s%s %s %s%s\n' "$2" "$(rep "$G_HEAVY" 3)" "${1^^}" "$(rep "$G_HEAVY" $(( 56 - n )))" "$C0"
  blank
}

banner_row() { printf '  %s%s%s%s%*s%s%s%s\n' "$ACC" "$BX_V" "$C0" "$2" $(( $1 - $3 )) '' "$ACC" "$BX_V" "$C0"; }
banner() {
  local W=52 v="v$APP_VERSION"
  printf '  %s%s%s%s%s\n' "$ACC" "$BX_TL" "$(rep "$BX_H" $W)" "$BX_TR" "$C0"
  banner_row $W "" 0
  banner_row $W "   ${ACC}${G_INFO}${C0}  ${WHITE}INSTALLEUR SUPERVISION${C0}$(rep ' ' 14)${DIM}${v}${C0}" $(( 42 + ${#v} ))
  banner_row $W "      ${RED}Zabbix${C0}  ${DIM}${G_MID}${C0}  ${ORANGE}Grafana${C0}  ${DIM}${G_MID}${C0}  ${WBLUE}Wazuh${C0}" 34
  banner_row $W "" 0
  printf '  %s%s%s%s%s\n' "$ACC" "$BX_BL" "$(rep "$BX_H" $W)" "$BX_BR" "$C0"
}

before() {
  local r
  blank
  title "Récapitulatif avant installation"
  for r in "$@"; do kv "${r%%|*}" "${r#*|}"; done
  blank
}

# =============================================================================
#  Questions
# =============================================================================
setup_input() {
  # Lit au clavier même quand le script arrive par « curl … | bash »
  if [[ -t 0 ]]; then
    exec 3<&0
  elif { exec 3</dev/tty; } 2>/dev/null; then
    :
  else
    exec 3<&0
  fi
}

input_closed() {
  printf '%s\n' "$C0"
  err_line "Plus de saisie possible : arrêt du programme."
  exit 1
}

read_answer() { # variable [secret]
  local __a
  if [[ "${2:-}" == "secret" ]]; then
    IFS= read -rs -u 3 __a || input_closed
  else
    printf '%s' "$ANS"
    IFS= read -r -u 3 __a || input_closed
    printf '%s' "$C0"
    if [[ ! -t 3 ]]; then printf '%s\n' "$__a"; fi
  fi
  printf -v "$1" '%s' "$__a"
}

q_prompt() { # question [indice]
  local hint=""
  if [[ -n "${2:-}" ]]; then hint="  ${DIM}$2${C0}"; fi
  printf '  %s?%s  %s%s%s%s %s%s%s ' "$ACC" "$C0" "$WHITE" "$1" "$C0" "$hint" "$ACC" "$G_PROMPT" "$C0"
}
q_title() { printf '  %s?%s  %s%s%s\n' "$ACC" "$C0" "$WHITE" "$1" "$C0"; blank; }

ask_yn() { # question défaut(o|n) → code 0 = oui
  local a hint="(o/N)"
  if [[ "$2" == "o" ]]; then hint="(O/n)"; fi
  while :; do
    q_prompt "$1" "$hint"
    read_answer a
    a=$(trim "${a,,}")
    case "$a" in
      "") [[ "$2" == "o" ]]; return ;;
      o|oui|y|yes) return 0 ;;
      n|non|no) return 1 ;;
      *) retry "Répondez o (oui) ou n (non)." ;;
    esac
  done
}

ask_name() { # question défaut → REPLY_VAL
  local a
  while :; do
    q_prompt "$1" "($2)"
    read_answer a
    a=$(trim "$a")
    if [[ -z "$a" ]]; then a="$2"; fi
    if [[ "$a" =~ ^[A-Za-z0-9_]{1,32}$ ]]; then REPLY_VAL="$a"; return 0; fi
    retry "Nom invalide : lettres, chiffres et _ uniquement (32 caractères max)."
  done
}

ask_secret() { # question → REPLY_SECRET
  local a b
  while :; do
    q_prompt "$1" "(vide = généré)"
    read_answer a secret
    if [[ -z "$a" ]]; then
      printf '%sgénéré automatiquement%s\n' "$DIM" "$C0"
      REPLY_SECRET=$(gen_pw 20)
      return 0
    fi
    printf '%s%s%s\n' "$DIM" "$G_MASK" "$C0"
    if (( ${#a} < 8 )); then retry "Trop court : 8 caractères minimum. Laissez vide pour en générer un."; continue; fi
    if [[ "$a" == *[[:cntrl:]]* ]]; then retry "Caractères de contrôle interdits."; continue; fi
    q_prompt "Confirmez le mot de passe"
    read_answer b secret
    printf '%s%s%s\n' "$DIM" "$G_MASK" "$C0"
    if [[ "$a" != "$b" ]]; then retry "Les deux saisies ne correspondent pas. Recommencez."; continue; fi
    REPLY_SECRET="$a"
    return 0
  done
}

print_items() { # largeur "clé|libellé|couleur|description"...
  local w="$1" item key label color desc
  shift
  for item in "$@"; do
    IFS='|' read -r key label color desc <<<"$item"
    printf '      %s%s%s%s%s   %s%s%s%s%s%s\n' "$BADGE" "$B_L" "$key" "$B_R" "$C0" "${!color}" "$(pad "$label" "$w")" "$C0" "$DIM" "$desc" "$C0"
  done
}

menu() { # question largeur "clé|libellé|couleur|description"... → REPLY_VAL
  local question="$1" w="$2" item a lo hi keys=()
  shift 2
  q_title "$question"
  print_items "$w" "$@"
  blank
  for item in "$@"; do keys+=("${item%%|*}"); done
  lo=$(printf '%s\n' "${keys[@]}" | sort | head -n 1)
  hi=$(printf '%s\n' "${keys[@]}" | sort | tail -n 1)
  while :; do
    printf '     %sVotre choix%s  %s(%s-%s)%s %s%s%s ' "$WHITE" "$C0" "$DIM" "$lo" "$hi" "$C0" "$ACC" "$G_PROMPT" "$C0"
    read_answer a
    a=$(trim "$a")
    for item in "${keys[@]}"; do
      if [[ "$a" == "$item" ]]; then REPLY_VAL="$a"; return 0; fi
    done
    retry "Choix invalide : tapez un numéro de la liste."
  done
}

# =============================================================================
#  Étapes d'installation
#  Chaque étape est une fonction lancée en arrière-plan, sa sortie va dans le
#  journal ; l'écran n'affiche que la ligne de progression.
# =============================================================================
add_step() { STEPS+=("$1|$2"); }

step_line() { # compteur libellé secondes|sim
  local dots d
  dots=$(( LABEL_W - $(vlen "$2") ))
  if (( dots < 3 )); then dots=3; fi
  if [[ "$3" == "sim" ]]; then d="simulé"; else d=$(fmt_dur "$3"); fi
  printf '%s  %s%s%s  %s%s%s  %s %s%s%s %s%s%s\n' "$CLR" "$OK" "$G_OK" "$C0" "$DIM" "$1" "$C0" "$2" \
    "$RULE" "$(rep "$G_DOT" "$dots")" "$C0" "$DIM" "$(printf '%10s' "$d")" "$C0"
}

show_failure() {
  local l
  blank
  err_line "L'installation s'est arrêtée à cette étape."
  note "Dernières lignes du journal :"
  blank
  tail -n 15 "$LOG_FILE" | while IFS= read -r l; do printf '       %s%s%s\n' "$DIM" "$l" "$C0"; done
  blank
  note "Journal complet : $LOG_FILE"
  note "Corrigez le problème, puis relancez le programme."
}

run_one() { # numéro total libellé fonction
  local counter t0 rc=0 i=0 c
  counter=$(printf '%02d/%02d' "$1" "$2")
  t0=$SECONDS
  if (( SIMULATION )); then
    SIM_CMDS=()
    "$4" </dev/null || rc=$?
    if (( TTY_OUT )); then
      printf '  %s%s%s  %s%s%s  %s' "$ACC" "${SPIN[0]}" "$C0" "$DIM" "$counter" "$C0" "$3"
      sleep 0.2
    fi
    step_line "$counter" "$3" sim
    for c in "${SIM_CMDS[@]}"; do printf '            %s$ %s%s\n' "$DIM" "$c" "$C0"; done
    return "$rc"
  fi
  printf '\n----- [%s] %s -----\n' "$counter" "$3" >>"$LOG_FILE"
  ( set -eE; "$4" ) </dev/null >>"$LOG_FILE" 2>&1 &
  STEP_PID=$!
  if (( TTY_OUT )); then
    printf '%s' "$HIDE"
    while kill -0 "$STEP_PID" 2>/dev/null; do
      printf '%s  %s%s%s  %s%s%s  %s  %s%s%s' "$CLR" "$ACC" "${SPIN[i % ${#SPIN[@]}]}" "$C0" "$DIM" "$counter" "$C0" "$3" \
        "$DIM" "$(fmt_dur $(( SECONDS - t0 )))" "$C0"
      i=$(( i + 1 ))
      sleep 0.1
    done
    printf '%s' "$SHOW"
  fi
  wait "$STEP_PID" || rc=$?
  STEP_PID=""
  if (( rc == 0 )); then
    step_line "$counter" "$3" $(( SECONDS - t0 ))
    return 0
  fi
  printf '%s  %s%s%s  %s%s%s  %s%s%s\n' "$CLR" "$ERR" "$G_ERR" "$C0" "$DIM" "$counter" "$C0" "$ERR" "$3" "$C0"
  log "ÉCHEC de l'étape « $3 » (code $rc)"
  show_failure
  return 1
}

run_steps() {
  # Appel volontairement hors de tout « if » ou « || » : sinon Bash désactive
  # l'arrêt automatique sur erreur à l'intérieur des étapes.
  local total=${#STEPS[@]} i=0 entry rc
  for entry in "${STEPS[@]}"; do
    i=$(( i + 1 ))
    run_one "$i" "$total" "${entry%%|*}" "${entry#*|}"
    rc=$?
    if (( rc != 0 )); then STEPS=(); return 1; fi
  done
  STEPS=()
  return 0
}

run_steps_or_exit() {
  run_steps
  if (( $? != 0 )); then exit 1; fi
}

# --- Exécution des commandes (ou affichage en simulation) --------------------
# Ces fonctions ne servent qu'à l'intérieur d'une étape : en cas d'échec, elles
# arrêtent l'étape (exit du sous-shell), qui s'affiche alors en rouge.
fail() {
  printf 'ÉCHEC : %s\n' "$1"
  if (( SIMULATION )); then return 1; fi
  exit 1
}

x() {
  local a disp="" rc
  for a in "$@"; do
    if [[ "$a" =~ [[:space:]\;\|\&\<\>\*\(] ]]; then disp+=" \"$a\""; else disp+=" $a"; fi
  done
  disp="${disp# }"
  disp="${disp/#apt_get/apt-get -y}"
  if (( SIMULATION )); then SIM_CMDS+=("$(mask "$disp")"); return 0; fi
  printf '+ %s\n' "$(mask "$disp")"
  rc=0
  "$@" || rc=$?
  if (( rc != 0 )); then fail "« $(mask "$disp") » a renvoyé le code $rc"; fi
  return 0
}

xsh() { # commande avec tube ou redirection
  local rc
  if (( SIMULATION )); then SIM_CMDS+=("$(mask "$1")"); return 0; fi
  printf '+ %s\n' "$(mask "$1")"
  rc=0
  eval "$1" || rc=$?
  if (( rc != 0 )); then fail "« $(mask "$1") » a renvoyé le code $rc"; fi
  return 0
}

write_file() { # chemin mode [propriétaire:groupe]   (contenu sur l'entrée standard)
  local path="$1" mode="$2" owner="${3:-root:root}" tmp
  if (( SIMULATION )); then cat >/dev/null; SIM_CMDS+=("écrit $path ($mode, $owner)"); return 0; fi
  printf '+ écrit %s (%s, %s)\n' "$path" "$mode" "$owner"
  install -d -m 755 "${path%/*}" || fail "impossible de créer ${path%/*}"
  tmp=$(mktemp) || fail "mktemp"
  cat >"$tmp" || fail "écriture temporaire"
  install -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path" || fail "impossible d'écrire $path"
  rm -f "$tmp"
  if command -v restorecon >/dev/null 2>&1; then restorecon "$path" 2>/dev/null || true; fi
  return 0
}

append_file() { # chemin   (contenu sur l'entrée standard)
  if (( SIMULATION )); then cat >/dev/null; SIM_CMDS+=("complète $1"); return 0; fi
  printf '+ complète %s\n' "$1"
  cat >>"$1" || fail "impossible de compléter $1"
  return 0
}

sql() { # requêtes SQL sur l'entrée standard (jamais dans la ligne de commande)
  local q l
  q=$(cat)
  if (( SIMULATION )); then
    SIM_CMDS+=("mysql${*:+ $*} <<SQL")
    while IFS= read -r l; do SIM_CMDS+=("  $(mask "$l")"); done <<<"$q"
    SIM_CMDS+=("SQL")
    return 0
  fi
  printf '+ mysql%s <<SQL\n%s\nSQL\n' "${*:+ $*}" "$(mask "$q")"
  mysql "$@" <<<"$q" || fail "requêtes SQL refusées par MariaDB"
  return 0
}

apt_get() {
  DEBIAN_FRONTEND=noninteractive apt-get -y -q \
    -o DPkg::Lock::Timeout=600 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

is_deb() { [[ "$FAMILY" == "deb" ]]; }
is_rpm() { [[ "$FAMILY" == "rpm" ]]; }

pkg_install() {
  if is_deb; then x apt_get install "$@"; else x dnf -y install "$@"; fi
}

pkg_installed() {
  if is_deb; then
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
  else
    rpm -q "$1" >/dev/null 2>&1
  fi
}

wait_http() { # url [secondes]
  local max="${2:-90}" i
  if (( SIMULATION )); then SIM_CMDS+=("curl $1   # attend que le service réponde"); return 0; fi
  printf '+ attente de %s\n' "$1"
  for ((i = 0; i < max; i += 3)); do
    if curl -fsS -o /dev/null "$1" 2>/dev/null; then return 0; fi
    sleep 3
  done
  fail "pas de réponse de $1 après $max s"
}

open_ports() { # ports au format 80/tcp
  local p
  if is_rpm; then
    if (( SIMULATION )) || systemctl is-active --quiet firewalld 2>/dev/null; then
      for p in "$@"; do x firewall-cmd --permanent --add-port="$p"; done
      x firewall-cmd --reload
    else
      printf 'firewalld inactif : aucun port à ouvrir\n'
    fi
  else
    if (( SIMULATION )); then SIM_CMDS+=("ufw allow $*   # seulement si ufw est actif"); return 0; fi
    if [[ -f /etc/ufw/ufw.conf ]] && grep -q '^ENABLED=yes' /etc/ufw/ufw.conf; then
      for p in "$@"; do x ufw allow "$p"; done
    else
      printf 'ufw inactif : aucun port à ouvrir\n'
    fi
  fi
}

selinux_on() {
  command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" != "Disabled" ]]
}

# =============================================================================
#  Serveur et distribution
# =============================================================================
distro_label() {
  case "$1" in
    debian) printf 'Debian' ;; ubuntu) printf 'Ubuntu' ;;
    rocky) printf 'Rocky Linux' ;; almalinux) printf 'AlmaLinux' ;; *) printf '%s' "$1" ;;
  esac
}
default_version() {
  case "$1" in debian) printf '13' ;; ubuntu) printf '24.04' ;; *) printf '9' ;; esac
}
tool_label() {
  case "$1" in zabbix) printf 'Zabbix' ;; grafana) printf 'Grafana' ;; wazuh) printf 'Wazuh' ;; *) printf '%s' "$1" ;; esac
}

detect_system() {
  HOST_NAME=$(hostname 2>/dev/null || printf 'serveur')
  HOST_NAME="${HOST_NAME%%.*}"
  HOST_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')
  if [[ -z "$HOST_IP" ]]; then HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}'); fi
  if [[ -z "$HOST_IP" ]]; then HOST_IP="<IP du serveur>"; fi
  MEM_MB=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null)
  MEM_MB="${MEM_MB:-0}"
  DISK_GB=$(df -P -BG / 2>/dev/null | awk 'NR == 2 {gsub("G", "", $4); print $4}')
  if [[ -r /etc/os-release ]]; then
    IFS='|' read -r OS_ID OS_VER OS_PRETTY OS_CODENAME < <(
      # shellcheck disable=SC1091
      . /etc/os-release
      printf '%s|%s|%s|%s\n' "${ID:-}" "${VERSION_ID:-}" "${PRETTY_NAME:-}" "${VERSION_CODENAME:-}"
    )
  fi
  if [[ -n "$FORCE_DISTRO" ]]; then
    OS_ID="$FORCE_DISTRO"
    OS_VER="${FORCE_VER:-$(default_version "$FORCE_DISTRO")}"
    OS_PRETTY="$(distro_label "$OS_ID") $OS_VER (choisie avec --distro)"
  fi
}

mem_label() { awk -v m="$MEM_MB" 'BEGIN { printf "%.1f Go", m / 1024 }' | tr '.' ','; }

internet_ok() { timeout 8 bash -c 'exec 3<>/dev/tcp/repo.zabbix.com/443' 2>/dev/null; }

setup_files() {
  local stamp
  stamp=$(date +%Y-%m-%d_%Hh%M)
  BACKUP_DIR="$STATE_DIR/sauvegardes/$stamp"
  if (( SIMULATION )); then return 0; fi
  OUT_DIR="$SCRIPT_DIR"
  if ! mkdir -p "$OUT_DIR/logs" "$OUT_DIR/recaps" 2>/dev/null || ! touch "$OUT_DIR/logs/.ecriture" 2>/dev/null; then
    OUT_DIR="/root/installeur-supervision"
    mkdir -p "$OUT_DIR/logs" "$OUT_DIR/recaps"
  fi
  rm -f "$OUT_DIR/logs/.ecriture"
  LOG_FILE="$OUT_DIR/logs/install_${stamp}.log"
  RECAP_FILE="$OUT_DIR/recaps/${HOST_NAME}_$(date +%Y-%m-%d).txt"
  : >"$LOG_FILE"
  chmod 600 "$LOG_FILE" 2>/dev/null || true
  mkdir -p "$STATE_DIR"
  log "Installeur supervision v$APP_VERSION sur $HOST_NAME ($HOST_IP) · ${OS_PRETTY:-distribution inconnue}"
}

check_system() {
  title "Vérification du serveur"
  if (( SIMULATION )); then
    info_line "Mode simulation : rien ne sera installé ni modifié."
  else
    if (( EUID != 0 )); then
      err_line "Ce programme doit être lancé en root."
      note "Relancez avec :  sudo bash install.sh"
      exit 1
    fi
    ok_line "Droits administrateur"
  fi
  setup_files
  if (( SIMULATION )); then
    ok_kv "Accès Internet" "non vérifié en simulation"
  elif internet_ok; then
    ok_line "Accès Internet"
  else
    warn_line "Pas de connexion directe à Internet (repo.zabbix.com, port 443)."
    note "Le programme va chercher la cause et essayer de la corriger."
  fi
  ok_kv "Serveur" "$HOST_NAME  $G_MID  $HOST_IP"
  ok_kv "Mémoire" "$(mem_label)  $G_MID  ${DISK_GB:-?} Go libres sur /"
}

set_distro() {
  DISTRO="$1"
  case "$DISTRO" in debian|ubuntu) FAMILY="deb" ;; *) FAMILY="rpm" ;; esac
  DIST_VER="$OS_VER"
  if [[ "$DISTRO" != "ubuntu" ]]; then DIST_VER="${OS_VER%%.*}"; fi
  if [[ -z "$DIST_VER" ]]; then DIST_VER=$(default_version "$DISTRO"); fi
  DIST_LABEL="$(distro_label "$DISTRO") $DIST_VER"
}

choose_distro() {
  local guess=""
  case "$OS_ID" in debian|ubuntu|rocky|almalinux) guess="$OS_ID" ;; esac
  if [[ -n "$guess" ]]; then
    info_kv "Distribution" "$OS_PRETTY"
    blank
    if ask_yn "Est-ce la bonne distribution ?" o; then set_distro "$guess"; log "Distribution : $DIST_LABEL"; return 0; fi
  else
    warn_line "Distribution non reconnue : ${OS_PRETTY:-inconnue}"
  fi
  blank
  menu "Sur quelle distribution êtes-vous ?" 13 \
    "1|Debian|WHITE|" "2|Ubuntu|WHITE|" "3|Rocky Linux|WHITE|" "4|AlmaLinux|WHITE|"
  case "$REPLY_VAL" in
    1) set_distro debian ;; 2) set_distro ubuntu ;; 3) set_distro rocky ;; 4) set_distro almalinux ;;
  esac
  if [[ "$OS_ID" != "$DISTRO" ]]; then
    if [[ -n "$OS_ID" ]]; then
      warn_line "Le système indique « ${OS_PRETTY} » : l'installation peut échouer."
    fi
    choose_version "$DISTRO"
    set_distro "$DISTRO"
  fi
  ok_kv "Distribution" "$DIST_LABEL"
  log "Distribution choisie à la main : $DIST_LABEL"
}

choose_version() { # distribution → OS_VER
  local v i=0 vs=() items=()
  read -ra vs <<<"${KNOWN_VERSIONS[$1]}"
  for v in "${vs[@]}"; do i=$(( i + 1 )); items+=("$i|$v|WHITE|"); done
  blank
  menu "Quelle version de $(distro_label "$1") ?" 8 "${items[@]}"
  OS_VER="${vs[REPLY_VAL - 1]}"
}

supported() { # outil → 0 si la version de la distribution est acceptée
  local list="${SUPPORT["$1:$DISTRO"]:-}"
  [[ " $list " == *" $DIST_VER "* ]]
}

check_support() { # outil → idem, avec un message en cas de refus
  local list="${SUPPORT["$1:$DISTRO"]:-}"
  if supported "$1"; then return 0; fi
  err_line "$(tool_label "$1") ne prend pas en charge $DIST_LABEL."
  note "Versions acceptées pour $(distro_label "$DISTRO") : ${list:-aucune}"
  if [[ "$1" == "zabbix" ]]; then
    note "Zabbix $ZBX_VERSION demande au minimum PHP 8.2 et MariaDB 10.11."
  fi
  return 1
}

present() { # outil → 0 si déjà installé sur ce serveur
  if (( SIMULATION )); then [[ -n "${SIM_DONE[$1]:-}" ]]; return; fi
  case "$1" in
    zabbix)     [[ -f "$STATE_DIR/zabbix.done" ]] || systemctl is-active --quiet zabbix-server 2>/dev/null ;;
    grafana)    pkg_installed grafana || pkg_installed grafana-enterprise ;;
    prometheus) [[ -x /usr/local/bin/prometheus ]] || pkg_installed prometheus || pkg_installed prometheus2 ;;
    loki)       pkg_installed loki ;;
    wazuh)      [[ -f "$STATE_DIR/wazuh.done" ]] || pkg_installed wazuh-manager ;;
    *) return 1 ;;
  esac
}

mark_done() {
  if (( SIMULATION )); then SIM_DONE[$1]=1; else : >"$STATE_DIR/$1.done"; fi
}

# =============================================================================
#  Accès aux dépôts : vérification et réparation automatique
#  Réseau filtré (pare-feu FortiGate…), DNS, heure, IPv6, certificats, proxy
# =============================================================================
BACKUP_DIR=""
FORCE_IPV4=0
PROXY_URL=""
DNS_MODE="" DNS_IFACE="" DNS_CHANGED=0
TIME_REMOTE=""
REPAIRS=()
LAST_OUT=""
FIX_APPLIED=0
SIM_BLOCK=0 SIM_HTTPS_DONE=0
D_DNS=1 D_TIME=0 D_HTTP=1 D_HTTP_APP="" D_HTTPS=1 D_IPV6=1 D_CA=1
PROBE_CODE="" PROBE_EXIT=0 PROBE_BLOCK=0 PROBE_APP=""

# curl passe en IPv4 quand le réseau IPv6 est défaillant
curl() { if (( FORCE_IPV4 )); then command curl -4 "$@"; else command curl "$@"; fi; }

pkg_refresh() { # mise à jour de la liste des paquets
  if (( SIMULATION )); then
    if is_deb; then SIM_CMDS+=("apt-get update"); else SIM_CMDS+=("dnf makecache --refresh"); fi
    if (( SIM_BLOCK && ! SIM_HTTPS_DONE )); then return 1; fi
    return 0
  fi
  if is_deb; then
    apt_get --error-on=any update
  else
    timeout 900 dnf -y makecache --refresh
  fi
}

spin_run() { # libellé fonction → code de retour (sortie dans LAST_OUT et le journal)
  local label="$1" fn="$2" t0=$SECONDS i=0 rc=0
  if (( SIMULATION )); then
    SIM_CMDS=()
    "$fn" </dev/null || rc=$?
    return "$rc"
  fi
  LAST_OUT=$(mktemp)
  printf '\n----- %s -----\n' "$label" >>"$LOG_FILE"
  ( set -eE; "$fn" ) </dev/null >"$LAST_OUT" 2>&1 &
  STEP_PID=$!
  if (( TTY_OUT )); then
    printf '%s' "$HIDE"
    while kill -0 "$STEP_PID" 2>/dev/null; do
      printf '%s  %s%s%s  %s  %s%s%s' "$CLR" "$ACC" "${SPIN[i % ${#SPIN[@]}]}" "$C0" "$label" \
        "$DIM" "$(fmt_dur $(( SECONDS - t0 )))" "$C0"
      i=$(( i + 1 ))
      sleep 0.1
    done
    printf '%s%s' "$CLR" "$SHOW"
  fi
  wait "$STEP_PID" || rc=$?
  STEP_PID=""
  cat "$LAST_OUT" >>"$LOG_FILE"
  return "$rc"
}

print_sim_cmds() {
  local c
  if (( SIMULATION )); then
    for c in "${SIM_CMDS[@]}"; do printf '            %s$ %s%s\n' "$DIM" "$c" "$C0"; done
    SIM_CMDS=()
  fi
  return 0
}

fix_line() { # état (ok|nul|ko) libellé résultat
  local sym="$G_OK" col="$OK" dots
  case "$1" in nul) sym="$G_DOT"; col="$DIM" ;; ko) sym="$G_ERR"; col="$ERR" ;; esac
  dots=$(( LABEL_W + 7 - $(vlen "$2") ))
  if (( dots < 3 )); then dots=3; fi
  printf '%s  %s%s%s  %s %s%s%s %s%s%s\n' "$CLR" "$col" "$sym" "$C0" "$2" "$RULE" "$(rep "$G_DOT" "$dots")" "$C0" "$col" "$3" "$C0"
  print_sim_cmds
}

diag_kv() { # état (ok|ko|na) libellé texte
  case "$1" in
    ok) printf '  %s%s%s  %s%s\n' "$OK" "$G_OK" "$C0" "$(pad "$2" 16)" "$3" ;;
    ko) printf '  %s%s%s  %s%s%s%s\n' "$WARN" "$G_WARN" "$C0" "$(pad "$2" 16)" "$WARN" "$3" "$C0" ;;
    *)  printf '  %s%s%s  %s%s%s%s\n' "$DIM" "$G_DOT" "$C0" "$(pad "$2" 16)" "$DIM" "$3" "$C0" ;;
  esac
}

# Petit fichier du dépôt officiel de la distribution (sans « http:// »)
official_path() {
  local arch
  arch=$(uname -m)
  case "$DISTRO" in
    debian)    printf 'deb.debian.org/debian/dists/%s/InRelease' "${OS_CODENAME:-stable}" ;;
    ubuntu)    printf 'archive.ubuntu.com/ubuntu/dists/%s/InRelease' "${OS_CODENAME:-noble}" ;;
    almalinux) printf 'repo.almalinux.org/almalinux/%s/BaseOS/%s/os/repodata/repomd.xml' "$DIST_VER" "$arch" ;;
    rocky)     printf 'dl.rockylinux.org/pub/rocky/%s/BaseOS/%s/os/repodata/repomd.xml' "$DIST_VER" "$arch" ;;
  esac
}

pkg_user_agent() {
  if is_deb; then printf 'Debian APT-HTTP/1.3 (2.6.1)'; else printf 'libdnf (%s; generic; Linux.%s)' "$DIST_LABEL" "$(uname -m)"; fi
}

probe() { # url [user-agent] → PROBE_CODE, PROBE_EXIT, PROBE_BLOCK, PROBE_APP
  local body opts=(-s -L -m 15 -o)
  body=$(mktemp)
  opts+=("$body" -w '%{http_code}')
  if [[ -n "${2:-}" ]]; then opts+=(-A "$2"); fi
  PROBE_EXIT=0
  PROBE_CODE=$(curl "${opts[@]}" "$1" 2>/dev/null) || PROBE_EXIT=$?
  PROBE_BLOCK=0
  PROBE_APP=""
  if grep -qiE 'fortigate|fortinet|fortiguard|application blocked|web page blocked|web filter|access denied by|has been blocked' "$body" 2>/dev/null; then
    PROBE_BLOCK=1
    PROBE_APP=$(sed 's/<[^>]*>/\n/g' "$body" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' \
      | grep -A1 -x 'Application' | tail -n 1)
    if [[ "$PROBE_APP" == "Application" ]]; then PROBE_APP=""; fi
  fi
  rm -f "$body"
}

time_offset() { # → écart en secondes avec l'heure d'Internet (vide si inconnu)
  local d r
  d=$(curl -skI -m 10 https://repo.zabbix.com/ 2>/dev/null | tr -d '\r' | awk -F': ' 'tolower($1) == "date" {print $2; exit}')
  if [[ -z "$d" ]]; then return 0; fi
  r=$(date -d "$d" +%s 2>/dev/null) || return 0
  TIME_REMOTE="$r"
  printf '%s' $(( r - $(date +%s) ))
}

diagnose() {
  local path host ua off free
  path=$(official_path)
  host="${path%%/*}"
  ua=$(pkg_user_agent)
  blank
  title "Diagnostic"

  probe "https://$host/"
  if (( PROBE_EXIT == 6 )); then
    D_DNS=0; diag_kv ko "DNS" "impossible de trouver $host"
  else
    D_DNS=1; diag_kv ok "DNS" "les noms de domaine se résolvent"
  fi

  off=$(time_offset)
  if [[ -z "$off" ]]; then
    D_TIME=0; diag_kv na "Heure" "non vérifiée"
  elif (( ${off#-} > 300 )); then
    D_TIME="$off"; diag_kv ko "Heure" "décalée de $(fmt_dur "${off#-}")"
  else
    D_TIME=0; diag_kv ok "Heure" "correcte"
  fi

  probe "http://$path" "$ua"
  if (( PROBE_BLOCK )); then
    D_HTTP=0; D_HTTP_APP="$PROBE_APP"
    diag_kv ko "HTTP" "bloqué par un pare-feu${PROBE_APP:+ (application « $PROBE_APP »)}"
  elif [[ "$PROBE_CODE" == "200" ]]; then
    D_HTTP=1; diag_kv ok "HTTP" "le dépôt officiel répond"
  else
    D_HTTP=0; diag_kv ko "HTTP" "refusé ou injoignable (code $PROBE_CODE)"
  fi

  probe "https://$path" "$ua"
  if (( PROBE_BLOCK )); then
    D_HTTPS=0; diag_kv ko "HTTPS" "bloqué par un pare-feu${PROBE_APP:+ (application « $PROBE_APP »)}"
    if [[ -z "$D_HTTP_APP" ]]; then D_HTTP_APP="$PROBE_APP"; fi
  elif [[ "$PROBE_CODE" == "200" ]]; then
    D_HTTPS=1; diag_kv ok "HTTPS" "le dépôt officiel répond"
  elif (( PROBE_EXIT == 35 || PROBE_EXIT == 60 || PROBE_EXIT == 77 )); then
    D_HTTPS=0; diag_kv ko "HTTPS" "erreur de certificat (heure, certificats ou inspection SSL)"
  else
    D_HTTPS=0; diag_kv ko "HTTPS" "refusé ou injoignable (code $PROBE_CODE)"
  fi

  D_IPV6=1
  if ip -6 route show default 2>/dev/null | grep -q .; then
    if ! command curl -6 -s -o /dev/null -m 8 "https://$host/" && command curl -4 -s -o /dev/null -m 8 "https://$host/"; then
      D_IPV6=0; diag_kv ko "IPv6" "le réseau IPv6 ne fonctionne pas"
    fi
  fi

  D_CA=1
  if is_deb && [[ -n "$LAST_OUT" && -f "$LAST_OUT" ]] && grep -qiE 'certificate|No system certificates' "$LAST_OUT"; then
    D_CA=0; diag_kv ko "Certificats" "certificats racine absents ou invalides"
  fi

  free=$(df -P -m /var 2>/dev/null | awk 'NR == 2 {print $4}')
  if [[ -n "$free" ]] && (( free < 1024 )); then diag_kv ko "Disque" "moins de 1 Go libre dans /var"; fi
}

# --- Solutions (lancées comme des étapes : x/xsh arrêtent en cas d'échec) ----
backup_file() { # fichier ou dossier → copie dans BACKUP_DIR (une seule fois)
  if (( ! SIMULATION )) && [[ -e "$BACKUP_DIR/${1##*/}" ]]; then return 0; fi
  if (( SIMULATION )) || [[ -e "$1" ]]; then
    x mkdir -p "$BACKUP_DIR"
    x cp -a "$1" "$BACKUP_DIR/"
  fi
  return 0
}

set_dnf_opt() { # clé valeur → /etc/dnf/dnf.conf (section [main])
  backup_file /etc/dnf/dnf.conf
  x sed -i "/^$1=/d" /etc/dnf/dnf.conf
  append_file /etc/dnf/dnf.conf <<<"$1=$2"
}

fix_dns() {
  if [[ "$DNS_MODE" == "resolvectl" ]]; then
    x resolvectl dns "$DNS_IFACE" 1.1.1.1 8.8.8.8
  else
    x mkdir -p "$BACKUP_DIR"
    xsh "cat /etc/resolv.conf > '$BACKUP_DIR/resolv.conf'"
    xsh "{ printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n'; grep -v '^nameserver' '$BACKUP_DIR/resolv.conf'; } > /etc/resolv.conf"
  fi
}

fix_time() {
  xsh "timedatectl set-ntp true 2>/dev/null || true"
  x date -s "@$TIME_REMOTE"
  xsh "hwclock --systohc 2>/dev/null || true"
}

fix_ipv4() {
  if is_deb; then
    write_file /etc/apt/apt.conf.d/99installeur-ipv4 644 <<<'Acquire::ForceIPv4 "true";'
  else
    set_dnf_opt ip_resolve 4
  fi
}

fix_cache() {
  if is_deb; then
    x apt-get clean
    xsh "rm -rf /var/lib/apt/lists/*"
  else
    x dnf -y clean all
  fi
}

fix_https() {
  local f expr files=()
  if is_deb; then
    backup_file /etc/apt/sources.list
    backup_file /etc/apt/sources.list.d
    expr='s#http://security\.debian\.org(/debian-security)?#https://deb.debian.org/debian-security#g;'
    expr+='s#http://(deb|ftp\.[a-z0-9.-]+|httpredir)\.debian\.org/debian#https://deb.debian.org/debian#g;'
    expr+='s#http://([a-z]{2}\.)?archive\.ubuntu\.com/ubuntu#https://archive.ubuntu.com/ubuntu#g;'
    expr+='s#http://security\.ubuntu\.com/ubuntu#https://security.ubuntu.com/ubuntu#g;'
    expr+='s#http://repo\.zabbix\.com#https://repo.zabbix.com#g'
    if (( SIMULATION )); then
      files=(/etc/apt/sources.list "/etc/apt/sources.list.d/*")
    else
      shopt -s nullglob
      files=(/etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources)
      shopt -u nullglob
    fi
  else
    backup_file /etc/yum.repos.d
    expr='s@^(mirrorlist|metalink)=@#\1=@;s@^#[[:space:]]*baseurl=@baseurl=@;/^baseurl=/ s@http://@https://@'
    if (( SIMULATION )); then
      files=("/etc/yum.repos.d/${DISTRO}*.repo")
    else
      shopt -s nullglob nocaseglob
      files=(/etc/yum.repos.d/almalinux*.repo /etc/yum.repos.d/rocky*.repo)
      shopt -u nullglob nocaseglob
    fi
  fi
  for f in "${files[@]}"; do
    if (( SIMULATION )) || [[ -f "$f" ]]; then x sed -i -E "$expr" "$f"; fi
  done
  if is_rpm; then zabbix_repo_https; fi
  if (( SIMULATION )); then SIM_HTTPS_DONE=1; fi
  return 0
}

zabbix_repo_https() { # le dépôt Zabbix en HTTPS (le HTTP peut être filtré)
  if is_deb; then
    xsh "sed -i 's#http://repo.zabbix.com#https://repo.zabbix.com#g' /etc/apt/sources.list.d/zabbix* 2>/dev/null || true"
  else
    xsh "sed -i 's#http://repo.zabbix.com#https://repo.zabbix.com#g' /etc/yum.repos.d/zabbix*.repo 2>/dev/null || true"
  fi
}

fix_ca() { # Debian/Ubuntu : réinstalle les certificats racine (les paquets restent vérifiés par signature)
  x apt_get -o Acquire::https::Verify-Peer=false update
  x apt_get -o Acquire::https::Verify-Peer=false install --reinstall ca-certificates
  x update-ca-certificates
}

fix_proxy() {
  if is_deb; then
    write_file /etc/apt/apt.conf.d/95installeur-proxy 644 <<EOF
Acquire::http::Proxy "$PROXY_URL";
Acquire::https::Proxy "$PROXY_URL";
EOF
  else
    set_dnf_opt proxy "$PROXY_URL"
  fi
}

ask_proxy() { # → 0 si une adresse de proxy a été donnée
  local a
  blank
  note "Dernière piste : certains réseaux imposent un proxy pour sortir sur Internet."
  while :; do
    q_prompt "Adresse du proxy" "(ex. http://10.0.0.1:3128, vide = aucun)"
    read_answer a
    a=$(trim "$a")
    if [[ -z "$a" ]]; then return 1; fi
    if [[ "$a" =~ ^https?://[^[:space:]]+$ ]]; then
      PROXY_URL="$a"
      export http_proxy="$a" https_proxy="$a" HTTP_PROXY="$a" HTTPS_PROXY="$a"
      export no_proxy="localhost,127.0.0.1,::1" NO_PROXY="localhost,127.0.0.1,::1"
      return 0
    fi
    retry "Format attendu : http://adresse:port"
  done
}

try_fix() { # libellé fonction → 0 si les dépôts répondent après cette solution
  local rc cmds=()
  FIX_APPLIED=0
  spin_run "$1" "$2"
  rc=$?
  if (( rc != 0 )); then fix_line ko "$1" "échec"; return 1; fi
  FIX_APPLIED=1
  cmds=("${SIM_CMDS[@]}")
  spin_run "$1 : nouvel essai" pkg_refresh
  rc=$?
  SIM_CMDS=("${cmds[@]}")
  if (( rc == 0 )); then fix_line ok "$1" "réparé"; return 0; fi
  fix_line nul "$1" "sans effet"
  return 1
}

repair_done() {
  local r
  blank
  ok_line "Accès aux dépôts réparé."
  if (( ${#REPAIRS[@]} )); then
    note "Modifications faites sur le serveur :"
    for r in "${REPAIRS[@]}"; do note "  $G_MID $r"; done
    note "Fichiers d'origine sauvegardés dans $BACKUP_DIR"
  fi
  log "Dépôts réparés : ${REPAIRS[*]:-aucune modification}"
}

restore_all() { # remet les fichiers d'origine (aucune solution n'a marché)
  if (( SIMULATION )) || [[ -z "$BACKUP_DIR" || ! -d "$BACKUP_DIR" ]]; then return 0; fi
  if [[ -d "$BACKUP_DIR/yum.repos.d" ]]; then cp -a "$BACKUP_DIR/yum.repos.d/." /etc/yum.repos.d/; fi
  if [[ -d "$BACKUP_DIR/sources.list.d" ]]; then cp -a "$BACKUP_DIR/sources.list.d/." /etc/apt/sources.list.d/; fi
  if [[ -f "$BACKUP_DIR/sources.list" ]]; then cp -a "$BACKUP_DIR/sources.list" /etc/apt/sources.list; fi
  if [[ -f "$BACKUP_DIR/dnf.conf" ]]; then cp -a "$BACKUP_DIR/dnf.conf" /etc/dnf/dnf.conf; fi
  rm -f /etc/apt/apt.conf.d/99installeur-ipv4 /etc/apt/apt.conf.d/95installeur-proxy
  note "Les fichiers de configuration d'origine ont été remis en place."
}

repair_failed() {
  blank
  err_line "Les dépôts de $DIST_LABEL restent inaccessibles malgré toutes les solutions essayées."
  restore_all
  if [[ -n "$D_HTTP_APP" ]]; then note "Un pare-feu FortiGate bloque l'application « $D_HTTP_APP »."; fi
  note "À demander à l'administrateur réseau : autoriser l'accès à $(official_path | cut -d/ -f1),"
  if [[ -n "$D_HTTP_APP" ]]; then
    note "ainsi que l'application « $D_HTTP_APP », en HTTP comme en HTTPS."
  else
    note "en HTTP comme en HTTPS."
  fi
  if (( ! D_DNS )); then note "Vérifiez aussi le DNS du serveur (/etc/resolv.conf) et la passerelle."; fi
  note "Journal complet : $LOG_FILE"
  log "Dépôts toujours inaccessibles après réparation : ${REPAIRS[*]:-aucune modification}"
  exit 1
}

repair() {
  local f fixes=()
  if (( ! D_DNS )); then fixes+=(dns); fi
  if (( D_TIME != 0 )); then fixes+=(heure); fi
  if (( ! D_IPV6 )); then fixes+=(ipv4); fi
  if (( ! D_HTTP )); then fixes+=(https cache); else fixes+=(cache https); fi
  if is_deb; then fixes+=(ca); fi
  fixes+=(proxy)

  blank
  title "Réparation automatique"
  for f in "${fixes[@]}"; do
    case "$f" in
      dns)
        DNS_MODE="file"
        if [[ -L /etc/resolv.conf ]] && command -v resolvectl >/dev/null 2>&1; then
          DNS_MODE="resolvectl"
          DNS_IFACE=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
        fi
        try_fix "DNS publics pendant l'installation" fix_dns && { DNS_CHANGED=$FIX_APPLIED; repair_done; return 0; }
        DNS_CHANGED=$FIX_APPLIED ;;
      heure)
        try_fix "Remise à l'heure du serveur" fix_time && { REPAIRS+=("heure synchronisée (NTP activé)"); repair_done; return 0; }
        if (( FIX_APPLIED )); then REPAIRS+=("heure synchronisée (NTP activé)"); fi ;;
      ipv4)
        try_fix "Téléchargements forcés en IPv4" fix_ipv4 && { FORCE_IPV4=1; REPAIRS+=("IPv4 forcé pour les paquets"); repair_done; return 0; }
        if (( FIX_APPLIED )); then FORCE_IPV4=1; REPAIRS+=("IPv4 forcé pour les paquets"); fi ;;
      cache)
        try_fix "Nettoyage du cache des paquets" fix_cache && { repair_done; return 0; } ;;
      https)
        try_fix "Dépôts officiels en HTTPS" fix_https && { REPAIRS+=("dépôts officiels en HTTPS"); repair_done; return 0; }
        if (( FIX_APPLIED )); then REPAIRS+=("dépôts officiels en HTTPS"); fi ;;
      ca)
        if (( ! D_CA )); then
          try_fix "Certificats racine" fix_ca && { REPAIRS+=("certificats racine réinstallés"); repair_done; return 0; }
        fi ;;
      proxy)
        if ask_proxy; then
          blank
          try_fix "Proxy $PROXY_URL" fix_proxy && { REPAIRS+=("proxy $PROXY_URL"); repair_done; return 0; }
          if (( FIX_APPLIED )); then REPAIRS+=("proxy $PROXY_URL"); fi
        fi ;;
    esac
  done
  repair_failed
}

repos_check() {
  local rc ok_txt="les dépôts répondent"
  if (( SIMULATION )); then ok_txt="simulé"; fi
  blank
  title "Accès aux dépôts de $DIST_LABEL"
  spin_run "Mise à jour de la liste des paquets" pkg_refresh
  rc=$?
  if (( rc == 0 )); then fix_line ok "Mise à jour de la liste des paquets" "$ok_txt"; return 0; fi
  fix_line ko "Mise à jour de la liste des paquets" "échec"
  warn_line "Les dépôts ne répondent pas : recherche de la cause et réparation."
  log "Dépôts inaccessibles : lancement du diagnostic"
  diagnose
  repair
}

sources_check() { # « nom|url »... → 0 si toutes les sources externes répondent
  local item name url bad=0
  if (( SIMULATION )); then return 0; fi
  for item in "$@"; do
    name="${item%%|*}"
    url="${item#*|}"
    probe "$url"
    if [[ "$PROBE_CODE" == "200" ]]; then continue; fi
    bad=1
    if (( PROBE_BLOCK )); then
      err_line "$name : bloqué par le pare-feu du réseau${PROBE_APP:+ (application « $PROBE_APP »)}."
    elif [[ "$PROBE_CODE" == "000" ]]; then
      err_line "$name : injoignable ($url)."
    else
      err_line "$name : réponse inattendue (code $PROBE_CODE)."
    fi
  done
  if (( bad )); then
    note "Rien n'a été modifié. Faites autoriser ces adresses par l'administrateur réseau, puis relancez."
    return 1
  fi
  return 0
}

restore_dns() {
  if (( ! DNS_CHANGED || SIMULATION )); then return 0; fi
  if [[ "$DNS_MODE" == "resolvectl" ]]; then
    resolvectl revert "$DNS_IFACE" 2>/dev/null
  elif [[ -f "$BACKUP_DIR/resolv.conf" ]]; then
    cat "$BACKUP_DIR/resolv.conf" >/etc/resolv.conf
  fi
  DNS_CHANGED=0
  note "DNS d'origine rétabli."
}

# =============================================================================
#  Récapitulatif final
# =============================================================================
recap_empty() { printf '  %s%s%*s%s%s\n' "$OK" "$BX_V" "$1" '' "$BX_V" "$C0"; }

recap_save() {
  local row
  {
    printf '\n==== %s · %s (%s) · %s ====\n\n' "$1" "$HOST_NAME" "$HOST_IP" "$(date '+%Y-%m-%d %H:%M')"
    for row in "${RECAP_ROWS[@]}"; do
      case "$row" in
        "") printf '\n' ;;
        "#"*) printf '%s\n' "${row#\#}" ;;
        *) printf '%s %s\n' "$(pad "${row%%|*}" 17)" "${row#*|}" ;;
      esac
    done
    printf '\n'
    for row in "${RECAP_NOTES[@]}"; do printf '%s\n' "$row"; done
  } >>"$RECAP_FILE"
  chmod 600 "$RECAP_FILE" 2>/dev/null || true
}

recap() { # titre   (lignes dans RECAP_ROWS, notes dans RECAP_NOTES)
  local t="$1" row n l v W=56
  for row in "${RECAP_ROWS[@]}"; do
    case "$row" in
      "") continue ;;
      "#"*) n=$(vlen "${row#\#}") ;;
      *) n=$(( 17 + $(vlen "${row#*|}") )) ;;
    esac
    if (( n + 6 > W )); then W=$(( n + 6 )); fi
  done
  n=$(vlen "$t")
  if (( n + 12 > W )); then W=$(( n + 12 )); fi

  blank
  printf '  %s%s%s %s%s %s%s%s %s%s%s%s\n' "$OK" "$BX_TL" "$BX_H" "$G_OK" "$C0" "$WHITE" "$t" "$C0" \
    "$OK" "$(rep "$BX_H" $(( W - n - 5 )))" "$BX_TR" "$C0"
  recap_empty "$W"
  for row in "${RECAP_ROWS[@]}"; do
    case "$row" in
      "") recap_empty "$W" ;;
      "#"*)
        l="${row#\#}"; n=$(vlen "$l")
        printf '  %s%s%s   %s%s%s%*s%s%s%s\n' "$OK" "$BX_V" "$C0" "$ACC" "$l" "$C0" $(( W - 3 - n )) '' "$OK" "$BX_V" "$C0" ;;
      *)
        l="${row%%|*}"; v="${row#*|}"; n=$(( 17 + $(vlen "$v") ))
        printf '  %s%s%s   %s%s%s%s%s%s%*s%s%s%s\n' "$OK" "$BX_V" "$C0" "$DIM" "$(pad "$l" 17)" "$C0" "$WHITE" "$v" "$C0" \
          $(( W - 3 - n )) '' "$OK" "$BX_V" "$C0" ;;
    esac
  done
  recap_empty "$W"
  printf '  %s%s%s%s%s\n' "$OK" "$BX_BL" "$(rep "$BX_H" "$W")" "$BX_BR" "$C0"
  for l in "${RECAP_NOTES[@]}"; do note "$l"; done
  blank
  if (( SIMULATION )); then
    printf '  %s%s%s  %sSimulation : récapitulatif non enregistré.%s\n' "$ACC" "$G_ARROW" "$C0" "$DIM" "$C0"
  else
    recap_save "$t"
    printf '  %s%s%s  %s%s%s%s%s%s\n' "$ACC" "$G_ARROW" "$C0" "$DIM" "$(pad 'Récapitulatif enregistré' 26)" "$C0" "$BLUE" "$RECAP_FILE" "$C0"
    printf '  %s%s%s  %s%s%s%s%s%s\n' "$ACC" "$G_ARROW" "$C0" "$DIM" "$(pad 'Journal complet' 26)" "$C0" "$BLUE" "$LOG_FILE" "$C0"
  fi
}

# =============================================================================
#  Étape commune
# =============================================================================
step_prepare() {
  if is_deb; then
    x apt_get update
    x apt_get install curl wget gnupg ca-certificates tar
  else
    x dnf -y makecache
    if ! command -v curl >/dev/null 2>&1; then x dnf -y install curl; fi
    x dnf -y install wget tar gnupg2 ca-certificates
  fi
}

# =============================================================================
#  ZABBIX
# =============================================================================
ZBX_DB="" ZBX_USER="" ZBX_DB_PW="" ZBX_ADMIN_PW=""

zbx_release_url() {
  local d="$DISTRO"
  if is_deb; then
    printf 'https://repo.zabbix.com/zabbix/%s/release/%s/pool/main/z/zabbix-release/zabbix-release_latest_%s+%s%s_all.deb' \
      "$ZBX_VERSION" "$d" "$ZBX_VERSION" "$d" "$DIST_VER"
  else
    if [[ "$d" == "almalinux" ]]; then d="alma"; fi
    printf 'https://repo.zabbix.com/zabbix/%s/release/%s/%s/noarch/zabbix-release-latest-%s.el%s.noarch.rpm' \
      "$ZBX_VERSION" "$d" "$DIST_VER" "$ZBX_VERSION" "$DIST_VER"
  fi
}

zbx_needs_modules() { is_rpm && [[ "$DIST_VER" == "8" || "$DIST_VER" == "9" ]]; }

zbx_modules() {
  # Rocky/Alma 8 et 9 livrent PHP et MariaDB trop anciens pour Zabbix 8.0 :
  # on active les versions plus récentes fournies par la distribution.
  x dnf -y module reset php mariadb
  x dnf -y module enable php:8.2 mariadb:10.11
}

zbx_repo() {
  local url
  url=$(zbx_release_url)
  if is_deb; then
    x curl -fsSL -o /tmp/zabbix-release.deb "$url"
    x dpkg -i /tmp/zabbix-release.deb
    zabbix_repo_https
    x apt_get update
  else
    if [[ -f /etc/yum.repos.d/epel.repo ]] && ! grep -q 'excludepkgs=zabbix' /etc/yum.repos.d/epel.repo; then
      x sed -i '/^\[epel\]/a excludepkgs=zabbix*' /etc/yum.repos.d/epel.repo
    fi
    x rpm -Uvh --replacepkgs "$url"
    zabbix_repo_https
    x dnf clean all
  fi
}

zbx_packages() {
  if is_deb; then
    pkg_install zabbix-server-mysql zabbix-frontend-php zabbix-apache-conf zabbix-sql-scripts zabbix-agent apache2-utils
  else
    pkg_install zabbix-server-mysql zabbix-web-mysql zabbix-apache-conf zabbix-sql-scripts zabbix-selinux-policy zabbix-agent httpd-tools
  fi
}

zbx_mariadb() {
  pkg_install mariadb-server
  x systemctl enable --now mariadb
}

zbx_database() {
  local pw
  pw=$(sql_escape "$ZBX_DB_PW")
  sql <<SQL
CREATE DATABASE IF NOT EXISTS \`$ZBX_DB\` CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;
CREATE USER IF NOT EXISTS '$ZBX_USER'@'localhost' IDENTIFIED BY '$pw';
ALTER USER '$ZBX_USER'@'localhost' IDENTIFIED BY '$pw';
GRANT ALL PRIVILEGES ON \`$ZBX_DB\`.* TO '$ZBX_USER'@'localhost';
FLUSH PRIVILEGES;
SQL
}

zbx_schema() {
  local schema=""
  if (( ! SIMULATION )); then
    if [[ -n "$(mysql -N -e "SHOW TABLES LIKE 'users'" "$ZBX_DB")" ]]; then
      printf 'Schéma déjà présent : import ignoré\n'
      return 0
    fi
    for schema in /usr/share/zabbix/sql-scripts/mysql/server.sql.gz /usr/share/zabbix-sql-scripts/mysql/server.sql.gz; do
      if [[ -f "$schema" ]]; then break; fi
    done
    if [[ ! -f "$schema" ]]; then fail "fichier server.sql.gz introuvable"; fi
  else
    schema="/usr/share/zabbix/sql-scripts/mysql/server.sql.gz"
  fi
  x mysql -e "SET GLOBAL log_bin_trust_function_creators = 1;"
  xsh "zcat $schema | mysql --default-character-set=utf8mb4 $ZBX_DB"
  x mysql -e "SET GLOBAL log_bin_trust_function_creators = 0;"
}

zbx_server_conf() {
  local f=/etc/zabbix/zabbix_server.conf
  x sed -i -E '/^(DBName|DBUser|DBPassword)=/d' "$f"
  append_file "$f" <<EOF

# Ajouté par l'installeur supervision
DBName=$ZBX_DB
DBUser=$ZBX_USER
DBPassword=$ZBX_DB_PW
EOF
}

zbx_web_conf() {
  local group="apache" pw
  if is_deb; then group="www-data"; fi
  pw=$(php_escape "$ZBX_DB_PW")
  write_file /etc/zabbix/web/zabbix.conf.php 640 "root:$group" <<EOF
<?php
// Écrit par l'installeur supervision : l'assistant web n'est plus nécessaire.

\$DB['TYPE']            = 'MYSQL';
\$DB['SERVER']          = 'localhost';
\$DB['PORT']            = '0';
\$DB['DATABASE']        = '$ZBX_DB';
\$DB['USER']            = '$ZBX_USER';
\$DB['PASSWORD']        = '$pw';
\$DB['SCHEMA']          = '';

\$DB['ENCRYPTION']          = false;
\$DB['KEY_FILE']            = '';
\$DB['CERT_FILE']           = '';
\$DB['CA_FILE']             = '';
\$DB['VERIFY_HOST']         = true;
\$DB['CIPHER_LIST']         = '';

\$DB['VAULT']               = '';
\$DB['VAULT_URL']           = '';
\$DB['VAULT_PREFIX']        = '';
\$DB['VAULT_DB_PATH']       = '';
\$DB['VAULT_TOKEN']         = '';
\$DB['VAULT_APP_ROLE_ID']   = '';
\$DB['VAULT_APP_SECRET_ID'] = '';
\$DB['VAULT_CERT_FILE']     = '';
\$DB['VAULT_KEY_FILE']      = '';

\$ZBX_SERVER_NAME           = '$HOST_NAME';
\$IMAGE_FORMAT_DEFAULT      = IMAGE_FORMAT_PNG;
\$SSO['CERT_STORAGE']       = 'database';
EOF
}

zbx_admin_pw() {
  local hash
  if (( SIMULATION )); then
    SIM_CMDS+=("htpasswd -inBC 10 \"\"   # empreinte bcrypt du mot de passe, lu sur l'entrée standard")
    SIM_CMDS+=("mysql $ZBX_DB -e \"UPDATE users SET passwd='<empreinte>' WHERE username='Admin';\"")
    return 0
  fi
  hash=$(printf '%s' "$ZBX_ADMIN_PW" | htpasswd -inBC 10 "" | tr -d ':\r\n')
  if [[ "$hash" != \$2* ]]; then fail "calcul de l'empreinte du mot de passe impossible"; fi
  printf "+ mysql %s -e \"UPDATE users SET passwd='<empreinte bcrypt>' WHERE username='Admin';\"\n" "$ZBX_DB"
  mysql "$ZBX_DB" -e "UPDATE users SET passwd='$hash' WHERE username='Admin';" || fail "mise à jour du compte Admin"
  return 0
}

zbx_firewall() { open_ports 80/tcp 10051/tcp; }

zbx_selinux() {
  if (( SIMULATION )) || selinux_on; then
    x setsebool -P httpd_can_connect_zabbix on
    x setsebool -P httpd_can_network_connect_db on
  else
    printf 'SELinux désactivé : rien à régler\n'
  fi
}

zbx_services() {
  local svc="zabbix-server zabbix-agent httpd php-fpm" fpm=""
  if is_deb; then
    svc="zabbix-server zabbix-agent apache2"
    if [[ "$DISTRO" == "ubuntu" && "$DIST_VER" == "26.04" ]]; then
      # Ubuntu 26.04 : PHP passe par php-fpm, Apache a besoin des modules proxy
      x a2enmod proxy proxy_fcgi
      if (( SIMULATION )); then
        fpm="php8.5-fpm"
      else
        fpm=$(systemctl list-unit-files 'php*-fpm.service' --no-legend 2>/dev/null | awk 'NR == 1 {sub(/\.service$/, "", $1); print $1}')
      fi
      if [[ -n "$fpm" ]]; then svc+=" $fpm"; fi
    fi
  fi
  # shellcheck disable=SC2086
  x systemctl restart $svc
  # shellcheck disable=SC2086
  x systemctl enable $svc
}

zbx_check() {
  wait_http "http://localhost/zabbix/" 60
  x systemctl is-active zabbix-server
}

install_zabbix() {
  section "Zabbix" "$RED"
  if present zabbix; then
    warn_line "Zabbix est déjà installé sur ce serveur."
    note "Rien n'a été modifié, pour ne pas écraser la configuration existante."
    return 0
  fi
  if ! check_support zabbix; then return 0; fi
  if ! sources_check "Dépôt Zabbix|$(zbx_release_url)"; then return 0; fi
  note "Entrée = garder la valeur entre parenthèses."
  blank
  ask_name "Nom de la base de données" zabbix;     ZBX_DB="$REPLY_VAL"
  ask_name "Utilisateur de la base" zabbix;        ZBX_USER="$REPLY_VAL"
  ask_secret "Mot de passe de la base";            ZBX_DB_PW="$REPLY_SECRET"
  ask_secret "Mot de passe du compte web Admin";   ZBX_ADMIN_PW="$REPLY_SECRET"
  add_secret "$ZBX_DB_PW";    add_secret "$(sql_escape "$ZBX_DB_PW")"
  add_secret "$ZBX_ADMIN_PW"
  before "Distribution|$DIST_LABEL" \
         "Composants|serveur Zabbix $ZBX_VERSION LTS, interface web, agent" \
         "Base|MariaDB  $G_MID  « $ZBX_DB »  $G_MID  utilisateur « $ZBX_USER »" \
         "Serveur web|Apache"
  if ! ask_yn "Lancer l'installation ?" o; then cancelled; return 0; fi
  blank
  log "Zabbix : base=$ZBX_DB utilisateur=$ZBX_USER"

  add_step "Préparation du système" step_prepare
  add_step "Ajout du dépôt officiel Zabbix" zbx_repo
  if zbx_needs_modules; then add_step "Versions de PHP et MariaDB" zbx_modules; fi
  add_step "Installation de Zabbix (serveur, web, agent)" zbx_packages
  add_step "Installation de MariaDB" zbx_mariadb
  add_step "Création de la base et de l'utilisateur" zbx_database
  add_step "Import du schéma Zabbix" zbx_schema
  add_step "Configuration du serveur Zabbix" zbx_server_conf
  add_step "Configuration de l'interface web" zbx_web_conf
  add_step "Mot de passe du compte Admin" zbx_admin_pw
  add_step "Pare-feu (ports 80 et 10051)" zbx_firewall
  if is_rpm; then add_step "Réglages SELinux" zbx_selinux; fi
  add_step "Démarrage des services" zbx_services
  add_step "Vérification de l'interface web" zbx_check
  run_steps_or_exit
  mark_done zabbix

  RECAP_ROWS=(
    "Interface web|http://$HOST_IP/zabbix"
    "Identifiant|Admin"
    "Mot de passe|$ZBX_ADMIN_PW"
    ""
    "#BASE DE DONNÉES  $G_MID  MARIADB"
    "Base|$ZBX_DB"
    "Utilisateur|$ZBX_USER"
    "Mot de passe|$ZBX_DB_PW"
  )
  RECAP_NOTES=("L'agent Zabbix est installé : le serveur se supervise déjà lui-même.")
  recap "Zabbix est prêt"
}

# =============================================================================
#  GRAFANA  (+ Prometheus / node_exporter, Loki / Alloy)
# =============================================================================
GF_PW="" DS_PROM=0 DS_LOKI=0

gf_repo() {
  if is_deb; then
    x install -d -m 755 /etc/apt/keyrings
    x curl -fsSL -o /etc/apt/keyrings/grafana.asc https://apt.grafana.com/gpg-full.key
    x chmod 644 /etc/apt/keyrings/grafana.asc
    write_file /etc/apt/sources.list.d/grafana.list 644 \
      <<<"deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main"
    x apt_get update
  else
    x rpm --import https://rpm.grafana.com/gpg.key
    write_file /etc/yum.repos.d/grafana.repo 644 <<'EOF'
[grafana]
name=grafana
baseurl=https://rpm.grafana.com
repo_gpgcheck=1
enabled=1
gpgcheck=1
gpgkey=https://rpm.grafana.com/gpg.key
sslverify=1
EOF
  fi
}

gf_key_url() {
  if is_deb; then printf 'https://apt.grafana.com/gpg-full.key'; else printf 'https://rpm.grafana.com/gpg.key'; fi
}

gf_repo_ensure() {
  if (( ! SIMULATION )) && { [[ -f /etc/apt/sources.list.d/grafana.list ]] || [[ -f /etc/yum.repos.d/grafana.repo ]]; }; then
    printf 'Dépôt Grafana déjà présent\n'
    return 0
  fi
  gf_repo
}

gf_install() { pkg_install grafana; }

gf_start() {
  x systemctl daemon-reload
  x systemctl enable --now grafana-server
  wait_http "http://localhost:3000/api/health" 120
}

gf_password() {
  local pw body code
  if (( SIMULATION )); then
    SIM_CMDS+=("curl -u admin:admin -X PUT http://localhost:3000/api/user/password   # nouveau mot de passe envoyé sur l'entrée standard")
    return 0
  fi
  pw=$(json_escape "$GF_PW")
  body=$(printf '{"oldPassword":"admin","newPassword":"%s","confirmNew":"%s"}' "$pw" "$pw")
  printf '+ curl -u admin:admin -X PUT http://localhost:3000/api/user/password (mot de passe masqué)\n'
  code=$(curl -s -o /dev/null -w '%{http_code}' -u admin:admin -H 'Content-Type: application/json' \
    -X PUT --data-binary @- http://localhost:3000/api/user/password <<<"$body")
  if [[ "$code" == "200" ]]; then return 0; fi
  printf 'API Grafana : code %s, nouvel essai avec grafana cli\n' "$code"
  grafana cli admin reset-admin-password "$GF_PW" || fail "changement du mot de passe admin"
  chown -R grafana:grafana /var/lib/grafana
  x systemctl restart grafana-server
  wait_http "http://localhost:3000/api/health" 120
}

gf_firewall() { open_ports 3000/tcp; }

gh_latest() { # dépôt GitHub → dernière version publiée (sans le « v »)
  curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest" | sed -E 's#.*/tag/v?##'
}

gh_install() { # dépôt nom binaire...   télécharge, vérifie et installe dans /usr/local/bin
  local repo="$1" name="$2" ver arch tarball base dir b
  shift 2
  case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch="" ;; esac
  if [[ -z "$arch" ]]; then fail "architecture non prise en charge : $(uname -m)"; return 1; fi
  if (( SIMULATION )); then
    ver="<version>"
    dir="/tmp/installeur.XXXX"
  else
    ver=$(gh_latest "$repo")
    if [[ ! "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then fail "version introuvable pour $repo"; fi
    dir=$(mktemp -d) || fail "mktemp"
  fi
  tarball="$name-$ver.linux-$arch.tar.gz"
  base="https://github.com/$repo/releases/download/v$ver"
  x curl -fsSL -o "$dir/$tarball" "$base/$tarball"
  x curl -fsSL -o "$dir/sha256sums.txt" "$base/sha256sums.txt"
  xsh "cd '$dir' && grep ' $tarball\$' sha256sums.txt | sha256sum -c -"
  x tar -xzf "$dir/$tarball" -C "$dir"
  for b in "$@"; do x install -m 755 "$dir/$name-$ver.linux-$arch/$b" /usr/local/bin/; done
  x rm -rf "$dir"
}

prom_users() {
  local u
  for u in prometheus node_exporter; do
    if (( SIMULATION )) || ! id "$u" >/dev/null 2>&1; then
      x useradd --system --no-create-home --shell /usr/sbin/nologin "$u"
    fi
  done
}

prom_download() { gh_install prometheus/prometheus prometheus prometheus promtool; }

prom_config() {
  x install -d -o prometheus -g prometheus -m 755 /etc/prometheus /var/lib/prometheus
  write_file /etc/prometheus/prometheus.yml 644 root:prometheus <<'EOF'
# Écrit par l'installeur supervision
global:
  scrape_interval: 15s

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]

  - job_name: node
    static_configs:
      - targets: ["localhost:9100"]
EOF
  write_file /etc/systemd/system/prometheus.service 644 <<'EOF'
[Unit]
Description=Prometheus
Wants=network-online.target
After=network-online.target

[Service]
User=prometheus
Group=prometheus
ExecStart=/usr/local/bin/prometheus \
  --config.file=/etc/prometheus/prometheus.yml \
  --storage.tsdb.path=/var/lib/prometheus \
  --web.listen-address=127.0.0.1:9090
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
}

node_install() {
  gh_install prometheus/node_exporter node_exporter node_exporter
  write_file /etc/systemd/system/node_exporter.service 644 <<'EOF'
[Unit]
Description=Prometheus node_exporter
Wants=network-online.target
After=network-online.target

[Service]
User=node_exporter
Group=node_exporter
ExecStart=/usr/local/bin/node_exporter --web.listen-address=127.0.0.1:9100
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
}

prom_start() {
  x systemctl daemon-reload
  x systemctl enable --now prometheus node_exporter
  wait_http "http://127.0.0.1:9090/-/ready" 60
}

loki_install() {
  pkg_install loki
  # La configuration livrée garde les données dans /tmp (perdues au redémarrage)
  x install -d -o loki -g loki -m 750 /var/lib/loki
  x sed -i -e 's#/tmp/loki#/var/lib/loki#g' -e 's#log_level: debug#log_level: info#' /etc/loki/config.yml
}

alloy_install() {
  local g groups=""
  pkg_install alloy
  write_file /etc/alloy/config.alloy 644 <<EOF
// Écrit par l'installeur supervision : envoie les logs de ce serveur vers Loki.

// Fichiers *.log de /var/log
local.file_match "varlog" {
  path_targets = [{__path__ = "/var/log/*.log", job = "varlog", host = "$HOST_NAME"}]
}

loki.source.file "varlog" {
  targets    = local.file_match.varlog.targets
  forward_to = [loki.write.local.receiver]
}

// Journal système (systemd), avec le nom du service en étiquette « unit »
loki.relabel "journal" {
  forward_to = []

  rule {
    source_labels = ["__journal__systemd_unit"]
    target_label  = "unit"
  }
}

loki.source.journal "journal" {
  forward_to    = [loki.write.local.receiver]
  relabel_rules = loki.relabel.journal.rules
  labels        = {job = "systemd-journal", host = "$HOST_NAME"}
}

loki.write "local" {
  endpoint {
    url = "http://127.0.0.1:3100/loki/api/v1/push"
  }
}
EOF
  if (( SIMULATION )); then
    groups="adm,systemd-journal"
  else
    for g in adm systemd-journal; do
      if getent group "$g" >/dev/null 2>&1; then groups+="${groups:+,}$g"; fi
    done
  fi
  if [[ -n "$groups" ]]; then x usermod -aG "$groups" alloy; fi
}

loki_start() {
  x systemctl enable loki
  x systemctl restart loki
  x systemctl enable alloy
  x systemctl restart alloy
  wait_http "http://localhost:3100/ready" 120
}

gf_datasources() {
  local content
  content="# Écrit par l'installeur supervision
apiVersion: 1

datasources:"
  if (( DS_PROM )); then
    content+="
  - name: Prometheus
    type: prometheus
    access: proxy
    url: http://localhost:9090"
  fi
  if (( DS_LOKI )); then
    content+="
  - name: Loki
    type: loki
    access: proxy
    url: http://localhost:3100"
  fi
  write_file /etc/grafana/provisioning/datasources/installeur-supervision.yaml 640 root:grafana <<<"$content"
  x systemctl restart grafana-server
  wait_http "http://localhost:3000/api/health" 120
}

choose_addons() { # → REPLY_VAL : "1", "2", "12" ou ""
  local a t ok toks=()
  local pstate="métriques du serveur (CPU, mémoire, disque)" lstate="logs du serveur"
  if present prometheus; then pstate+="  $G_MID  déjà installé"; fi
  if present loki; then lstate+="  $G_MID  déjà installé"; fi
  blank
  q_title "Quels compléments installer ?"
  print_items 28 "1|Prometheus + node_exporter|WHITE|$pstate" "2|Loki + Alloy|WHITE|$lstate" "0|Aucun|DIM|"
  blank
  while :; do
    printf '     %sNuméros séparés par un espace%s  %s(0)%s %s%s%s ' "$WHITE" "$C0" "$DIM" "$C0" "$ACC" "$G_PROMPT" "$C0"
    read_answer a
    read -ra toks <<<"${a//,/ }"
    ok=1
    REPLY_VAL=""
    for t in "${toks[@]}"; do
      case "$t" in
        0) ;;
        1|2) if [[ "$REPLY_VAL" != *"$t"* ]]; then REPLY_VAL+="$t"; fi ;;
        *) ok=0 ;;
      esac
    done
    if (( ok )); then return 0; fi
    retry "Choix invalide. Exemple : 1 2"
  done
}

install_grafana() {
  local pre=0 want=1 picks="" doP=0 doL=0
  GF_PW=""
  section "Grafana" "$ORANGE"
  if present grafana; then
    pre=1
    info_line "Grafana est déjà installé sur ce serveur."
    note "Pas de réinstallation : on passe directement aux compléments."
  else
    if ! check_support grafana; then return 0; fi
    if ! sources_check "Dépôt Grafana|$(gf_key_url)"; then return 0; fi
    ask_secret "Mot de passe du compte admin de Grafana"
    GF_PW="$REPLY_SECRET"
    add_secret "$GF_PW"; add_secret "$(json_escape "$GF_PW")"
    before "Distribution|$DIST_LABEL" "Composant|Grafana (dépôt officiel Grafana Labs)" "Port|3000"
    if ! ask_yn "Lancer l'installation ?" o; then cancelled; return 0; fi
    blank
    add_step "Préparation du système" step_prepare
    add_step "Ajout du dépôt officiel Grafana" gf_repo
    add_step "Installation de Grafana" gf_install
    add_step "Démarrage de Grafana" gf_start
    add_step "Mot de passe du compte admin" gf_password
    add_step "Pare-feu (port 3000)" gf_firewall
    run_steps_or_exit
    mark_done grafana
    blank
    ok_line "Grafana est installé."
    blank
    if ! ask_yn "Ajouter des compléments maintenant ?" o; then want=0; fi
  fi

  if (( want )); then choose_addons; picks="$REPLY_VAL"; fi
  if [[ "$picks" == *1* ]]; then
    if present prometheus; then info_line "Prometheus est déjà installé : ignoré."; else doP=1; fi
  fi
  if [[ "$picks" == *2* ]]; then
    if present loki; then info_line "Loki est déjà installé : ignoré."; else doL=1; fi
  fi

  if (( doP + doL == 0 && pre )); then
    info_line "Aucun complément ajouté. Rien n'a été modifié."
    return 0
  fi

  local srcs=()
  if (( doP )); then srcs+=("GitHub (Prometheus)|https://github.com/prometheus/prometheus/releases/latest"); fi
  if (( doL )); then srcs+=("Dépôt Grafana (Loki, Alloy)|$(gf_key_url)"); fi
  if (( ${#srcs[@]} )) && ! sources_check "${srcs[@]}"; then return 0; fi

  DS_PROM=$doP; DS_LOKI=$doL
  if present prometheus; then DS_PROM=1; fi
  if present loki; then DS_LOKI=1; fi

  if (( doP + doL > 0 )); then
    log "Grafana : compléments Prometheus=$doP Loki=$doL"
    blank
    if (( doP )); then
      add_step "Comptes système Prometheus" prom_users
      add_step "Téléchargement de Prometheus" prom_download
      add_step "Configuration de Prometheus" prom_config
      add_step "Installation de node_exporter" node_install
      add_step "Démarrage de Prometheus et node_exporter" prom_start
    fi
    if (( doL )); then
      if (( pre )); then add_step "Vérification du dépôt Grafana" gf_repo_ensure; fi
      add_step "Installation de Loki" loki_install
      add_step "Installation d'Alloy (collecte des logs)" alloy_install
      add_step "Démarrage de Loki et Alloy" loki_start
    fi
    add_step "Sources de données dans Grafana" gf_datasources
    run_steps_or_exit
    if (( doP )); then mark_done prometheus; fi
    if (( doL )); then mark_done loki; fi
  fi

  RECAP_ROWS=("Interface web|http://$HOST_IP:3000")
  if [[ -n "$GF_PW" ]]; then
    RECAP_ROWS+=("Identifiant|admin" "Mot de passe|$GF_PW")
  else
    RECAP_ROWS+=("Identifiants|inchangés")
  fi
  RECAP_NOTES=()
  if (( DS_PROM || DS_LOKI )); then
    RECAP_ROWS+=("" "#SOURCES DE DONNÉES AJOUTÉES")
    if (( DS_PROM )); then
      RECAP_ROWS+=("Prometheus|interne  $G_MID  localhost:9090")
      RECAP_NOTES+=("Astuce : importez le tableau de bord n° 1860 (Node Exporter Full) pour voir les métriques.")
    fi
    if (( DS_LOKI )); then
      RECAP_ROWS+=("Loki|interne  $G_MID  localhost:3100")
      RECAP_NOTES+=("Logs du serveur : Grafana $G_PROMPT Explore $G_PROMPT Loki.")
    fi
  fi
  if [[ -n "$GF_PW" ]]; then recap "Grafana est prêt"; else recap "Compléments Grafana prêts"; fi
}

# =============================================================================
#  WAZUH
# =============================================================================
WZ_DIR="$STATE_DIR/wazuh"
WZ_FORCE=0

wz_download() {
  x install -d -m 700 "$WZ_DIR"
  x curl -fsSL -o "$WZ_DIR/wazuh-install.sh" "$WAZUH_SCRIPT_URL"
}

wz_install() {
  local flags=(-a)
  if (( WZ_FORCE )); then flags+=(-i); fi
  if (( SIMULATION )); then SIM_CMDS+=("cd $WZ_DIR && bash wazuh-install.sh ${flags[*]}"); return 0; fi
  cd "$WZ_DIR" || fail "dossier $WZ_DIR introuvable"
  x bash wazuh-install.sh "${flags[@]}"
}

wz_passwords() {
  xsh "tar -O -xf '$WZ_DIR/wazuh-install-files.tar' wazuh-install-files/wazuh-passwords.txt > '$WZ_DIR/wazuh-passwords.txt'"
  x chmod 600 "$WZ_DIR/wazuh-passwords.txt"
}

wz_firewall() { open_ports 443/tcp 1514/tcp 1515/tcp 55000/tcp; }

wz_admin_password() {
  awk -F"'" '/indexer_username: *.admin./ {f = 1; next} f && /indexer_password/ {print $2; exit}' "$WZ_DIR/wazuh-passwords.txt"
}

install_wazuh() {
  local admin_pw copy=""
  section "Wazuh" "$WBLUE"
  if present wazuh; then
    warn_line "Wazuh est déjà installé sur ce serveur."
    note "Rien n'a été modifié, pour ne pas écraser la configuration existante."
    return 0
  fi
  WZ_FORCE=0
  if ! sources_check "Script Wazuh|$WAZUH_SCRIPT_URL" "Dépôt Wazuh|https://packages.wazuh.com/key/GPG-KEY-WAZUH"; then return 0; fi
  if ! supported wazuh; then
    warn_line "La documentation Wazuh ne cite pas $DIST_LABEL parmi les systèmes pris en charge."
    note "Son script s'installe quand même, mais sans garantie de fonctionnement."
    blank
    if ! ask_yn "Essayer quand même ?" n; then cancelled; return 0; fi
  fi
  if (( MEM_MB < 7500 )); then
    warn_line "Mémoire : $(mem_label). Wazuh en demande au moins 8 Go."
    note "En dessous, l'installation peut échouer ou l'interface être très lente."
    blank
    if ! ask_yn "Continuer quand même ?" n; then cancelled; return 0; fi
    # Le script Wazuh refuse sous 3,7 Go ou 2 processeurs, sauf avec -i
    if (( MEM_MB < 3800 )) || (( $(nproc 2>/dev/null || echo 1) < 2 )); then WZ_FORCE=1; fi
  else
    ok_kv "Mémoire" "$(mem_label) (8 Go minimum)"
  fi
  info_line "Wazuh s'installe avec son script officiel, en tout-en-un."
  note "Indexeur, serveur et tableau de bord sur ce serveur. Les mots de passe"
  note "sont générés par Wazuh et repris dans le récapitulatif."
  before "Distribution|$DIST_LABEL" "Mode|tout-en-un (script officiel)" "Durée réelle|10 à 15 minutes"
  if ! ask_yn "Lancer l'installation ?" o; then cancelled; return 0; fi
  blank
  log "Wazuh : installation tout-en-un (vérifications ignorées : $WZ_FORCE)"

  add_step "Préparation du système" step_prepare
  add_step "Téléchargement du script officiel Wazuh" wz_download
  add_step "Installation tout-en-un" wz_install
  add_step "Récupération des mots de passe" wz_passwords
  add_step "Pare-feu (ports 443, 1514, 1515, 55000)" wz_firewall
  run_steps_or_exit
  mark_done wazuh

  if (( SIMULATION )); then
    admin_pw="<généré par Wazuh>"
    copy="recaps/${HOST_NAME}_wazuh-passwords.txt"
  else
    admin_pw=$(wz_admin_password)
    if [[ -z "$admin_pw" ]]; then admin_pw="voir le fichier des autres comptes"; fi
    copy="$OUT_DIR/recaps/${HOST_NAME}_wazuh-passwords.txt"
    install -m 600 "$WZ_DIR/wazuh-passwords.txt" "$copy" 2>/dev/null || cp "$WZ_DIR/wazuh-passwords.txt" "$copy"
  fi
  RECAP_ROWS=(
    "Interface web|https://$HOST_IP"
    "Identifiant|admin"
    "Mot de passe|$admin_pw"
    ""
    "Autres comptes|$copy"
  )
  RECAP_NOTES=(
    "Certificat auto-signé : le navigateur affichera un avertissement au premier accès."
    "Les agents se connectent sur les ports 1514 et 1515."
  )
  recap "Wazuh est prêt"
}

# =============================================================================
#  Programme principal
# =============================================================================
main_menu() {
  local z="Supervision des serveurs et du réseau"
  local g="Tableaux de bord  $G_MID  + Prometheus, Loki"
  local w="Sécurité  $G_MID  SIEM"
  if present zabbix; then z+="  $G_MID  déjà installé"; fi
  if present grafana; then g="Déjà installé  $G_MID  ajouter des compléments"; fi
  if present wazuh; then w+="  $G_MID  déjà installé"; fi
  menu "Que voulez-vous installer ?" 11 \
    "1|Zabbix|RED|$z" "2|Grafana|ORANGE|$g" "3|Wazuh|WBLUE|$w" "0|Quitter|DIM|"
}

finish() {
  local mnt=""
  blank
  ok_line "Terminé."
  if (( ! SIMULATION )); then
    mnt=$(findmnt -n -o TARGET --target "$SCRIPT_DIR" 2>/dev/null || true)
    case "$mnt" in
      ""|/|/root|/home|/var|/usr|/opt|/srv|/tmp) ;;
      *) printf '     %sPour retirer la clé proprement :%s  cd / && umount %s\n' "$DIM" "$C0" "$mnt" ;;
    esac
  fi
  blank
}

on_interrupt() {
  if [[ -n "$STEP_PID" ]]; then
    pkill -TERM -P "$STEP_PID" 2>/dev/null
    kill "$STEP_PID" 2>/dev/null
  fi
  if [[ -t 3 ]]; then stty echo <&3 2>/dev/null; fi
  printf '%s%s\n' "$SHOW" "$C0"
  warn_line "Installation interrompue."
  if [[ "$LOG_FILE" != "/dev/null" ]]; then note "Journal : $LOG_FILE"; fi
  blank
  exit 130
}

main() {
  parse_args "$@"
  setup_style
  setup_input
  detect_system
  trap on_interrupt INT TERM
  trap restore_dns EXIT

  blank
  banner
  blank
  check_system
  choose_distro
  repos_check

  while :; do
    blank
    main_menu
    case "$REPLY_VAL" in
      0) break ;;
      1) install_zabbix ;;
      2) install_grafana ;;
      3) install_wazuh ;;
    esac
    blank
    if ! ask_yn "Installer autre chose sur ce serveur ?" n; then break; fi
  done
  finish
}

main "$@"
