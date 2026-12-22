# Sourced by mise.toml. `export.sh` runs `python3`, which can be a mise shim that loads
# mise.toml and sources this file again. The guard stops that recursion.
if [ -z "${NESTALGIE_IDF_ENV_LOADING-}" ]; then
    export NESTALGIE_IDF_ENV_LOADING=1
    . "$IDF_PATH/export.sh"
    unset NESTALGIE_IDF_ENV_LOADING
fi
