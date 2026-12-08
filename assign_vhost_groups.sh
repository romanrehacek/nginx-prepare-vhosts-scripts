#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage: sudo ./assign_vhost_groups.sh

List verified private vhost groups and eligible local accounts. Select one
account to add to every listed vhost group.

Example:
  sudo ./assign_vhost_groups.sh
EOF
}

if (($#)); then
  case "$1" in -h|--help) usage; exit 0 ;; *) usage >&2; exit 2 ;; esac
fi
[[ "$EUID" -eq 0 ]] || { echo "Run this script with sudo." >&2; exit 1; }

script_dir=$(dirname "$(readlink -f "$0")")
. "$script_dir/vhost_config.sh"
load_vhost_config "$script_dir/.env"
. "$script_dir/vhost_metadata.sh"

for command_name in awk getent id realpath stat usermod; do
  command -v "$command_name" >/dev/null || { echo "Required command missing: $command_name" >&2; exit 1; }
done
[[ -r /etc/passwd && -r /etc/group && -r /etc/login.defs && -r /etc/shells ]] || {
  echo "Could not read the local account and group databases." >&2
  exit 1
}
check_vhost_mount "$VHOSTS_BASE_DIR" || exit 1
validate_name_map "$VHOST_NAME_MAP" || exit 1

uid_min=$(awk '$1 == "UID_MIN" { print $2; exit }' /etc/login.defs)
gid_min=$(awk '$1 == "GID_MIN" { print $2; exit }' /etc/login.defs)
[[ "$uid_min" =~ ^[0-9]+$ ]] || uid_min=1000
[[ "$gid_min" =~ ^[0-9]+$ ]] || gid_min=1000

declare -a vhost_domains=() vhost_groups=() vhost_file_groups=() account_names=() account_labels=()
declare -A seen_groups=() seen_vhost_accounts=()

while IFS=$'\t' read -r mapped_domain mapped_name mapped_db mapped_cert mapped_base mapped_ssl mapped_www; do
  [[ -n "$mapped_domain" && "$mapped_base" == "$VHOSTS_BASE_DIR" ]] || continue
  valid_vhost_domain "$mapped_domain" && valid_vhost_name "$mapped_name" || continue

  passwd_record=$(awk -F: -v user="$mapped_name" '$1 == user { print; exit }' /etc/passwd)
  group_record=$(awk -F: -v group="$mapped_name" '$1 == group { print; exit }' /etc/group)
  [[ -n "$group_record" && -n "$passwd_record" ]] || continue
  IFS=: read -r group_name _ group_gid _ <<< "$group_record"
  IFS=: read -r account_name _ account_uid account_gid account_gecos account_home account_shell <<< "$passwd_record"
  [[ "$group_name" == "$mapped_name" && "$account_name" == "$mapped_name" && "$account_gid" == "$group_gid" ]] || continue
  [[ "$account_uid" =~ ^[0-9]+$ && "$account_gid" =~ ^[0-9]+$ && "$group_gid" =~ ^[0-9]+$ ]] || continue
  (( account_uid >= uid_min && group_gid >= gid_min && group_gid != 0 )) || continue
  [[ "$mapped_name" != root && "$mapped_name" != sftponly ]] || continue
  [[ "$account_home" == "$VHOSTS_BASE_DIR/$mapped_domain" && "$account_shell" == /bin/false && "$account_gecos" == "Created by prepare_vhost.sh" ]] || continue
  if awk -F: -v gid="$group_gid" -v owner="$mapped_name" '$4 == gid && $1 != owner { found=1 } END { exit !found }' /etc/passwd; then
    continue
  fi

  site="$VHOSTS_BASE_DIR/$mapped_domain"
  web="$site/public_html"
  [[ -d "$site" && ! -L "$site" && -d "$web" && ! -L "$web" ]] || continue
  [[ "$(stat -c '%u' -- "$site")" == 0 && "$(stat -c '%U' -- "$web")" == "$mapped_name" ]] || continue
  web_group=$(stat -c '%G' -- "$web") || continue
  [[ -z "${seen_groups[$mapped_name]:-}" ]] || continue
  seen_groups[$mapped_name]=true
  seen_vhost_accounts[$mapped_name]=true
  vhost_domains+=("$mapped_domain")
  vhost_groups+=("$mapped_name")
  vhost_file_groups+=("$web_group")
done < "$VHOST_NAME_MAP"

if ((${#vhost_groups[@]} == 0)); then
  echo "No mapped vhosts with a verified private domain group were found under $VHOSTS_BASE_DIR."
  exit 0
fi

while IFS=: read -r account_name _ account_uid _ _ _ account_shell; do
  [[ "$account_uid" =~ ^[0-9]+$ ]] || continue
  (( account_uid >= uid_min )) || continue
  [[ "$account_name" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*\$?$ ]] || continue
  ((${#account_name} <= 32)) || continue
  [[ "$account_name" != root && -z "${seen_vhost_accounts[$account_name]:-}" ]] || continue
  if [[ "$account_shell" == /bin/false || "$account_shell" == */nologin ]]; then
    [[ "$account_name" == nexa ]] || continue
    account_labels+=("restricted service account")
  else
    [[ -x "$account_shell" ]] || continue
    awk -v shell="$account_shell" '$0 == shell { found=1 } END { exit !found }' /etc/shells || continue
    account_labels+=("login account")
  fi
  account_names+=("$account_name")
done < /etc/passwd

if ((${#account_names[@]} == 0)); then
  echo "No eligible local login or service accounts were found."
  exit 0
fi

echo "Eligible domain groups"
for index in "${!vhost_groups[@]}"; do
  printf '  %2d. %-32s %-40s public_html group: %s\n' \
    "$((index + 1))" "${vhost_groups[$index]}" "${vhost_domains[$index]}" "${vhost_file_groups[$index]}"
done

echo
echo "Local accounts that can be added"
for index in "${!account_names[@]}"; do
  printf '  %2d. %-20s (%s)\n' "$((index + 1))" "${account_names[$index]}" "${account_labels[$index]}"
done

[[ -t 0 ]] || { echo "Interactive input is required to select an account." >&2; exit 1; }
read -r -p 'Select one account number to add to every listed domain group: ' selection || exit 1
[[ "$selection" =~ ^[1-9][0-9]*$ ]] || { echo "Enter one valid account number." >&2; exit 2; }
selected_account=
for index in "${!account_names[@]}"; do
  if [[ "$selection" == "$((index + 1))" ]]; then
    selected_account=${account_names[$index]}
    break
  fi
done
[[ -n "$selected_account" ]] || { echo "Account number out of range." >&2; exit 2; }

group_list=$(IFS=,; printf '%s' "${vhost_groups[*]}")
printf '\nAccount %s will be added to all %d listed domain groups.\n' "$selected_account" "${#vhost_groups[@]}"
while true; do
  read -r -p 'Apply these group changes? [y/N] ' confirmation || exit 1
  case "$confirmation" in
    y|Y) break ;;
    ''|n|N) echo "No changes made."; exit 0 ;;
    *) echo "Enter y or n." ;;
  esac
done

# Re-check the selected account, mapped domains, and private groups before apply.
getent passwd "$selected_account" >/dev/null || { echo "Account disappeared before apply: $selected_account" >&2; exit 1; }
validate_name_map "$VHOST_NAME_MAP" || exit 1
for index in "${!vhost_groups[@]}"; do
  mapped_name=${vhost_groups[$index]}
  mapped_domain=${vhost_domains[$index]}
  passwd_record=$(awk -F: -v user="$mapped_name" '$1 == user { print; exit }' /etc/passwd)
  group_record=$(awk -F: -v group="$mapped_name" '$1 == group { print; exit }' /etc/group)
  [[ -n "$group_record" && -n "$passwd_record" ]] || { echo "Vhost group changed before apply: $mapped_name" >&2; exit 1; }
  IFS=: read -r group_name _ group_gid _ <<< "$group_record"
  IFS=: read -r account_name _ account_uid account_gid account_gecos account_home account_shell <<< "$passwd_record"
  [[ "$group_name" == "$mapped_name" && "$account_name" == "$mapped_name" && "$account_gid" == "$group_gid" && \
    "$account_home" == "$VHOSTS_BASE_DIR/$mapped_domain" && "$account_shell" == /bin/false && \
    "$account_gecos" == "Created by prepare_vhost.sh" && "$group_gid" =~ ^[0-9]+$ ]] || {
    echo "Vhost group no longer matches its mapped account: $mapped_name" >&2
    exit 1
  }
  (( group_gid >= gid_min && group_gid != 0 )) || { echo "Vhost group is no longer eligible: $mapped_name" >&2; exit 1; }
  if awk -F: -v gid="$group_gid" -v owner="$mapped_name" '$4 == gid && $1 != owner { found=1 } END { exit !found }' /etc/passwd; then
    echo "Vhost group is no longer private: $mapped_name" >&2
    exit 1
  fi
  web="$VHOSTS_BASE_DIR/$mapped_domain/public_html"
  [[ -d "$web" && ! -L "$web" && "$(stat -c '%U' -- "$web")" == "$mapped_name" ]] || {
    echo "Mapped webroot changed before apply: $mapped_domain" >&2
    exit 1
  }
done

usermod -aG "$group_list" "$selected_account" || {
  echo "Could not add $selected_account to the selected domain groups." >&2
  exit 1
}
echo "Added $selected_account to the domain groups."

echo "Group assignments are saved. Existing sessions need to reconnect before the new groups take effect."
