# Installation & Update auf dem Webserver

Diese Anleitung beschreibt, wie der Webshop auf dem Linux-Webserver installiert,
aktualisiert und überprüft wird – automatisch per Skript oder manuell Schritt für Schritt.

---

## 0. Wie der Webshop aufgebaut ist (wichtig zum Verständnis)

Der Webshop besteht aus **zwei getrennten Teilen**, die beide laufen müssen:

```
 Browser ──► Apache (Port 80)
               ├── /             → Dateien aus /var/www/dualsweets/dist    (Frontend)
               └── /api, /health → Proxy auf 127.0.0.1:3001                (Backend)
                                          │
                            Node.js-Backend (pm2-Prozess "erp2robot")
                                          │
                                          ▼
                            iDempiere REST API (IDEMPIERE_BASE_URL)
```

| Teil | Wo | Läuft über |
|---|---|---|
| Frontend (Weboberfläche) | `/var/www/dualsweets/dist` | Apache, Port 80 |
| Backend (API) | `/var/www/dualsweets/server` | pm2, Port 3001 (aus `.env`) |
| Konfiguration | `/var/www/dualsweets/.env` | wird vom Backend gelesen |

> **„Cannot GET /“ auf `http://localhost:3001` ist KEIN Fehler.**
> Port 3001 ist nur die API. Dort gibt es keine Seite für `/`. Die Meldung zeigt sogar,
> dass das Backend läuft. Den Shop öffnet man über Apache: **`http://localhost/`** (ohne Port).
> Ob das Backend läuft, prüft man mit `http://localhost:3001/health` → `{"ok":true}`.
>
> Die Konsolenmeldung zu `.well-known/appspecific/com.chrome.devtools.json` / Content Security
> Policy stammt nur von den Chrome-DevTools und kann ignoriert werden.

**Richtiger Ordner:** `/var/www/dualsweets`. Ordner wie `/var/www/dhbw-shop` stammen aus der
Entwicklungszeit und werden nicht benötigt.

---

## 1. Voraussetzungen (einmalig)

```bash
node --version    # mindestens v18
npm --version
git --version
pm2 --version     # falls fehlt: sudo npm install -g pm2
apache2 -v        # Apache 2.4
```

Falls Node.js fehlt oder zu alt ist (Ubuntu/Debian):

```bash
curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
sudo apt-get install -y nodejs
```

---

## 2. Automatisch: Installationsskript

Das Skript `install.sh` liegt im Repository. Es **überschreibt die `.env` nicht**, sondern
sichert sie vorher nach `~/erp2robot-backups/`.

> Das Skript als **normaler Benutzer** starten, **nicht mit `sudo`**. Wo Root-Rechte nötig sind
> (Apache, Autostart, Ordnerrechte), fragt es selbst nach dem Passwort.

### Erst prüfen (ändert nichts)

```bash
cd /var/www/dualsweets
bash install.sh --diagnose
```

Falls `install.sh` dort noch nicht existiert (alter Stand), einmal direkt herunterladen:

```bash
curl -fsSL https://raw.githubusercontent.com/Nico43D/DHBW-ERP2Robot/webpage/install.sh -o ~/install.sh
bash ~/install.sh --diagnose
```

Die Diagnose zeigt u.a.:
- ob mehrere Backend-Prozesse laufen (z.B. einer aus `dhbw-shop`, einer aus `dualsweets`),
- ob ein zweiter pm2 (z.B. von `root`) läuft,
- ob die `.env` plausibel ist (ohne Passwörter anzuzeigen),
- ob iDempiere vom Webserver aus erreichbar ist,
- ob Apache auf den richtigen Ordner und Port zeigt.

Die Ausgabe enthält keine Passwörter und kann zur Fehlersuche komplett per Mail weitergeleitet werden.

### Installieren / Aktualisieren

```bash
bash install.sh            # bzw. bash ~/install.sh
```

Das Skript macht:
1. Programme prüfen (Node ≥ 18, git, npm, pm2 – pm2 wird bei Bedarf installiert)
2. `.env` sichern
3. Code von GitHub holen (`git pull` bzw. frisch klonen – ein alter, nicht-git Ordner wird nach `/var/www/dualsweets.alt-<datum>` verschoben)
4. `npm ci` und `npm run build` (erzeugt `dist/`)
5. **Alle alten Webshop-Prozesse in pm2 entfernen** und genau einen neuen Prozess `erp2robot` starten, `pm2 save`
6. Autostart nach Server-Neustart einrichten (`pm2 startup`)
7. Apache-Site `dualsweets` anlegen/aktivieren, falls nötig (fragt vorher)
8. Abschließend alles testen (Backend, iDempiere, Apache)

Optionen: `--dir <pfad>`, `--branch <name>`, `--name <pm2-name>`, `--yes` (keine Rückfragen), `--help`.

---

## 3. Manuell: Neuinstallation Schritt für Schritt

### 3.1 Alte Prozesse aufräumen

pm2 hat **pro Benutzer eine eigene Prozessliste**. Wer den Server einmal mit `sudo pm2 ...`
und einmal mit `pm2 ...` gestartet hat, hat zwei getrennte Listen. Nach einem Neustart werden
dann beide wiederhergestellt, eventuell mit altem Ordner und alter `.env`. Deshalb beide prüfen:

```bash
pm2 list          # Prozesse des eigenen Benutzers
sudo pm2 list     # Prozesse von root
```

Alle Webshop-Einträge (z.B. `erp2robot`, `duale-api`, `index`, alles mit `dhbw-shop` oder
`dualsweets`) entfernen. Details zu einem Eintrag zeigt `pm2 describe <id>` (Zeile `exec cwd`):

```bash
pm2 delete <id>          # für jeden Webshop-Eintrag
pm2 save --force

sudo pm2 delete <id>     # falls auch bei root etwas lief
sudo pm2 save --force
```

Prüfen, dass Port 3001 jetzt frei ist (keine Ausgabe = frei):

```bash
sudo ss -ltnp | grep ':3001'
```

### 3.2 Code holen

```bash
# .env sichern
mkdir -p ~/erp2robot-backups
cp /var/www/dualsweets/.env ~/erp2robot-backups/env-$(date +%F)

# alten Ordner zur Seite legen und neu klonen
sudo mv /var/www/dualsweets /var/www/dualsweets.alt-$(date +%F)
sudo mkdir -p /var/www/dualsweets
sudo chown "$USER":"$USER" /var/www/dualsweets
git clone --branch webpage https://github.com/Nico43D/DHBW-ERP2Robot.git /var/www/dualsweets

# .env zurückkopieren
cp ~/erp2robot-backups/env-$(date +%F) /var/www/dualsweets/.env
```

*Alternativ, wenn der Ordner schon ein Git-Checkout ist:*
`cd /var/www/dualsweets && git fetch && git reset --hard origin/webpage` (die `.env` bleibt dabei erhalten).

### 3.3 `.env` kontrollieren

```bash
nano /var/www/dualsweets/.env
```

Pflichtwerte:

```bash
IDEMPIERE_BASE_URL=http://<IP-von-iDempiere>:8080/api/v1   # neue IP, OHNE "/" am Ende
IDEMPIERE_USER=GardenAdmin
IDEMPIERE_PASSWORD=<passwort>
JWT_SECRET=<zufälliger Text, min. 32 Zeichen>              # erzeugen: openssl rand -hex 32
```

Hinweise:
- `PORT` nur setzen, wenn nicht 3001. **Der Port muss mit der Apache-Konfiguration (ProxyPass) übereinstimmen.**
- Wurde die Datei unter Windows bearbeitet, Zeilenenden korrigieren: `sed -i 's/\r$//' /var/www/dualsweets/.env`

### 3.4 Bauen

```bash
cd /var/www/dualsweets
npm ci
npm run build          # erzeugt /var/www/dualsweets/dist
```

### 3.5 Backend mit pm2 starten

```bash
cd /var/www/dualsweets
pm2 start server/index.js --name erp2robot --cwd /var/www/dualsweets --time
pm2 save

# Autostart nach Neustart (einmalig) – der Befehl gibt eine sudo-Zeile aus, diese ausführen:
pm2 startup systemd
pm2 save
```

Test:

```bash
curl http://localhost:3001/health        # → {"ok":true}
curl http://localhost:3001/api/catalog   # → JSON mit Produkten (= iDempiere-Verbindung OK)
```

### 3.6 Apache einrichten

Datei `/etc/apache2/sites-available/dualsweets.conf`:

```apache
<VirtualHost *:80>
    DocumentRoot /var/www/dualsweets/dist

    <Directory /var/www/dualsweets/dist>
        Require all granted
        FallbackResource /index.html
    </Directory>

    ProxyPreserveHost On
    ProxyPass /api http://127.0.0.1:3001/api
    ProxyPassReverse /api http://127.0.0.1:3001/api
    ProxyPass /health http://127.0.0.1:3001/health
    ProxyPassReverse /health http://127.0.0.1:3001/health
</VirtualHost>
```

Aktivieren:

```bash
sudo a2enmod proxy proxy_http rewrite
sudo a2ensite dualsweets
sudo a2dissite 000-default            # falls aktiv, sonst hat die Standardseite Vorrang
grep -rn "dhbw-shop" /etc/apache2/sites-enabled/   # darf nichts mehr finden
sudo apache2ctl configtest
sudo systemctl reload apache2
```

### 3.7 Testen

```bash
curl -s http://localhost/ | grep -o '<div id="root">'   # Frontend über Apache
curl http://localhost/api/catalog                        # Frontend → Backend → iDempiere
```

Im Browser: **`http://localhost/`** bzw. `http://<IP-des-Webservers>/`.

---

## 4. Update später (Kurzfassung)

```bash
cd /var/www/dualsweets
bash install.sh
```

oder manuell:

```bash
cd /var/www/dualsweets
git fetch && git reset --hard origin/webpage
npm ci && npm run build
pm2 restart erp2robot
```

Nach einer Änderung an der `.env` reicht: `pm2 restart erp2robot`.

---

## 5. Fehlersuche

| Symptom | Ursache / Lösung |
|---|---|
| `Cannot GET /` auf `:3001` | Normal, das ist die API. Den Shop über Apache öffnen: `http://localhost/` |
| `http://localhost/` zeigt Apache-Standardseite | `000-default` deaktivieren bzw. `dualsweets`-Site aktivieren (3.6) |
| Shop lädt, aber keine Produkte / Login geht nicht | `curl http://localhost:3001/api/catalog` prüfen; Log: `pm2 logs erp2robot --lines 50` |
| `/api/...` → 502/503 im Browser | Backend läuft nicht oder Port in `.env` ≠ Port in Apache-ProxyPass |
| Änderung in `.env` wirkt nicht | Es läuft ein Prozess aus einem anderen Ordner oder unter root → `pm2 list` **und** `sudo pm2 list` (3.1) |
| Nach Neustart wieder alter Stand | Alter Eintrag in pm2-Speicher → aufräumen (3.1), dann `pm2 save --force` |
| `EADDRINUSE` im pm2-Log | Port belegt (meist zweites Backend): `sudo ss -ltnp \| grep 3001` |
| iDempiere nicht erreichbar | `curl -X POST http://<IP>:8080/api/v1/auth/tokens` vom Webserver aus testen; IP/Firewall prüfen |

Nützliche Befehle:

```bash
pm2 status
pm2 logs erp2robot --lines 100
pm2 describe erp2robot        # zeigt Ordner (exec cwd) und Skriptpfad
bash install.sh --diagnose
```
