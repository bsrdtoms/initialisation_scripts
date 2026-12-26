#!/usr/bin/env python3
"""Tests d'intégration des scripts d'initialisation : oc-recherche et oc-conversations,
avec le vrai OpenCode, le vrai script et un vrai serveur S3 (MinIO, comme SSP Cloud).

NE PAS LANCER DANS TON SERVICE SSP CLOUD : ces tests créent un utilisateur
« onyxia » et écrivent dans /usr/local/bin. Ils refusent de démarrer si
/home/onyxia existe déjà. À lancer en root dans un conteneur jetable
(Linux avec python3, tmux, pgrep, unshare et la commande aws) :

  npm install --prefix /opt/oc @opencode/cli@2.5.1
  GOBIN=/opt/oc go install github.com/minio/minio@latest
  OPENCODE=/opt/oc/node_modules/.bin/opencode MINIO=/opt/oc/minio python3 tests/test_oc_recherche.py

Chaque « service » a son propre disque (/home/onyxia, /tmp), son propre nom et ses
propres programmes, isolés avec unshare. Deux services peuvent donc tourner en même
temps, comme sur SSP Cloud. Seuls sont remplacés : le modèle de langage (un petit
serveur qui répond toujours la même chose) et l'installation du bureau graphique,
qui n'est pas lancée.
"""
import fcntl, gzip, http.server, json, os, re, shutil, sqlite3, subprocess, sys, threading, time, unittest

DEPOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS = os.environ.get("SCRIPTS", "claude_desktop_opencode.sh opencode_chrome.sh").split()
OPENCODE = os.path.realpath(os.environ.get("OPENCODE") or shutil.which("opencode") or "/absent")
MINIO = os.environ.get("MINIO") or shutil.which("minio") or "/absent"
MAISON = "/home/onyxia"
OC = f"{MAISON}/work/opencode"
BANC = "/var/tmp/banc-oc"                    # disques des services et du serveur S3
PERDU = "/tmp/essai-oc"                      # dossier qui disparaît avec le premier service
GARDE = f"{MAISON}/work/projet"
PORT = 8399
EXPIRATION = 20                              # au lieu de 5 minutes
ENV = dict(PATH="/tmp/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", HOME=MAISON, LANG="C.UTF-8", TERM="xterm-256color",
           AWS_ACCESS_KEY_ID="essai", AWS_SECRET_ACCESS_KEY="essai-essai", AWS_DEFAULT_REGION="us-east-1",
           AWS_ENDPOINT_URL="http://127.0.0.1:9123", OPENCODE_S3_DEST="s3://essai/opencode",
           OC_PAUSE="2", OC_EXPIRATION=str(EXPIRATION))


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


def attendre(condition, delai=25):
    fin = time.time() + delai
    while time.time() < fin:
        if (r := condition()): return r
        time.sleep(0.3)
    return condition()


class Stockage:
    """un vrai serveur S3, vide au départ"""
    def __init__(self):
        shutil.rmtree(f"{BANC}/s3", ignore_errors=True); os.makedirs(f"{BANC}/s3")
        self.demarrer()
        assert attendre(lambda: self.aws("s3", "mb", "s3://essai").returncode == 0)

    def demarrer(self):
        self.p = subprocess.Popen([MINIO, "server", "--address", "127.0.0.1:9123", f"{BANC}/s3"], env=dict(
            PATH=ENV["PATH"], HOME=BANC, MINIO_ROOT_USER="essai", MINIO_ROOT_PASSWORD="essai-essai"),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def arreter(self): self.p.kill(); self.p.wait()
    def aws(self, *a): return subprocess.run(["aws", *a], env=dict(ENV, HOME="/root"), capture_output=True, text=True)
    def fichiers(self, dossier): return re.findall(r"(\S+)\n", self.aws("s3", "ls", f"s3://essai/opencode/{dossier}/").stdout)


class Service:
    """un service SSP Cloud neuf : disque vide, puis vrai script d'initialisation (sans le bureau graphique)"""
    def __init__(self, script, nom="vscode-1", env={}):
        self.nom, self.script, self.env, self.disque = nom, script, dict(ENV, **env), f"{BANC}/{nom}"
        shutil.rmtree(self.disque, ignore_errors=True)
        config = f"{self.disque}/home/.config/opencode"
        os.makedirs(config); os.makedirs(f"{self.disque}/home/work/projet"); os.makedirs(f"{self.disque}/tmp/bin")
        os.chmod(f"{self.disque}/tmp", 0o1777)
        with open(f"{config}/opencode.jsonc", "w") as f:
            json.dump({"provider": {"faux": {"npm": "@ai-sdk/openai-compatible", "models": {"m": {"name": "m"}},
                       "options": {"baseURL": f"http://127.0.0.1:{PORT}/v1", "apiKey": "x"}}}, "model": "faux/m"}, f)
        subprocess.run(["chown", "-R", "onyxia:users", f"{self.disque}/home"], check=True)
        self.demarrer()

    def demarrer(self):
        os.makedirs(MAISON, exist_ok=True)
        self.p = subprocess.Popen(["unshare", "-mupf", "--mount-proc", "--kill-child", "bash", "-c",
            f"hostname {self.nom} && mount --bind {self.disque}/home {MAISON} && mount --bind {self.disque}/tmp /tmp && echo pret && exec sleep infinity"],
            stdout=subprocess.PIPE, text=True)
        assert self.p.stdout.readline() == "pret\n"
        self.pid = subprocess.run(["pgrep", "-P", str(self.p.pid)], capture_output=True, text=True).stdout.strip()
        code = open(os.path.join(DEPOT, self.script)).read()
        debut_bureau = "# --- lancement en arriere-plan"
        assert code.count(debut_bureau) == 1
        # sur SSP Cloud chaque service a sa propre adresse ; ici on leur donne des ports différents
        self("opencode", "service", "set", "port", str(49400 + sum(map(ord, self.nom)) % 500))
        self.init = self.root("bash", input=code.split(debut_bureau)[0])

    def root(self, *cmd, **options):
        options = {"capture_output": True, "text": True, "timeout": 90, **options}
        dossier = options.pop("cwd", MAISON)
        return subprocess.run(["nsenter", "-t", self.pid, "-m", "-u", "-p", "env", "-C", dossier, *cmd], env=self.env, **options)

    def __call__(self, *cmd, **options): return self.root("runuser", "-u", "onyxia", "--", *cmd, **options)
    def oc(self, *a): return self("oc-recherche", *a)

    def journal(self, nom="sauvegarde.log"):
        try: return open(f"{self.disque}/home/work/opencode/{nom}").read()
        except OSError: return ""

    @property
    def base(self): return f"{self.disque}/home/work/opencode/data/opencode.db"

    def lire(self, requete, *parametres):
        # comme oc-recherche : attend la fin d'une mise à jour, pendant laquelle la conversation manque dans la base
        verrou = f"{self.disque}/home/work/opencode/conversations/.remplacement"
        with open(verrou if os.path.exists(verrou) else os.devnull) as f:
            if f.name == verrou: fcntl.flock(f, fcntl.LOCK_SH)
            db = sqlite3.connect(f"file:{self.base}?mode=ro", uri=True, timeout=10)
            try: return db.execute(requete, parametres).fetchall()
            finally: db.close()

    def ids(self):
        try: return {t: i for i, t in self.lire("select id, title from session_v2")}
        except sqlite3.OperationalError: return {}       # base pas encore créée

    def discuter(self, message, *options, cwd=GARDE):
        return self("opencode", "run", "--auto", *options, message, cwd=cwd)

    def eteindre(self):
        self.p.kill(); self.p.wait(); time.sleep(0.5)


class Terminal:
    """un vrai terminal (tmux) dans lequel on tape comme une personne"""
    def __init__(self, service, commande):
        self.service = service
        self.tmux("kill-server")
        self.tmux("new-session", "-d", "-x", "150", "-y", "45", "bash --norc")
        self.taper(commande)

    def tmux(self, *a): return self.service("tmux", "-L", "test", *a).stdout
    def ecran(self): return self.tmux("capture-pane", "-p")
    def taper(self, texte): self.tmux("send-keys", "-l", texte); time.sleep(0.4); self.tmux("send-keys", "Enter")
    def voir(self, texte, delai=25): return attendre(lambda: texte in self.ecran(), delai)
    def fermer(self): self.tmux("kill-server")


class Commun:
    @classmethod
    def setUpClass(cls):
        cls.s3 = Stockage(); cls.addClassCleanup(lambda: cls.s3.arreter())
        # --- premier service : on crée des conversations
        a = Service(cls.script, "vscode-1"); cls.addClassCleanup(a.eteindre)
        assert attendre(lambda: "sauvegarde automatique" in a.journal()), a.init
        a("mkdir", PERDU)
        for nom, dossier, message in (
                ("garde", GARDE, "Résume la recette de l'œuf dur"),
                ("perdu", PERDU, "Où est l'éléphant bleu ?"),
                ("perdu2", PERDU, "Une girafe à deux têtes")):
            r = a.discuter(message, "--title", f"Titre {nom}", cwd=dossier)
            assert "réponse factice" in r.stdout, r.stdout + r.stderr
        partagees = attendre(lambda: len(cls.s3.fichiers("conversations")) == 3)
        assert partagees, a.journal("conversations/journal.log")
        a("opencode", "service", "stop")
        r = a("bash", f"{OC}/opencode-backup.sh")
        assert "envoyee" in r.stdout or "pas de changement" in r.stdout, r.stdout + r.stderr
        a.eteindre(); time.sleep(EXPIRATION)
        # --- second service, tout neuf, qui récupère les conversations
        cls.neuf()

    @classmethod
    def neuf(cls):
        cls.s = Service(cls.script, "vscode-2"); cls.addClassCleanup(cls.s.eteindre)
        assert attendre(lambda: "conversations restaurees" in cls.s.journal()), cls.s.journal()
        assert attendre(lambda: len(cls.s.ids()) == 3), cls.s.journal("conversations/journal.log")
        cls.ids = {t.split()[1]: i for t, i in cls.s.ids().items()}

    def oc(self, *a): return self.s.oc(*a)

    # --- 1. installation -----------------------------------------------------
    def test_A1_A3_A4_installation_et_recuperation(self):
        self.assertEqual(self.s.init.returncode, 0)
        self.assertEqual(os.readlink("/usr/local/bin/oc-recherche"), f"{OC}/oc-recherche")
        self.assertEqual(self.s("realpath", f"{MAISON}/.local/share/opencode/opencode.db").stdout.strip(), f"{OC}/data/opencode.db")
        self.assertIn("3 conversation(s) trouvée(s)", self.oc().stdout)

    def test_A5_relancer_le_script_garde_les_conversations(self):
        n = self.s.lire("select count(*) from session_v2")
        r = self.s("timeout", "3", "bash", f"{OC}/opencode-backup.sh", "--init")
        self.assertIn("pas de restauration", r.stdout)
        self.assertEqual(self.s.lire("select count(*) from session_v2"), n)

    # --- 2. recherche ----------------------------------------------------------
    def test_B1_ordre_du_plus_recent_au_plus_ancien(self):
        titres = re.findall(r"\] Titre (\w+)", self.oc().stdout)
        attendu = [t.split()[1] for t, in self.s.lire("select title from session_v2 order by time_updated desc")]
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
        image = lambda: list(sqlite3.connect(f"file:{self.s.base}?mode=ro", uri=True).iterdump())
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
        self.assertTrue(t.voir("m faux"), t.ecran()); time.sleep(1.5)      # avant, OpenCode choisirait un autre modèle
        self.assertNotIn("Session location unavailable", t.ecran())
        t.taper(phrase)
        recu = attendre(lambda: self.s.lire(
            "select 1 from session_message u join session_message a on a.session_id = u.session_id and a.seq > u.seq"
            " where u.session_id = ? and u.type = 'user' and u.data like ? and a.type = 'assistant' and a.data like '%\"finish\":\"stop\"%'",
            self.ids[nom], f"%{phrase}%"))
        self.assertTrue(recu, t.ecran())
        self.assertEqual(self.s.lire("select directory from session_v2 where id = ?", self.ids[nom]), [(dossier,)])

    def test_D1_numero_dossier_existant(self):
        t = Terminal(self.s, "oc-recherche oeuf"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("Numéro de la conversation"), t.ecran()); t.taper("1")
        self.ecrire_et_verifier(t, "garde", GARDE)

    def test_D2_D5_entree_et_numero_inconnu(self):
        t = Terminal(self.s, "oc-recherche oeuf; echo fini-$?"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("Numéro de la conversation")); t.taper("7")
        self.assertTrue(t.voir("« 7 » n'est pas dans la liste"), t.ecran())
        self.assertNotIn("fini-0", t.ecran()); t.taper("")
        self.assertTrue(t.voir("fini-0"), t.ecran())

    def test_D3_numero_dossier_disparu(self):
        t = Terminal(self.s, "oc-recherche elephant"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("Numéro de la conversation"), t.ecran()); t.taper("1")
        self.ecrire_et_verifier(t, "perdu", f"{MAISON}/work")

    def test_D4_commande_rouvrir_copiee_telle_quelle(self):
        commande = re.search(r"rouvrir : (.*)", self.oc("girafe").stdout).group(1)
        t = Terminal(self.s, commande); self.addCleanup(t.fermer)
        self.ecrire_et_verifier(t, "perdu2", f"{MAISON}/work")

    def test_D6_pas_de_question_vers_une_autre_commande(self):
        r = self.s("bash", "-c", "oc-recherche | head -1")
        self.assertIn("conversation(s)", r.stdout); self.assertNotIn("Numéro", r.stdout)

    # --- 5. erreurs ---------------------------------------------------------------------
    def test_E1_base_absente(self):
        r = self.oc("--base", "/tmp/nexiste-pas.db")
        self.assertEqual(r.returncode, 1); self.assertIn("Base introuvable", r.stderr)

    def test_E3_organisation_de_la_base_inconnue(self):
        chemin = "/tmp/base-inconnue.db"
        ici = self.s.disque + chemin
        db = sqlite3.connect(ici); db.execute("create table if not exists x (y)"); db.commit(); db.close(); os.chmod(ici, 0o644)
        r = self.oc("--base", chemin)
        self.assertEqual(r.returncode, 1); self.assertNotIn("Traceback", r.stderr); self.assertIn("mise à jour", r.stderr)

    def test_E2_recuperation_en_cours_et_A2_raccourci_impossible(self):
        # aws ralenti pour ce service, et ln qui refuse de créer les raccourcis
        lent = Service.__new__(Service)
        lent.nom, lent.script, lent.env, lent.disque = "vscode-lent", self.script, ENV, f"{BANC}/vscode-lent"
        shutil.rmtree(lent.disque, ignore_errors=True)
        os.makedirs(f"{lent.disque}/home/.config/opencode"); os.makedirs(f"{lent.disque}/tmp/bin"); os.chmod(f"{lent.disque}/tmp", 0o1777)
        for nom, contenu in (("aws", '#!/bin/bash\n[ "$1 $2" = "s3 cp" ] && sleep 6\nexec /usr/local/bin/aws "$@"\n'),
                             ("ln", '#!/bin/bash\ncase "$*" in */usr/local/bin/*) exit 1;; esac\nexec /usr/bin/ln "$@"\n'),
                             ("sudo", '#!/bin/bash\nexec "$@"\n')):
            with open(f"{lent.disque}/tmp/bin/{nom}", "w") as f: f.write(contenu)
            os.chmod(f"{lent.disque}/tmp/bin/{nom}", 0o755)
        subprocess.run(["chown", "-R", "onyxia:users", f"{lent.disque}/home"], check=True)
        lent.demarrer(); self.addCleanup(lent.eteindre)
        self.assertEqual(lent.init.returncode, 0)
        self.assertIn("raccourci /usr/local/bin/oc-recherche non cree", lent.journal())
        r = lent(f"{OC}/oc-recherche")
        self.assertEqual(r.returncode, 1); self.assertIn("en cours de récupération", r.stderr)
        self.assertTrue(attendre(lambda: "3 conversation(s)" in lent(f"{OC}/oc-recherche").stdout))
        r = lent(f"{OC}/oc-recherche", "--base", "/tmp/nexiste-pas.db")
        self.assertIn("Base introuvable", r.stderr)       # la récupération n'est plus « en cours »


class DeuxServices:
    """chaque conversation ne peut être ouverte que sur un service à la fois"""
    def setUp(self):
        self.s3 = Stockage(); self.addCleanup(lambda: self.s3.arreter())
        self.a, self.b = Service(self.script, "vscode-a"), Service(self.script, "vscode-b")
        for s in (self.a, self.b):
            self.addCleanup(s.eteindre)
            self.assertTrue(attendre(lambda: "demarrage" in s.journal("conversations/journal.log")), s.journal())
        for s, numero in ((self.a, "un"), (self.b, "deux")):
            r = s.discuter(f"premier message {numero}", "--title", f"Conv {numero}")
            self.assertIn("factice", r.stdout, r.stderr + s.journal("conversations/journal.log"))
        for s in (self.a, self.b):
            self.assertTrue(attendre(lambda: len(s.ids()) == 2, 40), s.journal("conversations/journal.log"))
        self.un, self.deux = self.a.ids()["Conv un"], self.a.ids()["Conv deux"]
        self.libres()

    def libres(self):
        self.assertTrue(attendre(lambda: "Aucune" in self.a("oc-conversations", "etat").stdout, 40), self.a("oc-conversations", "etat").stdout)

    def ouvrir(self, service, sid):
        t = Terminal(service, f"cd {GARDE} && opencode --session {sid}"); self.addCleanup(t.fermer)
        t.voir("m faux")                         # modèle chargé : avant, OpenCode en choisirait un autre
        return t

    def reservee_par(self, sid, service):
        titre = service.ids() and next(n for n, i in service.ids().items() if i == sid)
        return attendre(lambda: f"{titre} : {service.nom}" in service("oc-conversations", "etat").stdout)

    def textes(self, service, sid):
        return [json.loads(d)["text"] for d, in service.lire(
            "select data from session_message where session_id = ? and type = 'user' order by seq", sid)]

    def test_F1_refus_par_tous_les_chemins(self):
        t = self.ouvrir(self.a, self.un)
        self.assertTrue(self.reservee_par(self.un, self.a), t.ecran())
        # 1. avec oc-recherche : message, puis on peut en choisir une autre
        u = Terminal(self.b, "oc-recherche premier un"); self.addCleanup(u.fermer)
        self.assertTrue(u.voir("Numéro de la conversation")); u.taper("1")
        self.assertTrue(u.voir("déjà ouverte sur le service vscode-a"), u.ecran())
        # 2. avec la commande opencode : retour à l'accueil et explication
        u = self.ouvrir(self.b, self.un)
        self.assertTrue(u.voir("Conversation ouverte ailleurs"), u.ecran()); self.assertIn("vscode-a", u.ecran())
        # 3. sans écran
        r = self.b.discuter("message interdit", "--session", self.un)
        self.assertNotIn("factice", r.stdout)
        self.assertEqual(self.textes(self.b, self.un), ["premier message un"])
        # ... et le service qui l'a ouverte peut toujours écrire
        t.taper("suite sur a")
        self.assertTrue(attendre(lambda: "suite sur a" in self.textes(self.a, self.un)), t.ecran())

    def test_F2_deux_conversations_differentes_en_meme_temps(self):
        t, u = self.ouvrir(self.a, self.un), self.ouvrir(self.b, self.deux)
        self.assertTrue(self.reservee_par(self.un, self.a)); self.assertTrue(self.reservee_par(self.deux, self.b))
        time.sleep(1); t.taper("suite un"); u.taper("suite deux")
        self.assertTrue(attendre(lambda: "suite un" in self.textes(self.a, self.un)), t.ecran())
        self.assertTrue(attendre(lambda: "suite deux" in self.textes(self.b, self.deux)), u.ecran())
        t.fermer(); u.fermer()
        for s in (self.a, self.b):              # chacun finit par avoir les deux, sans rien perdre
            self.assertTrue(attendre(lambda: self.textes(s, self.un)[-1:] == ["suite un"]
                                     and self.textes(s, self.deux)[-1:] == ["suite deux"], 40), s.journal("conversations/journal.log"))

    def test_F3_passer_d_un_service_a_l_autre(self):
        attendu = ["premier message un"]
        for tour, s in enumerate((self.a, self.b, self.a)):
            t = Terminal(s, "oc-recherche premier un"); self.addCleanup(t.fermer)
            self.assertTrue(t.voir("Numéro de la conversation"), f"passage {tour}" + t.ecran()); t.taper("1")
            self.assertTrue(t.voir("m faux"), t.ecran())
            self.assertTrue(self.reservee_par(self.un, s), f"passage {tour}" + t.ecran() + s.journal("conversations/journal.log") + str(s.ids())); time.sleep(1.5)
            self.assertEqual(self.textes(s, self.un), attendu, "les messages de l'autre service doivent être là")
            attendu.append(f"passage {tour}"); t.taper(attendu[-1])
            self.assertTrue(attendre(lambda: self.textes(s, self.un) == attendu), t.ecran())
            self.assertTrue(attendre(lambda: s.lire("select count(*) from session_message where session_id = ? and type = 'idle'", self.un)[0][0] == len(attendu)))
            t.fermer(); self.libres()

    def test_F9_ouvrir_directement_une_copie_perimee(self):
        # ce service ne se synchronise qu'au démarrage : sa copie est donc périmée au moment de l'ouvrir
        self.assertIn("envoyee", self.a("bash", f"{OC}/opencode-backup.sh").stdout)
        c = Service(self.script, "vscode-c", {"OC_PAUSE": "600"}); self.addCleanup(c.eteindre)
        self.assertTrue(attendre(lambda: len(c.ids()) == 2, 40)); time.sleep(3)
        self.assertIn("factice", self.a.discuter("ajout sur a", "--session", self.un).stdout)
        self.libres(); self.assertEqual(self.textes(c, self.un), ["premier message un"])
        t = self.ouvrir(c, self.un)
        self.assertTrue(t.voir("ajout sur a"), t.ecran()); time.sleep(3)
        t.taper("puis sur c")
        self.assertTrue(attendre(lambda: self.textes(c, self.un) == ["premier message un", "ajout sur a", "puis sur c"]), t.ecran())

    def test_F4_demandes_au_meme_instant(self):
        for essai in range(6):
            codes = {}
            def demander(s): codes[s.nom] = s("oc-conversations", "reserver", self.un, "--pid", "1").returncode
            fils = [threading.Thread(target=demander, args=(s,)) for s in (self.a, self.b)]
            [f.start() for f in fils]; [f.join() for f in fils]
            self.assertEqual(sorted(codes.values()), [0, 1], f"essai {essai}")
            for s in (self.a, self.b): s("oc-conversations", "liberer", self.un, "--pid", "1")
            self.libres()

    def test_F5_service_arrete_sans_prevenir(self):
        t = self.ouvrir(self.a, self.un); self.assertTrue(self.reservee_par(self.un, self.a), t.ecran())
        self.a.eteindre()
        reserver = lambda: self.b("oc-conversations", "reserver", self.un, "--pid", "1").returncode
        self.assertEqual(reserver(), 1)
        self.assertTrue(attendre(lambda: reserver() == 0, EXPIRATION + 15))

    def test_F6_reservation_gardee_tant_que_c_est_ouvert(self):
        t = self.ouvrir(self.a, self.un); self.assertTrue(self.reservee_par(self.un, self.a), t.ecran())
        time.sleep(EXPIRATION * 1.5)
        self.assertEqual(self.b("oc-conversations", "reserver", self.un, "--pid", "1").returncode, 1)

    def test_F7_suppression(self):
        self.b("opencode", "session", "delete", self.un)
        self.assertTrue(attendre(lambda: "Conv un" not in self.a.ids(), 40), self.b.journal("conversations/journal.log"))
        self.assertEqual(self.s3.fichiers("supprimees"), [f"{self.un}.json.gz"])
        time.sleep(5); self.assertNotIn("Conv un", self.b.ids())

    def test_F8_s3_injoignable_puis_versions_differentes(self):
        self.s3.arreter()
        for s in (self.a, self.b):              # on peut quand même travailler, avec un avertissement
            self.assertIn("factice", s.discuter(f"sans s3 {s.nom}", "--session", self.un).stdout)
            r = s("oc-conversations", "reserver", self.un, "--pid", "1")
            self.assertEqual(r.returncode, 4); self.assertIn("injoignable", r.stdout)
            s("oc-conversations", "liberer", self.un, "--pid", "1")
        self.s3.demarrer()
        def d_accord():                          # les deux versions sont gardées, et visibles sur les deux services
            vues = []
            for s in (self.a, self.b):
                autre = [i for t, i in s.ids().items() if t.startswith("Conv un (autre version, écrite sur vscode-")]
                if len(autre) != 1 or len(s.ids()) != 3: return False
                vues.append((self.textes(s, self.un), self.textes(s, autre[0])))
            return vues[0] == vues[1] and sorted(vues[0]) == [["premier message un", f"sans s3 {s.nom}"] for s in (self.a, self.b)]
        self.assertTrue(attendre(d_accord, 60), self.a.journal("conversations/journal.log") + self.b.journal("conversations/journal.log"))

    def reserver(self, service, sid): return service("oc-conversations", "reserver", sid, "--pid", "1").returncode
    def liberer(self, service, sid): service("oc-conversations", "liberer", sid, "--pid", "1")
    def journaux(self): return "".join(s.nom + "\n" + s.journal("conversations/journal.log") for s in (self.a, self.b))

    def test_F10_conversation_creee_a_l_ecran(self):
        # OpenCode affiche une nouvelle conversation avant de l'enregistrer : elle doit être réservée quand même
        self.assertEqual(self.reserver(self.a, "ses_pasencoredanslabase"), 5)
        time.sleep(6); self.assertEqual(self.reserver(self.b, "ses_pasencoredanslabase"), 1)
        self.liberer(self.a, "ses_pasencoredanslabase"); self.assertEqual(self.reserver(self.b, "ses_pasencoredanslabase"), 5)
        self.liberer(self.b, "ses_pasencoredanslabase")
        t = Terminal(self.a, f"cd {GARDE} && opencode"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("m faux"), t.ecran()); time.sleep(1); t.taper("bonjour depuis l'écran")
        nouvelle = attendre(lambda: next((i for i in self.b.ids().values() if i not in (self.un, self.deux)), None), 40)
        self.assertTrue(nouvelle, self.journaux())
        self.assertEqual(self.reserver(self.b, nouvelle), 1)
        t.taper("/new")                          # on la quitte sans fermer OpenCode : elle redevient libre
        self.assertTrue(attendre(lambda: self.reserver(self.b, nouvelle) == 0), t.ecran() + self.journaux())
        self.liberer(self.b, nouvelle)

    def test_F11_sous_conversations(self):
        r = self.a("opencode", "api", "session.create", "--data", json.dumps({"parentID": self.un, "title": "Fille"}))
        fille = json.loads(r.stdout)["data"]["id"]
        self.assertIn("factice", self.a.discuter("question à la fille", "--session", fille).stdout)
        self.assertTrue(attendre(lambda: self.textes(self.b, fille) == ["question à la fille"], 40), self.journaux())
        self.assertEqual(self.b.lire("select parent_id from session_v2 where id = ?", fille), [(self.un,)]); self.libres()
        self.assertEqual(self.reserver(self.a, self.un), 0)      # réserver la conversation réserve aussi ses sous-conversations
        self.assertNotIn("factice", self.b.discuter("interdit", "--session", fille).stdout)
        self.liberer(self.a, self.un); self.libres()
        self.assertIn("factice", self.b.discuter("suite de la fille", "--session", fille).stdout)
        self.assertTrue(attendre(lambda: self.textes(self.a, fille) == ["question à la fille", "suite de la fille"], 40), self.journaux())
        self.assertEqual(self.textes(self.a, self.un), ["premier message un"])

    def test_F12_supprimee_ici_mais_modifiee_ailleurs(self):
        t = self.ouvrir(self.a, self.un); self.assertTrue(self.reservee_par(self.un, self.a), t.ecran())
        self.b("opencode", "session", "delete", self.un); time.sleep(6)
        self.assertIn("Conv un", self.a.ids())   # ouverte sur a : elle n'y est pas supprimée
        t.taper("suite sur a"); self.assertTrue(attendre(lambda: len(self.textes(self.a, self.un)) == 2), t.ecran())
        time.sleep(3); t.fermer()
        self.assertTrue(attendre(lambda: "Conv un" in self.b.ids() and self.textes(self.b, self.un)[-1:] == ["suite sur a"], 40), self.journaux())
        self.assertIn("Conv un", self.a.ids())

    def test_F13_suppression_puis_restauration(self):
        sauver = lambda: self.a("bash", f"{OC}/opencode-backup.sh").stdout
        self.assertIn("envoyee", sauver())       # sauvegarde complète qui contient encore la conversation
        self.b("opencode", "session", "delete", self.un)
        self.assertTrue(attendre(lambda: "Conv un" not in self.a.ids(), 40), self.journaux())
        c = Service(self.script, "vscode-c"); self.addCleanup(c.eteindre)
        self.assertTrue(attendre(lambda: list(c.ids()) == ["Conv deux"], 40), c.journal("conversations/journal.log"))
        time.sleep(5)                            # elle ne revient pas à cause de la vieille sauvegarde
        for s in (self.a, self.b, c): self.assertEqual(list(s.ids()), ["Conv deux"], s.journal("conversations/journal.log"))
        # supprimée par erreur : l'avant-dernière sauvegarde la fait revenir partout
        self.assertIn("envoyee", sauver()); c("opencode", "service", "stop")
        r = c("bash", f"{OC}/opencode-backup.sh", "--restaurer-precedente"); self.assertIn("conversations restaurees", r.stdout, r.stderr)
        for s in (self.a, self.b, c):
            self.assertTrue(attendre(lambda: sorted(s.ids()) == ["Conv deux", "Conv un"], 40), s.journal("conversations/journal.log"))

    def test_F14_pannes_pendant_un_echange(self):
        # clés S3 refusées : on peut travailler, avec une explication
        r = self.a("env", "AWS_SECRET_ACCESS_KEY=perimee", "oc-conversations", "reserver", self.un, "--pid", "1")
        self.assertEqual(r.returncode, 4); self.assertIn("7 jours", r.stdout); self.liberer(self.a, self.un); self.libres()
        # version impossible à lire par OpenCode : chaque service garde la sienne, entière
        cle, ici = f"s3://essai/opencode/conversations/{self.un}.json.gz", f"{BANC}/paquet"
        self.assertEqual(self.s3.aws("s3", "cp", cle, ici).returncode, 0)
        paquet = json.loads(gzip.decompress(open(ici, "rb").read()))
        paquet["contenu"][self.un][2].append("msg_inconnu"); paquet["exports"][0]["messages"] = [{"id": "illisible"}]
        with open(ici, "wb") as f: f.write(gzip.compress(json.dumps(paquet).encode()))
        self.assertEqual(self.s3.aws("s3", "cp", ici, cle).returncode, 0)
        for s in (self.a, self.b):
            self.assertTrue(attendre(lambda: "echec, nouvel essai dans 60 s" in s.journal("conversations/journal.log"), 60), self.journaux())
            self.assertTrue(attendre(lambda: "Conv un" in s.ids() and self.textes(s, self.un) == ["premier message un"]), self.journaux())
        self.assertEqual(self.reserver(self.a, self.un), 4); self.liberer(self.a, self.un)
        # mise à jour d'OpenCode qui réorganise la base : rien ne doit être considéré comme supprimé
        db = sqlite3.connect(self.b.base); db.execute("alter table session_v2 rename to session_v3"); db.commit(); db.close()
        time.sleep(8)
        self.assertEqual(len(self.s3.fichiers("conversations")), 2); self.assertEqual(self.s3.fichiers("supprimees"), [])
        self.assertEqual(self.reserver(self.b, self.deux), 4)

    def test_F15_reservation_perdue_pendant_l_affichage(self):
        t = self.ouvrir(self.b, self.un); self.assertTrue(self.reservee_par(self.un, self.b), t.ecran()); time.sleep(2)
        # b ne donne plus signe de vie : sa réservation expire, et a peut modifier la conversation
        self.b("pkill", "-STOP", "-f", "oc-conversations --boucle")
        self.assertTrue(attendre(lambda: self.reserver(self.a, self.un) == 0, EXPIRATION + 15)); self.liberer(self.a, self.un)
        self.assertIn("factice", self.a.discuter("ajout sur a", "--session", self.un).stdout); self.libres()
        self.b("pkill", "-CONT", "-f", "oc-conversations --boucle"); time.sleep(4)
        t.taper("trop tard")                     # l'écran de b est périmé : message refusé, expliqué, et conversation mise à jour
        self.assertTrue(t.voir("renvoie-le"), t.ecran()); self.assertTrue(t.voir("ajout sur a"), t.ecran())
        self.assertEqual(self.textes(self.b, self.un), ["premier message un", "ajout sur a"]); time.sleep(4)
        self.assertTrue(t.voir("trop tard"), "le texte refusé doit être encore là" + t.ecran()); t.tmux("send-keys", "Enter")
        self.assertTrue(attendre(lambda: self.textes(self.b, self.un) == ["premier message un", "ajout sur a", "trop tard"]), t.ecran())
        self.assertEqual(len(self.b.ids()), 2, "aucune copie « autre version » inutile")

    def test_F16_ouvrir_sur_b_juste_apres_a(self):
        # b reçoit la nouvelle version au moment même où on l'ouvre : OpenCode ne doit pas rester à l'accueil
        for delai in (0, 0.4, 0.8):
            envois = lambda: self.a.journal("conversations/journal.log").count("envoyee")
            avant = envois(); self.a.discuter(f"ajout {delai}", "--session", self.un)
            self.assertTrue(attendre(lambda: envois() > avant)); time.sleep(delai)
            t = self.ouvrir(self.b, self.un)
            self.assertTrue(t.voir(f"ajout {delai}"), t.ecran()); time.sleep(5); self.assertIn(f"ajout {delai}", t.ecran())
            t.fermer(); self.libres()

    def choisir(self, t, titre, avant_entree=lambda: None):
        """dans un OpenCode déjà ouvert : cherche la conversation dans la liste, puis l'ouvre"""
        t.taper("/sessions"); time.sleep(0.8); t.tmux("send-keys", "-l", titre); time.sleep(0.8)
        avant_entree(); t.tmux("send-keys", "Enter")

    def ralentir(self):
        """mettre une conversation à jour, c'est la supprimer puis la remettre : on ralentit ces deux étapes, sur b seulement"""
        lent = f"{self.b.disque}/tmp/bin/opencode"
        with open(lent, "w") as f:
            f.write('#!/bin/sh\ncase "$2" in delete|import) touch "/tmp/etape-$2"; sleep 1.5;; esac\nexec /usr/local/bin/opencode "$@"\n')
        os.chmod(lent, 0o755)

    def ajouter_sur_a(self, etape):
        """ajoute un message sur a, puis attend que b en soit à cette étape de la mise à jour"""
        marque = f"{self.b.disque}/tmp/etape-{etape}"
        if os.path.exists(marque): os.remove(marque)
        self.assertIn("factice", self.a.discuter(f"ajout {etape}", "--session", self.un).stdout)
        self.assertTrue(attendre(lambda: os.path.exists(marque)), self.journaux())

    def test_F17_ouvrir_pendant_une_mise_a_jour(self):
        # b met la conversation à jour au moment même où on la choisit, alors qu'une autre est affichée
        self.ralentir(); t = self.ouvrir(self.b, self.deux)
        for etape in ("delete", "import"):
            self.choisir(t, "Conv un", lambda: self.ajouter_sur_a(etape))
            self.assertTrue(t.voir(f"ajout {etape}"), etape + t.ecran()); time.sleep(4)
            self.assertIn(f"ajout {etape}", t.ecran()); self.assertIn("Conv deux", t.ecran().split("\n")[0])
            self.assertTrue(self.reservee_par(self.un, self.b), self.journaux())
            self.choisir(t, "Conv deux"); self.assertTrue(t.voir("premier message deux"), t.ecran()); self.assertTrue(
                attendre(lambda: "Conv un" not in self.a("oc-conversations", "etat").stdout), self.journaux())

    def test_F18_onglet_en_arriere_plan_garde_apres_une_mise_a_jour(self):
        t = self.ouvrir(self.b, self.un); self.choisir(t, "Conv deux"); self.assertTrue(t.voir("premier message deux"), t.ecran())
        self.assertTrue(self.reservee_par(self.deux, self.b)); self.assertTrue(
            attendre(lambda: "Conv un" not in self.a("oc-conversations", "etat").stdout), self.journaux())
        self.assertIn("factice", self.a.discuter("ajout sur a", "--session", self.un).stdout)
        self.assertTrue(attendre(lambda: self.textes(self.b, self.un)[-1:] == ["ajout sur a"], 40), self.journaux()); time.sleep(3)
        self.assertRegex(t.ecran().split("\n")[0], "Conv un.*Conv deux"); self.assertIn("premier message deux", t.ecran())
        self.choisir(t, "Conv un"); self.assertTrue(t.voir("ajout sur a"), t.ecran())

    def test_F19_chercher_pendant_une_mise_a_jour(self):
        self.ralentir()
        for etape in ("delete", "import"):
            self.ajouter_sur_a(etape); self.assertIn("Conv un", self.b.oc("ajout", etape).stdout)
        self.ajouter_sur_a("import"); t = Terminal(self.b, f"oc-recherche --rouvrir {self.un}"); self.addCleanup(t.fermer)
        self.assertTrue(t.voir("ajout delete"), t.ecran())


class MemeProgramme(unittest.TestCase):
    def test_les_deux_scripts_contiennent_le_meme_oc_recherche(self):
        extraire = lambda f: open(os.path.join(DEPOT, f)).read().split("<<'PYEOF'\n")[1].split("\nPYEOF\n")[0]
        self.assertEqual(extraire("claude_desktop_opencode.sh"), extraire("opencode_chrome.sh"))
        extraire = lambda f: open(os.path.join(DEPOT, f)).read().split("# OpenCode : conversations persistantes")[1].split("# --- lancement en arriere")[0]
        self.assertEqual(extraire("claude_desktop_opencode.sh"), extraire("opencode_chrome.sh"))


for _script in SCRIPTS:
    _nom = "Test_" + _script.removesuffix(".sh")
    globals()[_nom] = type(_nom, (Commun, unittest.TestCase), {"script": _script})
    globals()[_nom + "_deux_services"] = type(_nom + "_deux_services", (DeuxServices, unittest.TestCase), {"script": _script})


if __name__ == "__main__":
    if os.geteuid() != 0 or os.path.exists(MAISON):
        sys.exit(f"Refus : il faut être root, dans un conteneur jetable où {MAISON} n'existe pas.")
    if not os.path.exists(OPENCODE) or not os.path.exists(MINIO):
        sys.exit("Indique les programmes OpenCode et MinIO : OPENCODE=/chemin/opencode MINIO=/chemin/minio")
    os.makedirs(BANC, exist_ok=True)
    if subprocess.run(["id", "onyxia"], capture_output=True).returncode:
        subprocess.run(["useradd", "-M", "-d", MAISON, "-g", "users", "-s", "/bin/bash", "onyxia"], check=True)
    with open("/usr/local/bin/opencode", "w") as f: f.write(f'#!/bin/sh\nexec "{OPENCODE}" "$@"\n')
    os.chmod("/usr/local/bin/opencode", 0o755)
    serveur = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), FauxModele)
    threading.Thread(target=serveur.serve_forever, daemon=True).start()
    try: unittest.main(verbosity=2, warnings="ignore")
    finally:
        shutil.rmtree(BANC, ignore_errors=True); shutil.rmtree(MAISON, ignore_errors=True)
        for f in ("opencode", "oc-recherche", "oc-conversations"):
            if os.path.lexists(f"/usr/local/bin/{f}"): os.remove(f"/usr/local/bin/{f}")
