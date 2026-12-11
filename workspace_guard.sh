#!/bin/bash

# Workspace mount guards for sealock.
#
# The mounted workspace is the one piece of the host the sandbox can write to,
# so it is also the way back out: anything the agent leaves there that the
# host later executes runs outside the sandbox.
#
#   guard_check_mount_target  refuses mount targets that hand over the whole
#                             account (/, $HOME and its parents) and asks
#                             before mounting sealock's own install writable.
#   guard_git_snapshot /      fingerprint every git config and hook in the
#   guard_git_report          workspace before the run and report what changed
#                             afterwards. Git runs these on the host (hooks,
#                             core.hooksPath, core.fsmonitor, filters, ...)
#                             and none of them show up in `git diff`.

# Returns 0 when $1 is strictly inside directory $2 (both absolute, physical).
_guard_is_inside() {
    local child="$1"
    local parent="${2%/}"
    case "$child" in
        "$parent"/*) return 0 ;;
    esac
    return 1
}

# Usage: guard_check_mount_target <dir> <readonly-flag> <script_dir> <allow_unsafe>
#   <dir>            physical path about to be mounted at /app
#   <readonly-flag>  non-empty when the mount is read-only
#   <script_dir>     sealock's install directory
#   <allow_unsafe>   1 when --allow-unsafe-dir was passed
# Returns 0 if safe to proceed (or user confirmed), non-zero otherwise.
guard_check_mount_target() {
    local dir="$1"
    local readonly_mount="$2"
    local script_dir="$3"
    local allow_unsafe="${4:-0}"

    if [ "$allow_unsafe" -eq 1 ]; then
        return 0
    fi

    local home_real=""
    if [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
        home_real=$(cd "$HOME" 2>/dev/null && pwd -P) || home_real=""
    fi

    local reason=""
    if [ "$dir" = "/" ]; then
        reason="the filesystem root"
    elif [ -n "$home_real" ] && [ "$dir" = "$home_real" ]; then
        reason="your home directory"
    elif [ -n "$home_real" ] && _guard_is_inside "$home_real" "$dir"; then
        reason="a parent of your home directory"
    fi
    if [ -n "$reason" ]; then
        echo "Error: refusing to mount $dir into the sandbox: it is $reason." >&2
        echo "The agent would get your SSH keys, shell startup files and every other project, which is a way out of the sandbox." >&2
        echo "Run sealock from a project directory or pass -d <path>. To mount it anyway, pass --allow-unsafe-dir." >&2
        return 1
    fi

    if [ -n "$readonly_mount" ]; then
        return 0
    fi

    local script_real=""
    script_real=$(cd "$script_dir" 2>/dev/null && pwd -P) || script_real=""
    if [ -z "$script_real" ]; then
        return 0
    fi
    if [ "$dir" != "$script_real" ] && ! _guard_is_inside "$script_real" "$dir"; then
        return 0
    fi

    echo >&2
    echo "Warning: $dir contains the sealock installation ($script_real)." >&2
    echo "The agent could rewrite the sandbox's own scripts, which run on the host the next time sealock starts." >&2

    if [ ! -t 0 ] || [ ! -r /dev/tty ]; then
        echo "No TTY — aborting for safety. Mount it read-only with -r, or pass --allow-unsafe-dir to skip this check." >&2
        return 1
    fi

    local reply
    read -r -p "Continue with a writable mount anyway? [y/N] " reply </dev/tty
    case "$reply" in
        y|Y|yes|YES) return 0 ;;
        *) echo "Aborted." >&2; return 1 ;;
    esac
}

# Print a cryptographic digest of stdin (the agent is the adversary here, so
# a CRC is only the last resort).
_guard_digest() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 | awk '{print $NF}'
    else
        cksum | awk '{print $1 "-" $2}'
    fi
}

# Usage: _guard_resolve <path>
# Prints the physical path <path> leads to, following every symlink (Bash 3.2
# and macOS have no portable realpath). Fails on a link loop.
_guard_resolve() {
    local p="$1" t d n=0
    while [ -L "$p" ]; do
        n=$((n + 1))
        [ "$n" -le 40 ] || return 1
        t=$(readlink "$p") || return 1
        case "$t" in
            /*) p="$t" ;;
            *) p="$(dirname "$p")/$t" ;;
        esac
    done
    if [ -d "$p" ]; then
        (cd -P "$p" 2>/dev/null && pwd -P)
        return
    fi
    d=$(cd -P "$(dirname "$p")" 2>/dev/null && pwd -P) || return 1
    printf '%s/%s\n' "${d%/}" "$(basename "$p")"
}

# Returns 0 when physical path $1 is strictly inside the workspace being
# snapshotted ($GUARD_ROOT, set by guard_git_snapshot).
_guard_in_root() {
    [ -n "${GUARD_ROOT:-}" ] && _guard_is_inside "$1" "$GUARD_ROOT"
}

# Regular files record the executable bit: git only runs executable hooks, so
# a chmod +x on an existing hook activates it without changing its content.
_guard_file_fp() {
    if [ -x "$1" ]; then printf '%s' 'x:'; else printf '%s' '-:'; fi
    _guard_digest < "$1"
}

# Symlinks are fingerprinted by their link text. Their target is read only
# when it resolves to a regular file inside the workspace: the agent can
# rewrite such a target without touching the link, while anything outside
# the workspace is out of its reach (and is never read, so a planted link
# cannot make the host read an arbitrary file).
_guard_fingerprint() {
    local path="$1" fp t
    if [ -L "$path" ]; then
        fp="link:$(readlink "$path" | _guard_digest)"
        t=$(_guard_resolve "$path") || t=""
        if [ -n "$t" ] && [ -f "$t" ] && _guard_in_root "$t"; then
            fp="$fp:$(_guard_file_fp "$t")"
        fi
        printf '%s' "$fp"
    elif [ -f "$path" ]; then
        _guard_file_fp "$path"
    else
        printf 'other'
    fi
}

# Usage: _guard_record <file> <key>
# Prints one snapshot record for <file> under the name <key>. The key comes
# from inside the sandbox: every control byte (NUL, TAB and newline included)
# becomes '?', so one file is always one TAB-separated record and one report
# line, and a crafted name can neither forge nor hide an entry (the same
# mapping is applied before and after the session).
_guard_record() {
    local rel
    rel=$(printf '%s' "${2#./}" | LC_ALL=C tr '\000-\037\177' '?')
    printf '%s\t%s\n' "$(_guard_fingerprint "$1")" "$rel"
}

# Usage: _guard_record_tree <physical dir> <key prefix>
# Records every file and symlink below a hooks directory (sample hooks and
# nested repositories excluded) under <key prefix>/<path inside the dir>.
_guard_record_tree() {
    local tree="$1" prefix="$2" f
    find "$tree" -name .git -prune -o \( \( -type f -o -type l \) ! -name '*.sample' -print0 \) 2>/dev/null |
    while IFS= read -r -d '' f; do
        _guard_record "$f" "$prefix/${f#"$tree"/}"
    done
}

# core.hooksPath values from the user's global and system git config. Only
# config is read (never hooks or fsmonitor); without git on the host no hook
# can run there, so there is nothing to watch.
_guard_global_hookspaths() {
    command -v git >/dev/null 2>&1 || return 0
    (cd / && git config --global --get-all core.hooksPath 2>/dev/null) || true
    (cd / && git config --system --get-all core.hooksPath 2>/dev/null) || true
}

# Usage: guard_git_snapshot <dir>
# Prints "<fingerprint><TAB><path relative to dir>" for every git config,
# hook, attributes file and gitdir/commondir pointer found in the workspace,
# for every file in a core.hooksPath directory inside it, and for the
# contents of hooks directories that are symlinks into it. Symlinked hooks
# that resolve to a file inside the workspace include that file's content.
# Every .git at any depth is covered (vendored deps and node_modules
# included): a shell prompt that runs `git status` makes any directory the
# user later enters a place where git runs.
# The caller keeps the output in memory (a shell variable), never in a file:
# any temp directory may be inside the writable workspace (a workspace of
# /tmp, or TMPDIR pointing into it), where the agent could rewrite or delete
# the baseline.
guard_git_snapshot() {
    local dir="$1"
    (
        cd "$dir" 2>/dev/null || exit 0
        GUARD_ROOT=$(pwd -P)
        find . -name .git -print0 -prune 2>/dev/null |
        while IFS= read -r -d '' gitpath; do
            # Tag each item: R = a .git entry (its parent is a working tree
            # root), G = a file to record.
            printf 'R%s\0' "$gitpath"
            if [ -d "$gitpath" ] && [ ! -L "$gitpath" ]; then
                find "$gitpath" \
                    \( -name objects -o -name refs -o -name logs -o -name lfs -o -name rr-cache \) -prune \
                    -o \( \( -type f -o -type l \) \
                          \( -name config -o -name config.worktree -o -name commondir \
                             -o -path '*/hooks/*' -o -path '*/info/attributes' \) \
                          ! -name '*.sample' -print0 \) \
                    -o \( -type l \( -name hooks -o -name info \) -print0 \) 2>/dev/null |
                while IFS= read -r -d '' f; do
                    printf 'G%s\0' "$f"
                done
            else
                # A .git file or symlink: a gitdir pointer (worktree, submodule).
                printf 'G%s\0' "$gitpath"
            fi
        done |
        {
            roots=""
            values=$(_guard_global_hookspaths)
            while IFS= read -r -d '' item; do
                path="${item#?}"
                case "$item" in
                    R*)
                        roots="$roots$(dirname "$path")
"
                        continue
                        ;;
                esac
                _guard_record "$path" "$path"
                if [ -L "$path" ]; then
                    # A symlinked hooks/ (or info/) directory: watch what is
                    # in it when it lives inside the workspace.
                    t=$(_guard_resolve "$path") || t=""
                    if [ -n "$t" ] && [ -d "$t" ] && _guard_in_root "$t"; then
                        _guard_record_tree "$t" "$path"
                    fi
                elif [ -f "$path" ] && command -v git >/dev/null 2>&1; then
                    case "$path" in
                        */config|*/config.worktree)
                            values="$values
$(git config --file "$path" --get-all core.hooksPath 2>/dev/null || true)"
                            ;;
                    esac
                fi
            done
            # core.hooksPath directories inside the workspace. A relative
            # value is relative to the working tree root, and a global one
            # applies to every repository, so resolve each value against
            # every root found.
            printf '%s\n' "$values" | while IFS= read -r v; do
                [ -n "$v" ] || continue
                case "$v" in
                    \~/*) v="${HOME:-}/${v#\~/}" ;;
                esac
                case "$v" in
                    /*) printf '%s\n' "$v" ;;
                    *) printf '%s' "$roots" | while IFS= read -r r; do
                           [ -z "$r" ] || printf '%s/%s\n' "$r" "$v"
                       done ;;
                esac
            done | LC_ALL=C sort -u | while IFS= read -r cand; do
                t=$(_guard_resolve "$cand") || continue
                if [ -d "$t" ] && _guard_in_root "$t"; then
                    _guard_record_tree "$t" ".${t#"$GUARD_ROOT"}"
                fi
            done
        }
    ) | LC_ALL=C sort -u || true
}

# Usage: guard_git_report <dir> <snapshot>
# Compares the workspace against a snapshot (the output of guard_git_snapshot,
# possibly empty) taken before the run and warns on stderr about added,
# modified and removed entries. Always returns 0.
guard_git_report() {
    local dir="$1"
    local before="$2"
    local changes
    # "before" and "after" go to awk as one stream split by a marker line.
    # Every record contains a TAB, so no record (and no agent-chosen path)
    # can look like the marker. Paths are chosen inside the sandbox: drop
    # control bytes before they reach the user's terminal.
    changes=$(
        {
            [ -z "$before" ] || printf '%s\n' "$before"
            echo '--after--'
            guard_git_snapshot "$dir"
        } | awk -F '\t' '
            $0 == "--after--" { after = 1; next }
            $0 == "" { next }
            !after { before[$2] = $1; next }
            {
                seen[$2] = 1
                if (!($2 in before)) print $2 "\tadded"
                else if (before[$2] != $1) print $2 "\tmodified"
            }
            END { for (p in before) if (!(p in seen)) print p "\tremoved" }
        ' | LC_ALL=C sort | LC_ALL=C tr -d '\000-\010\013-\037\177' \
          | awk -F '\t' '{ printf "  %-9s %s\n", $2, $1 }'
    ) || changes=""

    if [ -z "$changes" ]; then
        return 0
    fi

    {
        echo
        echo "Warning: git configuration or hooks changed during this session in $dir:"
        printf '%s\n' "$changes"
        echo "Git runs these on the host (outside the sandbox) the next time it is used there. Review them before running git in this directory."
    } >&2
    return 0
}
