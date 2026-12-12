if [ -n "${CANGJIE_HOME-}" ] && [ -n "${DYLD_LIBRARY_PATH-}" ]; then
    export DYLD_LIBRARY_PATH="$(_cj_clean "$DYLD_LIBRARY_PATH")"
fi
DYLD_FALLBACK_LIBRARY_PATH=$(_cj_clean "${DYLD_FALLBACK_LIBRARY_PATH-}")
export CANGJIE_HOME="$_cj_home"
export PATH="${CANGJIE_HOME}/bin:${CANGJIE_HOME}/tools/bin${PATH:+:$PATH}:${HOME}/.cjpm/bin"
export DYLD_FALLBACK_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/@tuple@:${CANGJIE_HOME}/lib/@tuple@:${CANGJIE_HOME}/third_party/llvm/lib:${CANGJIE_HOME}/third_party/python/lib:${CANGJIE_HOME}/tools/lib${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"

if [ -z "${SDKROOT+x}" ]; then
    _cj_sdkroot=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
    if [ -n "$_cj_sdkroot" ]; then
        SDKROOT="$_cj_sdkroot"
        export SDKROOT
    fi
    unset _cj_sdkroot
fi
xattr -dr com.apple.quarantine "$CANGJIE_HOME"/* >/dev/null 2>&1 || true
codesign -s - -f --preserve-metadata=entitlements,requirements,flags,runtime \
    "$CANGJIE_HOME/third_party/llvm/bin/debugserver" >/dev/null 2>&1 || true
