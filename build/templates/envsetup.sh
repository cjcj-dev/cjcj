#!/bin/sh
# Source this file from the SDK root in sh, or from any directory in bash/zsh.
if [ -n "${ZSH_VERSION-}" ]; then
    case ${ZSH_EVAL_CONTEXT-} in
        *:file) _cj_source=$(print -rP -- '%N') ;;
        *) echo "Please source envsetup.sh" >&2; exit 1 ;;
    esac
    case $- in
        *i*)
            if ! command -v compdef >/dev/null 2>&1; then
                autoload -Uz compinit && compinit || true
            fi
            if command -v compdef >/dev/null 2>&1; then
                compdef _gnu_generic cjc cjc-frontend
            fi
            ;;
    esac
elif [ -n "${BASH_VERSION-}" ]; then
    if ! (return 0 2>/dev/null); then
        echo "Please source envsetup.sh" >&2
        exit 1
    fi
    _cj_source=$BASH_SOURCE
else
    case $0 in
        *envsetup.sh) echo "Please source envsetup.sh" >&2; exit 1 ;;
    esac
    if [ ! -f ./envsetup.sh ]; then
        echo "Run '. ./envsetup.sh' from the SDK root" >&2
        return 1
    fi
    _cj_source=./envsetup.sh
fi

# Resolve symlinks without requiring GNU realpath on macOS.
_cj_root() (
    # Keep dirname and readlink available even when the caller has no PATH.
    PATH=${PATH:+$PATH:}/usr/bin:/bin
    file=$1
    while [ -L "$file" ]; do
        target=$(readlink "$file") || exit 1
        case $target in
            /*) file=$target ;;
            *) file=$(dirname "$file")/$target ;;
        esac
    done
    CDPATH='' cd -P "$(dirname "$file")" && pwd -P
)
_cj_home=$(_cj_root "$_cj_source") || return 1

# Use a subshell to keep caller variables, IFS and globbing intact.
_cj_clean() (
    if [ -z "${CANGJIE_HOME-}" ]; then
        printf '%s' "$1"
        exit 0
    fi
    rest=$1
    result=
    while [ -n "$rest" ]; do
        item=${rest%%:*}
        case $rest in
            *:*) rest=${rest#*:} ;;
            *) rest= ;;
        esac
        case $item in
            "${CANGJIE_HOME%/}"/*|"$HOME/.cjpm/bin") continue ;;
        esac
        result=${result}${result:+:}$item
    done
    printf '%s' "$result"
)
PATH=$(_cj_clean "${PATH-}")
@environment@
unset _cj_home _cj_source
unset -f _cj_clean _cj_root
