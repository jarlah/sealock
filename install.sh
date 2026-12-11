#!/bin/sh
set -eu

REPO="${SEALOCK_REPO:-jarlah/sealock}"
REF="${SEALOCK_REF:-main}"
INSTALL_HOME="${SEALOCK_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/sealock}"
BIN_DIR="${SEALOCK_BIN_DIR:-$HOME/.local/bin}"
TARBALL_URL="${SEALOCK_TARBALL_URL:-https://github.com/${REPO}/archive/${REF}.tar.gz}"

log() {
    printf '  > %s\n' "$1"
}

err() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

need() {
    if ! command -v "$1" >/dev/null 2>&1; then
        err "required command '$1' not found"
    fi
}

main() {
    printf '\n'
    printf '   ____             _            _\n'
    printf '  / ___|  ___  __ _| | ___   ___| | __\n'
    printf '  \\___ \\ / _ \\/ _` | |/ _ \\ / __| |/ /\n'
    printf '   ___) |  __/ (_| | | (_) | (__|   <\n'
    printf '  |____/ \\___|\\__,_|_|\\___/ \\___|_|\\_\\\n'
    printf '  network-locked sandbox for coding agents\n\n'

    need curl
    need tar
    need mktemp

    while [ "$INSTALL_HOME" != "/" ] && [ "${INSTALL_HOME%/}" != "$INSTALL_HOME" ]; do
        INSTALL_HOME="${INSTALL_HOME%/}"
    done

    if [ -z "$INSTALL_HOME" ] || [ "$INSTALL_HOME" = "/" ]; then
        err "refusing to install into '$INSTALL_HOME'"
    fi

    if [ -d "$INSTALL_HOME/.git" ]; then
        err "$INSTALL_HOME is a git checkout; update it with 'git -C \"$INSTALL_HOME\" pull' or set SEALOCK_HOME to another path"
    fi

    TMP_DIR="$(mktemp -d)"
    STAGE_DIR="${INSTALL_HOME}.tmp.$$"
    trap 'rm -rf "${TMP_DIR:-}" "${STAGE_DIR:-}"' EXIT

    ARCHIVE="$TMP_DIR/sealock.tar.gz"
    EXTRACT_DIR="$TMP_DIR/src"
    mkdir -p "$EXTRACT_DIR"

    log "downloading ${REPO} (${REF})..."
    if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 "$TARBALL_URL" -o "$ARCHIVE"; then
        err "failed to download ${TARBALL_URL}"
    fi

    tar -xzf "$ARCHIVE" -C "$EXTRACT_DIR" --strip-components=1

    if [ ! -f "$EXTRACT_DIR/sealock" ] || [ ! -d "$EXTRACT_DIR/dockerfiles" ] || [ ! -d "$EXTRACT_DIR/agents" ] || [ ! -d "$EXTRACT_DIR/egress" ] || [ ! -d "$EXTRACT_DIR/herdr" ] || [ ! -d "$EXTRACT_DIR/splash" ]; then
        err "downloaded archive does not look like a valid Sealock release"
    fi

    chmod +x \
        "$EXTRACT_DIR/sealock" \
        "$EXTRACT_DIR/herdr/launch.sh" \
        "$EXTRACT_DIR/herdr/agent-helper.sh"
    if [ -f "$EXTRACT_DIR/tests/test_cli.sh" ]; then
        chmod +x "$EXTRACT_DIR/tests/test_cli.sh"
    fi

    PARENT_DIR="$(dirname "$INSTALL_HOME")"
    mkdir -p "$PARENT_DIR" "$BIN_DIR"

    BACKUP_DIR="${INSTALL_HOME}.prev.$$"
    rm -rf "$STAGE_DIR" "$BACKUP_DIR"

    # Stage inside the same parent directory so the final mv is atomic.
    cp -R "$EXTRACT_DIR" "$STAGE_DIR"

    if [ -e "$INSTALL_HOME" ]; then
        mv "$INSTALL_HOME" "$BACKUP_DIR"
    fi
    if ! mv "$STAGE_DIR" "$INSTALL_HOME"; then
        if [ -e "$BACKUP_DIR" ]; then
            mv "$BACKUP_DIR" "$INSTALL_HOME" || true
        fi
        err "failed to move Sealock into $INSTALL_HOME"
    fi
    rm -rf "$BACKUP_DIR"

    ln -sfn "$INSTALL_HOME/sealock" "$BIN_DIR/sealock"

    log "installed Sealock to ${INSTALL_HOME}"
    log "linked ${BIN_DIR}/sealock -> ${INSTALL_HOME}/sealock"

    case ":${PATH:-}:" in
        *":${BIN_DIR}:"*) ;;
        *)
            printf '\n'
            log "add ${BIN_DIR} to your PATH:"
            printf '    export PATH="%s:%s"\n' "$BIN_DIR" "\$PATH"
            ;;
    esac

    if ! command -v docker >/dev/null 2>&1 && ! command -v podman >/dev/null 2>&1; then
        printf '\n'
        log "note: neither 'docker' nor 'podman' was found on PATH; install one before running sealock."
    fi

    printf '\n'
    log "ready! run 'sealock --help' or 'sealock -a claude --herdr' to get started."
    log "to uninstall: rm -rf \"${INSTALL_HOME}\" \"${BIN_DIR}/sealock\""
    printf '\n'
}

main "$@"
