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
#                  sauvegarde S3 (s3://thomasfr/opencode/opencode-latest.tar.gz)
#   - sauvegarde : envoi sur S3 toutes les 10 min, seulement si ca a change ;
#                  on garde la derniere et l'avant-derniere version
# Log : /home/onyxia/work/opencode/sauvegarde.log
# Sauvegarde a la main      : bash /home/onyxia/work/opencode/opencode-backup.sh
# Restaurer l'avant-derniere: bash /home/onyxia/work/opencode/opencode-backup.sh --restaurer-precedente
# Chercher dans toutes les conversations : oc-recherche mot1 mot2
#
# Plusieurs services en meme temps : chaque conversation est aussi enregistree
# separement sur S3 et ne peut etre ouverte que sur un service a la fois.
# Voir qui a ouvert quoi : oc-conversations etat
# Journal : /home/onyxia/work/opencode/conversations/journal.log
# =============================================================================
OC_WORK=/home/onyxia/work/opencode
mkdir -p "$OC_WORK/data"

cat > "$OC_WORK/opencode-backup.sh" <<'OCEOF'
#!/bin/bash
# Sauvegarde / restauration des conversations OpenCode vers S3.
#   (sans argument)          une sauvegarde maintenant
#   --loop                   une sauvegarde toutes les INTERVAL_MIN minutes, sans fin
#   --init                   au demarrage : lien vers le volume, restauration si vide, puis --loop
#   --restaurer-precedente   remet l'avant-derniere sauvegarde (OpenCode doit etre ferme) :
#                            les conversations supprimees par erreur reviennent, et celles
#                            qui ont une version plus recente sur S3 gardent la plus recente
set -uo pipefail

S3_DEST="${OPENCODE_S3_DEST:-s3://thomasfr/opencode}"
OC_WORK=/home/onyxia/work/opencode
DATA="$OC_WORK/data"
LINK=/home/onyxia/.local/share/opencode
INTERVAL_MIN="${INTERVAL_MIN:-10}"
EMPREINTE="$OC_WORK/.derniere-empreinte"

log() { echo "$(date '+%Y-%m-%d %H:%M') $*"; }

# --- acces S3 : la commande aws est deja dans l'image, et les cles S3 sont
#     dans les variables d'environnement du service (AWS_ENDPOINT_URL, etc.)
verifier_s3() {
  if ! command -v aws >/dev/null 2>&1; then log "ERREUR : commande aws absente"; return 1; fi
  if [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then log "ERREUR : identifiants S3 absents de l'environnement"; return 1; fi
}
s3() { aws s3 "$@" --only-show-errors; }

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
  s3 cp "$S3_DEST/opencode-latest.tar.gz" "$S3_DEST/opencode-previous.tar.gz" >/dev/null 2>&1 || true
  s3 cp "$tmp/opencode-latest.tar.gz" "$S3_DEST/opencode-latest.tar.gz" || { log "ERREUR envoi S3"; exit 1; }
  echo "$emp" > "$EMPREINTE"
  log "sauvegarde envoyee ($(du -h "$tmp/opencode-latest.tar.gz" | cut -f1))"
)

# --- restaurer une archive S3 dans le volume --------------------------------
restaurer() (
  archive="$1"
  aws s3 ls "$S3_DEST/$archive" >/dev/null 2>&1 || { log "aucune sauvegarde $archive sur S3"; exit 0; }
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  s3 cp "$S3_DEST/$archive" "$tmp/a.tar.gz" && tar -xzf "$tmp/a.tar.gz" -C "$tmp" || { log "ERREUR telechargement"; exit 1; }
  # pendant le remplacement de la base, oc-conversations attend (meme verrou que lui)
  mkdir -p "$OC_WORK/conversations"; exec 8>"$OC_WORK/conversations/.verrou"; flock 8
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
    lier_au_volume                 # d'abord : protege deja contre la pause, meme sans S3
    verifier_s3 || exit 1
    if [ -z "$(find "$DATA" -maxdepth 1 \( -name '*.db' -o -name storage \) -print -quit 2>/dev/null)" ]; then
      log "volume vide : on cherche une sauvegarde S3"
      restaurer opencode-latest.tar.gz; neuf=--neuf
    else
      log "conversations deja presentes sur le volume, pas de restauration"
    fi
    # partage des conversations entre services, une fois la restauration terminee
    setsid python3 "$OC_WORK/oc-conversations" --boucle ${neuf:-} < /dev/null &
    exec bash "$0" --loop ;;
  --loop)
    exec 9>"$OC_WORK/.verrou"
    flock -n 9 || { log "une sauvegarde automatique tourne deja"; exit 0; }
    log "sauvegarde automatique toutes les $INTERVAL_MIN min vers $S3_DEST"
    while true; do
      verifier_s3 && sauvegarder || log "echec, nouvel essai au prochain tour"
      sleep $((INTERVAL_MIN * 60))
    done ;;
  --restaurer-precedente)
    pgrep -x opencode >/dev/null && { echo "Ferme OpenCode d'abord."; exit 1; }
    verifier_s3 && restaurer opencode-previous.tar.gz ;;
  *)
    verifier_s3 && sauvegarder ;;
esac
OCEOF
chmod +x "$OC_WORK/opencode-backup.sh"

# --- oc-conversations : une conversation = un seul service a la fois ---------
cat > "$OC_WORK/oc-conversations" <<'CONVEOF'
#!/usr/bin/env python3
"""oc-conversations : partage les conversations OpenCode entre plusieurs services,
et garantit que chacune n'est ouverte que sur un seul service à la fois.

  oc-conversations etat                    montre les conversations réservées, et par quel service
  oc-conversations reserver ID [--pid P]   réserve la conversation pour ce service (0 oui, 1 non,
                                           3 oui mais elle vient d'être mise à jour,
                                           4 impossible à vérifier, 5 oui mais OpenCode ne la contient
                                           pas : pas encore enregistrée, ou supprimée)
  oc-conversations liberer ID --pid P      le programme P a refermé la conversation
  oc-conversations --boucle [--neuf]       synchronise en continu (lancé au démarrage du service ;
                                           --neuf : les conversations viennent d'une sauvegarde S3)

Sur S3, dans s3://.../opencode/ :
  conversations/ID.json.gz   dernière version de chaque conversation (avec ses sous-conversations)
  precedentes/ID.json.gz     version d'avant
  supprimees/ID.json.gz      conversations supprimées dans OpenCode (rien n'est effacé pour de bon)
  verrous/ID.json            qui a réservé la conversation

La réservation repose sur l'écriture conditionnelle de S3 : « écris ce fichier
seulement s'il n'a pas changé depuis que je l'ai lu ». Si deux services demandent
la même conversation au même instant, un seul réussit. Un service qui s'arrête
sans prévenir ne renouvelle plus ses réservations : elles expirent en 5 minutes.

Si une conversation a quand même été modifiée sur deux services (S3 en panne, par
exemple), les deux versions sont gardées : la seconde devient une conversation à
part, « Titre (autre version, écrite sur NOM-DU-SERVICE) ».
"""
import contextlib, fcntl, gzip, hashlib, hmac, http.client, json, os, pwd, socket, sqlite3, subprocess, sys, tempfile, time, urllib.parse
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from xml.etree import ElementTree

os.environ["HOME"] = MAISON = pwd.getpwuid(os.getuid()).pw_dir
OC = "/home/onyxia/work/opencode"
BASE = f"{MAISON}/.local/share/opencode/opencode.db"
DOSSIER = f"{OC}/conversations"
OUVERTES = "/tmp/oc-ouvertes"            # un fichier par conversation affichée : ID.numéro-du-programme
REFUS = "/tmp/oc-refus"                  # un fichier par conversation dont un message vient d'être refusé (lu par tui.js)
MOI = socket.gethostname()               # le nom du service, différent pour chacun
SEAU, _, PREFIXE = os.environ.get("OPENCODE_S3_DEST", "s3://thomasfr/opencode").removeprefix("s3://").partition("/")
PREFIXE = PREFIXE.strip("/") + "/" if PREFIXE.strip("/") else ""
EXPIRATION = int(os.environ.get("OC_EXPIRATION", 300))   # secondes sans nouvelles avant qu'une réservation soit libre
RENOUVELER = EXPIRATION / 5
PAUSE = int(os.environ.get("OC_PAUSE", 20))
ENVOI_EN_COURS = 300                     # pendant que le modèle travaille, un envoi toutes les 5 min au plus


def log(*mots, une_fois=False):
    texte = " ".join(map(str, mots))
    if une_fois and texte == log.dernier: return     # une panne qui dure n'est écrite qu'une fois
    log.dernier = texte
    with open(f"{DOSSIER}/journal.log", "a") as f: print(datetime.now().strftime("%Y-%m-%d %H:%M:%S"), texte, file=f)
log.dernier = None


# --- S3 ----------------------------------------------------------------------
class ErreurS3(Exception): pass
class DejaChange(Exception): pass        # l'écriture conditionnelle a été refusée


def s3(methode, cle="", corps=b"", parametres={}, **entetes):
    """une requête S3 signée (version 4) ; rend (contenu, en-têtes), ou None si le fichier n'existe pas.
    On n'utilise pas la commande aws : quand SSP Cloud refuse une écriture conditionnelle,
    elle reste bloquée plusieurs minutes au lieu de le dire."""
    env = os.environ
    url = urllib.parse.urlsplit(env.get("AWS_ENDPOINT_URL") or "https://" + env.get("AWS_S3_ENDPOINT", "minio.lab.sspcloud.fr"))
    region = env.get("AWS_DEFAULT_REGION") or "us-east-1"
    chemin = urllib.parse.quote(f"/{SEAU}/{PREFIXE + cle if cle else ''}".rstrip("/"))
    requete = "&".join(f"{k}={urllib.parse.quote(v, safe='')}" for k, v in sorted(parametres.items()))
    instant = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    h = {k.replace("_", "-"): v for k, v in entetes.items()}
    h.update({"host": url.netloc, "x-amz-date": instant, "x-amz-content-sha256": hashlib.sha256(corps).hexdigest()})
    if env.get("AWS_SESSION_TOKEN"): h["x-amz-security-token"] = env["AWS_SESSION_TOKEN"]
    noms = ";".join(sorted(h))
    a_signer = "\n".join([methode, chemin, requete, *(f"{k}:{h[k]}" for k in sorted(h)), "", noms, h["x-amz-content-sha256"]])
    portee = f"{instant[:8]}/{region}/s3/aws4_request"
    cle_s = ("AWS4" + env.get("AWS_SECRET_ACCESS_KEY", "")).encode()
    for morceau in portee.split("/"): cle_s = hmac.digest(cle_s, morceau.encode(), "sha256")
    texte = f"AWS4-HMAC-SHA256\n{instant}\n{portee}\n{hashlib.sha256(a_signer.encode()).hexdigest()}"
    h["authorization"] = (f"AWS4-HMAC-SHA256 Credential={env.get('AWS_ACCESS_KEY_ID', '')}/{portee}, "
                          f"SignedHeaders={noms}, Signature={hmac.new(cle_s, texte.encode(), 'sha256').hexdigest()}")
    for essai in range(2):                   # une coupure d'un instant n'est pas une panne
        if essai: time.sleep(1)
        connexion = (http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection)(url.netloc, timeout=10)
        try:
            connexion.request(methode, chemin + ("?" + requete if requete else ""), corps, h)
            r = connexion.getresponse(); contenu = r.read()
        except (OSError, http.client.HTTPException) as e:
            panne = f"stockage S3 injoignable ({type(e).__name__} {e})"; continue
        finally: connexion.close()
        if r.status in (200, 204) and b"<Error>" not in contenu[:300]: return contenu, r.headers
        if r.status in (409, 412): raise DejaChange()
        if r.status == 404 and b"NoSuchBucket" not in contenu: return None
        if r.status == 403:
            raise ErreurS3("S3 refuse la clé de ce service. Une clé est valable 7 jours au plus : ce que tu écris ici "
                           "n'est alors plus sauvegardé, il faut lancer un nouveau service")
        panne = f"réponse {r.status} de S3 : {contenu[:300].decode(errors='replace')}"
    raise ErreurS3(panne)


def lister(dossier):
    """{identifiant: version du fichier} pour tous les fichiers d'un dossier S3"""
    fichiers, suite = {}, {}
    while True:
        page = ElementTree.fromstring(s3("GET", parametres={"list-type": "2", "prefix": f"{PREFIXE}{dossier}/", **suite})[0])
        for o in page.iterfind("{*}Contents"):
            fichiers[o.findtext("{*}Key").rsplit("/", 1)[1].split(".")[0]] = o.findtext("{*}ETag")
        if page.findtext("{*}IsTruncated") != "true": return fichiers
        suite = {"continuation-token": page.findtext("{*}NextContinuationToken")}


def ecrire(cle, contenu, version):
    """écrit seulement si le fichier est toujours dans cette version (None : seulement s'il n'existe pas)"""
    r = s3("PUT", cle, contenu, **({"if_match": version} if version else {"if_none_match": "*"}))
    if r is None: raise DejaChange()             # le fichier attendu n'existe plus
    return r[1]["ETag"]


def lire(cle):
    """(contenu, version, âge en secondes selon l'horloge de S3) ou None"""
    r = s3("GET", cle)
    if r is None: return None
    ecrit, maintenant = (parsedate_to_datetime(r[1][x]) for x in ("Last-Modified", "Date"))
    return r[0], r[1]["ETag"], (maintenant - ecrit).total_seconds()


def version_actuelle(cle):
    """version du fichier sur S3, ou None s'il n'existe pas"""
    r = s3("HEAD", cle)
    return r and r[1]["ETag"]


def copier(source, cle):
    s3("PUT", cle, x_amz_copy_source=urllib.parse.quote(f"/{SEAU}/{PREFIXE}{source}"))


# --- mémoire de ce service : ce qui a déjà été échangé avec S3 -----------------
class Etat:
    """conversations : {ID: version (celle de S3 que nous avons reçue ou envoyée ; None : inconnue),
    signature (contenu à ce moment-là), envoi (date)} ; verrous : nos réservations"""
    def __init__(self):
        try: self.ecrit = open(f"{DOSSIER}/etat.json").read(); d = json.loads(self.ecrit)
        except (OSError, ValueError): self.ecrit, d = None, {}
        base = os.stat(BASE).st_ino if os.path.exists(BASE) else None
        if d.get("base") != base:            # base remplacée (restauration) : on ne suppose plus rien d'elle
            d["conversations"] = {}
        self.base, self.conversations, self.verrous = base, d.get("conversations", {}), d.get("verrous", {})

    def garder(self):
        texte = json.dumps(dict(base=self.base, conversations=self.conversations, verrous=self.verrous))
        if texte == self.ecrit: return
        tmp = f"{DOSSIER}/etat.json.tmp"
        with open(tmp, "w") as f: f.write(texte)
        os.replace(tmp, f"{DOSSIER}/etat.json"); self.ecrit = texte


@contextlib.contextmanager
def seul():
    """un seul oc-conversations à la fois agit dans ce service"""
    with open(f"{DOSSIER}/.verrou", "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        etat = Etat()
        try: yield etat
        finally: etat.garder()


@contextlib.contextmanager
def remplacement():
    """Mettre une conversation à jour, c'est la supprimer puis la remettre. Pendant ce temps elle manque
    dans la base : ce verrou dit à oc-recherche d'attendre avant de lire."""
    with open(f"{DOSSIER}/.remplacement", "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


# --- conversations locales -----------------------------------------------------
def base(requete, *parametres):
    if not os.path.exists(BASE): return []
    db = sqlite3.connect(f"file:{BASE}?mode=ro", uri=True, timeout=20)
    try: return db.execute(requete, parametres).fetchall()
    except sqlite3.OperationalError as e:
        # base tout juste créée, sans rien dedans. Sinon c'est qu'OpenCode a changé d'organisation :
        # on s'arrête, pour ne pas croire que toutes les conversations ont été supprimées.
        if "no such table" in str(e) and not db.execute("select 1 from sqlite_master").fetchone(): return []
        raise
    finally: db.close()


def racine(sid):
    """la conversation principale à laquelle appartient cette (sous-)conversation, ou None"""
    while True:
        r = base("select parent_id from session_v2 where id = ?", sid)
        if not r: return None
        if not r[0][0]: return sid
        sid = r[0][0]


def famille(sid):
    """la conversation puis ses sous-conversations, les parents d'abord"""
    ids = [sid]
    for i in ids: ids += [x for x, in base("select id from session_v2 where parent_id = ? order by id", i)]
    return ids


def contenu(sid):
    """de quoi comparer deux versions, pour la conversation et chaque sous-conversation : titre, archivée ou non,
    messages terminés, et lignes ajoutées par OpenCode lui-même (changement de modèle, etc.)"""
    c = {}
    for i in famille(sid):
        titre, archive = base("select title, time_archived from session_v2 where id = ?", i)[0]
        lignes = base("select id, type in ('agent-switched', 'model-switched', 'location-switched', 'system', 'idle')"
                      " from session_message where session_id = ? and not (type = 'assistant' and"
                      " json_extract(data, '$.time.completed') is null) and not (type in ('shell', 'compaction') and"
                      " json_extract(data, '$.status') = 'running') order by seq", i)
        c[i] = [titre, bool(archive), [m for m, auto in lignes if not auto], [m for m, auto in lignes if auto]]
    return c


def signature(c): return hashlib.sha256(json.dumps(c, sort_keys=True).encode()).hexdigest()
def messages(c): return {m for partie in c.values() for m in partie[2]}


def occupee(sid):
    """vrai si le modèle est en train de travailler dans cette conversation"""
    marques = ",".join("?" * len(f := famille(sid)))
    r = base(f"select 1 from session_v2 s where id in ({marques}) and time_busy is not null and"
             " (time_idle is null or time_busy > time_idle) and"
             " (select max(time_updated) from session_message where session_id = s.id) > ?", *f, (time.time() - 1800) * 1000)
    return bool(r) and subprocess.run(["pgrep", "-x", r"opencode(\.exe)?"], stdout=subprocess.DEVNULL).returncode == 0


def ouvertes():
    """conversations affichées en ce moment par un programme encore vivant"""
    ids = set()
    for nom in os.listdir(OUVERTES):
        sid, _, pid = nom.rpartition(".")
        if os.path.exists(f"/proc/{pid}"): ids.add(sid)
        else:
            with contextlib.suppress(OSError): os.remove(f"{OUVERTES}/{nom}")
    return ids


def opencode(*args):
    # sans serveur OpenCode déjà lancé, on en utilise un privé, le temps de la commande
    travail = f"{MAISON}/work" if os.path.isdir(f"{MAISON}/work") else MAISON
    options = dict(cwd=travail, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
    seul_ = [] if subprocess.run(["opencode", "service", "status"], **options).stdout.startswith("http") else ["--standalone"]
    r = subprocess.run(["opencode", *args, *seul_], **options)
    if r.returncode: raise RuntimeError(f"opencode {' '.join(args[:2])} : {(r.stderr or r.stdout).strip()[:300]}")
    return r.stdout


def emballer(sid):
    """la conversation et ses sous-conversations, prêtes à être envoyées ou remises en place"""
    c = contenu(sid)                         # d'abord : un message ajouté pendant l'export sera vu au prochain tour
    maj = {i: base("select time_updated from session_v2 where id = ?", i)[0][0] for i in c}
    return dict(version=1, service=MOI, contenu=c, maj=maj, exports=[json.loads(opencode("session", "export", i)) for i in c])


def installer(paquet):
    for e in paquet["exports"]:
        dossier = e["info"]["location"]["directory"]
        if not os.path.isdir(dossier):
            dossier = f"{MAISON}/work" if os.path.isdir(f"{MAISON}/work") else MAISON
        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            json.dump(e, f); f.flush()
            opencode("session", "import", f.name, "--directory", dossier)
    db = sqlite3.connect(BASE, timeout=30)       # OpenCode met la date du jour : on remet la vraie
    with db: db.executemany("update session_v2 set time_updated = ? where id = ?", [(t, i) for i, t in paquet["maj"].items()])
    db.close()


def garder_a_part(sid):
    """copie la conversation d'ici sous un autre titre ; rend ce titre"""
    titre = base("select title from session_v2 where id = ?", sid)[0][0] or "Sans titre"
    titre = f"{titre} (autre version, écrite sur {MOI})"
    copie = json.loads(opencode("api", "session.fork", "--param", f"sessionID={sid}", "--data", "{}"))["data"]["id"]
    opencode("api", "session.update", "--param", f"sessionID={copie}", "--data", json.dumps({"title": titre}))
    return titre


# --- réservation -----------------------------------------------------------------
def reserver(etat, sid):
    """(True, None) si la conversation est réservée pour ce service, sinon (False, qui l'a)"""
    cle = f"verrous/{sid}.json"
    for _ in range(4):
        mien = etat.verrous.get(sid)
        if mien and time.time() - mien["vu"] < RENOUVELER: return True, None
        depuis = mien["depuis"] if mien else time.time()
        version = mien["version"] if mien else None
        if not mien:
            actuel = lire(cle)
            if actuel:
                qui, version, age = json.loads(actuel[0]), actuel[1], actuel[2]
                if qui["service"] not in (None, MOI) and age < EXPIRATION: return False, dict(qui, age=age)
        try:
            debut = time.time()
            version = ecrire(cle, json.dumps(dict(service=MOI, depuis=depuis, ouverte=sid in ouvertes() or occupee(sid))).encode(), version)
            etat.verrous[sid] = dict(version=version, vu=debut, depuis=depuis); etat.garder()
            return True, None
        except DejaChange:                   # quelqu'un d'autre vient d'écrire : on relit
            etat.verrous.pop(sid, None)
    return False, dict(service="un autre service", depuis=time.time(), age=0)


def liberer(etat, sid):
    mien = etat.verrous.pop(sid, None)
    if mien:
        with contextlib.suppress(DejaChange):
            ecrire(f"verrous/{sid}.json", json.dumps(dict(service=None)).encode(), mien["version"])
        etat.garder()


# --- échanges ---------------------------------------------------------------------
def envoyer(etat, sid, version):
    """envoie la conversation (déjà réservée) ; version : celle qu'on remplace sur S3"""
    cle = f"conversations/{sid}.json.gz"
    if version_actuelle(cle) != version: raise DejaChange()
    paquet = emballer(sid)
    if version: copier(cle, f"precedentes/{sid}.json.gz")
    nouvelle = ecrire(cle, gzip.compress(json.dumps(paquet, ensure_ascii=False).encode(), 6), version)
    etat.conversations[sid] = dict(version=nouvelle, signature=signature(paquet["contenu"]), envoi=time.time()); etat.garder()
    log("envoyee", sid)


def recevoir(etat, sid, remplacer=True):
    """met la conversation locale à jour avec celle de S3. Rend (résultat, message) ; résultat :
    'identique' ; 'a-envoyer' : la nôtre contient déjà tout, et plus ; 'recue' ;
    'perimee' : il faudrait la remplacer, mais remplacer est faux"""
    r = lire(f"conversations/{sid}.json.gz")
    if not r: return "identique", ""
    paquet, version = json.loads(gzip.decompress(r[0])), r[1]
    message, avant = "Conversation mise à jour depuis un autre service.", None
    if racine(sid):
        ici, la_bas, connue = contenu(sid), paquet["contenu"], etat.conversations.get(sid)
        modifiee_ici = not connue or connue["signature"] != signature(ici)
        plus = modifiee_ici and messages(ici) > messages(la_bas)
        if plus or signature(ici) == signature(la_bas):
            etat.conversations[sid] = dict(version=version, signature=signature(la_bas), envoi=0); etat.garder()
            return "a-envoyer" if plus else "identique", ""
        if not remplacer: return "perimee", ""
        if modifiee_ici and not messages(ici) <= messages(la_bas):
            titre = garder_a_part(sid)
            message = f"Cette conversation avait aussi été modifiée sur un autre service. Ta version d'ici est gardée à part : « {titre} »."
            log("CONFLIT", sid, ": modifiee sur deux services ; la version d'ici devient :", titre)
        # à partir d'ici, ce qui est sur ce service peut être remplacé sans rien perdre
        etat.conversations[sid] = dict(version=None, signature=signature(ici), envoi=0); etat.garder()
        avant = emballer(sid)
    with remplacement():
        try:
            if avant: opencode("session", "delete", sid)
            installer(paquet)
            if not messages(contenu(sid)) >= messages(paquet["contenu"]): raise RuntimeError("import incomplet")
        except Exception:                        # échec : on remet la conversation comme elle était
            if racine(sid): opencode("session", "delete", sid)
            if avant: installer(avant)
            raise
    etat.base = os.stat(BASE).st_ino
    etat.conversations[sid] = dict(version=version, signature=signature(contenu(sid)), envoi=0); etat.garder()
    log("recue", sid)
    return "recue", message


def refus(qui):
    minutes = int(max(0, time.time() - (qui.get("depuis") or time.time())) / 60)     # une durée : les services sont en heure universelle
    depuis = f"{minutes // 60} h {minutes % 60:02d}" if minutes >= 60 else f"{minutes} min" if minutes else "moins d'une minute"
    return (f"Cette conversation est déjà ouverte sur le service {qui['service']} (depuis {depuis}). "
            "Ferme-la là-bas pour l'ouvrir ici. Si ce service est arrêté, elle sera libre dans moins de 5 minutes.")


def commande_reserver(sid, pid):
    marque = None
    try:
        r = racine(sid) or sid                   # toute neuve, elle n'est pas encore dans la base
        if pid:
            marque = f"{OUVERTES}/{r}.{pid}"
            open(marque, "w").close()            # avant tout, pour qu'elle ne soit pas libérée entre-temps
            with contextlib.suppress(OSError): os.remove(f"{REFUS}/{r}")
        limite = time.time() + 15
        while True:
            with seul() as etat: code, texte, attendre = essayer_reserver(etat, r, pid)
            if not attendre or time.time() > limite: break
            time.sleep(1)                        # l'autre service finit seulement de l'enregistrer
        if code == 0 and not racine(sid): code = 5
    except Exception as e:                       # une panne ne doit pas empêcher de travailler : on prévient
        log("reservation impossible :", sid, type(e).__name__, e)
        code, texte = 4, f"Impossible de vérifier si cette conversation est ouverte ou modifiée sur un autre service : {e}."
    if code == 1:
        if marque: os.remove(marque)
        else: open(f"{REFUS}/{r}", "w").close()  # message refusé : tui.js l'expliquera à l'écran
    if texte: print(texte)
    return code


def essayer_reserver(etat, r, pid):
    """(code, message, vrai s'il vaut la peine d'attendre un peu)"""
    ok, qui = reserver(etat, r)
    if not ok: return 1, refus(qui), not qui.get("ouverte", True)
    version = version_actuelle(f"conversations/{r}.json.gz")
    if not version or version == etat.conversations.get(r, {}).get("version"): return 0, "", False
    resultat, message = recevoir(etat, r, remplacer=bool(pid))
    if resultat == "recue": return 3, message, False
    if resultat != "perimee": return 0, "", False
    liberer(etat, r)                             # message en cours d'envoi : trop tard pour la remplacer
    return 1, "Cette conversation a été modifiée sur un autre service : rouvre-la pour voir la suite.", False


def commande_liberer(sid, pid):
    r = racine(sid) or sid
    with contextlib.suppress(OSError): os.remove(f"{OUVERTES}/{r}.{pid}")
    with seul() as etat: entretenir(etat, r)
    return 0


def entretenir(etat, sid):
    """conversation locale : garder ou rendre sa réservation, et l'envoyer si elle a changé"""
    connue = etat.conversations.get(sid)
    travaille = occupee(sid)
    utile = travaille or sid in ouvertes()
    if utile and not reserver(etat, sid)[0]: log("affichee ici, mais reservee par un autre service :", sid, une_fois=True)
    a_envoyer = racine(sid) and (not connue or not connue["version"] or connue["signature"] != signature(contenu(sid)))
    if a_envoyer and not (travaille and connue and time.time() - connue["envoi"] < ENVOI_EN_COURS):
        ok, qui = reserver(etat, sid)
        if not ok: log("modifiee ici alors qu'elle est reservee par", qui["service"], ":", sid, une_fois=True)
        else:
            try: envoyer(etat, sid, connue["version"] if connue else None)
            except DejaChange:                   # une autre version est arrivée sur S3 ; on ne remplace pas ce qui est affiché
                resultat, _ = recevoir(etat, sid, remplacer=not utile)
                if resultat == "a-envoyer": envoyer(etat, sid, etat.conversations[sid]["version"])
                if resultat == "perimee": log("modifiee aussi sur un autre service, a regler quand elle sera fermee ici :", sid, une_fois=True)
    if not utile: liberer(etat, sid)


def retirer(etat, sid):
    opencode("session", "delete", sid); etat.conversations.pop(sid, None); log("supprimee ailleurs, retiree ici :", sid)


echecs = {}                                      # {ID: (nombre d'échecs de suite, date du prochain essai)}


def tour(neuf):
    """un passage complet ; rend la valeur de neuf pour le prochain"""
    # pas encore de base : on attend le premier lancement d'OpenCode, car la créer en même temps que lui
    # pourrait le faire échouer. Base organisée autrement : on ne touche à rien.
    if not base("select 1 from sqlite_master where name = 'session_v2'"):
        log("pas de base OpenCode, ou organisation inconnue : rien a echanger", une_fois=True); return neuf
    distantes, supprimees = lister("conversations"), lister("supprimees")
    with seul() as etat: reservees = set(etat.verrous)
    locales = {i for i, in base("select id from session_v2 where parent_id is null")}

    def chacune(ids, action):
        for sid in sorted(ids, reverse=True):    # une par une, pour laisser passer une ouverture entre deux
            nombre, reprise = echecs.get(sid, (0, 0))
            if reprise > time.time(): continue
            try:
                with seul() as etat:
                    # un tour peut être long : les conversations affichées restent réservées pendant ce temps
                    for s in ouvertes() & set(etat.verrous): reserver(etat, s)
                    action(etat, sid)
                echecs.pop(sid, None)
            except (ErreurS3, DejaChange) as e: log("echec, nouvel essai au prochain tour :", sid, type(e).__name__, e, une_fois=True)
            except (RuntimeError, OSError, sqlite3.Error, ValueError, LookupError, subprocess.TimeoutExpired) as e:
                attente = (0, 60, 600)[min(nombre, 2)]       # d'abord tout de suite : OpenCode était peut-être en train de démarrer
                echecs[sid] = nombre + 1, time.time() + attente
                log(f"echec, nouvel essai dans {attente or PAUSE} s :", sid, type(e).__name__, e)

    def locale(etat, sid):
        connue = etat.conversations.get(sid)
        if sid in ouvertes() or occupee(sid): return entretenir(etat, sid)
        if sid not in distantes and connue: connue["version"] = None
        if sid not in distantes and sid in supprimees and (connue or neuf):
            # supprimée sur un autre service : on la retire ici, sauf si on y a écrit entre-temps
            if connue: inchangee = connue["signature"] == signature(contenu(sid))
            else: inchangee = messages(contenu(sid)) <= messages(json.loads(gzip.decompress(lire(f"supprimees/{sid}.json.gz")[0]))["contenu"])
            if inchangee and not version_actuelle(f"conversations/{sid}.json.gz"): return retirer(etat, sid)
        if sid in distantes and distantes[sid] != (connue or {}).get("version") and sid not in etat.verrous:
            if recevoir(etat, sid)[0] != "a-envoyer": return
        entretenir(etat, sid)

    def absente(etat, sid):
        connue = etat.conversations.get(sid)
        if racine(sid): return                   # arrivée entre-temps
        if not connue: recevoir(etat, sid)       # jamais vue ici
        elif reserver(etat, sid)[0]:             # elle était ici : supprimée dans OpenCode par la personne
            if version_actuelle(f"conversations/{sid}.json.gz") == connue["version"]:
                copier(f"conversations/{sid}.json.gz", f"supprimees/{sid}.json.gz")
                s3("DELETE", f"conversations/{sid}.json.gz")
                etat.conversations.pop(sid); log("supprimee ici, retiree de S3 :", sid)
            else: recevoir(etat, sid)            # ... mais modifiée ailleurs depuis : elle revient
            liberer(etat, sid)

    chacune(locales, locale)
    chacune(set(distantes) - locales, absente)
    chacune(reservees - locales - set(distantes), lambda etat, sid: sid in ouvertes() or liberer(etat, sid))
    return False


def boucle(neuf):
    verrou = open(f"{DOSSIER}/.boucle", "w")
    try: fcntl.flock(verrou, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError: return print("oc-conversations tourne déjà")
    log("demarrage sur", MOI)
    while True:
        try: neuf = tour(neuf)
        except Exception as e: log("echec, nouvel essai au prochain tour :", type(e).__name__, e, une_fois=True)
        time.sleep(PAUSE)


def commande_etat():
    titres = dict(base("select id, title from session_v2"))
    rien = True
    for sid in lister("verrous"):
        r = lire(f"verrous/{sid}.json")
        qui = json.loads(r[0]) if r else {}
        if qui.get("service") and r[2] < EXPIRATION:
            rien = False
            print(f"{titres.get(sid, sid)} : {qui['service']}{' (ce service)' if qui['service'] == MOI else ''}")
    if rien: print("Aucune conversation n'est ouverte en ce moment.")
    return 0


def main():
    a = sys.argv[1:]
    for d in (DOSSIER, OUVERTES, REFUS): os.makedirs(d, exist_ok=True)
    pid = a[a.index("--pid") + 1] if "--pid" in a[:-1] else None
    if a[:1] == ["--boucle"]: return boucle("--neuf" in a)
    if a[:1] == ["reserver"] and len(a) > 1: return commande_reserver(a[1], pid)
    if a[:1] == ["liberer"] and len(a) > 1 and pid: return commande_liberer(a[1], pid)
    if a[:1] == ["etat"]:
        try: return commande_etat()
        except (ErreurS3, sqlite3.Error) as e: sys.exit(f"Impossible de lire les réservations : {e}")
    print(__doc__)


if __name__ == "__main__":
    sys.exit(main())
CONVEOF
chmod +x "$OC_WORK/oc-conversations"

# Extension OpenCode qui reserve la conversation affichee (tui.js) et refuse un
# message si elle est ouverte ailleurs (server.js). Installee par opencode-contexte.sh.
mkdir -p "$OC_WORK/reservation"
cat > "$OC_WORK/reservation/server.js" <<'JSEOF'
// Dernier contrôle, juste avant l'envoi d'un message : refuse si la conversation
// est réservée par un autre service (utile aussi pour « opencode run »).
import { spawn } from "node:child_process"

const reserver = (id) =>
  new Promise((fini) => {
    const p = spawn("/home/onyxia/work/opencode/oc-conversations", ["reserver", id], { stdio: ["ignore", "pipe", "ignore"] })
    let texte = ""
    p.stdout.on("data", (d) => (texte += d))
    p.on("error", () => fini({ code: 0, texte }))
    p.on("close", (code) => fini({ code, texte: texte.trim() }))
  })

export default {
  id: "reservation-conversations",
  setup: async (ctx) => {
    await ctx.session.hook("prompt", async (e) => {
      const { code, texte } = await reserver(e.sessionID)
      if (code === 1) throw new Error(texte)
    })
  },
}
JSEOF
cat > "$OC_WORK/reservation/tui.js" <<'JSEOF'
// Suit la conversation affichée à l'écran : la réserve quand elle s'ouvre, la rend
// quand elle se ferme, et la referme si un autre service l'a déjà ouverte.
import { spawn } from "node:child_process"
import { existsSync, rmSync } from "node:fs"
import { createEffect, createRoot } from "solid-js"

const PROGRAMME = "/home/onyxia/work/opencode/oc-conversations"

const lancer = (...args) =>
  new Promise((fini) => {
    const p = spawn(PROGRAMME, [...args, "--pid", String(process.pid)], { stdio: ["ignore", "pipe", "ignore"] })
    let texte = ""
    p.stdout.on("data", (d) => (texte += d))
    p.on("error", () => fini({ code: 0, texte }))
    p.on("close", (code) => fini({ code, texte: texte.trim() }))
  })

const pause = (ms) => new Promise((r) => setTimeout(r, ms))

export default {
  id: "reservation-conversations.tui",
  setup: (ctx) => {
    let affichee // conversation réservée pour cet écran
    let occupe = false
    const racine = (id) => ctx.data.session.root(id)
    const actuelle = () => {
      const page = ctx.ui.router.current()
      return page.type === "session" ? racine(page.sessionID) : undefined
    }

    // Mettre une conversation à jour, c'est la supprimer puis la remettre aussitôt, dans sa version la plus
    // récente. Si on l'ouvre à cet instant, OpenCode la croit supprimée : il ferme son onglet et montre autre
    // chose (une autre conversation, ou l'accueil). « perdue » est alors la conversation à réafficher.
    // Au lancement d'OpenCode, c'est celle demandée par --session.
    const option = process.argv.findIndex((a) => a === "--session" || a === "-s")
    let perdue = option > 0 ? process.argv[option + 1] : undefined
    const supprimees = new Set() // conversations supprimées, et pas encore remises
    const remises = new Set() // conversations remises depuis le dernier passage de « verifier »
    let vue // conversation à l'écran
    let quittee = {} // celle qui y était avant, et l'heure à laquelle elle a été quittée
    let onglets = [] // onglets ouverts il y a un instant
    const fermes = new Map() // onglets fermés par une suppression, et leur place

    // appelé à chaque changement de page, même si elle ne reste affichée que quelques millisecondes
    const finSuivi = createRoot((fin) => {
      createEffect(() => {
        const id = actuelle()
        if (id === vue) return
        if (vue) quittee = { id: vue, quand: Date.now() }
        vue = id
        if (supprimees.has(id)) perdue = id
      })
      return fin
    })
    const finSuppressions = ctx.data.on("session.deleted", (e) => {
      const id = e.data.sessionID
      supprimees.add(id)
      if (onglets.includes(id)) fermes.set(id, onglets.indexOf(id))
      if (id === vue || (id === quittee.id && Date.now() - quittee.quand < 300)) perdue = id
    })
    const finRetours = ctx.data.on("session.created", (e) => {
      const id = e.data.sessionID
      if (!supprimees.delete(id)) return
      remises.add(id)
      if (fermes.has(id)) ctx.ui.tabs.open(id) // rouvert à la fin ; verifier le remet ensuite à sa place
    })

    const reafficher = async (id) => {
      if (actuelle() === racine(id)) {
        ctx.ui.router.navigate({ type: "home" }) // la quitter un instant oblige OpenCode à la relire
        await pause(500)
      }
      ctx.data.session.invalidate(id)
      ctx.data.session.message.invalidate(id)
      // OpenCode peut apprendre la suppression avec un peu de retard, et refermer encore la conversation : on insiste
      for (let essai = 0, stable = 0; essai < 8 && stable < 2; essai++) {
        if (actuelle() === racine(id)) stable++
        else {
          stable = 0
          ctx.ui.router.navigate({ type: "session", sessionID: id })
        }
        await pause(500)
      }
    }

    const verifier = async () => {
      onglets = ctx.ui.tabs.list().map((o) => o.sessionID)
      for (const [id, place] of fermes)
        if (onglets.includes(id) && !supprimees.has(id)) {
          fermes.delete(id)
          ctx.ui.tabs.move(id, place)
        }
      for (const id of remises) {
        // OpenCode croit qu'elle vient d'être créée, donc qu'elle est vide : on l'oblige à relire ses messages
        remises.delete(id)
        ctx.data.session.message.invalidate(id)
        if (ctx.ui.router.current().sessionID === id) ctx.data.session.message.sync(id).catch(() => {})
      }
      if (occupe) return
      const page = actuelle()
      if (perdue && racine(perdue) === page) perdue = page // sous-conversation de celle qui est affichée
      if (affichee && racine(affichee) === page) affichee = page
      // Un message vient d'être refusé par server.js. OpenCode n'affiche que « UnexpectedStatus: 500 » :
      // on refait donc la vérification ici, ce qui explique le refus et met la conversation à jour.
      const refus = `/tmp/oc-refus/${affichee}`
      const refuse = affichee !== undefined && existsSync(refus)
      if (refuse) {
        rmSync(refus, { force: true })
        affichee = undefined
      }
      const renvoyer = refuse ? " Ton message n'a pas été envoyé : relis la conversation, puis renvoie-le." : ""
      const id = perdue ?? page
      if (id === affichee && !perdue) return
      occupe = true
      try {
        if (affichee && affichee !== id) lancer("liberer", affichee)
        affichee = id
        if (!id) return
        const { code, texte } = await lancer("reserver", id)
        if (code === 1) {
          affichee = undefined
          if (actuelle() === racine(id) && !ctx.ui.tabs.close(id)) ctx.ui.router.navigate({ type: "home" })
          ctx.ui.dialog.alert({ title: "Conversation ouverte ailleurs", message: texte })
        } else if (code === 3 || (code !== 5 && perdue === id && actuelle() !== racine(id))) {
          await reafficher(id)
          const message = (texte || "Conversation mise à jour depuis un autre service.") + renvoyer
          ctx.ui.toast.show({ variant: "info", message, duration: 10000 })
        } else if (code === 4 || refuse) ctx.ui.toast.show({ variant: "warning", message: (texte + renvoyer).trim(), duration: 10000 })
      } finally {
        if (perdue === id) perdue = undefined
        occupe = false
      }
    }
    const minuterie = setInterval(verifier, 100)
    return () => {
      clearInterval(minuterie)
      for (const fin of [finSuivi, finSuppressions, finRetours]) fin()
      if (affichee) spawn(PROGRAMME, ["liberer", affichee, "--pid", String(process.pid)], { stdio: "ignore", detached: true }).unref()
    }
  },
}
JSEOF

# --- oc-recherche : chercher dans TOUTES les conversations OpenCode ----------
# (OpenCode ne montre que celles du dossier courant). Usage : oc-recherche mot1 mot2
cat > "$OC_WORK/oc-recherche" <<'PYEOF'
#!/usr/bin/env python3
"""oc-recherche : cherche dans toutes les conversations OpenCode, quel que soit
le dossier où elles ont été commencées.

  oc-recherche mot1 [mot2 ...]   conversations qui contiennent tous ces mots
  oc-recherche                   liste toutes les conversations, les plus récentes d'abord
Options :
  -n N        nombre maximum de conversations affichées (défaut 20)
  --outils    cherche aussi dans les commandes et résultats des outils
  --base F    autre fichier de base (défaut ~/.local/share/opencode/opencode.db)
  --rouvrir ID  rouvre directement la conversation qui a cet identifiant

La recherche ignore majuscules et accents. À la fin, tape le numéro d'une
conversation pour la rouvrir dans OpenCode, dans son dossier d'origine. Si ce
dossier n'existe plus, la conversation est d'abord rattachée à ~/work.
"""
import argparse, fcntl, json, os, shlex, signal, sqlite3, subprocess, sys, time, unicodedata
from datetime import datetime

GRAS, JAUNE, GRIS, FIN = ("\033[1m", "\033[33m", "\033[90m", "\033[0m") if sys.stdout.isatty() else ("",) * 4


BASE = os.path.expanduser("~/.local/share/opencode/opencode.db")
JOURNAL = "/home/onyxia/work/opencode/sauvegarde.log"
REMPLACEMENT = "/home/onyxia/work/opencode/conversations/.remplacement"
LIGATURES = str.maketrans({"œ": "oe", "æ": "ae"})


def simplifier(texte):
    """minuscules, sans accents ni ligatures : 'Éléphant' -> 'elephant', 'œuf' -> 'oeuf'"""
    t = unicodedata.normalize("NFD", texte.lower()).translate(LIGATURES)
    return "".join(c for c in t if unicodedata.category(c) != "Mn")


def extrait(texte, mot, largeur=70):
    """un bout du texte autour du premier mot trouvé, mot surligné"""
    # simplifier() peut changer la longueur (œ -> oe) : pour chaque lettre du
    # texte simplifié, on retient la position de la lettre d'origine
    positions = [i for i, c in enumerate(texte) for _ in simplifier(c)]
    i = simplifier(texte).find(mot)
    if i < 0 or i + len(mot) > len(positions):
        return " ".join(texte[:2 * largeur].split())
    a, b = positions[i], positions[i + len(mot) - 1] + 1
    debut, fin = max(0, a - largeur), min(len(texte), b + largeur)
    morceau = " ".join((texte[debut:a] + JAUNE + texte[a:b] + FIN + texte[b:fin]).split())
    return ("…" if debut else "") + morceau + ("…" if fin < len(texte) else "")


def choisir_extraits(textes, mots):
    """un extrait par mot cherché si possible, et au moins deux extraits s'il y a de quoi"""
    choisis, vus = [], set()
    for m in mots:
        if any(m in simplifier(e) for e in choisis):
            continue                                # déjà visible dans un extrait précédent
        for n, (simple, original) in enumerate(textes):
            if m in simple and n not in vus:
                vus.add(n); choisis.append(extrait(original, m)); break
        else:                                       # seul texte possible déjà pris : autre passage
            n = next((n for n, (simple, _) in enumerate(textes) if m in simple), None)
            if n is not None:
                choisis.append(extrait(textes[n][1], m))
    for n, (simple, original) in enumerate(textes):
        if len(choisis) >= 2: break
        m = next((m for m in mots if m in simple), None)
        if m and n not in vus:
            vus.add(n); choisis.append(extrait(original, m))
    return choisis


def valeurs(objet):
    """tous les textes contenus dans un objet JSON, tels quels (sans \\" ni \\n ajoutés)"""
    if isinstance(objet, dict):
        objet = list(objet.values())
    if isinstance(objet, list):
        return [v for o in objet for v in valeurs(o)]
    return [] if objet is None else [str(objet)]


def textes_de_la_partie(type_, data, avec_outils):
    if type_ in ("text", "reasoning"):
        return [data.get("text") or ""]
    if avec_outils and type_ == "tool":
        return ["\n".join(valeurs(data.get("state", data)))]
    return []


def nombre_positif(texte):
    if not texte.isdecimal() or int(texte) < 1:
        raise argparse.ArgumentTypeError("il faut un nombre entier supérieur ou égal à 1")
    return int(texte)


def restauration_en_cours():
    """vrai tant que les conversations sont en train d'être récupérées depuis S3"""
    return subprocess.run(["pgrep", "-f", r"^(/bin/)?bash [^ ]*opencode-backup\.sh --init"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def arreter(message):
    if restauration_en_cours():
        message = ("Les conversations sont en cours de récupération depuis S3 : "
                   f"réessaie dans un instant.\nPour suivre : tail {JOURNAL}")
    sys.exit(message)


def rouvrir(sid, dossier):
    """ouvre la conversation dans OpenCode ; si son dossier a disparu, OpenCode
    refuserait qu'on y écrive : on la rattache donc d'abord à un dossier existant.
    Si elle est déjà ouverte sur un autre service, l'explique et rend la main."""
    try:
        r = subprocess.run(["/home/onyxia/work/opencode/oc-conversations", "reserver", sid, "--pid", str(os.getpid())], stdout=subprocess.PIPE, text=True)
        if r.stdout.strip(): print(r.stdout.strip())
        if r.returncode == 1: return
    except OSError:
        pass                                        # oc-conversations absent : pas de réservation possible
    db = sqlite3.connect(f"file:{BASE}?mode=ro", uri=True)
    dossier = (db.execute("select directory from session_v2 where id = ?", (sid,)).fetchone() or [dossier])[0]
    db.close()
    if not os.path.isdir(dossier):
        travail = os.path.expanduser("~/work")
        nouveau = travail if os.path.isdir(travail) else os.path.expanduser("~")
        print(f"Le dossier {dossier} n'existe plus : la conversation est rattachée à {nouveau}.")
        try:
            # même opération que l'écran « Choose directory » d'OpenCode
            r = subprocess.run(["opencode", "api", "session.move", "--param", f"sessionID={sid}",
                                "--data", json.dumps({"directory": nouveau})],
                               cwd=nouveau, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
            erreur = (r.stderr or r.stdout).strip() if r.returncode else ""
            if r.returncode and not erreur: erreur = f"code {r.returncode}"
        except (OSError, subprocess.TimeoutExpired) as e:
            erreur = str(e)
        if erreur:
            print(f"Le rattachement a échoué ({erreur}).\nDans OpenCode, choisis un autre dossier avec « Choose directory ».")
        dossier = nouveau
    os.chdir(dossier)
    sys.stdout.flush()
    try:
        os.execvp("opencode", ["opencode", "--session", sid])
    except OSError as e:
        sys.exit(f"Impossible de lancer opencode : {e}")


def main():
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)   # pas d'erreur avec | head
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("mots", nargs="*")
    p.add_argument("-n", type=nombre_positif, default=20)
    p.add_argument("--outils", action="store_true")
    p.add_argument("--base", default=BASE)
    p.add_argument("--rouvrir", metavar="ID")
    p.add_argument("-h", "--help", action="store_true")
    a = p.parse_args()
    if a.help:
        print(__doc__); return
    if not os.path.exists(a.base):
        arreter(f"Base introuvable : {a.base}\nElle est créée au premier lancement d'OpenCode.")
    try:
        chercher(a)
    except (sqlite3.Error, ValueError, AttributeError) as e:
        arreter(f"Impossible de lire la base d'OpenCode ({e}).\n"
                "Une mise à jour d'OpenCode a peut-être changé son organisation : il faut alors adapter oc-recherche.")


def lire_base(chemin):
    """ouvre la base en lecture seule (on ne touche jamais aux conversations), figée dans son état du moment.
    Pour mettre une conversation à jour, oc-conversations la supprime puis la remet aussitôt : on attend
    d'abord qu'il ait fini (30 secondes au plus), sinon elle manquerait."""
    db = sqlite3.connect(f"file:{chemin}?mode=ro", uri=True)
    try:
        verrou = open(REMPLACEMENT)
    except OSError:
        return db                                   # aucune mise à jour n'a encore eu lieu
    with verrou:
        for essai in range(300):
            try:
                fcntl.flock(verrou, fcntl.LOCK_SH | fcntl.LOCK_NB); break
            except OSError:
                if essai == 10: print("Une conversation est en cours de mise à jour : un instant…", file=sys.stderr)
                time.sleep(0.1)
        db.execute("begin"); db.execute("select 1 from session_v2").fetchone()
    return db


def chercher(a):
    db = lire_base(a.base)
    if a.rouvrir:
        ligne = db.execute("select directory from session_v2 where id = ?", (a.rouvrir,)).fetchone()
        if not ligne:
            sys.exit(f"Aucune conversation n'a l'identifiant {a.rouvrir}.")
        db.close()
        rouvrir(a.rouvrir, ligne[0] or "?")
        sys.exit(1)
    mots = [simplifier(m) for m in a.mots]

    sessions = {}
    for sid, titre, dossier, parent, maj, archive in db.execute(
            "select id, title, directory, parent_id, time_updated, time_archived from session_v2"):
        sessions[sid] = dict(id=sid, titre=titre or "(sans titre)", dossier=dossier or "?",
                             parent=parent, maj=maj or 0, archive=archive, textes=[(simplifier(titre or ""), titre or "")])

    # messages de l'utilisateur (leur texte est dans le message lui-même)
    for sid, data in db.execute("select session_id, data from session_message where type='user'"):
        if sid in sessions:
            t = json.loads(data).get("text") or ""
            if t:
                sessions[sid]["textes"].append((simplifier(t), t))
    # réponses d'une conversation reçue d'un autre service (leur texte est dans le message)
    for sid, data in db.execute("select session_id, data from session_message where type='assistant'"):
        if sid in sessions:
            for partie in json.loads(data).get("content") or []:
                for t in textes_de_la_partie(partie.get("type"), partie, a.outils):
                    if t:
                        sessions[sid]["textes"].append((simplifier(t), t))
    # réponses écrites dans ce service (leur texte est découpé en morceaux)
    for sid, type_, data in db.execute("select session_id, type, data from session_part"):
        if sid in sessions:
            for t in textes_de_la_partie(type_, json.loads(data), a.outils):
                if t:
                    sessions[sid]["textes"].append((simplifier(t), t))

    trouves = []
    for s in sessions.values():
        tout = "\n".join(simple for simple, _ in s["textes"])
        if all(m in tout for m in mots):
            s["occurrences"] = sum(tout.count(m) for m in mots) if mots else 0
            trouves.append(s)
    trouves.sort(key=lambda s: s["maj"], reverse=True)

    if not trouves:
        print("Aucune conversation trouvée."); return
    print(f"{len(trouves)} conversation(s) trouvée(s)" + (f", {a.n} affichées" if len(trouves) > a.n else "") + "\n")
    trouves = trouves[:a.n]
    for i, s in enumerate(trouves, 1):
        date = datetime.fromtimestamp(s["maj"] / 1000).strftime("%d/%m/%Y %H:%M") if s["maj"] else "?"
        notes = []
        if s["parent"]: notes.append("sous-conversation")
        if s["archive"]: notes.append("archivée")
        if not os.path.isdir(s["dossier"]): notes.append("dossier absent")
        print(f"{GRAS}[{i}] {s['titre']}{FIN}  {GRIS}{date}" + (f"  ({', '.join(notes)})" if notes else "") + FIN)
        print(f"    dossier : {s['dossier']}")
        if mots:
            for e in choisir_extraits(s["textes"][1:], mots):
                print(f"    · {e}")
        if os.path.isdir(s["dossier"]):
            commande = f"cd {shlex.quote(s['dossier'])} && opencode --session {s['id']}"
        else:
            commande = f"oc-recherche --rouvrir {s['id']}"
        print(f"    {GRIS}rouvrir : {commande}{FIN}\n")

    db.close()
    while sys.stdin.isatty() and sys.stdout.isatty():
        try:
            choix = input("Numéro de la conversation à rouvrir (Entrée pour quitter) : ").strip()
        except (EOFError, KeyboardInterrupt):
            print(); return
        if not choix:
            return
        if choix.isdecimal() and 1 <= int(choix) <= len(trouves):
            s = trouves[int(choix) - 1]
            rouvrir(s["id"], s["dossier"])
            continue                                # ouverte ailleurs : on peut en choisir une autre
        print(f"« {choix} » n'est pas dans la liste : tape un numéro entre 1 et {len(trouves)}.")


if __name__ == "__main__":
    main()
PYEOF
chmod +x "$OC_WORK/oc-recherche"
for commande in oc-recherche oc-conversations; do
  sudo ln -sf "$OC_WORK/$commande" "/usr/local/bin/$commande" 2>/dev/null || \
    ln -sf "$OC_WORK/$commande" "/usr/local/bin/$commande" 2>/dev/null || \
    echo "$(date '+%Y-%m-%d %H:%M') ERREUR : raccourci /usr/local/bin/$commande non cree ; lancer $OC_WORK/$commande" \
      | tee -a "$OC_WORK/sauvegarde.log"
done

# --- opencode-contexte : vraie taille de contexte des modeles SSP Cloud -------
# SSP Cloud ecrit ~/.config/opencode/opencode.jsonc au demarrage, avec des
# modeles sans limite declaree : OpenCode suppose alors 200 000 tokens.
# On y inscrit les vraies limites du serveur llm.lab.sspcloud.fr (mesurees le
# 2026-12-09 : le serveur renvoie sa limite exacte quand on lui envoie un texte
# trop long). L'interface d'OpenCode calcule ainsi le % de contexte utilise sur
# 1 million pour qwen4-35b-moe. Le script attend que le fichier existe (jusqu'a
# 10 min), garde une copie (opencode.jsonc.avant-contexte) et peut etre relance.
# qwen4-35b-moe devient aussi le modele par defaut (sinon SSP Cloud met qwen3),
# en mode de reflexion « high » (suffixe #high, affiche en bas de l'ecran d'OpenCode).
# Relance manuelle : bash /home/onyxia/work/opencode/opencode-contexte.sh
cat > "$OC_WORK/opencode-contexte.sh" <<'CTXEOF'
#!/bin/bash
CFG="${OPENCODE_CFG:-/home/onyxia/.config/opencode/opencode.jsonc}"
for _ in $(seq 1 120); do [ -s "$CFG" ] && break; sleep 5; done
# extension qui reserve chaque conversation a un seul service
mkdir -p "$(dirname "$CFG")/plugins"
ln -sfn /home/onyxia/work/opencode/reservation "$(dirname "$CFG")/plugins/reservation"
[ -s "$CFG" ] || { echo "opencode-contexte : $CFG introuvable, rien a faire"; exit 0; }
[ -e "$CFG.avant-contexte" ] || cp "$CFG" "$CFG.avant-contexte"
python3 - "$CFG" <<'PY'
import json, re, sys
p = sys.argv[1]
texte = open(p).read()
try:
    d = json.loads(texte)
except ValueError:  # jsonc : on retire les lignes de commentaire
    d = json.loads(re.sub(r'^\s*//.*$', '', texte, flags=re.M))
LIMITES = {"qwen4-35b-moe": 1048576, "qwen3-8-27b": 196608, "gemma4-26b-moe": 131072}
faits = []
for nom_fournisseur, fournisseur in (d.get("provider") or {}).items():
    for nom, modele in (fournisseur.get("models") or {}).items():
        if nom in LIMITES and isinstance(modele, dict):
            limite = modele.setdefault("limit", {})
            limite["context"] = LIMITES[nom]
            limite.setdefault("output", 32768)
            faits.append(f"{nom}={LIMITES[nom]}")
            if nom == "qwen4-35b-moe":  # le modele au contexte d'1 million devient celui par defaut
                d["model"] = f"{nom_fournisseur}/{nom}#high"  # niveau de reflexion « high »
                faits.append(f"modele par defaut={d['model']}")
if faits:
    json.dump(d, open(p, "w"), indent=2, ensure_ascii=False)
print("opencode-contexte :", ", ".join(faits) if faits else "aucun modele connu dans la config")
PY
CTXEOF
chmod +x "$OC_WORK/opencode-contexte.sh"
chown -R onyxia:users "$OC_WORK" 2>/dev/null || chown -R onyxia:onyxia "$OC_WORK" 2>/dev/null || true
if [ "$(id -u)" = 0 ]; then
  setsid runuser -u onyxia -- bash "$OC_WORK/opencode-contexte.sh" < /dev/null >> "$OC_WORK/contexte.log" 2>&1 &
else
  setsid bash "$OC_WORK/opencode-contexte.sh" < /dev/null >> "$OC_WORK/contexte.log" 2>&1 &
fi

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
