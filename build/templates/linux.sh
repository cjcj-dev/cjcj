LD_LIBRARY_PATH=$(_cj_clean "${LD_LIBRARY_PATH-}")
export CANGJIE_HOME="$_cj_home"
export PATH="${CANGJIE_HOME}/bin:${CANGJIE_HOME}/tools/bin${PATH:+:$PATH}:${HOME}/.cjpm/bin"
export LD_LIBRARY_PATH="${CANGJIE_HOME}/runtime/lib/@tuple@:${CANGJIE_HOME}/lib/@tuple@:${CANGJIE_HOME}/tools/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
