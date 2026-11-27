# DevOps & Nginx Production Runbook

A quick-reference deployment and incident-response handbook for full-stack engineers running Node.js or PHP (Laravel) apps behind Nginx on Ubuntu.

**Covers:**

- Production Linux server setup (hardening, firewall, runtimes, deploy keys)
- Nginx reverse proxy configuration (Node.js and PHP-FPM)
- SSL/TLS hardening and HTTP→HTTPS redirects
- Incident troubleshooting playbook (502, 504, 403, 413, 429)

## Quick Start

| Need | Go to |
|------|-------|
| Deploy a new Ubuntu VPS end to end | [docs/01-server-deployment-checklist.md](docs/01-server-deployment-checklist.md) |
| Site is down / returning HTTP errors | [docs/02-nginx-troubleshooting-runbook.md](docs/02-nginx-troubleshooting-runbook.md) |
| Proxy a Node/NestJS/Next.js app (port 3000) | [configs/reverse-proxy-node.conf](configs/reverse-proxy-node.conf) |
| Serve Laravel via PHP-FPM | [configs/laravel-php-fpm.conf](configs/laravel-php-fpm.conf) |
| Drop IP scans + force HTTPS | [configs/ssl-redirect-catchall.conf](configs/ssl-redirect-catchall.conf) |
| Practice safely in a local container | [scripts/docker-nginx-lab.sh](scripts/docker-nginx-lab.sh) |

## Repository Layout

```
.
├── README.md
├── docs/
│   ├── 01-server-deployment-checklist.md
│   └── 02-nginx-troubleshooting-runbook.md
├── configs/
│   ├── reverse-proxy-node.conf
│   ├── laravel-php-fpm.conf
│   └── ssl-redirect-catchall.conf
└── scripts/
    └── docker-nginx-lab.sh
```

## Golden Rule for Production Incidents

1. **DB backup / snapshot first.** Nothing else is reversible without it.
2. **Read the logs.** `sudo tail -n 100 /var/log/nginx/error.log` and the application logs (`pm2 logs`, `journalctl -u php8.3-fpm`, `storage/logs/laravel.log`).
3. **Back up config before editing.** `sudo cp -a /etc/nginx /etc/nginx.bak.$(date +%F-%H%M)`
4. **Test, then reload.** `sudo nginx -t && sudo systemctl reload nginx`

> Never `restart` Nginx when `reload` will do: reload keeps existing connections alive and refuses to apply a broken config.

## Conventions

- Placeholders: `example.com`, `/var/www/project`, `deploy` user. Replace before use.
- PHP version is shown as `8.3`; adjust to what is installed (`php -v`).
- Configs are templates: copy to `/etc/nginx/sites-available/`, never edit in place on the server without a backup.
