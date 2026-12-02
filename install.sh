#!/usr/bin/env bash
# =============================================================================
# DHBW-ERP2Robot – Installations-/Update-Skript für den Webserver
#
#   ./install.sh               Installieren bzw. auf den neuesten Stand bringen
#   ./install.sh --diagnose    Nur prüfen und Bericht ausgeben (ändert nichts)
#
# Optionen:
#   --dir <pfad>      Installationsordner        (Default: /var/www/dualsweets)
#   --branch <name>   Git-Branch                 (Default: webpage)
#   --name <name>     Name des PM2-Prozesses     (Default: erp2robot)
#   --repo <url>      Git-Repository             (Default: GitHub-Repo des Projekts)
#   --yes             Alle Rückfragen mit "Ja" beantworten
#
# Das Skript als NORMALER Benutzer ausführen (nicht mit sudo). Wo Root-Rechte
# nötig sind, fragt es selbst per sudo nach. Die vorhandene .env wird NIE
# überschrieben, sondern nur gesichert.
# =============================================================================
set -euo pipefail

INSTALL_DIR="/var/www/dualsweets"
BRANCH="webpage"
PM2_NAME="erp2robot"
REPO_URL="https://github.com/Nico43D/DHBW-ERP2Robot.git"
ASSUME_YES=0
MODE="install"
# Ordner, die von früheren Installationen stammen können
LEGACY_DIRS=("/var/www/dhbw-shop" "/var/www/dual-shop" "/var/www/Dual-Shop")
# PM2-Namen, die in alten Anleitungen verwendet wurden
LEGACY_PM2_NAMES=("erp2robot" "duale-api" "dualsweets" "server" "index")

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)      INSTALL_DIR="${2%/}"; shift 2 ;;
    --branch)   BRANCH="$2"; shift 2 ;;
    --name)     PM2_NAME="$2"; shift 2 ;;
    --repo)     REPO_URL="$2"; shift 2 ;;
    --yes|-y)   ASSUME_YES=1; shift ;;
    --diagnose|--check) MODE="diagnose"; shift ;;
    -h|--help)  sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "Unbekannte Option: $1 (siehe --help)"; exit 1 ;;
  esac
done

# ----------------------------------------------------------------------------- Helfer
if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YLW=$'\e[33m'; C_BLU=$'\e[34m'; C_B=$'\e[1m'; C_0=$'\e[0m'
else
  C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_B=""; C_0=""
fi
step() { echo; echo "${C_B}${C_BLU}==> $*${C_0}"; }
ok()   { echo "  ${C_GRN}✔${C_0} $*"; }
warn() { echo "  ${C_YLW}!${C_0} $*"; }
err()  { echo "  ${C_RED}✘${C_0} $*"; }
info() { echo "    $*"; }
die()  { err "$*"; exit 1; }

ask() { # ask "Frage?"  → 0 = ja
  [[ $ASSUME_YES -eq 1 ]] && return 0
  local a; read -r -p "  ? $1 [J/n] " a </dev/tty || a=""
  [[ -z "$a" || "$a" =~ ^[JjYy] ]]
}

SUDO=""
if [[ $EUID -ne 0 ]]; then SUDO="sudo"; fi

# Wert aus .env lesen (letzte nicht auskommentierte Zeile, Anführungszeichen entfernt)
env_get() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  grep -E "^[[:space:]]*${key}=" "$file" 2>/dev/null | tail -n1 | cut -d= -f2- \
    | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

http_code() { # http_code <url> [curl-optionen...]
  local url="$1"; shift
  local code
  code="$(curl -s -o /dev/null -m 8 -w '%{http_code}' "$@" "$url" 2>/dev/null)" || true
  echo "${code:-000}"
}

git_in() { git -c safe.directory="$INSTALL_DIR" -C "$INSTALL_DIR" "$@"; }

# PM2-Prozesse des aktuellen Benutzers als "name<TAB>id<TAB>status<TAB>cwd<TAB>script"
pm2_list() {
  command -v pm2 >/dev/null 2>&1 || return 0
  pm2 jlist 2>/dev/null | node -e '
    let s = require("fs").readFileSync(0, "utf8");
    const i = s.indexOf("["); if (i < 0) process.exit(0);
    try {
      for (const p of JSON.parse(s.slice(i))) {
        const e = p.pm2_env || {};
        console.log([p.name, p.pm_id, e.status, e.pm_cwd, e.pm_exec_path].join("\t"));
      }
    } catch (_) {}
  ' || true
}

# Prozesse, die mit diesem Projekt zu tun haben (alter Name, alter Ordner, server/index.js)
pm2_project_procs() {
  pm2_list | while IFS=$'\t' read -r name id status cwd script; do
    local hit=0
    for n in "$PM2_NAME" "${LEGACY_PM2_NAMES[@]}"; do [[ "$name" == "$n" ]] && hit=1; done
    [[ "$script" == */server/index.js ]] && hit=1
    [[ "$cwd" == "$INSTALL_DIR"* ]] && hit=1
    for d in "${LEGACY_DIRS[@]}"; do [[ "$cwd" == "$d"* || "$script" == "$d"* ]] && hit=1; done
    [[ $hit -eq 1 ]] && printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$id" "$status" "$cwd" "$script"
  done
}

port_owner() { # Zeigt, welcher Prozess auf dem Port lauscht
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -ltnpH "( sport = :$port )" 2>/dev/null || true
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null || true
  fi
}

port_busy() { [[ -n "$(port_owner "$1")" ]] || [[ "$(http_code "http://127.0.0.1:$1/")" != "000" ]]; }

# ----------------------------------------------------------------------------- Prüfungen
check_tools() {
  step "Benötigte Programme"
  local missing=0
  for t in git node npm curl; do
    if command -v "$t" >/dev/null 2>&1; then ok "$t gefunden ($(command -v "$t"))"
    else err "$t fehlt"; missing=1; fi
  done
  if command -v node >/dev/null 2>&1; then
    local major; major="$(node -p 'process.versions.node.split(".")[0]')"
    if (( major < 18 )); then err "Node.js $(node -v) ist zu alt – mindestens Version 18 nötig"; missing=1
    else ok "Node.js $(node -v)"; fi
  fi
  if command -v pm2 >/dev/null 2>&1; then ok "pm2 $(pm2 -v 2>/dev/null | tail -n1)"
  else warn "pm2 ist nicht installiert"; fi
  return $missing
}

check_pm2_daemons() {
  step "PM2-Daemons auf diesem Rechner"
  # Jeder Benutzer (auch root!) hat einen EIGENEN pm2 mit eigener Prozessliste.
  # Typischer Fehler: einmal mit "sudo pm2" gestartet, einmal ohne → zwei Backends.
  local daemons
  daemons="$(ps -eo user:20,args 2>/dev/null | grep -E 'PM2 v[0-9.]+: God Daemon' | grep -v grep || true)"
  if [[ -z "$daemons" ]]; then
    info "Kein PM2-Daemon läuft."
    return
  fi
  echo "$daemons" | while read -r line; do info "$line"; done
  local me; me="$(id -un)"
  local others; others="$(echo "$daemons" | awk -v me="$me" '$1 != me {print $1}' | sort -u)"
  if [[ -n "$others" ]]; then
    warn "Es läuft auch ein PM2 von anderen Benutzern: $(echo $others | tr '\n' ' ')"
    info "Deren Prozesse sieht man mit:  sudo -u <benutzer> pm2 list   (bzw. für root: sudo pm2 list)"
    info "Läuft dort ebenfalls ein Webshop-Backend, kann es den Port blockieren oder"
    info "nach einem Neustart einen alten Stand starten. Siehe INSTALLATION.md → Aufräumen."
  fi
}

check_pm2_procs() {
  step "PM2-Prozesse von $(id -un), die zum Webshop gehören"
  if ! command -v pm2 >/dev/null 2>&1; then info "(pm2 nicht installiert)"; return; fi
  local procs; procs="$(pm2_project_procs)"
  if [[ -z "$procs" ]]; then info "Keine."; return; fi
  echo "$procs" | while IFS=$'\t' read -r name id status cwd script; do
    info "[$id] $name  status=$status"
    info "     Ordner: $cwd"
    info "     Skript: $script"
    if [[ "$cwd" != "$INSTALL_DIR"* ]]; then
      warn "Dieser Prozess läuft NICHT aus $INSTALL_DIR – er nutzt eine andere .env!"
    fi
  done
  local n; n="$(echo "$procs" | grep -c . || true)"
  (( n > 1 )) && warn "$n Webshop-Prozesse gefunden – es sollte genau einer sein."
  return 0
}

check_dirs() {
  step "Installationsordner"
  if [[ -d "$INSTALL_DIR" ]]; then
    ok "$INSTALL_DIR existiert"
    [[ -d "$INSTALL_DIR/.git" ]] && info "Git-Stand: $(git_in log -1 --format='%h %cd %s' --date=short 2>/dev/null || echo '?') (Branch: $(git_in rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?'))"
    [[ -f "$INSTALL_DIR/.env" ]] && ok ".env vorhanden" || err ".env fehlt in $INSTALL_DIR"
    if [[ -f "$INSTALL_DIR/dist/index.html" ]]; then
      ok "Frontend-Build vorhanden (dist/, Stand $(date -r "$INSTALL_DIR/dist/index.html" '+%d.%m.%Y %H:%M'))"
    else
      err "Kein Frontend-Build (dist/index.html fehlt) → 'npm run build' nötig"
    fi
    [[ -d "$INSTALL_DIR/node_modules" ]] && ok "node_modules vorhanden" || err "node_modules fehlt → 'npm ci' nötig"
  else
    warn "$INSTALL_DIR existiert nicht"
  fi
  for d in "${LEGACY_DIRS[@]}"; do
    [[ -d "$d" && "$d" != "$INSTALL_DIR" ]] && warn "Alter Ordner gefunden: $d (wird vom Skript nicht angefasst, aber auch nicht benötigt)"
  done
  return 0
}

check_env() {
  step "Konfiguration (.env) – Passwörter werden nicht angezeigt"
  local f="$INSTALL_DIR/.env"
  [[ -f "$f" ]] || { err "Keine .env unter $f"; return 0; }
  local url user pw jwt port
  url="$(env_get "$f" IDEMPIERE_BASE_URL)"; user="$(env_get "$f" IDEMPIERE_USER)"
  pw="$(env_get "$f" IDEMPIERE_PASSWORD)";  jwt="$(env_get "$f" JWT_SECRET)"
  port="$(env_get "$f" PORT)"
  info "IDEMPIERE_BASE_URL = ${url:-<nicht gesetzt → Default http://localhost:8080/api/v1>}"
  info "IDEMPIERE_USER     = ${user:-<nicht gesetzt>}"
  info "IDEMPIERE_PASSWORD = $([[ -n "$pw" ]] && echo '<gesetzt>' || echo '<NICHT gesetzt>')"
  info "JWT_SECRET         = $([[ -n "$jwt" ]] && echo "<gesetzt, ${#jwt} Zeichen>" || echo '<NICHT gesetzt>')"
  info "PORT               = ${port:-3001 (Default)}"
  [[ -z "$user" || -z "$pw" ]] && err "IDEMPIERE_USER/IDEMPIERE_PASSWORD fehlen – Login bei iDempiere wird scheitern"
  [[ "$url" == *localhost* || "$url" == *127.0.0.1* ]] && warn "IDEMPIERE_BASE_URL zeigt auf localhost – stimmt das? (iDempiere läuft meist auf einer anderen IP)"
  [[ "$url" == */ ]] && warn "IDEMPIERE_BASE_URL endet mit '/' – bitte ohne abschließenden Schrägstrich angeben"
  [[ -n "$url" && "${url%/}" != */api/v1 ]] && warn "IDEMPIERE_BASE_URL endet nicht auf /api/v1 – erwartet z.B. http://10.0.0.5:8080/api/v1"
  if grep -q $'\r' "$f"; then
    warn ".env hat Windows-Zeilenumbrüche (CRLF) – das kann Werte verfälschen. Beheben mit: sed -i 's/\\r\$//' $f"
  fi
  return 0
}

check_idempiere() {
  step "Erreichbarkeit iDempiere (vom Webserver aus)"
  local f="$INSTALL_DIR/.env" url
  url="$(env_get "$f" IDEMPIERE_BASE_URL)"; url="${url:-http://localhost:8080/api/v1}"; url="${url%/}"
  local code; code="$(http_code "$url/auth/tokens" -X POST -H 'Content-Type: application/json' -d '{}')"
  case "$code" in
    000) err "$url ist NICHT erreichbar (keine Verbindung). IP/Port/Firewall prüfen." ;;
    *)   ok "$url antwortet (HTTP $code auf Test-Request – Server ist erreichbar)" ;;
  esac
}

check_backend() {
  local port="$1"
  step "Backend (API) auf Port $port"
  local owner; owner="$(port_owner "$port")"
  [[ -n "$owner" ]] && info "Lauschender Prozess: $(echo "$owner" | head -n1 | sed 's/  */ /g')"
  local h; h="$(http_code "http://127.0.0.1:$port/health")"
  if [[ "$h" == "200" ]]; then ok "Backend läuft: http://127.0.0.1:$port/health → 200"
  else err "Backend antwortet nicht auf /health (HTTP $h)"; return 1; fi

  info "Hinweis: http://localhost:$port/ zeigt \"Cannot GET /\" – das ist RICHTIG, das Backend liefert"
  info "nur /api/* und /health. Die Weboberfläche kommt über Apache (siehe unten)."

  local c; c="$(http_code "http://127.0.0.1:$port/api/catalog")"
  case "$c" in
    200) ok "Katalog von iDempiere geladen (/api/catalog → 200) – Verbindung zu iDempiere funktioniert" ;;
    401|403) err "/api/catalog → $c: Backend erreicht iDempiere, aber Anmeldung scheitert (User/Passwort/Rolle in .env prüfen)" ;;
    429) warn "/api/catalog → 429 (Rate-Limit). Kurz warten und erneut prüfen." ;;
    *) err "/api/catalog → HTTP $c: Backend kann den Katalog nicht von iDempiere laden. Log: pm2 logs $PM2_NAME --lines 50" ;;
  esac
  return 0
}

webserver_confs() {
  for d in /etc/apache2/sites-enabled /etc/httpd/conf.d /etc/nginx/sites-enabled /etc/nginx/conf.d; do
    [[ -d "$d" ]] && echo "$d"
  done
}

check_webserver() {
  local port="${1:-3001}"
  step "Frontend über Apache/Nginx (Port 80)"
  local confs=(); mapfile -t confs < <(webserver_confs)
  if [[ ${#confs[@]} -eq 0 ]]; then
    err "Keine Apache/Nginx-Konfiguration gefunden – ohne Webserver ist die Oberfläche nicht erreichbar."
    return 0
  fi
  local hits; hits="$(grep -rnE 'DocumentRoot|root |ProxyPass |proxy_pass|/var/www' "${confs[@]}" 2>/dev/null | grep -vE ':[[:space:]]*#' || true)"
  [[ -n "$hits" ]] && echo "$hits" | while read -r l; do info "$l"; done
  if grep -rqs "$INSTALL_DIR/dist" "${confs[@]}"; then ok "Webserver zeigt auf $INSTALL_DIR/dist"
  else err "Keine aktive Webserver-Konfiguration zeigt auf $INSTALL_DIR/dist"; fi
  for d in "${LEGACY_DIRS[@]}"; do
    grep -rqs "$d" "${confs[@]}" && warn "Webserver-Konfiguration verweist auf alten Ordner $d → auf $INSTALL_DIR/dist ändern!"
  done
  grep -rqsE "(ProxyPass|proxy_pass).*:$port" "${confs[@]}" \
    && ok "Proxy für /api zeigt auf Port $port" \
    || err "Kein Proxy /api → 127.0.0.1:$port gefunden (Port in .env und Apache müssen übereinstimmen)"

  local page; page="$(curl -s -m 8 http://127.0.0.1/ 2>/dev/null | head -c 3000 || true)"
  if [[ "$page" == *'id="root"'* ]]; then ok "http://127.0.0.1/ liefert die Webshop-Oberfläche"
  else err "http://127.0.0.1/ liefert NICHT die Webshop-Oberfläche (HTTP $(http_code http://127.0.0.1/))"; fi
  local c; c="$(http_code http://127.0.0.1/api/catalog)"
  [[ "$c" == "200" ]] && ok "http://127.0.0.1/api/catalog → 200 (Proxy + Backend + iDempiere OK)" \
                      || err "http://127.0.0.1/api/catalog → HTTP $c (Proxy zum Backend prüfen)"
  return 0
}

setup_apache() {
  local port="$1"
  command -v apache2ctl >/dev/null 2>&1 || command -v a2ensite >/dev/null 2>&1 || {
    info "Apache (Debian/Ubuntu) nicht gefunden – Webserver bitte manuell einrichten (INSTALLATION.md, Abschnitt 5)."
    return 0; }
  step "Apache-Konfiguration"
  local conf=/etc/apache2/sites-available/dualsweets.conf
  if grep -rqs "$INSTALL_DIR/dist" /etc/apache2/sites-enabled && grep -rqsE "ProxyPass .*:$port/api" /etc/apache2/sites-enabled; then
    ok "Apache ist bereits passend eingerichtet"
    $SUDO systemctl reload apache2 2>/dev/null || true
    return 0
  fi
  warn "Apache liefert $INSTALL_DIR/dist noch nicht aus bzw. der /api-Proxy auf Port $port fehlt."
  ask "Apache-Site $conf anlegen/überschreiben und aktivieren?" || return 0
  [[ -f "$conf" ]] && $SUDO cp -p "$conf" "$conf.bak-$(date +%Y%m%d-%H%M%S)"
  $SUDO tee "$conf" >/dev/null <<EOF
# DHBW-ERP2Robot Webshop – erzeugt von install.sh
<VirtualHost *:80>
    DocumentRoot $INSTALL_DIR/dist

    <Directory $INSTALL_DIR/dist>
        Require all granted
        FallbackResource /index.html
    </Directory>

    ProxyPreserveHost On
    ProxyPass /api http://127.0.0.1:$port/api
    ProxyPassReverse /api http://127.0.0.1:$port/api
    ProxyPass /health http://127.0.0.1:$port/health
    ProxyPassReverse /health http://127.0.0.1:$port/health
</VirtualHost>
EOF
  $SUDO a2enmod proxy proxy_http rewrite >/dev/null
  $SUDO a2ensite dualsweets >/dev/null
  # Andere aktive Sites, die ebenfalls *:80 ohne ServerName belegen, würden vorgehen
  local other
  for other in /etc/apache2/sites-enabled/*; do
    [[ "$(basename "$other")" == "dualsweets.conf" ]] && continue
    [[ -e "$other" ]] || continue
    if ask "Andere aktive Site $(basename "$other") deaktivieren (sonst kann sie Vorrang haben)?"; then
      $SUDO a2dissite "$(basename "$other" .conf)" >/dev/null
    fi
  done
  $SUDO apache2ctl configtest || die "Apache-Konfiguration fehlerhaft – siehe Ausgabe oben."
  $SUDO systemctl reload apache2
  ok "Apache eingerichtet und neu geladen"
}

# ----------------------------------------------------------------------------- Diagnose
run_diagnose() {
  echo "${C_B}DHBW-ERP2Robot – Diagnose ($(date '+%d.%m.%Y %H:%M'), Benutzer: $(id -un), Host: $(hostname))${C_0}"
  check_tools || true
  check_dirs
  check_env
  check_pm2_daemons
  check_pm2_procs
  local port; port="$(env_get "$INSTALL_DIR/.env" PORT)"; port="${port:-3001}"
  check_backend "$port" || true
  check_idempiere
  check_webserver "$port"
  echo
  echo "Fertig. Diese Ausgabe kann zur Fehlersuche komplett weitergeleitet werden (enthält keine Passwörter)."
}

# ----------------------------------------------------------------------------- Installation
install_pm2() {
  command -v pm2 >/dev/null 2>&1 && return 0
  step "pm2 installieren"
  ask "pm2 ist nicht installiert. Jetzt global installieren (sudo npm install -g pm2)?" || die "pm2 wird benötigt."
  $SUDO npm install -g pm2
  hash -r
  command -v pm2 >/dev/null 2>&1 || die "pm2 konnte nicht installiert werden."
  ok "pm2 installiert"
}

ensure_writable_dir() {
  local parent; parent="$(dirname "$INSTALL_DIR")"
  if [[ ! -d "$INSTALL_DIR" ]]; then
    if [[ -w "$parent" ]]; then mkdir -p "$INSTALL_DIR"
    else $SUDO mkdir -p "$INSTALL_DIR"; fi
  fi
  if [[ ! -w "$INSTALL_DIR" ]] || [[ -n "$(find "$INSTALL_DIR" -maxdepth 2 ! -user "$(id -u)" -print -quit 2>/dev/null)" ]]; then
    warn "$INSTALL_DIR (oder Dateien darin) gehören nicht $(id -un)."
    ask "Besitzer auf $(id -un) ändern (sudo chown -R)?" || die "Ohne Schreibrechte kann nicht installiert werden."
    $SUDO chown -R "$(id -un):$(id -gn)" "$INSTALL_DIR"
    ok "Besitzer geändert"
  fi
}

backup_env() {
  local f="$INSTALL_DIR/.env"
  ENV_BACKUP=""
  [[ -f "$f" ]] || return 0
  local bdir="$HOME/erp2robot-backups"; mkdir -p "$bdir"; chmod 700 "$bdir"
  ENV_BACKUP="$bdir/env-$(date +%Y%m%d-%H%M%S)"
  cp -p "$f" "$ENV_BACKUP"; chmod 600 "$ENV_BACKUP"
  ok ".env gesichert nach $ENV_BACKUP"
}

update_code() {
  step "Code holen/aktualisieren ($REPO_URL, Branch $BRANCH)"
  if [[ -d "$INSTALL_DIR/.git" ]]; then
    local changes; changes="$(git_in status --porcelain --untracked-files=no 2>/dev/null || true)"
    if [[ -n "$changes" ]]; then
      warn "Lokale Änderungen im Ordner gefunden:"
      echo "$changes" | head -n 20 | while read -r l; do info "$l"; done
      local patch="$HOME/erp2robot-backups/local-changes-$(date +%Y%m%d-%H%M%S).patch"
      git_in diff > "$patch" || true
      info "Gesichert als Patch: $patch"
      ask "Diese Änderungen verwerfen und auf den GitHub-Stand setzen?" || die "Abgebrochen."
    fi
    git_in remote set-url origin "$REPO_URL"
    git_in fetch --prune origin
    git_in checkout -B "$BRANCH" "origin/$BRANCH"
    git_in reset --hard "origin/$BRANCH"
    ok "Aktualisiert auf $(git_in log -1 --format='%h – %s (%cd)' --date=short)"
  else
    if [[ -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]]; then
      local old="${INSTALL_DIR}.alt-$(date +%Y%m%d-%H%M%S)"
      warn "$INSTALL_DIR ist kein Git-Checkout. Der alte Inhalt wird nach $old verschoben."
      ask "Fortfahren?" || die "Abgebrochen."
      $SUDO mv "$INSTALL_DIR" "$old"
      ensure_writable_dir
      ok "Alter Stand liegt in $old"
    fi
    git clone --branch "$BRANCH" "$REPO_URL" "$INSTALL_DIR"
    ok "Geklont: $(git_in log -1 --format='%h – %s (%cd)' --date=short)"
  fi
}

setup_env() {
  step ".env prüfen"
  local f="$INSTALL_DIR/.env"
  if [[ ! -f "$f" ]]; then
    if [[ -n "${ENV_BACKUP:-}" && -f "$ENV_BACKUP" ]]; then
      cp -p "$ENV_BACKUP" "$f"; ok ".env aus Sicherung wiederhergestellt"
    else
      cp "$INSTALL_DIR/.env.example" "$f"
      warn "Es gab keine .env – Vorlage wurde kopiert. Bitte jetzt die Pflichtwerte eingeben."
      local url pw
      read -r -p "  IDEMPIERE_BASE_URL (z.B. http://10.0.0.5:8080/api/v1): " url </dev/tty
      read -r -s -p "  IDEMPIERE_PASSWORD für GardenAdmin: " pw </dev/tty; echo
      sed -i "s#^IDEMPIERE_BASE_URL=.*#IDEMPIERE_BASE_URL=${url}#" "$f"
      # Passwort per node setzen, damit Sonderzeichen sicher sind
      PW="$pw" node -e 'const fs=require("fs");const f=process.argv[1];
        fs.writeFileSync(f, fs.readFileSync(f,"utf8").replace(/^IDEMPIERE_PASSWORD=.*$/m, "IDEMPIERE_PASSWORD="+process.env.PW));' "$f"
    fi
  fi
  if grep -q $'\r' "$f"; then sed -i 's/\r$//' "$f"; ok "Windows-Zeilenumbrüche in .env entfernt"; fi
  local jwt; jwt="$(env_get "$f" JWT_SECRET)"
  if [[ -z "$jwt" || "$jwt" == your-* || ${#jwt} -lt 32 ]]; then
    local secret; secret="$(node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))')"
    if grep -qE '^JWT_SECRET=' "$f"; then sed -i "s#^JWT_SECRET=.*#JWT_SECRET=${secret}#" "$f"
    else echo "JWT_SECRET=${secret}" >> "$f"; fi
    ok "JWT_SECRET war leer/Platzhalter – zufälliger Wert gesetzt"
  fi
  chmod 600 "$f"
  check_env
}

build_app() {
  step "Abhängigkeiten installieren (npm ci)"
  ( cd "$INSTALL_DIR" && { npm ci --no-audit --no-fund || { warn "npm ci fehlgeschlagen, versuche npm install"; npm install --no-audit --no-fund; }; } )
  ok "Abhängigkeiten installiert"
  step "Frontend bauen (npm run build)"
  ( cd "$INSTALL_DIR" && npm run build )
  [[ -f "$INSTALL_DIR/dist/index.html" ]] || die "Build fehlgeschlagen – dist/index.html fehlt."
  ok "Frontend gebaut → $INSTALL_DIR/dist"
}

restart_pm2() {
  local port="$1"
  step "Alte Webshop-Prozesse in PM2 aufräumen"
  local procs; procs="$(pm2_project_procs)"
  if [[ -n "$procs" ]]; then
    echo "$procs" | while IFS=$'\t' read -r name id status cwd script; do info "[$id] $name ($status) – $cwd"; done
    if ask "Diese Prozesse stoppen und entfernen (werden gleich sauber neu gestartet)?"; then
      echo "$procs" | cut -f2 | sort -rn | while read -r id; do pm2 delete "$id" >/dev/null && ok "PM2-Prozess $id entfernt"; done
    fi
  else
    info "Keine alten Prozesse."
  fi

  if port_busy "$port"; then
    err "Port $port ist weiterhin belegt:"
    port_owner "$port" | while read -r l; do info "$l"; done
    info "Wahrscheinlich läuft ein Backend in einem anderen PM2 (z.B. von root). Prüfen mit:"
    info "  sudo pm2 list        bzw.  sudo -u <benutzer> pm2 list"
    info "und dort entfernen mit:  sudo pm2 delete <id> && sudo pm2 save"
    die "Bitte Port $port freigeben und das Skript erneut starten."
  fi

  step "Backend mit PM2 starten"
  ( cd "$INSTALL_DIR" && pm2 start server/index.js --name "$PM2_NAME" --cwd "$INSTALL_DIR" --time >/dev/null )
  pm2 save --force >/dev/null
  ok "PM2-Prozess '$PM2_NAME' gestartet und gespeichert"

  # Autostart nach Neustart des Servers
  if command -v systemctl >/dev/null 2>&1; then
    local unit="pm2-$(id -un)"
    if systemctl list-unit-files 2>/dev/null | grep -q "^${unit}.service"; then
      ok "Autostart ist eingerichtet (systemd: $unit)"
    elif ask "Autostart nach Server-Neustart einrichten (pm2 startup, braucht sudo)?"; then
      $SUDO env PATH="$PATH:$(dirname "$(command -v node)")" "$(command -v pm2)" startup systemd -u "$(id -un)" --hp "$HOME" >/dev/null
      pm2 save --force >/dev/null
      ok "Autostart eingerichtet (systemd: $unit)"
    fi
  fi
}

wait_for_backend() {
  local port="$1"
  for _ in $(seq 1 20); do
    [[ "$(http_code "http://127.0.0.1:$port/health")" == "200" ]] && return 0
    sleep 1
  done
  err "Backend startet nicht. Letzte Log-Zeilen:"
  pm2 logs "$PM2_NAME" --lines 30 --nostream 2>/dev/null || true
  return 1
}

run_install() {
  echo "${C_B}DHBW-ERP2Robot – Installation/Update${C_0}"
  info "Ordner: $INSTALL_DIR   Branch: $BRANCH   PM2-Name: $PM2_NAME"
  if [[ $EUID -eq 0 ]]; then
    warn "Das Skript läuft als root. Dann läuft auch pm2 als root (sudo pm2 ...)."
    warn "Empfohlen ist, es als normaler Benutzer ohne sudo zu starten."
    ask "Trotzdem als root fortfahren?" || exit 1
  fi
  check_tools || die "Bitte fehlende Programme installieren (siehe INSTALLATION.md, Abschnitt 1)."
  install_pm2
  check_pm2_daemons

  ensure_writable_dir
  backup_env
  update_code
  setup_env
  build_app

  local port; port="$(env_get "$INSTALL_DIR/.env" PORT)"; port="${port:-3001}"
  restart_pm2 "$port"
  wait_for_backend "$port" || die "Installation abgeschlossen, aber das Backend läuft nicht (siehe Log oben)."
  check_backend "$port" || true
  check_idempiere
  setup_apache "$port"
  check_webserver "$port"

  local ip; ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  echo
  echo "${C_B}${C_GRN}Fertig.${C_0} Der Webshop (Frontend über Apache) ist erreichbar unter:"
  info "auf dem Server:   http://localhost/          (OHNE :$port – Port $port ist nur die API)"
  [[ -n "$ip" ]] && info "im Netzwerk:      http://$ip/"
  info "Backend-Test:     http://localhost:$port/health  → {\"ok\":true}"
  echo
  info "Nützliche Befehle:  pm2 status | pm2 logs $PM2_NAME | pm2 restart $PM2_NAME"
  info "Erneut prüfen:      $INSTALL_DIR/install.sh --diagnose"
}

if [[ "$MODE" == "diagnose" ]]; then run_diagnose; else run_install; fi
