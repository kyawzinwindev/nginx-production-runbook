# 01 – Server Deployment Checklist (Ubuntu VPS)

Target: Ubuntu 22.04/24.04 LTS, fresh VPS, root access. Run top to bottom; each step has a verification.

- [ ] 1. Harden the server and firewall
- [ ] 2. Install runtimes
- [ ] 3. SSH deploy key and clone
- [ ] 4. Environment and permissions
- [ ] 5. Nginx site enablement
- [ ] 6. DNS and SSL

---

## 1. Server Hardening & UFW Firewall

```bash
apt update && apt -y upgrade
adduser deploy
usermod -aG sudo deploy
rsync --archive --chown=deploy:deploy ~/.ssh /home/deploy
```

**Test login as `deploy` from a second terminal before continuing**, then disable root and password login:

```bash
sudo sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
sudo sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sudo sshd -t && sudo systemctl reload ssh
```

> Ubuntu cloud images may override these in `/etc/ssh/sshd_config.d/*.conf`. Check with `sudo sshd -T | grep -Ei 'permitrootlogin|passwordauthentication'`.

Firewall (allow SSH **before** enabling):

```bash
sudo apt -y install ufw fail2ban unattended-upgrades
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw enable
```

| Port | Purpose |
|------|---------|
| 22 | SSH |
| 80 | HTTP (redirect + ACME challenge) |
| 443 | HTTPS |

**Verify:**

```bash
sudo ufw status verbose        # only 22, 80, 443 allowed
sudo systemctl is-active fail2ban
```

> Do not open 3000, 3306, 5432 or 6379. Apps and databases listen on localhost only.

---

## 2. Runtime Setup

### Node.js + PM2

```bash
curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
sudo apt -y install nodejs nginx
sudo npm install -g pm2
```

```bash
node -v && npm -v && pm2 -v && nginx -v
```

### PHP-FPM + Composer

```bash
sudo apt -y install php-fpm php-cli php-mysql php-mbstring php-xml php-curl php-zip php-bcmath php-gd unzip
curl -sS https://getcomposer.org/installer -o /tmp/composer-setup.php
sudo php /tmp/composer-setup.php --install-dir=/usr/local/bin --filename=composer
```

```bash
php -v && composer --version
systemctl list-units 'php*-fpm*' --no-pager
ls /run/php/                     # note the socket name, e.g. php8.3-fpm.sock
```

---

## 3. SSH Deploy Keys & Clone

Use a read-only per-repo deploy key, not a personal key.

```bash
ssh-keygen -t ed25519 -C "deploy@$(hostname)" -f ~/.ssh/project_deploy -N ""
cat ~/.ssh/project_deploy.pub
```

Add the public key in the repo settings (GitHub: **Settings → Deploy keys**, leave write access off). Then:

```bash
cat >> ~/.ssh/config <<'EOF'
Host github-project
  HostName github.com
  User git
  IdentityFile ~/.ssh/project_deploy
  IdentitiesOnly yes
EOF
chmod 600 ~/.ssh/config ~/.ssh/project_deploy

ssh -T git@github-project        # expect "successfully authenticated"

sudo mkdir -p /var/www
sudo chown deploy:deploy /var/www
git clone git@github-project:ORG/project.git /var/www/project
```

---

## 4. Environment & Permissions

```bash
cd /var/www/project
cp .env.example .env && nano .env        # production values; never commit .env
chmod 600 .env
```

**Node:**

```bash
npm ci && npm run build
pm2 start npm --name project -- start    # or: pm2 start dist/main.js --name project
pm2 save
pm2 startup systemd -u deploy --hp /home/deploy   # run the printed sudo command
```

**Laravel:**

```bash
composer install --no-dev --optimize-autoloader
php artisan key:generate
php artisan migrate --force
php artisan config:cache && php artisan route:cache && php artisan view:cache
```

**Ownership and modes** (755 directories, 644 files, `www-data` owner):

```bash
sudo chown -R www-data:www-data /var/www/project
sudo find /var/www/project -type d -exec chmod 755 {} \;
sudo find /var/www/project -type f -exec chmod 644 {} \;
# Laravel writable paths
sudo chmod -R ug+rwX /var/www/project/storage /var/www/project/bootstrap/cache
# keep secrets private (www-data must still read .env)
sudo chmod 640 /var/www/project/.env
```

> Node apps run under PM2 as `deploy`; if they write uploads, give that directory to the PM2 user instead of `www-data`.
> Every parent directory up to `/` needs the execute bit (`x`) for `www-data`. Check with `namei -l /var/www/project/public/index.php`.

**Verify:**

```bash
pm2 status                                    # Node: status online
curl -I http://127.0.0.1:3000                 # Node: 200/3xx
sudo -u www-data test -r /var/www/project/public/index.php && echo OK   # Laravel
```

---

## 5. Nginx: sites-available → sites-enabled

```bash
sudo cp configs/reverse-proxy-node.conf /etc/nginx/sites-available/project   # or laravel-php-fpm.conf
sudo nano /etc/nginx/sites-available/project     # set server_name, paths, PHP socket

sudo ln -s /etc/nginx/sites-available/project /etc/nginx/sites-enabled/project
sudo rm -f /etc/nginx/sites-enabled/default      # remove welcome page

sudo nginx -t && sudo systemctl reload nginx
```

Rate-limit `limit_req_zone` lines must live in the `http {}` context. Files in `sites-enabled` are included there, so top-level placement works.

**Verify:**

```bash
ls -l /etc/nginx/sites-enabled/
curl -I -H "Host: example.com" http://127.0.0.1
sudo systemctl enable nginx
```

---

## 6. DNS A-Record & Certbot SSL

1. At your DNS provider create:

| Type | Name | Value | TTL |
|------|------|-------|-----|
| A | `@` | `<server IPv4>` | 300 |
| A | `www` | `<server IPv4>` | 300 |

2. Wait for propagation:

```bash
dig +short example.com A
dig +short www.example.com A
```

3. Issue the certificate:

```bash
sudo apt -y install certbot python3-certbot-nginx
sudo certbot --nginx -d example.com -d www.example.com
```

4. Verify and test renewal:

```bash
sudo certbot certificates
sudo certbot renew --dry-run
systemctl list-timers | grep certbot
curl -I https://example.com
echo | openssl s_client -connect example.com:443 -servername example.com 2>/dev/null | openssl x509 -noout -dates -issuer
```

> Certbot needs port 80 reachable and DNS resolving to this server. Rate limit: 5 duplicate certificates per week. Use `--dry-run` or `--staging` while testing.

---

## Final Go-Live Checklist

| Check | Command | Expected |
|-------|---------|----------|
| Firewall | `sudo ufw status` | Only 22/80/443 |
| Nginx config | `sudo nginx -t` | syntax ok |
| App up | `pm2 status` / `systemctl is-active php8.3-fpm` | online / active |
| HTTPS | `curl -I https://example.com` | 200 |
| HTTP redirect | `curl -I http://example.com` | 301 → https |
| Renewal | `sudo certbot renew --dry-run` | success |
| No default site | `ls /etc/nginx/sites-enabled` | no `default` |
