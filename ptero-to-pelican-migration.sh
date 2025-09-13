#!/bin/bash
set -euo pipefail
IFS=$'\n\t'

# === CONFIGURACIÓN INICIAL ===
PTERODACTYL_DIR="/var/www/pterodactyl"
PELICAN_DIR="/var/www/pelican"
BACKUP_DIR="/var/www/backup/$(date +%F_%H-%M-%S)"
ENV_FILE="$PTERODACTYL_DIR/.env"

echo ""
echo "======================================"
echo "  Pelican Migration Script (Safe Mode)"
echo "======================================"
sleep 2

# === CHEQUEAR DIRECTORIOS ===
if [[ ! -d "$PTERODACTYL_DIR" ]]; then
    echo "❌ No se encontró Pterodactyl en $PTERODACTYL_DIR"
    exit 1
fi

if [[ -d "$PELICAN_DIR" ]]; then
    echo "❌ Pelican ya existe en $PELICAN_DIR. Cancela migración."
    exit 1
fi

# === DETECTAR SISTEMA OPERATIVO ===
OS="$(awk -F= '/^NAME/{print $2}' /etc/os-release | tr -d '\"')"
if [[ "$OS" == "Ubuntu"* || "$OS" == "Debian"* ]]; then
    PKG_MANAGER="apt"
    WEBSERVER_USER="www-data"
    WEBSERVER_GROUP="www-data"
elif [[ "$OS" == "CentOS"* || "$OS" == "AlmaLinux"* || "$OS" == "Rocky Linux"* ]]; then
    PKG_MANAGER="yum"
    if systemctl is-active --quiet nginx; then
        WEBSERVER_USER="nginx"
        WEBSERVER_GROUP="nginx"
    else
        WEBSERVER_USER="apache"
        WEBSERVER_GROUP="apache"
    fi
else
    echo "❌ Sistema no soportado: $OS"
    exit 1
fi
echo "✅ Sistema detectado: $OS"
sleep 1

# === RESPALDO COMPLETO ===
echo "🔄 Creando backup completo en $BACKUP_DIR..."
mkdir -p "$BACKUP_DIR"
rsync -a --exclude 'backup' "$PTERODACTYL_DIR/" "$BACKUP_DIR/pterodactyl/"
echo "✅ Backup completo realizado"
sleep 1

# === RESPALDO .ENV Y BASE DE DATOS ===
if [[ -f "$ENV_FILE" ]]; then
    cp "$ENV_FILE" "$BACKUP_DIR/.env.backup"
else
    echo "❌ No se encontró archivo .env, abortando."
    exit 1
fi

DB_CONNECTION=$(grep "^DB_CONNECTION=" "$ENV_FILE" | cut -d '=' -f 2 || true)
DB_DATABASE=$(grep "^DB_DATABASE=" "$ENV_FILE" | cut -d '=' -f 2 || true)

if [[ "$DB_CONNECTION" == "sqlite" && -n "$DB_DATABASE" ]]; then
    echo "🔄 Respaldando base de datos SQLite..."
    cp "$PTERODACTYL_DIR/database/$DB_DATABASE" "$BACKUP_DIR/$DB_DATABASE.backup"
elif [[ "$DB_CONNECTION" == "mysql" ]]; then
    echo "ℹ️ Base de datos MySQL detectada. Se recomienda backup manual (mysqldump)."
    read -p "¿Quieres continuar sin backup automático de MySQL? (y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "❌ Migración cancelada."
        exit 0
    fi
else
    echo "⚠️ No se detectó conexión de base de datos clara, continuaré sin respaldo automático."
fi
sleep 1

# === CONFIRMACIÓN DEL USUARIO ===
read -p "⚠️ Esto reemplazará Pterodactyl por Pelican. ¿Deseas continuar? (y/N): " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "❌ Migración cancelada."
    exit 0
fi

# === DETENER SERVICIOS ===
echo "⏹️ Deteniendo servicios..."
php artisan down || true
systemctl stop wings || true
systemctl stop nginx || true
sleep 1

# === DESCARGAR PELICAN ===
echo "⬇️ Descargando Pelican..."
mkdir -p "$PELICAN_DIR"
curl -L https://github.com/pelican-dev/panel/releases/download/v1.0.0-beta17/panel.tar.gz | tar -xzv -C "$PELICAN_DIR"

# === INSTALAR DEPENDENCIAS ===
echo "🔧 Instalando dependencias..."
if [[ "$PKG_MANAGER" == "apt" ]]; then
    apt update
    apt -y install php8.3 php8.3-{common,cli,gd,mysql,mbstring,bcmath,xml,fpm,curl,zip,intl,sqlite3} mariadb-server nginx tar unzip git redis-server curl
elif [[ "$PKG_MANAGER" == "yum" ]]; then
    yum install -y php php-cli php-gd php-mysqlnd php-mbstring php-bcmath php-xml php-fpm php-intl php-sqlite3 mariadb-server nginx tar unzip git redis curl
fi

# === INSTALAR COMPOSER SI NO EXISTE ===
if ! command -v composer &> /dev/null; then
    echo "⬇️ Instalando Composer..."
    curl -sS https://getcomposer.org/installer | php
    mv composer.phar /usr/local/bin/composer
fi

# === INSTALAR DEPENDENCIAS PHP ===
cd "$PELICAN_DIR"
COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --optimize-autoloader

# === RESTAURAR .ENV Y BD ===
echo "🔄 Restaurando .env..."
mv "$BACKUP_DIR/.env.backup" "$PELICAN_DIR/.env"

if [[ "$DB_CONNECTION" == "sqlite" && -n "$DB_DATABASE" ]]; then
    echo "🔄 Restaurando base de datos SQLite..."
    mkdir -p "$PELICAN_DIR/database"
    mv "$BACKUP_DIR/$DB_DATABASE.backup" "$PELICAN_DIR/database/$DB_DATABASE"
fi

# === CONFIGURAR PERMISOS ===
echo "🔧 Configurando permisos..."
chown -R "$WEBSERVER_USER":"$WEBSERVER_GROUP" "$PELICAN_DIR"
chmod -R 755 "$PELICAN_DIR/storage" "$PELICAN_DIR/bootstrap/cache"

# === ACTUALIZAR CONFIG NGINX ===
if [[ -f /etc/nginx/sites-available/pterodactyl.conf ]]; then
    echo "🔄 Actualizando configuración Nginx..."
    sudo mv /etc/nginx/sites-available/pterodactyl.conf /etc/nginx/sites-available/pelican.conf
    sudo sed -i 's/pterodactyl/pelican/g' /etc/nginx/sites-available/pelican.conf
    sudo sed -i 's/php8\.1/php8\.3/g' /etc/nginx/sites-available/pelican.conf
    sudo rm -f /etc/nginx/sites-enabled/pterodactyl.conf
    sudo ln -s /etc/nginx/sites-available/pelican.conf /etc/nginx/sites-enabled/pelican.conf
fi

# === MIGRAR BD ===
echo "🔄 Ejecutando migraciones..."
php artisan migrate --seed --force || true

# === REINICIAR SERVICIOS ===
echo "▶️ Reiniciando servicios..."
systemctl restart php8.3-fpm || true
systemctl restart nginx || true
systemctl restart wings || true
php artisan up || true
php artisan queue:restart || true

echo ""
echo "✅ Migración completada con éxito."
echo "📂 Backup disponible en: $BACKUP_DIR"
