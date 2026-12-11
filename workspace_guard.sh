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

# Symlinks are fingerprinted by their target and never followed, so a link
# planted by the agent cannot make the host read an arbitrary file. Regular
# files also record the executable bit: git only runs executable hooks, so a
# chmod +x on an existing hook activates it without changing its content.
_guard_fingerprint() {
    local path="$1"
    if [ -L "$path" ]; then
        printf 'link:%s' "$(readlink "$path" | _guard_digest)"
    elif [ -f "$path" ]; then
        if [ -x "$path" ]; then printf '%s' 'x:'; else printf '%s' '-:'; fi
        _guard_digest < "$path"
    else
        printf 'other'
    fi
}

# Usage: guard_mktemp_outside <dir>
# Prints the path of a new temp file that is not inside <dir> (mktemp honors
# $TMPDIR, which may point into the workspace, where the agent could delete
# or rewrite it).
guard_mktemp_outside() {
    local dir="$1" f parent
    f=$(mktemp) || return 1
    parent=$(cd "$(dirname "$f")" 2>/dev/null && pwd -P) || parent=""
    if [ -n "$parent" ] && [ "$parent" != "$dir" ] && ! _guard_is_inside "$parent" "$dir"; then
        printf '%s\n' "$f"
        return 0
    fi
    rm -f "$f"
    mktemp /tmp/sealock.XXXXXX
}

# Usage: guard_git_snapshot <dir> <outfile>
# Writes "<fingerprint><TAB><path relative to dir>" for every git config,
# hook, attributes file and gitdir/commondir pointer found in the workspace.
# Every .git at any depth is covered (vendored deps and node_modules
# included): a shell prompt that runs `git status` makes any directory the
# user later enters a place where git runs.
guard_git_snapshot() {
    local dir="$1"
    local out="$2"
    : > "$out"
    (
        cd "$dir" 2>/dev/null || exit 0
        find . -name .git -print0 -prune 2>/dev/null |
        while IFS= read -r -d '' gitpath; do
            if [ -d "$gitpath" ] && [ ! -L "$gitpath" ]; then
                find "$gitpath" \
                    \( -name objects -o -name refs -o -name logs -o -name lfs -o -name rr-cache \) -prune \
                    -o \( \( -type f -o -type l \) \
                          \( -name config -o -name config.worktree -o -name commondir \
                             -o -path '*/hooks/*' -o -path '*/info/attributes' \) \
                          ! -name '*.sample' -print0 \) \
                    -o \( -type l \( -name hooks -o -name info \) -print0 \) 2>/dev/null
            else
                # A .git file or symlink: a gitdir pointer (worktree, submodule).
                printf '%s\0' "$gitpath"
            fi
        done |
        while IFS= read -r -d '' path; do
            # The path is chosen inside the sandbox. Replace every control byte
            # (NUL, TAB and newline included) with '?' so one file is always one
            # TAB-separated record and one report line: a name containing a
            # newline or TAB can neither forge/hide an entry nor corrupt the
            # before/after diff keying (the same mapping is applied both times).
            rel=$(printf '%s' "${path#./}" | LC_ALL=C tr '\000-\037\177' '?')
            printf '%s\t%s\n' "$(_guard_fingerprint "$path")" "$rel"
        done
    ) | LC_ALL=C sort > "$out"
}

# Usage: guard_git_report <dir> <snapshot-file>
# Compares the workspace against a snapshot taken before the run and warns on
# stderr about added, modified and removed entries. Always returns 0.
guard_git_report() {
    local dir="$1"
    local before="$2"
    if [ -z "$before" ]; then
        return 0
    fi
    if [ ! -f "$before" ]; then
        {
            echo
            echo "Warning: the git snapshot taken before this session ($before) is gone, so sealock cannot tell whether git configuration or hooks in $dir changed."
            echo "Review .git/config and .git/hooks before running git in this directory."
        } >&2
        return 0
    fi

    local after changes
    after=$(guard_mktemp_outside "$dir") || return 0
    guard_git_snapshot "$dir" "$after"
    # Paths are chosen inside the sandbox: drop control bytes before they
    # reach the user's terminal. Records are told apart by file name, not
    # by FNR, so an empty "before" snapshot still counts as the baseline.
    changes=$(awk -F '\t' '
        FILENAME == ARGV[1] { before[$2] = $1; next }
        {
            seen[$2] = 1
            if (!($2 in before)) print $2 "\tadded"
            else if (before[$2] != $1) print $2 "\tmodified"
        }
        END { for (p in before) if (!(p in seen)) print p "\tremoved" }
    ' "$before" "$after" | LC_ALL=C sort | LC_ALL=C tr -d '\000-\010\013-\037\177' \
        | awk -F '\t' '{ printf "  %-9s %s\n", $2, $1 }') || changes=""
    rm -f "$after"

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
