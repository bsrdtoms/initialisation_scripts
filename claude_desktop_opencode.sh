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
import argparse, json, os, shlex, signal, sqlite3, subprocess, sys, unicodedata
from datetime import datetime

GRAS, JAUNE, GRIS, FIN = ("\033[1m", "\033[33m", "\033[90m", "\033[0m") if sys.stdout.isatty() else ("",) * 4


BASE = os.path.expanduser("~/.local/share/opencode/opencode.db")
JOURNAL = "/home/onyxia/work/opencode/sauvegarde.log"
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
    refuserait qu'on y écrive : on la rattache donc d'abord à un dossier existant"""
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


def chercher(a):
    # lecture seule : on ne touche jamais aux conversations
    db = sqlite3.connect(f"file:{a.base}?mode=ro", uri=True)
    if a.rouvrir:
        ligne = db.execute("select directory from session_v2 where id = ?", (a.rouvrir,)).fetchone()
        if not ligne:
            sys.exit(f"Aucune conversation n'a l'identifiant {a.rouvrir}.")
        db.close()
        rouvrir(a.rouvrir, ligne[0] or "?")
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
    # réponses (leur texte est découpé en morceaux)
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
        print(f"« {choix} » n'est pas dans la liste : tape un numéro entre 1 et {len(trouves)}.")


if __name__ == "__main__":
    main()
PYEOF
chmod +x "$OC_WORK/oc-recherche"
sudo ln -sf "$OC_WORK/oc-recherche" /usr/local/bin/oc-recherche 2>/dev/null || \
  ln -sf "$OC_WORK/oc-recherche" /usr/local/bin/oc-recherche 2>/dev/null || \
  echo "$(date '+%Y-%m-%d %H:%M') ERREUR : raccourci /usr/local/bin/oc-recherche non cree ; lancer $OC_WORK/oc-recherche" \
    | tee -a "$OC_WORK/sauvegarde.log"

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
