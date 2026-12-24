# Deploying Cattr on your own server

One command builds Cattr as a Docker image on your computer and deploys it to a Linux server, such as a
DigitalOcean droplet. You get Cattr on your own domain with HTTPS, a MySQL database, and a running queue worker,
websockets and scheduled jobs.

```
                 server
Internet ──443──▶ Nginx + certbot ──▶ 127.0.0.1:8080 ──▶ app (Cattr container) ──▶ db (MySQL 8.4 container)
```

If the server has no Nginx, a Caddy container takes Nginx's place and handles HTTPS itself (`PROXY=caddy`).

| File | Purpose |
| --- | --- |
| `deploy.sh` | Run on **your computer**: builds the image, uploads it with `deploy/`, runs the setup on the server |
| `server-setup.sh` | Runs **on the server**: Docker, firewall, secrets, starts Cattr, configures Nginx and the certificate |
| `docker-compose.yml` | The containers: `app`, `db`, and `caddy` (only with `PROXY=caddy`) |
| `nginx/cattr.conf.template` | Nginx site for Cattr, installed as `/etc/nginx/sites-available/cattr-<domain>.conf` |
| `Caddyfile` | HTTPS configuration for the Caddy container (`PROXY=caddy` only) |
| `env.production.example` | Settings template; the server's copy with real secrets is `deploy/.env` |
| `backup.sh` | Database, screenshots and secrets backup |

## What you need

**On your computer:** Docker Desktop (running) and this repository.

**The server:**
- **Ubuntu 22.04/24.04 or Debian 12**, **x86_64**. All regular DigitalOcean droplets qualify.
- At least **1 vCPU and 2 GB RAM** (2 vCPU / 4 GB for 20+ employees) and enough disk for screenshots: about
  1–3 GB per employee per month. A DigitalOcean Volume can be added later if the disk fills up.
- **SSH access as `root`**, or as a user with passwordless `sudo`. Add your SSH key to the droplet, or run
  `ssh-copy-id root@SERVER_IP` once.
- Nginx already installed is fine: Cattr gets its own site file and does not touch your other sites. Ports
  **80 and 443** must be served by that Nginx. Port **8080** on `127.0.0.1` is used by Cattr; set
  `APP_PORT` in `deploy/.env` if it is taken.

**A domain or subdomain** for Cattr, for example `track.example.com`.

## 1. Point the domain to the server

At your DNS provider (or DigitalOcean → Networking → Domains), add an **A record**: `track.example.com` → the
droplet's IPv4 address. Wait until `ping track.example.com` shows that address; certbot needs it to issue the
certificate.

## 2. Open the ports

If the droplet has a DigitalOcean **Cloud Firewall**, allow inbound **TCP 22, 80 and 443**. The server's own
firewall (ufw) is set up by the script.

## 3. Deploy

Start Docker Desktop, then from the repository folder on your computer:

```bash
./deploy/deploy.sh root@SERVER_IP track.example.com you@example.com
```

- `track.example.com`: the domain from step 1
- `you@example.com`: becomes the Cattr administrator login and the Let's Encrypt contact

The first run takes 10–30 minutes, mostly building the image on your computer. At the end it prints:

```
Cattr:            https://track.example.com
Desktop app URL:  https://track.example.com
Admin email:      you@example.com
Admin password:   ...
```

Log in and **change the password** in your profile.

### Without a domain (HTTP only, for testing)

Give the server IP instead of the domain:

```bash
./deploy/deploy.sh root@SERVER_IP SERVER_IP you@example.com
```

Cattr then runs at `http://SERVER_IP`, and the desktop app uses `http://SERVER_IP` as its hostname (with
`http://`, otherwise the app tries HTTPS). Logins and screenshots travel unencrypted, so switch to a domain
before real use:

1. Add the DNS A record (step 1).
2. On the server, in `/opt/cattr/deploy/.env`, set `DOMAIN=track.example.com` and
   `APP_URL=https://track.example.com`.
3. Remove the IP site, `rm /etc/nginx/sites-enabled/cattr-SERVER_IP.conf`, and run
   `bash /opt/cattr/deploy/server-setup.sh`. It creates the Nginx site for the domain and gets the certificate.
4. In the desktop apps, log out and log in again with `https://track.example.com`.

## 4. Connect the desktop app

Install the app from <https://github.com/cattr-app/desktop-application/releases/latest>. As hostname, enter
`https://track.example.com` and log in with the employee's email and password.

On macOS, the app needs **Screen & System Audio Recording** and **Accessibility** in System Settings → Privacy &
Security. Quit and reopen it after granting them.

## Updating and rolling back

After changing the code, deploy again without the domain and email:

```bash
./deploy/deploy.sh root@SERVER_IP
```

This rebuilds the image, uploads it, and restarts Cattr; database migrations run on start. Data, `deploy/.env`
and the Nginx site stay as they are. To go back to the image before the last deployment:

```bash
./deploy/deploy.sh root@SERVER_IP --rollback
```

The rollback switches the code only; database migrations of the newer version stay applied.

## Email

Invitations and password resets need an SMTP account (for example Postmark, Mailgun, Amazon SES or your mail
provider). DigitalOcean blocks outgoing port 25, so use port 587 or 465. On the server, uncomment and fill the
`MAIL_` lines in `/opt/cattr/deploy/.env`, then:

```bash
cd /opt/cattr/deploy && docker compose up -d
```

## Backups

```bash
bash /opt/cattr/deploy/backup.sh
```

This stores the database, the screenshots and `deploy/.env` in `/var/backups/cattr/<date>`, keeping 7. To run it
every night, add this line with `crontab -e` as root:

```
0 3 * * * bash /opt/cattr/deploy/backup.sh >> /var/log/cattr-backup.log 2>&1
```

Copy backups off the server as well (DigitalOcean Spaces, another server, your computer). DigitalOcean's own
droplet backups are a good addition. **Keep a copy of `deploy/.env`**: without its `APP_KEY`, encrypted data in the
database cannot be read.

## Everyday commands (on the server)

```bash
cd /opt/cattr/deploy
docker compose ps                 # status
docker compose logs -f app        # Cattr logs
docker compose restart app        # restart Cattr
docker compose down               # stop Cattr and MySQL (data is kept)
docker compose up -d              # start again
nginx -t && systemctl reload nginx
certbot certificates              # certificate status (renewal is automatic)
```

Never run `docker compose down -v`: `-v` deletes the database and all screenshots.

## Troubleshooting

| Problem | Check |
| --- | --- |
| Setup says HTTPS is not active | DNS A record points to the server? Ports 80/443 open? Then rerun `bash /opt/cattr/deploy/server-setup.sh` on the server |
| `502 Bad Gateway` | Cattr is not running or still starting: `docker compose ps`, `docker compose logs app` |
| `413 Request Entity Too Large` | Another Nginx config with a smaller `client_max_body_size` takes precedence for this domain |
| Desktop app: "Incorrect hostname" | Enter the full `https://track.example.com` |
| Desktop app shows no tasks | The task must be assigned to that user and have status **Open** |
| Dashboard pages show "No data" | Select your projects in the project filter at the top |

## Good to know

- The desktop app's "log in via browser" option fails with a server error in this Cattr version; log in with
  email and password.
- On the first start Cattr registers the installation with its developers (`stats.cattr.app`), sending the
  administrator email, the Cattr version and the installed modules.
- Track only with your employees' knowledge: tell them in writing what is recorded (time, screenshots,
  keyboard/mouse activity). Monitoring rules differ by country.
