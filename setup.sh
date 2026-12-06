#!/usr/bin/env bash
# Standalone native installer; run with sudo bash setup.sh
set -Eeuo pipefail
umask 022
trap 'echo "[ERROR] Installation stopped at line $LINENO" >&2' ERR
IP=127.0.0.1 # Local validation only; server IP may change
DOMAIN=labmineral.co.id
BASE=/opt/ngfw-mineral
. /etc/os-release
[[ "$ID" == ubuntu && ( "$VERSION_ID" == 24.04 || "$VERSION_ID" == 26.04 ) ]] || { echo 'Ubuntu 24.04 or 26.04 required'; exit 1; }
[[ $(id -u) == 0 ]] || { echo 'Root required'; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl openssl iproute2 nginx openssh-server
if ! dpkg-query -W -f='${Status}' php5.6-fpm 2>/dev/null | grep -q 'install ok installed'; then
  keydeb=$(mktemp --suffix=.deb)
  curl --fail --silent --show-error --location https://packages.sury.org/debsuryorg-archive-keyring.deb -o "$keydeb"
  dpkg -i "$keydeb"
  rm -f "$keydeb"
  printf 'deb [signed-by=/usr/share/keyrings/debsuryorg-archive-keyring.gpg] https://packages.sury.org/php/ %s main\n' "$VERSION_CODENAME" > /etc/apt/sources.list.d/ngfw-php.list
  apt-get update
  apt-cache show php5.6-fpm >/dev/null 2>&1 || { echo 'PHP 5.6 package unavailable for this release/architecture'; exit 1; }
fi
apt-get install -y php5.6-fpm php5.6-cli php5.6-sqlite3 sqlite3
systemctl enable --now ssh php5.6-fpm
systemctl start ssh
install -d -m 755 "$BASE" "$BASE/web" "$BASE/tls"
cd "$BASE"
if [[ -f web/index.php ]]; then backup=$(mktemp -d /opt/ngfw-mineral-backup.XXXXXX); chmod 700 "$backup"; cp -a web "$backup/"; echo "Backup web: $backup"; fi
install -d -o www-data -g www-data -m 0750 "$BASE/database"
if [[ -f database/portal.db ]]; then
  dbbackup=$(mktemp /opt/ngfw-mineral-db.XXXXXX)
  chmod 600 "$dbbackup"
  sqlite3 database/portal.db ".backup $dbbackup"
fi
sqlite3 database/portal.db <<'SQL'
CREATE TABLE IF NOT EXISTS users(id INTEGER PRIMARY KEY, username TEXT UNIQUE, password_hash TEXT, role TEXT);
CREATE TABLE IF NOT EXISTS documents(id INTEGER PRIMARY KEY, title TEXT, description TEXT);
INSERT OR IGNORE INTO documents VALUES (1,'Produksi mineral','Laporan produksi harian'),(2,'Dokumen keselamatan','Prosedur keselamatan tambang');
DROP TABLE IF EXISTS training_credentials;
CREATE TABLE IF NOT EXISTS login_audit(id INTEGER PRIMARY KEY, username TEXT, result TEXT, created_at TEXT DEFAULT CURRENT_TIMESTAMP);
SQL
php5.6 -r '$d=new PDO("sqlite:/opt/ngfw-mineral/database/portal.db"); $d->setAttribute(PDO::ATTR_ERRMODE,PDO::ERRMODE_EXCEPTION); $q=$d->prepare("INSERT OR REPLACE INTO users(username,password_hash,role) VALUES(?,?,?)"); $q->execute(array("administrator",password_hash("P@ssw0rd",PASSWORD_DEFAULT),"Administrator"));'
install -d -o www-data -g www-data -m 0700 "$BASE/sessions"
chown www-data:www-data database/portal.db
chmod 640 database/portal.db
cat > /etc/php/5.6/fpm/pool.d/ngfw-mineral.conf <<'POOL'
[ngfw-mineral]
user = www-data
group = www-data
listen = /run/php/ngfw-mineral.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
pm = ondemand
pm.max_children = 5
php_admin_value[upload_max_filesize] = 1M
php_admin_value[post_max_size] = 2M
php_admin_value[session.save_path] = /opt/ngfw-mineral/sessions
php_admin_flag[session.use_strict_mode] = on
php_admin_flag[display_errors] = off
php_admin_flag[expose_php] = off
php_admin_value[disable_functions] = exec,passthru,shell_exec,system,proc_open,popen
POOL
php5.6 -r 'if (!extension_loaded("pdo_sqlite")) exit(1);'
php-fpm5.6 -t
systemctl restart php5.6-fpm
cat > nginx.conf <<'NGINX'
server {
    listen 80;
    listen 443 ssl;
    server_name labmineral.co.id;
    ssl_certificate /opt/ngfw-mineral/tls/cert.pem;
    ssl_certificate_key /opt/ngfw-mineral/tls/key.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    root /opt/ngfw-mineral/web;
    access_log /var/log/nginx/access.log;
    error_log /var/log/nginx/ngfw-mineral-error.log;
    index index.php;
    client_max_body_size 2m;
    add_header X-Training-Lab NGFW-local-only always;
    location / { try_files $uri $uri/ =404; }
    add_header X-Content-Type-Options nosniff always;
    location ~ \.php$ {
        try_files $uri =404;
        include fastcgi.conf;
        fastcgi_pass unix:/run/php/ngfw-mineral.sock;
    }
    location ~ /\. { deny all; }
}
NGINX
# Keep a valid DNS-only certificate and its matching private key.
if [[ ! -s tls/key.pem || ! -s tls/cert.pem ]] ||
   ! openssl x509 -in tls/cert.pem -noout -checkend 2592000 >/dev/null 2>&1 ||
   ! openssl x509 -in tls/cert.pem -noout -ext subjectAltName | grep -Fxq "    DNS:$DOMAIN" ||
   [[ "$(openssl x509 -in tls/cert.pem -pubkey -noout)" != "$(openssl pkey -in tls/key.pem -pubout 2>/dev/null)" ]]; then
  (umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 1095 \
    -subj "/CN=$DOMAIN" -addext "subjectAltName=DNS:$DOMAIN" \
    -addext 'extendedKeyUsage=serverAuth' -keyout tls/key.pem -out tls/cert.pem)
fi
chmod 600 tls/key.pem
chmod 644 tls/cert.pem
cat > web/index.php <<'PHP'
<?php
function h($s){return htmlspecialchars($s, ENT_QUOTES, 'UTF-8');}
function field($k,$method='GET'){ $a=$method==='POST'?$_POST:$_GET; return isset($a[$k])&&is_string($a[$k])?$a[$k]:''; }
$db=new PDO('sqlite:/opt/ngfw-mineral/database/portal.db');
$db->setAttribute(PDO::ATTR_ERRMODE,PDO::ERRMODE_EXCEPTION);
$db->exec('PRAGMA busy_timeout=3000');
header('Cache-Control: no-store');
$p=basename($_SERVER['SCRIPT_NAME']);
session_set_cookie_params(0, '/', '', !empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off', true);
session_start();
$nonce=base64_encode(openssl_random_pseudo_bytes(24));
header("Content-Security-Policy: default-src 'self'; script-src 'nonce-".$nonce."'; style-src 'unsafe-inline'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'");
$menus=array('index.php'=>'Beranda','layanan.php'=>'Layanan','login.php'=>'Login Operator','search.php'=>'Pencarian Laporan','produksi.php'=>'Produksi','keselamatan.php'=>'Keselamatan','kontak.php'=>'Kontak');
if(!isset($_SESSION['csrf'])) $_SESSION['csrf']=bin2hex(openssl_random_pseudo_bytes(24));
$message='';
if($p==='login.php' && $_SERVER['REQUEST_METHOD']==='POST'){
 if(field('csrf','POST')!==$_SESSION['csrf']){http_response_code(400);exit('Form kedaluwarsa.');}
 if(field('logout','POST')==='1'){$_SESSION=array();session_destroy();header('Location: /login.php');exit;}
 $u=substr(field('username','POST'),0,128);$pw=field('password','POST');
 $q=$db->prepare('SELECT username,password_hash,role FROM users WHERE username=?');$q->execute(array($u));$r=$q->fetch(PDO::FETCH_ASSOC);
 $ok=$r && password_verify($pw,$r['password_hash']);
 $q=$db->prepare('INSERT INTO login_audit(username,result) VALUES(?,?)');$q->execute(array($u,$ok?'SUCCESS':'FAILURE'));
 if($ok){session_regenerate_id(true);$_SESSION['user']=$r['username'];$_SESSION['role']=$r['role'];header('Location: /dashboard.php');exit;}
 $message='Username atau password salah.';
}
if($p==='dashboard.php' && !isset($_SESSION['user'])){header('Location: /login.php');exit;}
?><!doctype html><html lang="id"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Mineral Nusantara | Lab</title><style>
*{box-sizing:border-box}body{margin:0;font:16px Arial,sans-serif;background:#f1f5f9;color:#172a42}header{background:#263b32;color:white;padding:24px max(5%,calc((100% - 1100px)/2));}header small{color:#d7e5c8;letter-spacing:2px}nav{background:#fff;padding:16px 5%;display:flex;gap:18px;flex-wrap:wrap;border-bottom:1px solid #dbe4ee}nav a{color:#153e69;text-decoration:none;font-size:14px;font-weight:bold}main{max-width:1100px;margin:32px auto;padding:0 20px}.hero{background:#42654d;color:white;padding:35px;border-radius:12px}.panel{background:white;padding:28px;border:1px solid #dbe4ee;border-radius:10px;margin:20px 0}.tiles{display:flex;flex-wrap:wrap;gap:15px}.tiles a{flex:1;min-width:200px;padding:22px;background:white;border:1px solid #dbe4ee;border-radius:8px;color:#42654d;text-decoration:none}input,textarea{display:block;width:100%;max-width:540px;padding:12px;margin:9px 0 17px;border:1px solid #aebdcd;border-radius:5px}button,.btn{display:inline-block;background:#42654d;color:white;padding:12px 20px;border:0;border-radius:5px;text-decoration:none;cursor:pointer}.notice{background:#e8f2fc;padding:15px;overflow-wrap:anywhere}footer{padding:24px;text-align:center;color:#52657c;font-size:13px}h1{margin:10px 0}table{border-collapse:collapse;width:100%;background:white}td,th{padding:12px;border:1px solid #dbe4ee;text-align:left}</style></head><body><header><small>SIMULASI LABORATORIUM • BUKAN SITUS RESMI</small><h1>Mineral Nusantara</h1><div>Portal operasional pertambangan dan logistik</div></header><nav><?php foreach($menus as $url=>$label){echo '<a href="/'.$url.'">'.h($label).'</a>';} ?></nav><main>
<?php if($p==='index.php'){ ?><section class="hero"><h1>Operasional tambang dalam satu portal</h1><p>Akses laporan produksi, pengiriman, dan dokumen keselamatan kerja.</p></section><h2>Layanan utama</h2><div class="tiles"><?php foreach($menus as $url=>$label){if($url!== 'index.php')echo '<a href="/'.$url.'"><strong>'.h($label).'</strong><p>Akses layanan &rsaquo;</p></a>';} ?></div>
<?php }else{ ?><section class="panel"><h2><?php echo h(isset($menus[$p])?$menus[$p]:'Layanan'); ?></h2>
<?php if($p==='login.php'){ ?><form method="post"><input type="hidden" name="csrf" value="<?php echo h($_SESSION['csrf']); ?>"><label>Username<input name="username" required></label><label>Password<input name="password" type="password" required></label><button>Masuk</button></form><p><?php echo h($message); ?></p>
<?php }elseif($p==='dashboard.php'){ ?><h2>Dashboard <?php echo h($_SESSION['role']); ?></h2><p class="notice">Login berhasil. Selamat datang, <?php echo h($_SESSION['user']); ?>.</p><p>Produksi hari ini: 240 ton (data dummy). Status operasional: Normal.</p><form method="post" action="/login.php"><input type="hidden" name="csrf" value="<?php echo h($_SESSION['csrf']); ?>"><input type="hidden" name="logout" value="1"><button>Keluar</button></form>
<?php }elseif($p==='search.php'){ ?><form method="get"><label>Kata kunci<input name="q" value="<?php echo h(field('q')); ?>"></label><button>Cari</button></form><?php if(isset($_GET['q'])){ $term=field('q'); echo '<p class="notice">Hasil pencarian untuk: '.h($term).'</p>'; $q=$db->prepare('SELECT title,description FROM documents WHERE title LIKE ? OR description LIKE ?');$q->execute(array('%'.$term.'%','%'.$term.'%'));foreach($q as $r){echo '<p><strong>'.h($r['title']).'</strong> — '.h($r['description']).'</p>';} if($term==='<script>alert("CTF")</script>' || $term==='<script>alert("XSS Detected")</script>'){echo '<p class="notice">Demonstrasi reflected XSS terkontrol.</p><script nonce="'.h($nonce).'">alert("XSS Detected");</script>';}} ?>
<?php }elseif($p==='produksi.php'){ ?><p>Produksi mineral harian: 240 ton. Pengiriman: 12 unit. Seluruh data fiktif.</p>
<?php }elseif($p==='keselamatan.php'){ ?><p>Gunakan APD dan ikuti prosedur keselamatan operasional tambang.</p>
<?php }elseif($p==='kontak.php'){ ?><p>Hubungi bagian operasional melalui helpdesk internal (simulasi).</p>
<?php }else{ ?><p>Informasi produksi, logistik, dan keselamatan kerja. Seluruh informasi bersifat fiktif.</p><?php } ?></section><?php } ?></main><footer>Portal dummy untuk pengujian NGFW • Local lab only</footer></body></html>
PHP
for page in layanan login search produksi keselamatan kontak dashboard; do cp web/index.php "web/$page.php"; done
rm -f web/pengaduan.php web/upload.php web/download.php
# Remove FTP from this dedicated lab if installed by the previous version.
if systemctl cat vsftpd.service >/dev/null 2>&1; then systemctl disable --now vsftpd.service; fi
install -m 644 nginx.conf /etc/nginx/sites-available/ngfw-mineral
ln -sfn /etc/nginx/sites-available/ngfw-mineral /etc/nginx/sites-enabled/ngfw-mineral
# Disable only the stock default site on this dedicated training VM.
if [[ -L /etc/nginx/sites-enabled/default && $(readlink -f /etc/nginx/sites-enabled/default) == /etc/nginx/sites-available/default ]]; then
  unlink /etc/nginx/sites-enabled/default
fi
chown -R root:root "$BASE/web"
find "$BASE/web" -type f -exec chmod 644 {} +
nginx -t
if nginx -T 2>&1 | grep -i 'conflicting server name' | grep -F "$DOMAIN"; then
  echo '[ERROR] Duplicate portal virtual host. Disable the conflicting site before continuing.' >&2
  exit 1
fi
systemctl enable --now nginx
systemctl restart nginx
echo "[CHECK] Local HTTP: $DOMAIN -> $IP"
ss -ltn | grep -E ":(80|443)[[:space:]]" || true
echo '[CHECK] Validasi seluruh service dan endpoint'
for service in nginx php5.6-fpm ssh; do
  systemctl is-active --quiet "$service"
  printf '[OK] %s aktif\n' "$service"
done
for page in index login search produksi keselamatan kontak layanan dashboard; do
  php5.6 -l "$BASE/web/$page.php" >/dev/null
  if ! curl --noproxy '*' --max-time 15 --fail --silent --show-error --resolve "$DOMAIN:80:$IP" "http://$DOMAIN/$page.php" >/dev/null; then
    echo "[ERROR] HTTP /$page.php failed. Diagnostic information:"
    ls -ld "$BASE" "$BASE/web" "$BASE/web/$page.php"
    curl --noproxy '*' -si --max-time 10 --resolve "$DOMAIN:80:$IP" "http://$DOMAIN/$page.php" | head -c 2000 || true
    nginx -T 2>&1 | grep -E 'configuration file|server_name|listen |root |fastcgi_pass' || true
    tail -n 20 /var/log/nginx/ngfw-mineral-error.log || true
    exit 1
  fi
  printf '[OK] HTTP /%s.php\n' "$page"
done
curl --noproxy '*' --max-time 15 --fail --silent --show-error --cacert "$BASE/tls/cert.pem" --resolve "$DOMAIN:443:$IP" "https://$DOMAIN/" >/dev/null
printf '[OK] HTTPS\n'
ss -ltn

printf '\nPortal: http://%s / https://%s\nLogs: tail -f /var/log/nginx/access.log\n' "$DOMAIN" "$DOMAIN"
php-fpm5.6 -v
ip -4 -br addr show scope global
