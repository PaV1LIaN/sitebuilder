#!/bin/bash
# Runs as the SSH login. Only install(1) needs admin rights during SetupBxWeb.
set -euo pipefail
export PATH=/usr/bin:/bin
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
action=$1
ip=$2
root=$3
nonce=$4
digest=$5
inline=$6
mode=$7
guard=${8:--}
worker=/usr/local/sbin/sitebuilder-test
store=/var/lib/sitebuilder-test

read -r _ _ endpoint _ <<< "${SSH_CONNECTION:-}"
[[ $endpoint == "$ip" ]] || die 'Not the test SSH endpoint specified in the local config.'
[[ $nonce =~ ^[0-9a-f]{32}$ && $digest =~ ^[0-9a-f]{64}$ ]] || die 'Invalid transfer metadata.'
[[ $root == */local/sitebuilder && $(realpath -e -- "$root") == "$root" ]] || die 'Invalid project path.'
[[ $HOME == /* && $HOME != / && $(realpath -e -- "$HOME") == "$HOME" ]] || die 'Invalid SSH home.'
doc=${root%/local/sitebuilder}
[[ "$HOME/" != "$doc/"* && "$store/" != "$doc/"* ]] || die 'Staging and backups must be outside the web root.'
tmp="$HOME/.sitebuilder-upload-$nonce"
file="$tmp/input"

if [[ $action == stage ]]; then
    mkdir -m 0700 -- "$tmp"
    trap 'rm -f -- "$file"; rmdir -- "$tmp"' EXIT
    # Windows PowerShell ends its pipeline with CRLF.
    tr -d '\r\n' | base64 -d > "$file"
    [[ $(sha256sum < "$file") == "$digest  -" ]] || die 'Upload checksum mismatch.'
    trap - EXIT
    echo "STAGED:$nonce"
    exit 0
fi
if [[ $inline != - ]]; then
    mkdir -m 0700 -- "$tmp"
else
    [[ -d $tmp && ! -L $tmp && -O $tmp && -f $file && ! -L $file && -O $file ]] || die 'Upload missing.'
fi
trap 'rm -f -- "$file" "$tmp/output"; rmdir -- "$tmp"' EXIT
if [[ $inline != - ]]; then printf '%s' "$inline" | base64 -d > "$file"; fi
[[ $(sha256sum < "$file") == "$digest  -" ]] || die 'Input checksum mismatch.'
[[ $(stat -c %u "$root") == "$(id -u bxweb)" ]] || die 'Expected SiteBuilder to be owned by bxweb.'
cd /

if [[ $action == setup ]]; then
    [[ $mode == tty ]] || die 'Setup requires an interactive administrator.'
    [[ -x /usr/bin/php && -d /usr/local/sbin ]] || die 'Need /usr/bin/php and /usr/local/sbin.'
    [[ ! -L $worker && ! -L $store ]] || die 'Refusing a symlink.'
    if [[ -e $worker ]]; then
        [[ -f $worker && $(stat -c %u "$worker") == 0 ]] || die 'Unexpected worker owner.'
        grep -qxF '// SiteBuilder test worker v1' "$worker" || die 'Unknown existing worker.'
        [[ $(sha256sum < "$worker") == "$digest  -" ]] || die 'Different worker installed. Ask the administrator to review it.'
    fi
    /usr/bin/php -l "$file"
    /usr/bin/php -r 'exit(PHP_VERSION_ID >= 80100 && function_exists("posix_geteuid") && function_exists("posix_getpwnam") && function_exists("proc_open") ? 0 : 1);' || die 'Need PHP CLI 8.1+ with POSIX and proc_open.'
    if [[ ! -e $store ]]; then
        sudo -- /usr/bin/install -d -o bxweb -g bxweb -m 0700 "$store"
    fi
    [[ $(stat -c '%U:%G:%a' "$store") == bxweb:bxweb:700 && -d $store ]] || die 'Expected a private bxweb state directory.'
    if [[ ! -e $worker ]]; then
        sudo -- /usr/bin/install -o root -g root -m 0755 -T "$file" "$worker"
    fi
    [[ $(stat -c '%U:%G:%a' "$worker") == root:root:755 && $(sha256sum < "$worker") == "$digest  -" ]] || die 'Worker verification failed.'
    echo 'SETUP OK. Run -Action Check -AsBxWeb.'
    exit 0
fi

[[ $action == run && -f $worker && ! -L $worker && $(stat -c '%U:%G:%a' "$worker") == root:root:755 ]] || die 'Install the worker with -Action SetupBxWeb first.'
if [[ $guard != - ]]; then
    # Check before both Plan and Deploy. The worker independently verifies
    # current files and protects against edits during the replacement itself.
    rules=$(printf '%s' "$guard" | base64 -d) || die 'Invalid patch manifest.'
    while read -r name before after; do
        [[ $name =~ ^[a-zA-Z0-9_][a-zA-Z0-9_./-]*$ && $name != *..* &&
           $before =~ ^(-|[0-9a-f]{64})$ && $after =~ ^[0-9a-f]{64}$ ]] || die 'Invalid patch entry.'
        path="$root/$name"
        [[ ! -L $path && $(realpath -m -- "$path") == "$path" ]] || die "Unsafe target: $name"
        current=-
        if [[ -e $path ]]; then
            [[ -f $path && -r $path ]] || die "Cannot verify file: $name"
            current=$(sha256sum < "$path")
            current=${current%% *}
        fi
        [[ $current == "$before" || $current == "$after" ]] || die "Version conflict: $name (sha256=$current). No patch applied."
    done <<< "$rules"
    echo 'Patch base verified.'
fi
options=()
if [[ $mode == batch ]]; then options+=(-n); fi
# The SSH login opens its own private file; sudo reads passwords from the tty.
exec < "$file"
sudo "${options[@]}" -u bxweb -- "$worker" | tr -d '\r' | tee "$tmp/output" | sed -u "/^SB_OK:$nonce$/d"
grep -qxF "SB_OK:$nonce" "$tmp/output" || die 'Missing worker receipt.'
