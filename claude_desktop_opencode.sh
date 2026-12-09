#!/bin/bash
# =============================================================================
# Script d'initialisation Onyxia / SSP Cloud (variante avec sauvegarde OpenCode)
# Reconstruit un poste "Claude Desktop" complet dans un service code-server :
#   - pile graphique headless  : Xvfb + fluxbox + x11vnc + websockify/noVNC
#   - Claude Desktop for Linux : depot apt officiel downloads.claude.ai
#   - Google Chrome            : pour ouvrir les liens depuis Claude Desktop
#   - tout est reinstallable hors ligne au demarrage suivant grace aux caches
#     de paquets .deb conserves dans /home/onyxia/work (seul dossier persistant)
#
# Acces a l'interface : https://<domaine-du-service>/proxy/6080/vnc.html
# Log d'installation  : /home/onyxia/work/claude-desktop/init.log
# Relance manuelle    : bash /home/onyxia/work/claude-desktop/run.sh
# =============================================================================
set -u

WORK=/home/onyxia/work/claude-desktop
RUN="$WORK/run.sh"

mkdir -p "$WORK/debs/partial" "$WORK/browser-debs/partial" "$WORK/profile" "$WORK/chrome-profile"

# --- run.sh : script idempotent d'installation + demarrage ------------------
cat > "$RUN" <<'RUNEOF'
#!/usr/bin/env bash
set -e
WORK=/home/onyxia/work/claude-desktop
export DEBIAN_FRONTEND=noninteractive
KEYRING=/usr/share/keyrings/claude-desktop-archive-keyring.asc
FPR=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
PKGS="xvfb x11vnc fluxbox novnc websockify xterm dbus-x11 curl gnupg wmctrl x11-utils libsecret-1-0"
SUDO=sudo
[ "$(id -u)" = 0 ] && SUDO=""

need_install() {
  ! command -v claude-desktop >/dev/null 2>&1 ||
  ! command -v Xvfb          >/dev/null 2>&1 ||
  ! command -v websockify    >/dev/null 2>&1
}

# --- 1. paquets -------------------------------------------------------------
if need_install && ls "$WORK"/debs/*.deb >/dev/null 2>&1; then
  echo "[1/3] installation hors-ligne depuis le cache .deb"
  $SUDO dpkg -i "$WORK"/debs/*.deb > /tmp/dpkg.log 2>&1 || $SUDO apt-get -y -f install
fi

if need_install; then
  echo "[1/3] installation depuis les depots (les .deb sont mis en cache dans work)"
  mkdir -p "$WORK/debs/partial"
  APTCACHE="-o Dir::Cache::archives=$WORK/debs"
  $SUDO apt-get update -qq
  $SUDO apt-get $APTCACHE install -y --no-install-recommends $PKGS
  $SUDO curl -fsSLo "$KEYRING" https://downloads.claude.ai/claude-desktop/key.asc
  gpg --show-keys "$KEYRING" | tr -d ' ' | grep -q "$FPR"
  echo "deb [arch=amd64,arm64 signed-by=$KEYRING] https://downloads.claude.ai/claude-desktop/apt/stable stable main" \
    | $SUDO tee /etc/apt/sources.list.d/claude-desktop.list >/dev/null
  $SUDO apt-get update -qq
  $SUDO apt-get $APTCACHE install -y --no-install-recommends claude-desktop
  $SUDO rm -rf "$WORK/debs/partial" "$WORK/debs/lock"
  $SUDO chown -R "$(id -u):$(id -g)" "$WORK/debs" 2>/dev/null || true
fi

# --- 2. Google Chrome (pour ouvrir les liens depuis Claude Desktop) --------
install_chrome_from_cache() {
  echo "[2/4] Google Chrome : installation hors-ligne depuis le cache .deb"
  $SUDO dpkg -i "$WORK"/browser-debs/*.deb > /tmp/dpkg-chrome.log 2>&1 || $SUDO apt-get -y -f install
}

install_chrome_from_web() {
  echo "[2/4] Google Chrome : telechargement + installation"
  mkdir -p "$WORK/browser-debs/partial"
  local tmp; tmp="$(mktemp -d)"
  curl -fsSLo "$tmp/google-chrome-stable_current_amd64.deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
  $SUDO dpkg -i "$tmp/google-chrome-stable_current_amd64.deb" > /tmp/dpkg-chrome.log 2>&1 \
    || $SUDO apt-get -o Dir::Cache::archives="$WORK/browser-debs" -y -f install
  cp -n "$tmp/google-chrome-stable_current_amd64.deb" "$WORK/browser-debs/" 2>/dev/null || true
  rm -rf "$tmp" "$WORK/browser-debs/partial" "$WORK/browser-debs/lock"
  $SUDO chown -R "$(id -u):$(id -g)" "$WORK/browser-debs" 2>/dev/null || true
}

if ! command -v google-chrome-stable >/dev/null; then
  if ls "$WORK"/browser-debs/*.deb >/dev/null 2>&1; then install_chrome_from_cache; fi
  command -v google-chrome-stable >/dev/null || install_chrome_from_web
fi

# --- 3. profils persistants (Claude + Chrome) -------------------------------
echo "[3/4] profils persistants"
mkdir -p "$WORK/profile" "$WORK/chrome-profile" "$HOME/.config"
if [ -e "$HOME/.config/Claude" ] && [ ! -L "$HOME/.config/Claude" ]; then
  mv "$HOME/.config/Claude" "$HOME/.config/Claude.bak.$(date +%s)"
fi
ln -sfn "$WORK/profile" "$HOME/.config/Claude"
if [ -e "$HOME/.config/google-chrome" ] && [ ! -L "$HOME/.config/google-chrome" ]; then
  mv "$HOME/.config/google-chrome" "$HOME/.config/google-chrome.bak.$(date +%s)"
fi
ln -sfn "$WORK/chrome-profile" "$HOME/.config/google-chrome"

# --- 3ter. Historique Claude Code CLI (~/.claude/projects + sessions) via PVC -----
# Persiste les transcripts de conversation (memoire, historique) sur le PVC $WORK,
# sinon ils sont perdus a chaque redemarrage du pod (seul ~/.claude.json, l'auth,
# est restaure via le secret Vault - cf. 3bis). Merge le contenu existant au 1er run.
echo "[3ter/4] historique Claude Code CLI (projects + sessions)"
mkdir -p "$HOME/.claude" "$WORK/claude-projects" "$WORK/claude-sessions"
if [ -e "$HOME/.claude/projects" ] && [ ! -L "$HOME/.claude/projects" ]; then
  cp -a "$HOME/.claude/projects/." "$WORK/claude-projects/" 2>/dev/null
  rm -rf "$HOME/.claude/projects"
fi
ln -sfn "$WORK/claude-projects" "$HOME/.claude/projects"
if [ -e "$HOME/.claude/sessions" ] && [ ! -L "$HOME/.claude/sessions" ]; then
  cp -a "$HOME/.claude/sessions/." "$WORK/claude-sessions/" 2>/dev/null
  rm -rf "$HOME/.claude/sessions"
fi
ln -sfn "$WORK/claude-sessions" "$HOME/.claude/sessions"

# --- 3bis. Claude Code CLI : restauration depuis un secret Vault Onyxia -----
# Si le secret "Mes secrets" a ete injecte comme variable d'environnement
# (valeur = contenu de ~/.claude.json encode en base64), on le materialise ici.
# Ne remplace jamais un ~/.claude.json deja present (evite d'ecraser une
# session locale plus recente par une copie potentiellement perimee).
if [ ! -s "$HOME/.claude.json" ] && [ -n "${CLAUDE_CODE_JSON_B64:-}" ]; then
  echo "[3bis/4] restauration de ~/.claude.json depuis le secret Vault CLAUDE_CODE_JSON_B64"
  echo "$CLAUDE_CODE_JSON_B64" | base64 -d > "$HOME/.claude.json" 2>/tmp/claude-json-restore.log \
    && chmod 600 "$HOME/.claude.json" \
    || echo "  echec du decodage, voir /tmp/claude-json-restore.log"
fi

# --- 4. pile graphique + Claude Desktop + Chrome ----------------------------
echo "[4/4] demarrage de la pile graphique"
export DISPLAY=:1
pkill -f "Xvfb :1" || true
pkill -f x11vnc || true
pkill -f websockify || true
pkill -f /usr/lib/claude-desktop || true
pkill -f /usr/bin/claude-desktop || true
pkill -f /opt/google/chrome/chrome || true
sleep 2
Xvfb :1 -screen 0 1600x900x24 >/tmp/xvfb.log 2>&1 &
sleep 2
fluxbox >/tmp/fluxbox.log 2>&1 &
x11vnc -display :1 -forever -shared -nopw -rfbport 5901 >/tmp/x11vnc.log 2>&1 &
sleep 2
websockify --web=/usr/share/novnc 6080 localhost:5901 >/tmp/novnc.log 2>&1 &
sleep 3
setsid dbus-run-session -- claude-desktop --password-store=basic < /dev/null > /tmp/claude.log 2>&1 &
sleep 20
setsid google-chrome-stable --no-sandbox --password-store=basic < /dev/null > /tmp/chrome.log 2>&1 &
sleep 5
echo "NPROC=$(pgrep -cf /usr/lib/claude-desktop)"
echo "NPROC_CHROME=$(pgrep -cf /opt/google/chrome/chrome)"
if [ -n "${VSCODE_PROXY_URI:-}" ]; then
  echo "URL: $(echo "$VSCODE_PROXY_URI" | sed 's|{{port}}|6080|')vnc.html?path=proxy/6080/websockify&autoconnect=true&resize=remote"
else
  echo "URL: https://<domaine-du-service>/proxy/6080/vnc.html?path=proxy/6080/websockify&autoconnect=true&resize=remote"
fi
RUNEOF

chmod +x "$RUN"
chown -R onyxia:users /home/onyxia/work/claude-desktop 2>/dev/null || \
  chown -R onyxia:onyxia /home/onyxia/work/claude-desktop 2>/dev/null || true

# =============================================================================
# OpenCode : conversations persistantes (pause ET suppression du service)
#   - pause      : ~/.local/share/opencode pointe vers le volume persistant
#                  /home/onyxia/work/opencode/data (comme pour Claude Code)
#   - suppression: au demarrage, si le volume est vide, on restaure la derniere
#                  sauvegarde S3 (s3/thomasfr/opencode/opencode-latest.tar.gz)
#   - sauvegarde : envoi sur S3 toutes les 10 min, seulement si ca a change ;
#                  on garde la derniere et l'avant-derniere version
# Log : /home/onyxia/work/opencode/sauvegarde.log
# Sauvegarde a la main      : bash /home/onyxia/work/opencode/opencode-backup.sh
# Restaurer l'avant-derniere: bash /home/onyxia/work/opencode/opencode-backup.sh --restaurer-precedente
# =============================================================================
OC_WORK=/home/onyxia/work/opencode
mkdir -p "$OC_WORK/data"

cat > "$OC_WORK/opencode-backup.sh" <<'OCEOF'
#!/bin/bash
# Sauvegarde / restauration des conversations OpenCode vers S3.
#   (sans argument)          une sauvegarde maintenant
#   --loop                   une sauvegarde toutes les INTERVAL_MIN minutes, sans fin
#   --init                   au demarrage : lien vers le volume, restauration si vide, puis --loop
#   --restaurer-precedente   remet l'avant-derniere sauvegarde (OpenCode doit etre ferme)
set -uo pipefail

S3_DEST="${OPENCODE_S3_DEST:-s3/thomasfr/opencode}"
OC_WORK=/home/onyxia/work/opencode
DATA="$OC_WORK/data"
LINK=/home/onyxia/.local/share/opencode
INTERVAL_MIN="${INTERVAL_MIN:-10}"
EMPREINTE="$OC_WORK/.derniere-empreinte"

log() { echo "$(date '+%Y-%m-%d %H:%M') $*"; }

# --- mc, le client S3 ------------------------------------------------------
configurer_mc() {
  if ! command -v mc >/dev/null 2>&1; then
    sudo bash /opt/install-mc.sh >/dev/null 2>&1 || \
    { sudo curl -fsSLo /usr/local/bin/mc https://dl.min.io/client/mc/release/linux-amd64/mc && sudo chmod +x /usr/local/bin/mc; }
  fi
  local endpoint="${AWS_ENDPOINT_URL:-}"
  [ -z "$endpoint" ] && [ -n "${AWS_S3_ENDPOINT:-}" ] && endpoint="https://$AWS_S3_ENDPOINT"
  if [ -z "${AWS_ACCESS_KEY_ID:-}" ] || [ -z "$endpoint" ]; then
    log "ERREUR : identifiants S3 absents de l'environnement"; return 1
  fi
  # Refait a chaque fois : la cle temporaire de SSP Cloud change.
  mc alias set s3 "$endpoint" "$AWS_ACCESS_KEY_ID" "${AWS_SECRET_ACCESS_KEY:-}" \
    --session-token "${AWS_SESSION_TOKEN:-}" --api S3v4 >/dev/null 2>&1 || \
  mc alias set s3 "$endpoint" "$AWS_ACCESS_KEY_ID" "${AWS_SECRET_ACCESS_KEY:-}" --api S3v4 >/dev/null 2>&1
}

# --- copie propre d'une base SQLite, meme si OpenCode ecrit dedans ---------
copier_base() {
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$1" ".backup '$2'"
  else
    python3 -c 'import sqlite3,sys
s=sqlite3.connect(sys.argv[1]); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()' "$1" "$2"
  fi
}

# --- une sauvegarde (dans un sous-shell : le dossier temporaire est toujours efface)
sauvegarder() (
  [ -n "$(ls -A "$DATA" 2>/dev/null)" ] || { log "rien a sauvegarder (dossier vide)"; exit 0; }
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  mkdir -p "$tmp/opencode"
  # fichiers ordinaires, sans journaux, instantanes ni bases (copiees a part)
  tar -C "$DATA" --exclude='./log' --exclude='./snapshot' \
      --exclude='./*.db' --exclude='./*.db-wal' --exclude='./*.db-shm' -cf - . \
    | tar -C "$tmp/opencode" -xf - || exit 1
  for db in "$DATA"/*.db; do
    [ -e "$db" ] && { copier_base "$db" "$tmp/opencode/$(basename "$db")" || exit 1; }
  done
  emp=$(cd "$tmp/opencode" && find . -type f -print0 | sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)
  if [ -f "$EMPREINTE" ] && [ "$(cat "$EMPREINTE")" = "$emp" ]; then
    log "pas de changement, rien envoye"; exit 0
  fi
  tar -C "$tmp" -czf "$tmp/opencode-latest.tar.gz" opencode || exit 1
  mc cp --quiet "$S3_DEST/opencode-latest.tar.gz" "$S3_DEST/opencode-previous.tar.gz" >/dev/null 2>&1 || true
  mc cp --quiet "$tmp/opencode-latest.tar.gz" "$S3_DEST/opencode-latest.tar.gz" >/dev/null || { log "ERREUR envoi S3"; exit 1; }
  echo "$emp" > "$EMPREINTE"
  log "sauvegarde envoyee ($(du -h "$tmp/opencode-latest.tar.gz" | cut -f1))"
)

# --- restaurer une archive S3 dans le volume --------------------------------
restaurer() (
  archive="$1"
  mc ls "$S3_DEST/$archive" >/dev/null 2>&1 || { log "aucune sauvegarde $archive sur S3"; exit 0; }
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  mc cp --quiet "$S3_DEST/$archive" "$tmp/a.tar.gz" >/dev/null && tar -xzf "$tmp/a.tar.gz" -C "$tmp" || { log "ERREUR telechargement"; exit 1; }
  if [ -n "$(ls -A "$DATA" 2>/dev/null)" ]; then
    mv "$DATA" "$DATA.avant-restauration-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$DATA"
  fi
  cp -a "$tmp/opencode/." "$DATA/"
  rm -f "$EMPREINTE"
  log "conversations restaurees depuis $archive"
)

# --- au demarrage : ~/.local/share/opencode -> volume persistant -----------
lier_au_volume() {
  mkdir -p "$DATA" "$(dirname "$LINK")"
  if [ -e "$LINK" ] && [ ! -L "$LINK" ]; then
    cp -an "$LINK/." "$DATA/" 2>/dev/null     # fusionne sans ecraser
    mv "$LINK" "$LINK.bak.$(date +%s)"
  fi
  ln -sfn "$DATA" "$LINK"
}

case "${1:-}" in
  --init)
    configurer_mc || exit 1
    lier_au_volume
    if [ -z "$(find "$DATA" -maxdepth 1 \( -name '*.db' -o -name storage \) -print -quit 2>/dev/null)" ]; then
      log "volume vide : on cherche une sauvegarde S3"
      restaurer opencode-latest.tar.gz
    else
      log "conversations deja presentes sur le volume, pas de restauration"
    fi
    exec bash "$0" --loop ;;
  --loop)
    exec 9>"$OC_WORK/.verrou"
    flock -n 9 || { log "une sauvegarde automatique tourne deja"; exit 0; }
    log "sauvegarde automatique toutes les $INTERVAL_MIN min vers $S3_DEST"
    while true; do
      configurer_mc && sauvegarder || log "echec, nouvel essai au prochain tour"
      sleep $((INTERVAL_MIN * 60))
    done ;;
  --restaurer-precedente)
    pgrep -x opencode >/dev/null && { echo "Ferme OpenCode d'abord."; exit 1; }
    configurer_mc && restaurer opencode-previous.tar.gz ;;
  *)
    configurer_mc && sauvegarder ;;
esac
OCEOF
chmod +x "$OC_WORK/opencode-backup.sh"
chown -R onyxia:users "$OC_WORK" 2>/dev/null || chown -R onyxia:onyxia "$OC_WORK" 2>/dev/null || true

# runuser -u (et pas -l) garde les variables d'environnement, dont les cles S3
if [ "$(id -u)" = 0 ]; then
  setsid runuser -u onyxia -- bash "$OC_WORK/opencode-backup.sh" --init < /dev/null >> "$OC_WORK/sauvegarde.log" 2>&1 &
else
  setsid bash "$OC_WORK/opencode-backup.sh" --init < /dev/null >> "$OC_WORK/sauvegarde.log" 2>&1 &
fi
echo "OpenCode : restauration + sauvegarde automatique lancees (voir $OC_WORK/sauvegarde.log)"

# --- lancement en arriere-plan pour ne pas retarder le demarrage du service --
if [ "$(id -u)" = 0 ]; then
  setsid runuser -l onyxia -c "bash $RUN" < /dev/null > "$WORK/init.log" 2>&1 &
else
  setsid bash "$RUN" < /dev/null > "$WORK/init.log" 2>&1 &
fi

echo "Claude Desktop : installation lancee en arriere-plan (voir $WORK/init.log)"
exit 0
