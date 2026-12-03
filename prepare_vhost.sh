#!/bin/bash
set -Ee -o pipefail

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Create a vhost using prompts, or pass --domain for scripted use.

Options:
  --domain DOMAIN     Full DNS hostname; also determines webroot and Nginx file
  --name IDENTIFIER   Linux user, private group, database and DB user name
  --www               Include www.DOMAIN (overrides the automatic choice)
  --no-www            Do not include www.DOMAIN
  --skip-ssl          Skip DNS checks and Certbot; create an HTTP vhost
  --yes               Skip final confirmation (requires --domain when non-interactive)
  -h, --help          Show this help and examples

Without --domain, the script asks for the domain. For a likely root domain
(two labels, e.g. example.com), it asks whether to include www; subdomains
omit www by default. It then asks whether DNS is ready unless --skip-ssl is set.
After preflight checks, review the configuration and press Enter or Y to create,
or N to cancel. Non-interactive runs require --domain and --yes.

Examples:
  sudo $0
  sudo $0 --domain beta.example.com --name example_site --no-www
  sudo $0 --domain example.com --www
  sudo $0 --domain shop.example.com --no-www --skip-ssl --yes
EOF
}
batch=false domain_arg= name_arg= skip_ssl=false yes=false domain_seen=false name_seen=false www_mode=auto www_seen=false
while (($#)); do
  case "$1" in
    --domain) (($# >= 2)) && [[ "$domain_seen" == false && -n "$2" && "$2" != -* ]] || { usage >&2; exit 2; }; domain_arg=$2; domain_seen=true; batch=true; shift 2 ;;
    --name) (($# >= 2)) && [[ "$name_seen" == false && -n "$2" && "$2" != -* ]] || { usage >&2; exit 2; }; name_arg=$2; name_seen=true; shift 2 ;;
    --skip-ssl) [[ "$skip_ssl" == false ]] || exit 2; skip_ssl=true; shift ;;
    --www|--no-www)
      [[ "$www_seen" == false ]] || { echo "Choose only one of --www or --no-www" >&2; exit 2; }
      www_seen=true; [[ "$1" == --www ]] && www_mode=www || www_mode=no-www; shift ;;
    --yes) [[ "$yes" == false ]] || exit 2; yes=true; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
if [[ "$batch" == true && -z "$domain_arg" ]]; then echo "--domain is required in batch mode" >&2; usage >&2; exit 2; fi
if [[ "$yes" == true && ! -t 0 && "$batch" == false ]]; then echo "--yes requires --domain when stdin is not a terminal" >&2; exit 2; fi
if [[ "$EUID" -ne 0 ]]; then echo "Please run this script as sudo!" >&2; exit 1; fi

script_dir=$(dirname "$(readlink -f "$0")")
. "$script_dir/vhost_config.sh"
load_vhost_config "$script_dir/.env"
NGINX_CONFIG_DIR=/etc/nginx/conf.d
VHOSTS_DIR=/root/vhosts
. "$script_dir/vhost_metadata.sh"
command -v sha256sum >/dev/null && command -v tr >/dev/null && command -v sed >/dev/null && command -v cut >/dev/null || { echo "Core utilities needed to derive a stable identifier are missing." >&2; exit 1; }
domain=$domain_arg
if [[ "$batch" == false ]]; then read -r -p "Enter domain name (e.g., domain.com): " domain; fi
if ! valid_vhost_domain "$domain"; then
  echo "Error: enter a valid DNS hostname (up to 253 characters)." >&2; exit 1
fi
vhost_name=$name_arg
[[ -n "$vhost_name" ]] || vhost_name=$(derive_vhost_name "$domain")
valid_vhost_name "$vhost_name" || { echo "Error: identifier must match ^[a-z][a-z0-9_]{0,31}$" >&2; exit 1; }
explicit_name=$name_seen
www_prompt=false
[[ "$yes" == false && -t 0 ]] && www_prompt=true
select_www_alias "$domain" "$www_mode" "$www_prompt" || exit 1
www_server_name=
[[ "$include_www" == true ]] && www_server_name="www.$domain"
set_requested_vhost_names "$domain" "$include_www"
echo "WWW alias selection: $([[ "$include_www" == true ]] && echo "www.$domain included" || echo "not included")"
if [[ "$batch" == false && "$skip_ssl" == false ]]; then
  while :; do
    read -r -p "Have DNS records been set up for $domain? (yes/no): " dns_ready || exit 1
    case "$dns_ready" in yes|y|ano|a) break;; no|n|nie) skip_ssl=true; break;; *) echo "Enter yes or no." >&2;; esac
  done
fi
webroot="$VHOSTS_BASE_DIR/$domain"
db_name=$vhost_name; db_user=$db_name
nginx_config="$NGINX_CONFIG_DIR/$domain.conf"
output_file="$VHOSTS_DIR/$domain.txt"
template_file="$script_dir/template.conf"
pool_dir="/etc/php/$PHP_FPM_VERSION/fpm/pool.d"
pool_file="$pool_dir/$domain.conf"
pool_template="$pool_dir/www.conf"
pool_socket="/run/php/php${PHP_FPM_VERSION}-fpm-${domain}.sock"
fpm_binary="php-fpm$PHP_FPM_VERSION"
fpm_service="php${PHP_FPM_VERSION}-fpm"

# Refuse every detectable collision before creating any resource. Base storage must be mounted.
check_vhost_mount "$VHOSTS_BASE_DIR" || exit 1
[[ -d "$NGINX_CONFIG_DIR" ]] || { echo "Nginx config directory does not exist: $NGINX_CONFIG_DIR" >&2; exit 1; }
[[ -f "$template_file" ]] || { echo "Missing template: $template_file" >&2; exit 1; }
[[ -f "$pool_template" && ! -L "$pool_template" ]] || { echo "Missing or unsafe PHP-FPM pool template: $pool_template" >&2; exit 1; }
[[ ! -e "$pool_file" && ! -L "$pool_file" && ! -e "$pool_socket" && ! -L "$pool_socket" ]] || { echo "Refusing existing PHP-FPM pool or socket for $domain" >&2; exit 1; }
(( ${#pool_socket} <= 107 )) || { echo "PHP-FPM socket path is too long for a Unix socket: $pool_socket" >&2; exit 1; }
command -v "$fpm_binary" >/dev/null || { echo "Missing PHP-FPM binary: $fpm_binary" >&2; exit 1; }
systemctl is-active --quiet "$fpm_service" || { echo "PHP-FPM service is not active: $fpm_service" >&2; exit 1; }
"$fpm_binary" -t || { echo "Existing PHP-FPM configuration is invalid" >&2; exit 1; }
awk '/^[[:space:]]*\[/ { n++; if ($0 !~ /^[[:space:]]*\[www\][[:space:]]*([;#].*)?$/) bad=1 } /^[[:space:]]*include[[:space:]]*=/ { bad=1 } END { exit !(n==1 && !bad) }' "$pool_template" || { echo "Cannot safely copy www pool: expected one [www] section and no include directives" >&2; exit 1; }
if [[ -e "$VHOSTS_DIR" || -L "$VHOSTS_DIR" ]]; then
  [[ -d "$VHOSTS_DIR" && ! -L "$VHOSTS_DIR" && "$(stat -c '%u' "$VHOSTS_DIR")" == 0 ]] || { echo "Refusing unsafe credentials directory: $VHOSTS_DIR" >&2; exit 1; }
fi
[[ ! -e "$webroot" && ! -L "$webroot" ]] || { echo "Refusing existing webroot: $webroot" >&2; exit 1; }
[[ ! -e "$nginx_config" && ! -L "$nginx_config" ]] || { echo "Refusing existing Nginx config: $nginx_config" >&2; exit 1; }
[[ ! -e "$output_file" && ! -L "$output_file" ]] || { echo "Refusing existing credentials: $output_file" >&2; exit 1; }
! id "$vhost_name" >/dev/null 2>&1 || { echo "Refusing existing account: $vhost_name" >&2; exit 1; }
! getent group "$vhost_name" >/dev/null || { echo "Refusing existing group: $vhost_name" >&2; exit 1; }
[[ ! -e "/home/$vhost_name" && ! -L "/home/$vhost_name" ]] || { echo "Refusing existing account home directory: /home/$vhost_name" >&2; exit 1; }
getent group sftponly >/dev/null || command -v groupadd >/dev/null || { echo "groupadd is required" >&2; exit 1; }
for cmd in adduser usermod userdel groupadd groupdel gpasswd chpasswd mysql openssl nginx systemctl sed mktemp ln awk grep realpath stat setfacl getent id; do command -v "$cmd" >/dev/null || { echo "Required command missing: $cmd" >&2; exit 1; }; done
id roman >/dev/null 2>&1 || { echo "Required account roman does not exist." >&2; exit 1; }
id www-data >/dev/null 2>&1 || { echo "Required account www-data does not exist." >&2; exit 1; }
[[ -d /root ]] || exit 1
mysql -N -B -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$db_name';" | grep -qx 0 || { echo "Refusing existing database: $db_name (or MySQL query failed)" >&2; exit 1; }
mysql -N -B -e "SELECT COUNT(*) FROM mysql.user WHERE User='$db_user' AND Host='localhost';" | grep -qx 0 || { echo "Refusing existing database user: $db_user (or MySQL query failed)" >&2; exit 1; }
if [[ "$skip_ssl" == false ]]; then
  command -v dig >/dev/null || { echo "dig is required for DNS validation" >&2; exit 1; }
  command -v certbot >/dev/null || { echo "Certbot is required unless --skip-ssl is used" >&2; exit 1; }
  cert_listing=$(certbot certificates 2>/dev/null) || { echo "Could not inspect existing Certbot certificates" >&2; exit 1; }
  if certbot_lineage_conflicts "$cert_listing" "$domain" "$include_www"; then
    echo "Refusing existing Certbot lineage or certificate domain for $domain" >&2; exit 1
  fi
  server_ip=$(hostname -I | awk '{print $1}')
  check_vhost_dns "$server_ip" "${requested_dns_names[@]}" || exit 1
fi
if [[ -e "$VHOST_NAME_MAP" || -L "$VHOST_NAME_MAP" ]]; then
  validate_name_map "$VHOST_NAME_MAP" || exit 1
  [[ -z "$(mapped_name_for_domain "$domain" "$VHOST_NAME_MAP" || true)" ]] || { echo "Refusing existing domain mapping for $domain" >&2; exit 1; }
  ! map_contains_name "$vhost_name" "$VHOST_NAME_MAP" || { echo "Refusing identifier already mapped to another domain: $vhost_name" >&2; exit 1; }
fi
nginx -t
if [[ "$yes" == false ]]; then
  tty=false; [[ -t 0 ]] && tty=true
  require_confirmation_mode "$yes" "$tty" || exit 1
  confirm_provisioning "$domain" "$vhost_name" "$explicit_name" "$skip_ssl" "$VHOSTS_BASE_DIR" "$include_www" || exit 0
fi
mkdir -p "$VHOSTS_DIR" || { echo "Could not create credentials directory: $VHOSTS_DIR" >&2; exit 1; }
chmod 700 "$VHOSTS_DIR" || { echo "Could not secure credentials directory: $VHOSTS_DIR" >&2; exit 1; }

user_created=false group_created=false private_group_created=false roman_group_added=false webroot_created=false db_created=false db_user_created=false config_created=false www_group_added=false credentials_created=false pool_created=false
tmp_config= tmp_credentials= tmp_pool=
vhost_pass=$(openssl rand -base64 12); db_pass=$(openssl rand -base64 12)
rollback() {
  trap - ERR
  set +e
  echo "Provisioning failed; cleaning resources created by this invocation." >&2
  [[ "$config_created" == true ]] && rm -f -- "$nginx_config"
  [[ "$pool_created" == true ]] && rm -f -- "$pool_file"
  [[ -n "$tmp_pool" ]] && rm -f -- "$tmp_pool"
  [[ -n "$tmp_config" ]] && rm -f -- "$tmp_config"
  [[ -n "$tmp_credentials" ]] && rm -f -- "$tmp_credentials"
  if [[ "$db_user_created" == true ]]; then mysql -e "DROP USER '$db_user'@'localhost';"; fi
  if [[ "$db_created" == true ]]; then mysql -e "DROP DATABASE \`$db_name\`;"; fi
  [[ "$credentials_created" == true ]] && rm -f -- "$output_file"
  if [[ "$webroot_created" == true ]]; then
    if [[ "$config_created" == true ]]; then
      for nginx_log in "$webroot/logs/access.log" "$webroot/logs/error.log"; do
        [[ -f "$nginx_log" && ! -L "$nginx_log" && "$(stat -c '%u' "$nginx_log" 2>/dev/null)" == 0 ]] && rm -f -- "$nginx_log"
      done
    fi
    rmdir "$webroot/public_html" "$webroot/logs" "$webroot" 2>/dev/null || true
  fi
  if [[ "$user_created" == true ]] && id "$vhost_name" >/dev/null 2>&1; then
    # Delete only the account created here; never remove its home recursively.
    userdel "$vhost_name" 2>/dev/null || true
  fi
  [[ "$www_group_added" == true ]] && gpasswd -d www-data sftponly >/dev/null 2>&1
  [[ "$roman_group_added" == true ]] && gpasswd -d roman "$vhost_name" >/dev/null 2>&1
  [[ "$private_group_created" == true ]] && groupdel "$vhost_name" 2>/dev/null
  [[ "$group_created" == true ]] && groupdel sftponly 2>/dev/null
  nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1
  if [[ "$pool_created" == true ]]; then "$fpm_binary" -t >/dev/null 2>&1 && systemctl reload "$fpm_service" >/dev/null 2>&1; fi
  exit 1
}
trap rollback ERR
fail() { echo "ERROR: $*" >&2; rollback; }

if ! getent group sftponly >/dev/null; then groupadd sftponly || fail "Failed to create sftponly group"; group_created=true; fi
groupadd "$vhost_name" || fail "Failed to create private group"
private_group_created=true
if ! id -nG roman | tr ' ' '\n' | grep -qx "$vhost_name"; then
  usermod -aG "$vhost_name" roman || fail "Failed to add roman to the vhost group"
  roman_group_added=true
fi
adduser --no-create-home --shell /bin/false --ingroup "$vhost_name" --force-badname --disabled-password --gecos "Created by prepare_vhost.sh" "$vhost_name" || fail "Failed to create account"
user_created=true
echo "$vhost_name:$vhost_pass" | chpasswd || fail "Failed to set account password"
usermod -d "$webroot" "$vhost_name" || fail "Failed to set account home"
adduser "$vhost_name" sftponly || fail "Failed to add account to sftponly"
if ! id -nG www-data | tr ' ' '\n' | grep -qx sftponly; then usermod -aG sftponly www-data || fail "Failed to add www-data to sftponly"; www_group_added=true; fi
mkdir -- "$webroot" || fail "Could not atomically create webroot"
webroot_created=true
mkdir "$webroot/public_html" "$webroot/logs" || fail "Failed to create domain directories"
chown "$vhost_name:$vhost_name" "$webroot/public_html" "$webroot/logs" || fail "Failed to set directory ownership"
chmod 2775 "$webroot/public_html" "$webroot/logs" || fail "Failed to set directory permissions"
setfacl -m d:u::rwx,d:g::rwx,d:m::rwx,d:o::r-x "$webroot/public_html" "$webroot/logs" || fail "Failed to set inherited group permissions"
chown "root:$vhost_name" "$webroot" || fail "Failed to set webroot ownership"
chmod 0750 "$webroot" || fail "Failed to restrict webroot permissions"
setfacl -m u:www-data:--x "$webroot" || fail "Failed to grant Nginx webroot traversal"

mysql -e "CREATE DATABASE \`$db_name\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;" || fail "Failed to create database"
db_created=true
mysql -e "CREATE USER '$db_user'@'localhost' IDENTIFIED BY '$db_pass';" || fail "Failed to create database user"
db_user_created=true
mysql -e "GRANT ALL PRIVILEGES ON \`$db_name\`.* TO '$db_user'@'localhost'; FLUSH PRIVILEGES;" || fail "Failed to grant database privileges"

tmp_pool=$(mktemp "$pool_dir/.vhost-pool.XXXXXX") || fail "Could not create temporary pool config"
awk -v domain="$domain" -v name="$vhost_name" -v socket="$pool_socket" '
  /^[[:space:]]*\[www\]/ { print "; Managed vhost pool: " domain; print "[" domain "]"; next }
  /^[[:space:]]*(user|group|listen([.](owner|group|mode|acl_users|acl_groups))?|pm|pm\.max_children|pm\.process_idle_timeout)[[:space:]]*=/ { next }
  { print }
  END {
    print "user = " name
    print "group = " name
    print "listen = " socket
    print "listen.owner = www-data"
    print "listen.group = www-data"
    print "listen.mode = 0660"
    print "pm = ondemand"
    print "pm.max_children = 2"
    print "pm.process_idle_timeout = 10s"
  }
' "$pool_template" > "$tmp_pool" || fail "Could not render PHP-FPM pool"
grep -Fxq "[$domain]" "$tmp_pool" && \
  grep -Fxq "user = $vhost_name" "$tmp_pool" && \
  grep -Fxq "group = $vhost_name" "$tmp_pool" && \
  grep -Fxq "listen = $pool_socket" "$tmp_pool" && \
  grep -Fxq 'listen.owner = www-data' "$tmp_pool" && \
  grep -Fxq 'listen.group = www-data' "$tmp_pool" && \
  grep -Fxq 'listen.mode = 0660' "$tmp_pool" && \
  ! grep -Eq '^[[:space:]]*listen\.acl_(users|groups)[[:space:]]*=' "$tmp_pool" || fail "Rendered PHP-FPM pool does not have the required domain identity and socket access"
chmod 644 "$tmp_pool" || fail "Could not set PHP-FPM pool permissions"
ln -- "$tmp_pool" "$pool_file" || fail "Could not atomically install PHP-FPM pool"
pool_created=true
rm -f -- "$tmp_pool"; tmp_pool=
"$fpm_binary" -t || fail "PHP-FPM configuration test failed"
systemctl reload "$fpm_service" || fail "PHP-FPM reload failed"
for ((attempt = 0; attempt < 50; attempt++)); do
  [[ -S "$pool_socket" ]] && break
  sleep 0.2
done
[[ -S "$pool_socket" ]] || fail "PHP-FPM socket was not created: $pool_socket"
[[ "$(stat -c '%U:%G:%a' "$pool_socket")" == 'www-data:www-data:660' ]] || fail "PHP-FPM socket ownership or permissions are incorrect"
tmp_config=$(mktemp "$NGINX_CONFIG_DIR/.${vhost_name}.XXXXXX")
sed -e "s|__DOMAIN__|$domain|g" -e "s|__VHOST_NAME__|$vhost_name|g" -e "s|__WWW_DOMAIN__|$www_server_name|g" -e "s|__VHOSTS_BASE_DIR__|$VHOSTS_BASE_DIR|g" -e "s|__PHP_FPM_SOCKET__|$pool_socket|g" "$template_file" > "$tmp_config" || fail "Failed to render Nginx config"
ln -- "$tmp_config" "$nginx_config" || fail "Could not atomically install Nginx config"
config_created=true
rm -f -- "$tmp_config"
tmp_config=
nginx -t || fail "Nginx configuration test failed"
systemctl reload nginx || fail "Nginx reload failed"
tmp_credentials=$(mktemp "$VHOSTS_DIR/.${vhost_name}.XXXXXX")
cat > "$tmp_credentials" <<EOF
VHOST: $domain
DOMAIN: $domain
Webroot: $webroot/public_html
Nginx config: $nginx_config
SFTP username: $vhost_name
SFTP password: $vhost_pass
Database: $db_name
Database user: $db_user
Database password: $db_pass
Database host: localhost
SSL: $([[ "$skip_ssl" == true ]] && echo skipped || echo created)
EOF
chmod 600 "$tmp_credentials" || fail "Could not secure credentials"
ln -- "$tmp_credentials" "$output_file" || fail "Could not atomically save credentials"
credentials_created=true
rm -f "$tmp_credentials"
tmp_credentials=
if [[ "$skip_ssl" == false ]]; then
  certbot --nginx "${certbot_domain_args[@]}" --non-interactive --agree-tos --register-unsafely-without-email || fail "Certbot failed"
fi
cert_name=- ssl_created=false
if [[ "$skip_ssl" == false ]]; then cert_name=$domain; ssl_created=true; fi
write_name_mapping "$domain" "$vhost_name" "$db_name" "$cert_name" "$VHOSTS_BASE_DIR" "$ssl_created" "$include_www" "$VHOST_NAME_MAP" || fail "Could not securely save domain-to-identifier mapping"
trap - ERR
echo "Vhost $domain (system identifier $vhost_name) created successfully. Credentials: $output_file"
