#!/usr/bin/env bash
set -euo pipefail

handle_error(){ echo -e "\n\033[0;31m❌ Error on line $1 (exit $?)\033[0m"; exit 1; }
trap 'handle_error $LINENO' ERR

YELLOW='\033[1;33m'; GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[1;34m'; NC='\033[0m'
msg(){ echo -e "${BLUE}$*${NC}"; }
ok(){ echo -e "${GREEN}✓ $*${NC}"; }
warn(){ echo -e "${YELLOW}⚠ $*${NC}"; }
die(){ echo -e "${RED}✗ $*${NC}"; exit 1; }
lower(){ echo "${1:-}" | tr '[:upper:]' '[:lower:]'; }

: "${BENCH_NAME:=frappe-bench}"
: "${FRAPPE_BRANCH:=version-16}"
: "${INSTALL_MODE:=production}"     # production|dev
: "${ENABLE_SSL:=no}"
: "${ENABLE_UFW:=no}"
: "${ENABLE_SWAP:=auto}"
: "${SWAP_GB:=4}"
: "${SITE_NAME:=}"
: "${MARIADB_ROOT_PASSWORD:=}"
: "${ADMIN_PASSWORD:=}"
: "${LE_EMAIL:=}"
: "${NON_INTERACTIVE:=no}"
: "${ALLOW_EXISTING_BENCH:=no}"
: "${PYTHON_TARGET:=3.11}"
: "${NODE_MAJOR:=20}"

SERVER_IP="$(hostname -I | awk '{print $1}')"
OS_NAME=""; OS_VER=""
PYTHON_BIN=""

require_not_root(){ [[ "${EUID}" -ne 0 ]] || die "Do NOT run as root. Use a sudo user."; }
ensure_sudo(){ sudo -v; }

ask_twice_secret(){
  local prompt="$1" a b
  while true; do
    read -rsp "$prompt: " a; echo
    read -rsp "Confirm: " b; echo
    [[ "$a" == "$b" ]] && echo "$a" && return 0
    warn "Inputs do not match. Try again."
  done
}

require_env(){
  local name="$1" value="$2"
  if [[ -z "$value" ]]; then
    die "Missing required ${name}. Provide it as an env var when NON_INTERACTIVE=yes."
  fi
}

ensure_cmd(){
  local cmd="$1" pkg="$2"
  command -v "$cmd" >/dev/null 2>&1 || { sudo apt update -y; sudo apt install -y "$pkg"; }
}

detect_os(){
  ensure_cmd lsb_release lsb-release
  OS_NAME="$(lsb_release -is)"
  OS_VER="$(lsb_release -rs)"
  ok "Detected OS: $OS_NAME $OS_VER"

  case "$OS_NAME" in
    Ubuntu) [[ "$OS_VER" == "22.04" || "$OS_VER" == "24.04" ]] || die "Only Ubuntu 22.04/24.04 supported" ;;
    Debian) [[ "$OS_VER" == "12" ]] || die "Only Debian 12 supported" ;;
    *) die "Supported: Ubuntu 22.04/24.04 or Debian 12" ;;
  esac
}

check_existing_bench(){
  local bench_dir="$HOME/$BENCH_NAME"
  if [[ -d "$bench_dir" && "$(lower "$ALLOW_EXISTING_BENCH")" != "yes" ]]; then
    die "${bench_dir} already exists. Set ALLOW_EXISTING_BENCH=yes to reuse it."
  fi
}

maybe_create_swap(){
  local mode="$(lower "$ENABLE_SWAP")"
  [[ "$mode" != "no" ]] || { ok "Swap disabled."; return 0; }
  if swapon --show | awk 'NR>1{print}' | grep -q .; then ok "Swap already present."; return 0; fi

  local mem_gb
  mem_gb="$(awk '/MemTotal/ {printf "%.0f\n", $2/1024/1024}' /proc/meminfo)"
  if [[ "$mode" == "auto" && "$mem_gb" -ge 4 ]]; then ok "AUTO: RAM ${mem_gb}GB, not creating swap."; return 0; fi

  msg "Creating ${SWAP_GB}GB swap..."
  sudo fallocate -l "${SWAP_GB}G" /swapfile 2>/dev/null || sudo dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_GB*1024))
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
  ok "Swap created."
}

apt_install_base(){
  msg "Installing base packages..."
  sudo apt update -y
  sudo apt upgrade -y
  sudo apt install -y \
    git curl wget ca-certificates gnupg software-properties-common \
    build-essential pkg-config \
    cron redis-server nginx supervisor \
    mariadb-server mariadb-client default-libmysqlclient-dev \
    pipx \
    xvfb fontconfig libxrender1 xfonts-75dpi xfonts-base
  sudo systemctl enable redis-server supervisor nginx mariadb >/dev/null 2>&1 || true
  sudo systemctl restart redis-server supervisor mariadb nginx || true
  ok "Base packages installed."
}

ensure_supervisor_base_config(){
  msg "Ensuring Supervisor includes /etc/supervisor/conf.d/*.conf ..."
  if [[ ! -f /etc/supervisor/supervisord.conf ]]; then
    sudo tee /etc/supervisor/supervisord.conf >/dev/null <<'EOF_SUPERVISOR'
[unix_http_server]
file=/var/run/supervisor.sock
chmod=0700

[supervisord]
logfile=/var/log/supervisor/supervisord.log
pidfile=/var/run/supervisord.pid
childlogdir=/var/log/supervisor

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///var/run/supervisor.sock

[include]
files = /etc/supervisor/conf.d/*.conf
EOF_SUPERVISOR
  else
    if ! sudo grep -q '^\[include\]' /etc/supervisor/supervisord.conf; then
      sudo tee -a /etc/supervisor/supervisord.conf >/dev/null <<'EOF_SUPERVISOR_APPEND'

[include]
files = /etc/supervisor/conf.d/*.conf
EOF_SUPERVISOR_APPEND
    else
      sudo sed -i '/^\[include\]/,/^\[/{s/^files\s*=.*/files = \/etc\/supervisor\/conf.d\/\*.conf/}' /etc/supervisor/supervisord.conf || true
    fi
  fi
  sudo mkdir -p /etc/supervisor/conf.d
  sudo systemctl restart supervisor
  ok "Supervisor base config ready."
}

configure_mariadb(){
  msg "Configuring MariaDB utf8mb4..."
  local pass="$MARIADB_ROOT_PASSWORD"
  if [[ -z "$pass" ]]; then
    if [[ "$(lower "$NON_INTERACTIVE")" == "yes" ]]; then
      require_env "MARIADB_ROOT_PASSWORD" "$pass"
    fi
    pass="$(ask_twice_secret "Enter MariaDB root password")"
  fi
  MARIADB_ROOT_PASSWORD="$pass"

  local cnf="/etc/mysql/mariadb.conf.d/99-frappe.cnf"
  if [[ ! -f "$cnf" ]]; then
    sudo tee "$cnf" >/dev/null <<'EOF_MARIADB'
[mysqld]
character-set-client-handshake = FALSE
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci

[mysql]
default-character-set = utf8mb4
EOF_MARIADB
  fi
  sudo systemctl restart mariadb || true

  local marker="$HOME/.mariadb_root_set_v16.marker"
  if [[ ! -f "$marker" ]]; then
    sudo mysql -e "ALTER USER 'root'@'localhost' IDENTIFIED BY '${pass}';" >/dev/null 2>&1 || true
    sudo mysql -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${pass}');" >/dev/null 2>&1 || true
    sudo mysql -u root -p"${pass}" -e "DELETE FROM mysql.user WHERE User='';" >/dev/null 2>&1 || true
    sudo mysql -u root -p"${pass}" -e "DROP DATABASE IF EXISTS test; DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';" >/dev/null 2>&1 || true
    sudo mysql -u root -p"${pass}" -e "FLUSH PRIVILEGES;" >/dev/null 2>&1 || true
    touch "$marker"
  fi
  ok "MariaDB configured."
}

python_version_ok(){
  local ver="$1" major minor
  major="${ver%%.*}"
  minor="${ver#*.}"; minor="${minor%%.*}"
  [[ "$major" -eq 3 && "$minor" -ge 11 && "$minor" -le 12 ]]
}

pick_python(){
  local candidates=("python${PYTHON_TARGET}" python3.12 python3.11)
  for candidate in "${candidates[@]}"; do
    if command -v "$candidate" >/dev/null 2>&1; then
      local ver
      ver="$($candidate -c 'import sys; print("%s.%s" % sys.version_info[:2])')"
      if python_version_ok "$ver"; then
        PYTHON_BIN="$(command -v "$candidate")"
        ok "Using existing Python: $PYTHON_BIN (v$ver)"
        return 0
      fi
    fi
  done
  return 1
}

install_python(){
  if pick_python; then
    return 0
  fi

  msg "Installing Python ${PYTHON_TARGET}..."
  if [[ "$OS_NAME" == "Ubuntu" ]]; then
    if ! apt-cache show "python${PYTHON_TARGET}" >/dev/null 2>&1; then
      sudo add-apt-repository ppa:deadsnakes/ppa -y
      sudo apt update -y
    fi
  fi
  sudo apt install -y "python${PYTHON_TARGET}" "python${PYTHON_TARGET}-venv" "python${PYTHON_TARGET}-dev"
  PYTHON_BIN="/usr/bin/python${PYTHON_TARGET}"

  [[ -x "$PYTHON_BIN" ]] || die "Python ${PYTHON_TARGET} not found after install."
  ok "Python ready: $($PYTHON_BIN --version)"
}

install_node(){
  if command -v node >/dev/null 2>&1; then
    local current_major
    current_major="$(node -p 'process.versions.node.split(".")[0]')"
    if [[ "$current_major" -ge 18 ]]; then
      ok "Node already installed: v$(node -v)"
      sudo npm i -g yarn@1.22.19
      ok "Yarn: $(yarn -v)"
      return 0
    fi
  fi

  msg "Installing Node.js ${NODE_MAJOR} (NodeSource APT)..."
  sudo apt update -y
  sudo apt install -y ca-certificates curl gnupg
  sudo mkdir -p /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | sudo gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" \
    | sudo tee /etc/apt/sources.list.d/nodesource.list >/dev/null
  sudo apt update -y
  sudo apt install -y nodejs
  node -v >/dev/null 2>&1 || die "Node install failed."
  sudo npm i -g yarn@1.22.19
  ok "Node: $(node -v) | Yarn: $(yarn -v)"
}

ensure_local_bin_path(){
  export PATH="$HOME/.local/bin:$PATH"
  if ! grep -q 'HOME/.local/bin' "$HOME/.bashrc" 2>/dev/null; then
    echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
  fi
}

install_uv(){
  msg "Installing uv (required by bench v16)..."
  ensure_local_bin_path
  pipx ensurepath >/dev/null 2>&1 || true

  if command -v uv >/dev/null 2>&1; then
    ok "uv already installed: $(uv --version 2>/dev/null || true)"
    return 0
  fi

  if pipx install uv --python "$PYTHON_BIN" >/dev/null 2>&1; then
    ok "uv installed via pipx."
  else
    warn "pipx uv install failed; trying pip install --user uv..."
    "$PYTHON_BIN" -m pip install --user -U pip
    "$PYTHON_BIN" -m pip install --user -U uv
  fi

  command -v uv >/dev/null 2>&1 || die "uv still not found. Check PATH: $PATH"
  ok "uv ready: $(uv --version 2>/dev/null || echo installed)"
}

install_bench(){
  msg "Installing bench using pipx (Python ${PYTHON_TARGET})..."
  ensure_local_bin_path
  pipx ensurepath >/dev/null 2>&1 || true

  if ! command -v bench >/dev/null 2>&1; then
    pipx install frappe-bench --python "$PYTHON_BIN"
  else
    pipx upgrade frappe-bench || true
  fi

  command -v bench >/dev/null 2>&1 || die "bench not found after pipx install"
  ok "bench installed."
}

bench_init_site_install(){
  msg "Initializing bench: $BENCH_NAME (branch: $FRAPPE_BRANCH)"
  cd "$HOME"

  command -v uv >/dev/null 2>&1 || die "uv missing before bench init."

  bench init "$BENCH_NAME" --frappe-branch "$FRAPPE_BRANCH" --python "$PYTHON_BIN" --verbose

  cd "$HOME/$BENCH_NAME"

  if [[ -z "$SITE_NAME" ]]; then
    if [[ "$(lower "$NON_INTERACTIVE")" == "yes" ]]; then
      require_env "SITE_NAME" "$SITE_NAME"
    fi
    read -rp "Enter Site Name (FQDN recommended): " SITE_NAME
  fi

  if [[ -z "$ADMIN_PASSWORD" ]]; then
    if [[ "$(lower "$NON_INTERACTIVE")" == "yes" ]]; then
      require_env "ADMIN_PASSWORD" "$ADMIN_PASSWORD"
    fi
    ADMIN_PASSWORD="$(ask_twice_secret "Enter ERPNext Administrator password")"
  fi

  msg "Creating site: $SITE_NAME"
  bench new-site "$SITE_NAME" --db-root-username root --db-root-password "$MARIADB_ROOT_PASSWORD" --admin-password "$ADMIN_PASSWORD"

  msg "Installing ERPNext..."
  bench get-app erpnext --branch "$FRAPPE_BRANCH"
  bench --site "$SITE_NAME" install-app erpnext

  ok "ERPNext installed."
}

ensure_bench_supervisor_loaded(){
  msg "Generating Supervisor configs from bench (fixes 'no such group')..."
  cd "$HOME/$BENCH_NAME"
  ensure_supervisor_base_config
  yes | sudo bench setup supervisor
  sudo supervisorctl reread
  sudo supervisorctl update
  sudo supervisorctl restart all || true
  ok "Supervisor programs loaded."
  sudo supervisorctl status || true
}

production_setup(){
  msg "Production setup..."
  cd "$HOME/$BENCH_NAME"
  sudo chmod 755 "$HOME"
  sudo rm -f /etc/nginx/sites-enabled/default || true
  sudo systemctl restart nginx || true

  yes | sudo bench setup production "$USER"
  bench setup redis || true
  bench setup socketio || true
  bench --site "$SITE_NAME" scheduler enable || true
  bench --site "$SITE_NAME" scheduler resume || true

  ensure_bench_supervisor_loaded

  sudo systemctl restart redis-server nginx mariadb supervisor || true
  bench doctor || true
  ok "Production setup complete."
}

setup_ufw(){
  [[ "$(lower "$ENABLE_UFW")" == "yes" ]] || { ok "UFW disabled."; return 0; }
  msg "Enabling UFW..."
  sudo apt install -y ufw
  sudo ufw allow OpenSSH
  sudo ufw allow 80/tcp
  sudo ufw allow 443/tcp
  sudo ufw --force enable
  sudo ufw status verbose || true
  ok "UFW enabled."
}

install_ssl(){
  [[ "$(lower "$ENABLE_SSL")" == "yes" ]] || { ok "SSL disabled."; return 0; }
  if [[ -z "$LE_EMAIL" ]]; then
    if [[ "$(lower "$NON_INTERACTIVE")" == "yes" ]]; then
      require_env "LE_EMAIL" "$LE_EMAIL"
    fi
    read -rp "Enter email for Let's Encrypt: " LE_EMAIL
  fi

  msg "Installing certbot..."
  sudo apt install -y snapd
  sudo snap install core
  sudo snap refresh core
  sudo snap install --classic certbot
  sudo ln -sf /snap/bin/certbot /usr/bin/certbot

  msg "Issuing certificate for $SITE_NAME..."
  sudo certbot --nginx --non-interactive --agree-tos --email "$LE_EMAIL" -d "$SITE_NAME" || warn "Certbot failed (check DNS/port 80)."
  sudo systemctl reload nginx || true
  ok "SSL done."
}

final_info(){
  echo -e "\n${GREEN}===================== DONE =====================${NC}"
  echo -e "${GREEN}Bench:${NC}   $HOME/$BENCH_NAME"
  echo -e "${GREEN}Site:${NC}    $SITE_NAME"
  echo -e "${GREEN}IP:${NC}      $SERVER_IP"
  echo -e "${GREEN}Python:${NC}  $($PYTHON_BIN --version)"
  echo -e "${GREEN}Node:${NC}    $(node -v 2>/dev/null || true)"
  if [[ "$(lower "$ENABLE_SSL")" == "yes" ]]; then
    echo -e "${GREEN}Open:${NC}    https://$SITE_NAME"
  else
    echo -e "${GREEN}Open:${NC}    http://$SITE_NAME (or http://$SERVER_IP)"
  fi
  echo -e "${GREEN}Supervisor:${NC} sudo supervisorctl status"
  echo -e "${GREEN}================================================${NC}\n"

}

# ---------------- MAIN ----------------
require_not_root
ensure_sudo
detect_os
check_existing_bench

if [[ "$(lower "$NON_INTERACTIVE")" == "yes" ]]; then
  require_env "MARIADB_ROOT_PASSWORD" "$MARIADB_ROOT_PASSWORD"
  require_env "SITE_NAME" "$SITE_NAME"
  require_env "ADMIN_PASSWORD" "$ADMIN_PASSWORD"
fi

maybe_create_swap
apt_install_base
configure_mariadb
install_python
install_node
install_uv
install_bench
bench_init_site_install

if [[ "$(lower "$INSTALL_MODE")" == "production" ]]; then
  production_setup
  setup_ufw
  install_ssl
else
  ok "DEV mode: cd ~/$BENCH_NAME && bench start"
fi

final_info
