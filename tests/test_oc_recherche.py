#!/usr/bin/env python3
"""Tests d'intégration de oc-recherche, avec le vrai OpenCode et le vrai script d'initialisation.

NE PAS LANCER DANS TON SERVICE SSP CLOUD : ces tests créent un utilisateur
« onyxia », écrivent dans /home/onyxia et dans /usr/local/bin. Ils refusent de
démarrer si /home/onyxia existe déjà. À lancer en root dans un conteneur jetable
(Linux avec python3, tmux, pgrep et npm) :

  npm install --prefix /opt/oc @opencode/cli@2.5.1
  OPENCODE=/opt/oc/node_modules/.bin/opencode python3 tests/test_oc_recherche.py

Déroulé, pour chacun des deux scripts : un premier service où l'on crée des
conversations, une sauvegarde, puis un second service tout neuf qui les
récupère. Seuls sont remplacés : le stockage S3 (un dossier local), le modèle de
langage (un petit serveur qui répond toujours la même chose) et l'installation
du bureau graphique, qui n'est pas lancée.
"""
import http.server, json, os, re, shutil, sqlite3, subprocess, sys, threading, time, unittest

DEPOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS = os.environ.get("SCRIPTS", "claude_desktop_opencode.sh opencode_chrome.sh").split()
OPENCODE = os.path.realpath(os.environ.get("OPENCODE") or shutil.which("opencode") or "/absent")
MAISON = "/home/onyxia"
OC = f"{MAISON}/work/opencode"
BASE = f"{MAISON}/.local/share/opencode/opencode.db"
S3 = "/tmp/faux-s3"
PERDU = "/tmp/essai-oc"                      # dossier qui disparaît avec le premier service
GARDE = f"{MAISON}/work/projet"
PORT = 8399
ENV = dict(PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", HOME=MAISON, LANG="C.UTF-8", TERM="xterm-256color",
           AWS_ACCESS_KEY_ID="faux", OPENCODE_S3_DEST="s3://faux")

FAUX_AWS = f"""#!/bin/bash
# aws s3 cp A B | aws s3 ls A, avec un dossier local a la place de S3
shift; action=$1; shift
a="${{1/#s3:\\/\\/faux/{S3}}}"; b="${{2/#s3:\\/\\/faux/{S3}}}"
case $action in cp) [ -e /tmp/faux-s3-lent ] && sleep 6; cp "$a" "$b" ;; ls) ls "$a" ;; esac
"""


class FauxModele(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def do_POST(self):
        demande = json.loads(self.rfile.read(int(self.headers["content-length"])))
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers()
        morceaux = (({"role": "assistant", "content": "Voici la réponse factice."}, None), ({}, "stop"))
        # à la recette de l'œuf, le modèle commence par lancer une vraie commande contenant des guillemets
        outil = next((o["function"]["name"] for o in demande.get("tools", []) if o["function"]["name"] in ("bash", "shell")), None)
        if outil and "recette" in json.dumps(demande["messages"]) and demande["messages"][-1]["role"] == "user" \
                and "suite de" not in json.dumps(demande["messages"][-1]):
            appel = dict(index=0, id="c1", type="function", function=dict(
                name=outil, arguments=json.dumps({"command": 'echo "kiwi vert"', "description": "essai"})))
            morceaux = (({"role": "assistant", "tool_calls": [appel]}, None), ({}, "tool_calls"))
        for delta, fin in morceaux:
            bloc = dict(id="x", object="chat.completion.chunk", created=1, model="m",
                        choices=[dict(index=0, delta=delta, finish_reason=fin)])
            self.wfile.write(f"data: {json.dumps(bloc)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


def onyxia(*cmd, **options):
    options = {"cwd": MAISON, "capture_output": True, "text": True, "timeout": 60, **options}
    return subprocess.run(["runuser", "-u", "onyxia", "--", *cmd], env=ENV, **options)


def attendre(condition, delai=25):
    fin = time.time() + delai
    while time.time() < fin:
        if (r := condition()): return r
        time.sleep(0.3)
    return condition()


def lire_base(requete, *parametres):
    db = sqlite3.connect(f"file:{BASE}?mode=ro", uri=True)
    try: return db.execute(requete, parametres).fetchall()
    finally: db.close()


def eteindre_service():
    subprocess.run(["pkill", "-KILL", "-u", "onyxia"])
    time.sleep(0.5)


def demarrer_service(script):
    """service neuf : disque vide, puis vrai script d'initialisation (sans le bureau graphique)"""
    eteindre_service()
    for d in (MAISON, PERDU): shutil.rmtree(d, ignore_errors=True)
    if os.path.lexists("/usr/local/bin/oc-recherche"): os.remove("/usr/local/bin/oc-recherche")
    config = f"{MAISON}/.config/opencode"
    os.makedirs(config); os.makedirs(GARDE)
    with open(f"{config}/opencode.jsonc", "w") as f:
        json.dump({"provider": {"faux": {"npm": "@ai-sdk/openai-compatible", "models": {"m": {"name": "m"}},
                   "options": {"baseURL": f"http://127.0.0.1:{PORT}/v1", "apiKey": "x"}}}, "model": "faux/m"}, f)
    subprocess.run(["chown", "-R", "onyxia:users", MAISON], check=True)
    code = open(os.path.join(DEPOT, script)).read()
    debut_bureau = "# --- lancement en arriere-plan"
    assert code.count(debut_bureau) == 1
    return subprocess.run(["bash"], input=code.split(debut_bureau)[0], env=ENV, text=True, capture_output=True, timeout=60)


def journal():
    try: return open(f"{OC}/sauvegarde.log").read()
    except OSError: return ""


class Terminal:
    """un vrai terminal (tmux) dans lequel on tape comme une personne"""
    def __init__(self, commande):
        self.tmux("kill-server")
        self.tmux("new-session", "-d", "-x", "150", "-y", "45", "bash --norc")
        self.taper(commande)

    def tmux(self, *a): return onyxia("tmux", "-L", "test", *a).stdout
    def ecran(self): return self.tmux("capture-pane", "-p")
    def taper(self, texte): self.tmux("send-keys", "-l", texte); time.sleep(0.4); self.tmux("send-keys", "Enter")
    def voir(self, texte, delai=25): return attendre(lambda: texte in self.ecran(), delai)
    def fermer(self): self.tmux("kill-server")


class Commun:
    @classmethod
    def setUpClass(cls):
        shutil.rmtree(S3, ignore_errors=True); os.makedirs(S3); os.chmod(S3, 0o777)
        # --- premier service : on crée des conversations
        demarrer_service(cls.script)
        attendre(lambda: "sauvegarde automatique" in journal())
        os.makedirs(PERDU); os.chmod(PERDU, 0o777)
        cls.ids = {}
        for nom, dossier, message in (
                ("garde", GARDE, "Résume la recette de l'œuf dur"),
                ("perdu", PERDU, "Où est l'éléphant bleu ?"),
                ("perdu2", PERDU, "Une girafe à deux têtes")):
            r = onyxia("opencode", "run", "--auto", "--title", f"Titre {nom}", message, cwd=dossier)
            assert "réponse factice" in r.stdout, r.stdout + r.stderr
            cls.ids[nom] = lire_base("select id from session_v2 where title = ?", f"Titre {nom}")[0][0]
        onyxia("opencode", "service", "stop")
        eteindre_service()
        r = onyxia("bash", f"{OC}/opencode-backup.sh")
        assert "sauvegarde envoyee" in r.stdout, r.stdout + r.stderr
        cls.neuf()

    @classmethod
    def neuf(cls):
        cls.sortie_init = demarrer_service(cls.script)
        assert attendre(lambda: "conversations restaurees" in journal()), journal()
        attendre(lambda: "pas de changement" in journal() or "sauvegarde envoyee" in journal())

    @classmethod
    def tearDownClass(cls):
        eteindre_service()

    def oc(self, *a): return onyxia("oc-recherche", *a)

    # --- 1. installation -----------------------------------------------------
    def test_A1_A3_A4_installation_et_recuperation(self):
        self.assertEqual(self.sortie_init.returncode, 0)
        self.assertEqual(os.readlink("/usr/local/bin/oc-recherche"), f"{OC}/oc-recherche")
        self.assertEqual(os.path.realpath(BASE), f"{OC}/data/opencode.db")
        self.assertIn("3 conversation(s) trouvée(s)", self.oc().stdout)

    def test_A5_relancer_le_script_garde_les_conversations(self):
        n = lire_base("select count(*) from session_v2")
        r = onyxia("timeout", "3", "bash", f"{OC}/opencode-backup.sh", "--init")
        self.assertIn("pas de restauration", r.stdout)
        self.assertEqual(lire_base("select count(*) from session_v2"), n)

    # --- 2. recherche ----------------------------------------------------------
    def test_B1_ordre_du_plus_recent_au_plus_ancien(self):
        titres = re.findall(r"\] Titre (\w+)", self.oc().stdout)
        attendu = [t.split()[1] for t, in lire_base("select title from session_v2 order by time_updated desc")]
        self.assertEqual(titres, attendu)

    def test_B2_B3_B4_mots_accents_majuscules(self):
        for mots, nom in ((["ELEPHANT"], "perdu"), (["girafe", "TETES"], "perdu2"), (["éléphant", "factice"], "perdu")):
            r = self.oc(*mots).stdout
            self.assertIn("1 conversation(s)", r); self.assertIn(self.ids[nom], r)
        self.assertIn("Aucune conversation trouvée.", self.oc("elephant", "girafe").stdout)

    def test_B5_B6_outils_et_guillemets(self):
        self.assertIn("Aucune", self.oc("kiwi").stdout)
        self.assertIn('echo "kiwi vert"', self.oc("--outils", '"kiwi vert"').stdout)

    def test_B7_ligature_oe(self):
        for mot in ("oeuf", "œuf", "ŒUF"):
            self.assertIn("l'œuf dur", self.oc(mot).stdout, mot)

    def test_B8_chercher_ne_modifie_rien(self):
        image = lambda: list(sqlite3.connect(f"file:{BASE}?mode=ro", uri=True).iterdump())
        avant = image(); self.oc("factice"); self.oc("--outils", "kiwi"); self.assertEqual(avant, image())

    # --- 3. affichage ------------------------------------------------------------
    def test_C2_C3_nombre_et_dossier_absent(self):
        r = self.oc("-n", "1").stdout
        self.assertIn("3 conversation(s) trouvée(s), 1 affichées", r)
        self.assertIn("(dossier absent)", self.oc("elephant").stdout)
        self.assertNotIn("(dossier absent)", self.oc("oeuf").stdout)

    def test_C4_nombre_invalide(self):
        for n in ("0", "-1", "abc"):
            r = self.oc("-n", n)
            self.assertEqual(r.returncode, 2, n); self.assertIn("nombre entier", r.stderr)

    def test_C5_un_extrait_par_mot(self):
        lignes = [l for l in self.oc("factice", "girafe").stdout.splitlines() if l.startswith("    · ")]
        self.assertTrue(any("factice" in l for l in lignes)); self.assertTrue(any("girafe" in l for l in lignes))

    # --- 4. réouverture -------------------------------------------------------------
    def ecrire_et_verifier(self, t, nom, dossier):
        """la conversation est ouverte : on écrit dedans et le modèle doit répondre"""
        phrase = f"suite de {nom}"
        self.assertTrue(t.voir("Voici la réponse factice."), t.ecran())
        time.sleep(1.5)
        self.assertNotIn("Session location unavailable", t.ecran())
        t.taper(phrase)
        recu = attendre(lambda: lire_base(
            "select 1 from session_message u join session_message a on a.session_id = u.session_id and a.seq > u.seq"
            " where u.session_id = ? and u.type = 'user' and u.data like ? and a.type = 'assistant' and a.data like '%\"finish\":\"stop\"%'",
            self.ids[nom], f"%{phrase}%"))
        self.assertTrue(recu, t.ecran())
        self.assertEqual(lire_base("select directory from session_v2 where id = ?", self.ids[nom]), [(dossier,)])

    def test_D1_numero_dossier_existant(self):
        t = Terminal("oc-recherche oeuf"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("Numéro de la conversation")); t.taper("1")
        self.ecrire_et_verifier(t, "garde", GARDE)

    def test_D2_D5_entree_et_numero_inconnu(self):
        t = Terminal("oc-recherche oeuf; echo fini-$?"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("Numéro de la conversation")); t.taper("7")
        self.assertTrue(t.voir("« 7 » n'est pas dans la liste"), t.ecran())
        self.assertNotIn("fini-0", t.ecran()); t.taper("")
        self.assertTrue(t.voir("fini-0"), t.ecran())

    def test_D3_numero_dossier_disparu(self):
        t = Terminal("oc-recherche elephant"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("Numéro de la conversation")); t.taper("1")
        self.ecrire_et_verifier(t, "perdu", f"{MAISON}/work")

    def test_D4_commande_rouvrir_copiee_telle_quelle(self):
        commande = re.search(r"rouvrir : (.*)", self.oc("girafe").stdout).group(1)
        t = Terminal(commande); self.addCleanup(t.fermer)
        self.ecrire_et_verifier(t, "perdu2", f"{MAISON}/work")

    def test_D6_pas_de_question_vers_une_autre_commande(self):
        r = onyxia("bash", "-c", "oc-recherche | head -1")
        self.assertIn("conversation(s)", r.stdout); self.assertNotIn("Numéro", r.stdout)

    # --- 5. erreurs ---------------------------------------------------------------------
    def test_E1_base_absente(self):
        r = self.oc("--base", "/tmp/nexiste-pas.db")
        self.assertEqual(r.returncode, 1); self.assertIn("Base introuvable", r.stderr)

    def test_E3_organisation_de_la_base_inconnue(self):
        chemin = "/tmp/base-inconnue.db"
        db = sqlite3.connect(chemin); db.execute("create table if not exists x (y)"); db.commit(); db.close()
        self.addCleanup(os.remove, chemin)
        r = self.oc("--base", chemin)
        self.assertEqual(r.returncode, 1); self.assertNotIn("Traceback", r.stderr); self.assertIn("mise à jour", r.stderr)

    # (nom en Z : relance un service neuf, donc en dernier)
    def test_Z_A2_E2_raccourci_impossible_et_recuperation_en_cours(self):
        open("/tmp/faux-s3-lent", "w").close(); self.addCleanup(os.remove, "/tmp/faux-s3-lent")
        os.rename("/usr/bin/ln", "/usr/bin/ln.vrai")
        with open("/usr/bin/ln", "w") as f:
            f.write('#!/bin/sh\ncase "$*" in */usr/local/bin/oc-recherche) exit 1;; esac\nexec /usr/bin/ln.vrai "$@"\n')
        os.chmod("/usr/bin/ln", 0o755)
        try: r = demarrer_service(self.script)
        finally: os.replace("/usr/bin/ln.vrai", "/usr/bin/ln")
        self.assertEqual(r.returncode, 0)
        self.assertIn("raccourci /usr/local/bin/oc-recherche non cree", journal())
        r = onyxia(f"{OC}/oc-recherche")
        self.assertEqual(r.returncode, 1); self.assertIn("en cours de récupération", r.stderr)
        self.assertTrue(attendre(lambda: "conversations restaurees" in journal()))
        self.assertTrue(attendre(lambda: "3 conversation(s)" in onyxia(f"{OC}/oc-recherche").stdout))
        r = onyxia(f"{OC}/oc-recherche", "--base", "/tmp/nexiste-pas.db")
        self.assertIn("Base introuvable", r.stderr)       # la récupération n'est plus « en cours »


class MemeProgramme(unittest.TestCase):
    def test_les_deux_scripts_contiennent_le_meme_oc_recherche(self):
        extraire = lambda f: open(os.path.join(DEPOT, f)).read().split("<<'PYEOF'\n")[1].split("\nPYEOF\n")[0]
        self.assertEqual(extraire("claude_desktop_opencode.sh"), extraire("opencode_chrome.sh"))


for _script in SCRIPTS:
    _nom = "Test_" + _script.removesuffix(".sh")
    globals()[_nom] = type(_nom, (Commun, unittest.TestCase), {"script": _script})


if __name__ == "__main__":
    if os.geteuid() != 0 or os.path.exists(MAISON):
        sys.exit(f"Refus : il faut être root, dans un conteneur jetable où {MAISON} n'existe pas.")
    if not os.path.exists(OPENCODE):
        sys.exit("Indique le programme OpenCode : OPENCODE=/chemin/vers/opencode")
    if subprocess.run(["id", "onyxia"], capture_output=True).returncode:
        subprocess.run(["useradd", "-M", "-d", MAISON, "-g", "users", "-s", "/bin/bash", "onyxia"], check=True)
    for nom, contenu in (("aws", FAUX_AWS), ("opencode", f'#!/bin/sh\nexec "{OPENCODE}" "$@"\n')):
        with open(f"/usr/local/bin/{nom}", "w") as f: f.write(contenu)
        os.chmod(f"/usr/local/bin/{nom}", 0o755)
    serveur = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), FauxModele)
    threading.Thread(target=serveur.serve_forever, daemon=True).start()
    try: unittest.main(verbosity=2, warnings="ignore")
    finally:
        eteindre_service()
        for d in (MAISON, PERDU, S3): shutil.rmtree(d, ignore_errors=True)
        for f in ("aws", "opencode", "oc-recherche"):
            if os.path.lexists(f"/usr/local/bin/{f}"): os.remove(f"/usr/local/bin/{f}")
