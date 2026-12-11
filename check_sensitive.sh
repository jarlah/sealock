#!/bin/bash

# Scans a directory for obviously sensitive files and prompts the user
# to confirm before the directory is mounted into the agent container.
#
# Usage: check_sensitive_files <dir> [agent_name]
# Returns 0 if safe to proceed (clean, or user confirmed), non-zero otherwise.

check_sensitive_files() {
    local dir="$1"
    local agent_name="${2:-the agent}"

    if [ -z "$dir" ] || [ ! -d "$dir" ]; then
        echo "check_sensitive_files: invalid directory: ${dir:-<empty>}" >&2
        return 2
    fi

    # Directory names to skip entirely while scanning.
    local prune_dirs=(
        .git node_modules vendor target build dist
        _build deps .gradle .cargo
        .venv venv .tox .next .cache __pycache__
    )

    # Filename / glob patterns considered sensitive.
    local sensitive_names=(
        ".env" ".env.*"
        ".netrc" ".pgpass" ".git-credentials"
        ".npmrc" ".pypirc"
        ".htpasswd" "htpasswd"
        "id_rsa" "id_dsa" "id_ecdsa" "id_ed25519"
        "*.pem" "*.key" "*.p12" "*.pfx" "*.ppk" "*.keystore" "*.jks"
        "master.key"
        "credentials" "credentials.json"
        "application_default_credentials.json"
        "secrets.yml" "secrets.yaml" "secrets.json"
        "service-account*.json" "*-key.json"
        "settings-security.xml"
        "kubeconfig" "*.kubeconfig"
        "terraform.tfvars" "*.tfvars" "*.tfstate" "*.tfstate.backup"
    )

    # Filenames that match a sensitive pattern but are safe to ignore.
    local allowlist_names=(
        ".env.example" ".env.sample" ".env.template"
        ".env.dist" ".env.defaults"
        "terraform.tfvars.example"
    )

    # -H: follow a symlink given as the directory itself (the container
    # runtime resolves it when mounting), but never symlinks found inside.
    local find_args=(
        -H
        "$dir"
        -maxdepth 4
    )

    # Prune common vendor/build directories.
    local first=1
    local d pat
    find_args+=( \( )
    for d in "${prune_dirs[@]}"; do
        if [ $first -eq 1 ]; then
            find_args+=( -name "$d" )
            first=0
        else
            find_args+=( -o -name "$d" )
        fi
    done
    find_args+=( \) -prune -o )

    # Match any sensitive filename pattern.
    find_args+=( -type f \( )
    first=1
    for pat in "${sensitive_names[@]}"; do
        if [ $first -eq 1 ]; then
            find_args+=( -name "$pat" )
            first=0
        else
            find_args+=( -o -name "$pat" )
        fi
    done
    find_args+=( \) -print0 )

    local matches=()
    local path base skip allow
    while IFS= read -r -d '' path; do
        base="${path##*/}"
        skip=0
        for allow in "${allowlist_names[@]}"; do
            if [ "$base" = "$allow" ]; then
                skip=1
                break
            fi
        done
        if [ $skip -eq 0 ]; then
            matches+=("$path")
        fi
    done < <(find "${find_args[@]}" 2>/dev/null)

    if [ ${#matches[@]} -eq 0 ]; then
        return 0
    fi

    echo >&2
    echo "Warning: found potentially sensitive file(s) in $dir:" >&2
    printf '  %s\n' "${matches[@]}" >&2
    echo >&2
    echo "These files will be exposed to $agent_name inside the container." >&2

    if [ ! -t 0 ] || [ ! -r /dev/tty ]; then
        echo "No TTY — aborting for safety. Remove or move sensitive files before mounting this directory." >&2
        return 1
    fi

    local reply
    read -r -p "Continue anyway? [y/N] " reply </dev/tty
    case "$reply" in
        y|Y|yes|YES) return 0 ;;
        *) echo "Aborted." >&2; return 1 ;;
    esac
}
