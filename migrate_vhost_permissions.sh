#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage: sudo ./migrate_vhost_permissions.sh [--domain DOMAIN] [--apply]

By default, inspect existing vhosts and print the migration plan. With --apply,
update every eligible vhost one at a time. NGX, STKOK CRM, and Labdoor are
excluded. Use --domain to plan or apply only the selected site. The shared
PHP-FPM www pool is kept active.

Examples:
  sudo ./migrate_vhost_permissions.sh
  sudo ./migrate_vhost_permissions.sh --apply
  sudo ./migrate_vhost_permissions.sh --domain beta.kramareliving.sjbdigital.dev
  sudo ./migrate_vhost_permissions.sh --domain beta.kramareliving.sjbdigital.dev --apply
EOF
}

apply=false selected_domain=
while (($#)); do
  case "$1" in
    --apply) [[ "$apply" == false ]] || { usage >&2; exit 2; }; apply=true; shift ;;
    --domain)
      (($# >= 2)) && [[ -z "$selected_domain" && -n "$2" && "$2" != -* ]] || { usage >&2; exit 2; }
      selected_domain=$2
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ "$EUID" -eq 0 ]] || { echo "Run this script with sudo." >&2; exit 1; }
script_dir=$(dirname "$(readlink -f "$0")")
. "$script_dir/vhost_config.sh"
load_vhost_config "$script_dir/.env"
. "$script_dir/vhost_metadata.sh"
if [[ -n "$selected_domain" ]] && ! valid_vhost_domain "$selected_domain"; then
  echo "Invalid domain: $selected_domain" >&2
  exit 2
fi

NGINX_CONFIG_DIR=/etc/nginx/conf.d
POOL_ROOT=/etc/php
BACKUP_ROOT=/root/vhost-permissions-backups
EXCLUDED_DOMAINS=(
  beta.ngx.sjbdigital.dev
  beta.stkok-crm.sjbdigital.dev
  beta.labdoor.sjbdigital.dev
)

for command_name in findmnt find stat getent id realpath nginx systemctl \
  mountpoint getfacl setfacl chgrp chmod chown usermod gpasswd mktemp cp mv curl awk grep sed; do
  command -v "$command_name" >/dev/null || { echo "Required command missing: $command_name" >&2; exit 1; }
done

check_vhost_mount "$VHOSTS_BASE_DIR" || exit 1
if [[ "$apply" == true ]]; then
  command -v flock >/dev/null || { echo "flock is required for --apply." >&2; exit 1; }
  chmod_help=$(chmod --help 2>&1) || { echo "Could not inspect chmod options." >&2; exit 1; }
  setfacl_help=$(setfacl --help 2>&1) || { echo "Could not inspect setfacl options." >&2; exit 1; }
  [[ "$chmod_help" == *--no-dereference* ]] || { echo "GNU chmod with --no-dereference is required for safe --apply." >&2; exit 1; }
  [[ "$setfacl_help" == *--physical* ]] || { echo "setfacl with physical symlink handling is required for safe --apply." >&2; exit 1; }
  exec 9>/run/nginx-vhost-permissions.lock
  flock -n 9 || { echo "Another permissions migration is running." >&2; exit 1; }
fi
[[ -d "$NGINX_CONFIG_DIR" && ! -L "$NGINX_CONFIG_DIR" ]] || { echo "Unsafe or missing Nginx configuration directory." >&2; exit 1; }
getent passwd roman >/dev/null || { echo "Required account roman does not exist." >&2; exit 1; }
getent passwd www-data >/dev/null || { echo "Required account www-data does not exist." >&2; exit 1; }
if [[ "$apply" == true ]]; then
  nginx -t >/dev/null || { echo "Current Nginx configuration is invalid." >&2; exit 1; }
fi

declare -a candidate_domains=()
declare -A candidate_account=() candidate_group=() candidate_site=() candidate_web=()
declare -A candidate_conf=() candidate_pool=() candidate_pool_version=()
declare -A candidate_shared=() candidate_old_socket=() candidate_new_socket=() candidate_raw_socket=()
declare -A candidate_pool_ready=()
declare -A candidate_http_before=() candidate_status=() candidate_reason=()

contains_domain() {
  local wanted="$1" item
  for item in "${EXCLUDED_DOMAINS[@]}"; do [[ "$item" == "$wanted" ]] && return 0; done
  return 1
}

fpm_version_from_path() {
  local pool_path="$1" rest
  rest="${pool_path#${POOL_ROOT}/}"
  printf '%s' "${rest%%/*}"
}

socket_version() {
  local socket_path="$1" filename
  filename=${socket_path##*/}
  [[ "$filename" =~ ^php([0-9]+\.[0-9]+)-fpm\.sock$ ]] || return 1
  printf '%s' "${BASH_REMATCH[1]}"
}

inspect_domain() {
  local domain="$1" site="$VHOSTS_BASE_DIR/$domain" web="$VHOSTS_BASE_DIR/$domain/public_html"
  local conf="$NGINX_CONFIG_DIR/$domain.conf" account group passwd_record group_record uid gid
  local roots root_count line socket_path raw_socket version pool_candidate
  local php_count pool_file scan_result mounted_path mount_list

  if contains_domain "$domain"; then
    candidate_status[$domain]="SKIP"
    candidate_reason[$domain]="explicitly excluded"
    return
  fi
  if ! valid_vhost_domain "$domain" || [[ ! -d "$site" || -L "$site" || ! -d "$web" || -L "$web" ]]; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="invalid domain or unsafe/missing webroot"; return
  fi
  if [[ ! -f "$conf" || -L "$conf" ]]; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="missing regular Nginx vhost file"; return
  fi
  if ! awk -v wanted="$domain" '
    $1 == "server_name" {
      for (i = 2; i <= NF; i++) {
        value = $i; sub(/;$/, "", value)
        if (value == wanted) found = 1
      }
    }
    END { exit !found }
  ' "$conf"; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="Nginx file does not declare this exact server_name"; return
  fi
  roots=$(awk '$1 == "root" { value=$2; sub(/;$/, "", value); print value }' "$conf")
  root_count=$(printf '%s\n' "$roots" | awk 'NF { n++ } END { print n+0 }')
  if [[ "$root_count" -eq 0 ]] || ! awk -v expected="$web" '{ value=$0; sub(/\/$/, "", value); if (value != expected) bad=1 } END { exit bad }' <<< "$roots"; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="Nginx root is not the expected public_html path"; return
  fi

  account=$(stat -c '%U' -- "$web")
  passwd_record=$(getent passwd "$account" || true)
  group=$(id -gn "$account" 2>/dev/null || true)
  group_record=$(getent group "$group" || true)
  if [[ -z "$passwd_record" || -z "$group_record" || "$group" != "$account" ]] || ! valid_vhost_name "$account"; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="web owner has no matching private primary group"; return
  fi
  IFS=: read -r _ _ uid gid _ _ _ <<< "$passwd_record"
  [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || { candidate_status[$domain]="SKIP"; candidate_reason[$domain]="invalid account identity"; return; }
  [[ "$(stat -c '%u' -- "$web")" -ne 0 ]] || { candidate_status[$domain]="SKIP"; candidate_reason[$domain]="webroot is owned by root"; return; }
  [[ "$(stat -c '%u' -- "$site")" == 0 ]] || { candidate_status[$domain]="SKIP"; candidate_reason[$domain]="domain root is not owned by root"; return; }
  [[ -d "$site/logs" && ! -L "$site/logs" ]] || { candidate_status[$domain]="SKIP"; candidate_reason[$domain]="missing or unsafe logs directory"; return; }

  if ! validate_site_symlinks "$domain" "$site" "$web"; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="contains unapproved or unverifiable symlinks"; return
  fi
  if ! scan_result=$(find -P "$site" -xdev -type f -links +1 -print -quit); then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="could not safely scan files"; return
  elif [[ -n "$scan_result" ]]; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="contains multiply-linked files"; return
  fi
  if ! scan_result=$(find -P "$site" -xdev ! -type d ! -type f ! -type l -print -quit); then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="could not safely scan filesystem objects"; return
  elif [[ -n "$scan_result" ]]; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="contains special filesystem objects"; return
  fi
  if ! mount_list=$(findmnt -rn -o TARGET); then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="could not inspect mount points"; return
  fi
  while IFS= read -r mounted_path; do
    case "$mounted_path" in "$site"|"$site"/*) candidate_status[$domain]="SKIP"; candidate_reason[$domain]="contains nested mount $mounted_path"; return;; esac
  done <<< "$mount_list"

  local -a pass_sockets=() pool_files=()
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*fastcgi_pass[[:space:]]+unix:([^\;]+)\; ]]; then
      raw_socket="${BASH_REMATCH[1]}"
      socket_path="$raw_socket"
      socket_path="${socket_path/\/var\/run/\/run}"
      [[ " ${pass_sockets[*]} " == *" $socket_path "* ]] || pass_sockets+=("$socket_path")
    elif [[ "$line" =~ ^[[:space:]]*fastcgi_pass[[:space:]]+ ]]; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="uses a non-Unix FastCGI upstream"; return
    fi
  done < "$conf"
  php_count=${#pass_sockets[@]}
  if ((php_count > 1)); then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="uses multiple PHP-FPM sockets"; return
  fi
  if ((php_count == 0)); then
    if ! scan_result=$(find -P "$web" -xdev -type f -name '*.php' -print -quit); then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="could not inspect PHP files"; return
    elif [[ -n "$scan_result" ]]; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="has PHP files but no FastCGI pool in its vhost"; return
    fi
    candidate_pool[$domain]="static"
    candidate_pool_version[$domain]="-"
    candidate_old_socket[$domain]="-"
    candidate_new_socket[$domain]="-"
    candidate_raw_socket[$domain]="-"
    candidate_shared[$domain]=false
    candidate_conf[$domain]="$conf"
    candidate_site[$domain]="$site"
    candidate_web[$domain]="$web"
    candidate_account[$domain]="$account"
    candidate_group[$domain]="$group"
    candidate_status[$domain]="READY"
    candidate_reason[$domain]="static vhost, file permissions only"
    return
  fi

  socket_path=${pass_sockets[0]}
  pool_glob=("$POOL_ROOT"/*/fpm/pool.d/"$domain.conf")
  for pool_candidate in "${pool_glob[@]}"; do
    [[ -e "$pool_candidate" || -L "$pool_candidate" ]] || continue
    pool_files+=("$pool_candidate")
  done
  if ((${#pool_files[@]} > 1)); then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="multiple domain-specific pool files"; return
  fi

  if ((${#pool_files[@]} == 1)); then
    pool_file=${pool_files[0]}
    version=$(fpm_version_from_path "$pool_file")
    [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]] || { candidate_status[$domain]="SKIP"; candidate_reason[$domain]="invalid PHP-FPM version path"; return; }
    if [[ ! -f "$pool_file" || -L "$pool_file" ]] || ! grep -Fxq "[$domain]" "$pool_file"; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="unsafe or mismatched dedicated pool"; return
    fi
    if ! grep -Fxq "listen = $socket_path" "$pool_file" && ! grep -Fxq "listen = /var${socket_path}" "$pool_file"; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="Nginx socket does not match the dedicated pool"; return
    fi
    if ! grep -Eq '^[[:space:]]*user[[:space:]]*=[[:space:]]*[^[:space:]]+' "$pool_file" || ! grep -Eq '^[[:space:]]*group[[:space:]]*=[[:space:]]*[^[:space:]]+' "$pool_file"; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="dedicated pool lacks explicit user/group"; return
    fi
    if grep -Eq '^[[:space:]]*user[[:space:]]*=[[:space:]]*www-data[[:space:]]*$' "$pool_file" && \
       grep -Eq '^[[:space:]]*group[[:space:]]*=[[:space:]]*www-data[[:space:]]*$' "$pool_file"; then
      candidate_pool[$domain]="$pool_file"
      candidate_shared[$domain]=false
      candidate_old_socket[$domain]="$socket_path"
      candidate_new_socket[$domain]="$socket_path"
      candidate_raw_socket[$domain]="$raw_socket"
      candidate_pool_ready[$domain]=false
    elif grep -Eq "^[[:space:]]*user[[:space:]]*=[[:space:]]*$account[[:space:]]*$" "$pool_file" && \
         grep -Eq "^[[:space:]]*group[[:space:]]*=[[:space:]]*$group[[:space:]]*$" "$pool_file"; then
      candidate_pool[$domain]="$pool_file"
      candidate_shared[$domain]=false
      candidate_old_socket[$domain]="$socket_path"
      candidate_new_socket[$domain]="$socket_path"
      candidate_raw_socket[$domain]="$raw_socket"
      candidate_pool_ready[$domain]=true
    else
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="dedicated pool is configured for an unexpected account"; return
    fi
  else
    version=$(socket_version "$socket_path" || true)
    [[ -n "$version" ]] || { candidate_status[$domain]="SKIP"; candidate_reason[$domain]="cannot determine PHP-FPM version from shared socket"; return; }
    pool_file="$POOL_ROOT/$version/fpm/pool.d/www.conf"
    if [[ ! -f "$pool_file" || -L "$pool_file" ]] || ! grep -Fxq '[www]' "$pool_file"; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="shared www pool template is missing or unsafe"; return
    fi
    if [[ "$socket_path" != "/run/php/php${version}-fpm.sock" ]]; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="shared socket is not the standard www socket"; return
    fi
    candidate_pool[$domain]="$POOL_ROOT/$version/fpm/pool.d/$domain.conf"
    candidate_shared[$domain]=true
    candidate_old_socket[$domain]="$socket_path"
    candidate_new_socket[$domain]="/run/php/php${version}-fpm-${domain}.sock"
    candidate_raw_socket[$domain]="$raw_socket"
    candidate_pool_ready[$domain]=false
    if [[ -e "${candidate_pool[$domain]}" || -L "${candidate_pool[$domain]}" || -e "${candidate_new_socket[$domain]}" || -L "${candidate_new_socket[$domain]}" ]]; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="target pool file or socket already exists"; return
    fi
    if ! awk '/^[[:space:]]*\[/ { n++; if ($0 !~ /^[[:space:]]*\[www\][[:space:]]*([;#].*)?$/) bad=1 } /^[[:space:]]*include[[:space:]]*=/ { bad=1 } END { exit !(n == 1 && !bad) }' "$pool_file"; then
      candidate_status[$domain]="SKIP"; candidate_reason[$domain]="shared pool template contains unsupported sections/includes"; return
    fi
  fi
  if ! command -v "php-fpm$version" >/dev/null || ! systemctl is-active --quiet "php${version}-fpm" || ! "php-fpm$version" -t >/dev/null 2>&1; then
    candidate_status[$domain]="SKIP"; candidate_reason[$domain]="PHP-FPM service/binary/configuration is unavailable"; return
  fi
  candidate_pool_version[$domain]="$version"
  candidate_conf[$domain]="$conf"
  candidate_site[$domain]="$site"
  candidate_web[$domain]="$web"
  candidate_account[$domain]="$account"
  candidate_group[$domain]="$group"
  candidate_status[$domain]="READY"
  if [[ "${candidate_shared[$domain]}" == true ]]; then
    candidate_reason[$domain]="PHP-FPM ${version}, new dedicated pool"
  elif [[ "${candidate_pool_ready[$domain]}" == true ]]; then
    candidate_reason[$domain]="PHP-FPM ${version}, account already configured"
  else
    candidate_reason[$domain]="PHP-FPM ${version}, update dedicated pool"
  fi
}

validate_site_symlinks() {
  local domain="$1" site="$2" web="$3" link target allowed_theme allowed_node_modules allowed_bin link_list
  allowed_theme="$web/wp-content/themes/kramare-living"
  allowed_node_modules="$allowed_theme/node_modules"
  allowed_bin="$allowed_node_modules/.bin"

  link_list=$(mktemp) || return 1
  if ! find -P "$site" -xdev -type l -print0 > "$link_list"; then
    rm -f -- "$link_list"
    return 1
  fi
  while IFS= read -r -d '' link; do
    if [[ "$domain" != beta.kramareliving.sjbdigital.dev || "$selected_domain" != beta.kramareliving.sjbdigital.dev || "$(dirname "$link")" != "$allowed_bin" ]]; then
      rm -f -- "$link_list"
      return 1
    fi
    [[ -d "$allowed_bin" && ! -L "$allowed_bin" && -d "$allowed_node_modules" && ! -L "$allowed_node_modules" ]] || { rm -f -- "$link_list"; return 1; }
    target=$(realpath -e -- "$link") || { rm -f -- "$link_list"; return 1; }
    case "$target" in
      "$allowed_node_modules"/*) ;;
      *) rm -f -- "$link_list"; return 1 ;;
    esac
    [[ -f "$target" && ! -L "$target" ]] || { rm -f -- "$link_list"; return 1; }
  done < "$link_list"
  rm -f -- "$link_list"
}

shopt -s nullglob
for site_path in "$VHOSTS_BASE_DIR"/*/; do
  domain=${site_path%/}; domain=${domain##*/}
  [[ -z "$selected_domain" || "$domain" == "$selected_domain" ]] || continue
  candidate_domains+=("$domain")
done
shopt -u nullglob
if [[ ${#candidate_domains[@]} -eq 0 ]]; then
  if [[ -n "$selected_domain" ]]; then echo "Domain directory not found under $VHOSTS_BASE_DIR: $selected_domain" >&2; exit 1; fi
  echo "No domain directories found under $VHOSTS_BASE_DIR"
  exit 0
fi

for domain in "${candidate_domains[@]}"; do inspect_domain "$domain"; done

printf '%-8s %-48s %-18s %-14s %s\n' 'STATUS' 'DOMAIN' 'ACCOUNT' 'POOL' 'DETAIL'
ready_count=0
for domain in "${candidate_domains[@]}"; do
  status=${candidate_status[$domain]:-SKIP}
  account=${candidate_account[$domain]:--}
  pool=${candidate_pool_version[$domain]:--}
  detail=${candidate_reason[$domain]:-not eligible}
  printf '%-8s %-48s %-18s %-14s %s\n' "$status" "$domain" "$account" "$pool" "$detail"
  [[ "$status" == READY ]] && ready_count=$((ready_count + 1))
done

if [[ "$apply" == false ]]; then
  printf '\nPlan only. %d vhost(s) eligible. Run with --apply to make changes.\n' "$ready_count"
  exit 0
fi
((ready_count > 0)) || { echo "No eligible vhosts to update."; exit 0; }

mkdir -p -- "$BACKUP_ROOT"
chown root:root "$BACKUP_ROOT"
chmod 700 "$BACKUP_ROOT"
backup_dir=$(mktemp -d "$BACKUP_ROOT/$(date '+%Y%m%d_%H%M%S').XXXXXX")
chown root:root "$backup_dir"
chmod 700 "$backup_dir"

http_status() {
  local domain="$1" web="$2" status route="/"
  [[ -f "$web/wp-login.php" ]] && route=/wp-login.php
  status=$(curl --noproxy '*' --silent --insecure --max-time 15 --output /dev/null \
    --write-out '%{http_code}' --resolve "$domain:443:127.0.0.1" "https://$domain$route" 2>/dev/null) || status=000
  [[ "$status" =~ ^[0-9]{3}$ ]] || status=000
  printf '%s' "$status"
}

rollback_site() {
  local domain="$1" site="$2" conf="$3" pool="$4" pool_existed="$5" backup="$6" version="$7" roman_added="$8"
  local rollback_failed=false
  set +e
  echo "Rolling back $domain from $backup" >&2
  setfacl --restore="$backup/site.acl" || rollback_failed=true
  cp -a -- "$backup/nginx.conf" "$conf" || rollback_failed=true
  if [[ -n "$version" ]]; then
    if [[ "$pool_existed" == true ]]; then cp -a -- "$backup/pool.conf" "$pool" || rollback_failed=true; else rm -f -- "$pool" || rollback_failed=true; fi
  fi
  if [[ "$roman_added" == true ]]; then gpasswd -d roman "${candidate_group[$domain]}" >/dev/null 2>&1 || rollback_failed=true; fi
  if [[ -n "$version" ]] && { ! "php-fpm$version" -t >/dev/null 2>&1 || ! systemctl reload "php${version}-fpm" >/dev/null 2>&1; }; then rollback_failed=true; fi
  if ! nginx -t >/dev/null 2>&1 || ! systemctl reload nginx >/dev/null 2>&1; then rollback_failed=true; fi
  set -e
  if [[ "$rollback_failed" == true ]]; then
    echo "Rollback incomplete for $domain. Inspect backup and server state at $backup." >&2
    return 1
  fi
  echo "Rollback completed for $domain." >&2
}

process_domain() {
  local domain="$1" site="${candidate_site[$1]}" web="${candidate_web[$1]}"
  local account="${candidate_account[$1]}" group="${candidate_group[$1]}"
  local conf="${candidate_conf[$1]}" pool="${candidate_pool[$1]}" version="${candidate_pool_version[$1]}"
  local shared="${candidate_shared[$1]}" old_socket="${candidate_old_socket[$1]}" new_socket="${candidate_new_socket[$1]}"
  local raw_socket="${candidate_raw_socket[$1]}" one_backup="$backup_dir/$domain"
  local pool_existed=true before after tmp_pool tmp_conf roman_added=false
  local base_name mode directory file directory_list file_list new_mode

  if [[ "$pool" == static ]]; then
    version=""
  fi
  if ! validate_site_symlinks "$domain" "$site" "$web"; then
    echo "[$domain] Symlink validation changed or failed. Skipping without changes." >&2
    return 2
  fi
  before=$(http_status "$domain" "$web")
  if [[ ! "$before" =~ ^[23][0-9][0-9]$ ]]; then
    echo "[$domain] Baseline HTTP status is $before. Skipping this vhost without changes." >&2
    return 2
  fi
  if ! mkdir -m 700 -- "$one_backup" || ! getfacl -R -P -p -n -- "$site" > "$one_backup/site.acl" || ! cp -a -- "$conf" "$one_backup/nginx.conf"; then
    echo "[$domain] Could not create a complete backup; no changes made." >&2
    return 1
  fi
  if [[ -n "$version" ]]; then
    if [[ -e "$pool" ]]; then
      if ! cp -a -- "$pool" "$one_backup/pool.conf"; then echo "[$domain] Could not back up pool; no changes made." >&2; return 1; fi
    else
      pool_existed=false
    fi
  fi
  directory_list=$(mktemp) && file_list=$(mktemp) || {
    rm -f -- "${directory_list:-}" "${file_list:-}"
    echo "[$domain] Could not prepare physical file scan; no changes made." >&2
    return 1
  }
  if ! find -P "$web" "$site/logs" -xdev -type d -print0 > "$directory_list" || \
     ! find -P "$web" "$site/logs" -xdev -type f -print0 > "$file_list"; then
    rm -f -- "$directory_list" "$file_list"
    echo "[$domain] Could not scan the site safely; no changes made." >&2
    return 1
  fi
  echo "[$domain] Applying permissions and pool configuration..."

  if ! id -nG roman | tr ' ' '\n' | grep -qx "$group"; then
    if ! usermod -aG "$group" roman; then rm -f -- "$directory_list" "$file_list"; echo "[$domain] Cannot add roman to $group" >&2; return 1; fi
    roman_added=true
  fi
  if ! find -P "$web" "$site/logs" -xdev \( -type d -o -type f \) -exec chgrp -h "$group" -- {} +; then rm -f -- "$directory_list" "$file_list"; echo "[$domain] Group update failed" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; fi
  if ! find -P "$web" "$site/logs" -xdev \( -type d -o -type f \) -user www-data -exec chown --no-dereference "$account" {} +; then
    rm -f -- "$directory_list" "$file_list"
    echo "[$domain] Could not transfer www-data-owned files to $account" >&2
    rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"
    return 1
  fi
  if ! chown "root:$group" "$site" || ! chmod --no-dereference 0750 "$site" || ! setfacl -P -m u:www-data:--x "$site"; then
    rm -f -- "$directory_list" "$file_list"
    echo "[$domain] Domain root access update failed" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1
  fi

  while IFS= read -r -d '' directory; do
    mode=$(stat -c '%a' -- "$directory") || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Cannot inspect directory mode: $directory" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
    if (( (8#$mode & 0007) != 0 )); then
      chmod --no-dereference 2775 -- "$directory" || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Directory permissions failed: $directory" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      setfacl -P -m d:u::rwx,d:g::rwx,d:o::r-x -- "$directory" || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Default ACL failed: $directory" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
    elif (( (8#$mode & 0070) != 0 )); then
      chmod --no-dereference 2770 -- "$directory" || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Directory permissions failed: $directory" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      setfacl -P -m d:u::rwx,d:g::rwx,d:o::--- -- "$directory" || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Default ACL failed: $directory" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
    fi
  done < "$directory_list"
  while IFS= read -r -d '' file; do
    base_name=${file##*/}
    case "$base_name" in
      .user.ini|auth.json|composer-auth.json|.htpasswd|id_rsa|id_ed25519|*.key|*.pem|*.p12|*.pfx|*.sql)
        continue
        ;;
    esac
    mode=$(stat -c '%a' -- "$file") || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Cannot inspect file mode: $file" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
    if [[ "$base_name" == .env || "$base_name" == .env.* ]]; then
      if (( (8#$mode & 0077) != 0 )); then
        chmod --no-dereference 0660 -- "$file" || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Could not restrict environment file: $file" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      fi
      continue
    fi
    if [[ "$base_name" == wp-config.php ]]; then
      if (( (8#$mode & 0044) != 0 )); then
        chmod --no-dereference 0660 -- "$file" || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] Could not restrict wp-config.php: $file" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      fi
    else
      if (( (8#$mode & 0044) != 0 )); then
        new_mode=$((8#$mode | 0060))
        printf -v new_mode '%o' "$new_mode"
        chmod --no-dereference "$new_mode" -- "$file" || { rm -f -- "$directory_list" "$file_list"; echo "[$domain] File permissions failed: $file" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      fi
    fi
  done < "$file_list"
  rm -f -- "$directory_list" "$file_list"

  if [[ -n "$version" ]]; then
    if [[ "$shared" == true ]]; then
      tmp_pool=$(mktemp "$(dirname "$pool")/.${domain}.XXXXXX") || { rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      awk -v domain="$domain" -v socket="$new_socket" -v user="$account" -v group="$group" '
        /^[[:space:]]*\[www\][[:space:]]*$/ { print "; Managed vhost pool: " domain; print "[" domain "]"; next }
        /^[[:space:]]*(user|group|listen|listen\.(owner|group|mode|acl_users|acl_groups)|pm|pm\.max_children|pm\.start_servers|pm\.min_spare_servers|pm\.max_spare_servers|pm\.process_idle_timeout)[[:space:]]*=/ { next }
        { print }
        END {
          print "user = " user
          print "group = " group
          print "listen = " socket
          print "listen.owner = www-data"
          print "listen.group = www-data"
          print "listen.mode = 0660"
          print "pm = ondemand"
          print "pm.max_children = 2"
          print "pm.process_idle_timeout = 10s"
        }
      ' "/etc/php/$version/fpm/pool.d/www.conf" > "$tmp_pool" || { rm -f -- "$tmp_pool"; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      chmod 0644 "$tmp_pool" && chown root:root "$tmp_pool" && mv -f -- "$tmp_pool" "$pool" || { rm -f -- "$tmp_pool"; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      tmp_conf=$(mktemp "$(dirname "$conf")/.${domain}.XXXXXX") || { rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      awk -v old="unix:$raw_socket;" -v new="unix:$new_socket;" '
        {
          line = $0
          if (line ~ /^[[:space:]]*fastcgi_pass[[:space:]]+unix:/) {
            position = index(line, old)
            if (position) line = substr(line, 1, position - 1) new substr(line, position + length(old))
          }
          print line
        }
      ' "$conf" > "$tmp_conf" || { rm -f -- "$tmp_conf"; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      if ! grep -Fq "fastcgi_pass unix:$new_socket;" "$tmp_conf"; then rm -f -- "$tmp_conf"; echo "[$domain] Could not update exact Nginx socket reference" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; fi
      chown --reference="$conf" "$tmp_conf" && chmod --reference="$conf" "$tmp_conf" && mv -f -- "$tmp_conf" "$conf" || { rm -f -- "$tmp_conf"; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
    else
      tmp_pool=$(mktemp "$(dirname "$pool")/.${domain}.XXXXXX") || { rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      awk -v user="$account" -v group="$group" '
        /^[[:space:]]*user[[:space:]]*=/ { print "user = " user; next }
        /^[[:space:]]*group[[:space:]]*=/ { print "group = " group; next }
        { print }
      ' "$pool" > "$tmp_pool" || { rm -f -- "$tmp_pool"; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
      chown --reference="$pool" "$tmp_pool" && chmod --reference="$pool" "$tmp_pool" && mv -f -- "$tmp_pool" "$pool" || { rm -f -- "$tmp_pool"; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; }
    fi
    if ! "php-fpm$version" -t || ! nginx -t; then
      echo "[$domain] PHP-FPM or Nginx validation failed" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1
    fi
    if ! systemctl reload "php${version}-fpm"; then
      echo "[$domain] PHP-FPM reload failed" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1
    fi
    if [[ "$shared" == true ]]; then
      for ((attempt=0; attempt<50; attempt++)); do [[ -S "$new_socket" ]] && break; sleep 0.2; done
      if [[ ! -S "$new_socket" ]]; then echo "[$domain] New PHP-FPM socket was not created" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; fi
      if ! systemctl reload nginx; then echo "[$domain] Nginx reload failed" >&2; rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"; return 1; fi
    fi
  elif ! nginx -t; then
    echo "[$domain] Nginx validation failed" >&2
    rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"
    return 1
  fi

  after=000
  for ((attempt=0; attempt<3; attempt++)); do
    after=$(http_status "$domain" "$web")
    [[ "$after" =~ ^[23][0-9][0-9]$ ]] && break
    sleep 2
  done
  if [[ ! "$after" =~ ^[23][0-9][0-9]$ ]]; then
    echo "[$domain] HTTP check regressed from $before to $after" >&2
    rollback_site "$domain" "$site" "$conf" "$pool" "$pool_existed" "$one_backup" "$version" "$roman_added"
    return 1
  fi
  echo "[$domain] Applied; HTTP $before -> $after."
}

for domain in "${candidate_domains[@]}"; do
  [[ "${candidate_status[$domain]}" == READY ]] || continue
  if process_domain "$domain"; then
    continue
  else
    result=$?
  fi
  if [[ "$result" -eq 2 ]]; then
    continue
  else
    echo "Stopped after failure. Successful earlier vhosts remain migrated." >&2
    echo "Backups are in $backup_dir" >&2
    exit 1
  fi
done

echo "Migration finished. Backups are in $backup_dir"
