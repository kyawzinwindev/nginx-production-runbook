# 02 – Nginx Troubleshooting Runbook

Follow the [Golden Rule](../README.md#golden-rule-for-production-incidents): snapshot DB → read logs → back up config → `nginx -t && systemctl reload nginx`.

## Triage (60 seconds)

```bash
sudo tail -n 100 /var/log/nginx/error.log
sudo tail -n 50  /var/log/nginx/access.log
sudo systemctl status nginx --no-pager
sudo nginx -t
sudo ss -tlnp | grep -E ':80|:443|:3000'
pm2 status; systemctl is-active php8.3-fpm
```

| Symptom | Section | Error-log signature |
|---------|---------|---------------------|
| 502 | [1](#1-502-bad-gateway) | `connect() failed (111: Connection refused)` |
| 504 | [2](#2-504-gateway-timeout) | `upstream timed out (110: Connection timed out)` |
| 403 | [3](#3-403-forbidden) | `open() ... failed (13: Permission denied)` |
| 413 | [4](#4-413-request-entity-too-large) | `client intended to send too large body` |
| 429 | [5](#5-429-too-many-requests) | `limiting requests, excess: ...` |

Back up config before any change:

```bash
sudo cp -a /etc/nginx /etc/nginx.bak.$(date +%F-%H%M)
```

---

## 1. 502 Bad Gateway

**Log signatures**

```
connect() failed (111: Connection refused) while connecting to upstream, client: 1.2.3.4, upstream: "http://127.0.0.1:3000/"
connect() to unix:/run/php/php8.3-fpm.sock failed (2: No such file or directory) while connecting to upstream
connect() to unix:/run/php/php8.3-fpm.sock failed (13: Permission denied) while connecting to upstream
upstream prematurely closed connection while reading response header from upstream
```

**Root causes**

| Cause | Check |
|-------|-------|
| PM2 app crashed / not started | `pm2 status` |
| App listening on a different port or only another interface | `ss -tlnp \| grep node` |
| PHP-FPM stopped | `systemctl status php8.3-fpm` |
| Socket path in Nginx ≠ real socket (PHP version upgrade) | `ls /run/php/` |
| Socket permission (`listen.owner/group` ≠ `www-data`) | `ls -l /run/php/*.sock` |
| App killed by OOM | `dmesg -T \| grep -i 'killed process'` |

**Fix: Node**

```bash
pm2 status
pm2 logs project --lines 100 --nostream
pm2 restart project
curl -I http://127.0.0.1:3000          # must respond before Nginx can
```

If it crash-loops, read the stack trace in `pm2 logs`, usually a missing `.env`, failed build, or DB connection.

**Fix: PHP-FPM**

```bash
sudo systemctl restart php8.3-fpm
sudo journalctl -u php8.3-fpm -n 50 --no-pager
ls /run/php/                           # match fastcgi_pass to this
sudo grep -E '^(listen|listen\.owner|listen\.group)' /etc/php/8.3/fpm/pool.d/www.conf
sudo nginx -t && sudo systemctl reload nginx
```

**Verify:** `curl -I https://example.com` returns non-5xx and no new `connect() failed` lines in `error.log`.

---

## 2. 504 Gateway Timeout

**Log signatures**

```
upstream timed out (110: Connection timed out) while reading response header from upstream, upstream: "http://127.0.0.1:3000/api/report"
```

Backend side, appearing after Nginx gives up and closes the connection:

```
BrokenPipeError: [Errno 32] Broken pipe          # Python
Error: write EPIPE                               # Node.js
```

**Root cause:** the backend did not answer within `proxy_read_timeout` (default 60s). Usually a slow DB query, a lock, an external API call, or an exhausted connection pool. The backend later tries to write to a socket Nginx already closed, hence `EPIPE`.

**Diagnose**

```bash
# Which requests are slow? ($request_time is the last field if you add it to log_format)
sudo awk '$9==504 {print $4, $7}' /var/log/nginx/access.log | tail -20

# Time the endpoint directly, bypassing Nginx
curl -o /dev/null -s -w 'total: %{time_total}s\n' http://127.0.0.1:3000/api/report

# Active / slow DB queries
mysql -e "SHOW FULL PROCESSLIST;"
sudo -u postgres psql -c "SELECT pid, now()-query_start AS dur, state, left(query,80) FROM pg_stat_activity WHERE state<>'idle' ORDER BY dur DESC;"
```

**Fix order:** 1) fix the slow query (index, `EXPLAIN`, pagination), 2) move long jobs to a queue, 3) only then raise the timeout for the specific route.

```nginx
location /api/report {
    proxy_pass http://127.0.0.1:3000;
    proxy_read_timeout 300s;   # only for this slow route
    proxy_send_timeout 300s;
}
```

For PHP-FPM, also raise `fastcgi_read_timeout 300s;` and `max_execution_time` / `request_terminate_timeout` in the FPM pool.

```bash
sudo nginx -t && sudo systemctl reload nginx
```

> Raising global timeouts hides the problem and ties up workers. Keep the default and override per route.

**Verify:** the endpoint completes under the limit; no new `upstream timed out` lines.

---

## 3. 403 Forbidden

**Log signatures**

```
open() "/var/www/project/public/index.html" failed (13: Permission denied), client: 1.2.3.4, request: "GET / HTTP/1.1"
directory index of "/var/www/project/public/" is forbidden
"/var/www/project/public/index.php" is not found (13: Permission denied)
```

**Root causes**

| Cause | Check |
|-------|-------|
| File/dir not readable by `www-data` | `ls -l` |
| A **parent** directory lacks `x` (traverse) | `namei -l <path>` |
| Wrong owner after deploy as root | `stat -c '%U:%G %a' <path>` |
| No `index` file and autoindex off | `ls public/` |
| SELinux/AppArmor (rare on Ubuntu) | `sudo aa-status` |

**Diagnose**

```bash
namei -l /var/www/project/public/index.php
sudo -u www-data cat /var/www/project/public/index.php >/dev/null && echo readable
```

`namei` shows each path component; look for one without `x` for "other" or `www-data`.

**Fix**

```bash
sudo chown -R www-data:www-data /var/www/project
sudo find /var/www/project -type d -exec chmod 755 {} \;
sudo find /var/www/project -type f -exec chmod 644 {} \;
sudo chmod 755 /var/www            # parents must be traversable
```

Home-directory deploys (`/home/deploy/app`) fail because `/home/deploy` is `750` or `700`. Move to `/var/www` rather than opening the home directory.

**Verify:** `curl -I https://example.com/` returns 200 and `namei -l` shows `x` on every component.

---

## 4. 413 Request Entity Too Large

**Log signature**

```
client intended to send too large body: 52428800 bytes, client: 1.2.3.4, request: "POST /upload HTTP/1.1"
```

**Root cause:** body exceeds `client_max_body_size` (default **1M**). The limit must be raised in every layer that enforces one.

| Layer | Setting |
|-------|---------|
| Nginx | `client_max_body_size 20M;` (http, server or location) |
| PHP | `upload_max_filesize = 20M` and `post_max_size = 25M` in `/etc/php/8.3/fpm/php.ini` |
| Multer (Node) | `multer({ limits: { fileSize: 20 * 1024 * 1024 } })` |
| Express body parser | `express.json({ limit: '20mb' })` |
| NestJS | `app.useBodyParser('json', { limit: '20mb' })` / `MulterModule.register({ limits: {...} })` |
| Cloud proxy/CDN in front | Cloudflare free plan caps at 100 MB |

**Fix**

```bash
sudo nano /etc/nginx/sites-available/project     # add: client_max_body_size 20M;
sudo nginx -t && sudo systemctl reload nginx

# PHP
sudo sed -i 's/^upload_max_filesize.*/upload_max_filesize = 20M/; s/^post_max_size.*/post_max_size = 25M/' /etc/php/8.3/fpm/php.ini
sudo systemctl reload php8.3-fpm
```

**Verify**

```bash
head -c 15M /dev/urandom > /tmp/test15.bin
curl -s -o /dev/null -w '%{http_code}\n' -F file=@/tmp/test15.bin https://example.com/upload
php -i | grep -E 'upload_max_filesize|post_max_size'   # CLI value; confirm FPM via phpinfo() if in doubt
```

A 413 from Nginx means the Nginx limit; a 413 with an app-formatted body (JSON/HTML) means the app limit.

---

## 5. 429 Too Many Requests

**Log signature**

```
limiting requests, excess: 20.450 by zone "api", client: 1.2.3.4, server: example.com, request: "POST /api/login HTTP/1.1"
```

(`limiting requests, dry run, ...` appears when `limit_req_dry_run on;`.)

**Root cause:** the client exceeded `rate` plus `burst` in a `limit_req_zone`. Check whether it is abuse, a legitimate spike, or all users sharing one IP (NAT, or Nginx behind a CDN so `$binary_remote_addr` is the proxy IP).

**Diagnose**

```bash
sudo grep 'limiting requests' /var/log/nginx/error.log | awk -F'client: ' '{print $2}' | cut -d, -f1 | sort | uniq -c | sort -rn | head
grep -rn 'limit_req' /etc/nginx/
```

**Tune**

```nginx
# http context
limit_req_zone $binary_remote_addr zone=api:10m rate=10r/s;
limit_req_status 429;                   # default is 503

# location
location /api/ {
    limit_req zone=api burst=20 nodelay;
    proxy_pass http://127.0.0.1:3000;
}
```

| Parameter | Meaning |
|-----------|---------|
| `rate=10r/s` | Sustained rate per key |
| `burst=20` | Extra requests queued above rate |
| `nodelay` | Serve burst immediately instead of pacing; excess beyond burst is rejected |
| `zone=api:10m` | 10 MB holds about 160,000 IPs |

Guidance: set `rate` to normal peak per client, `burst` to 2× rate for page loads, stricter zone for `/login` (e.g. `rate=5r/m burst=5`). Allowlist trusted IPs with `geo` + `map` so their key is empty (empty keys are not limited):

```nginx
geo $limited { default 1; 203.0.113.10 0; }
map $limited $limit_key { 0 ""; 1 $binary_remote_addr; }
limit_req_zone $limit_key zone=api:10m rate=10r/s;
```

Behind Cloudflare/another proxy, restore the real IP first (`set_real_ip_from <proxy range>; real_ip_header CF-Connecting-IP;`).

```bash
sudo nginx -t && sudo systemctl reload nginx
```

**Verify**

```bash
for i in $(seq 1 40); do curl -s -o /dev/null -w '%{http_code} ' https://example.com/api/health; done; echo
```

Expect `200`s then `429`s once burst is exhausted.

---

## Rollback

```bash
sudo rm -rf /etc/nginx && sudo cp -a /etc/nginx.bak.<timestamp> /etc/nginx
sudo nginx -t && sudo systemctl reload nginx
```
