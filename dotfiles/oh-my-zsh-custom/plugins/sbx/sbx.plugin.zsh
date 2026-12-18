if [[ ${commands[sbx]} ]]; then
  # shellcheck disable=SC2206
  path=(${path} "$(dirname "$(readlink "$(which sbx)")")")
  export LMSTUDIO_BASEURL="${LMSTUDIO_BASEURL:=http://localhost:1234/v1}"

  function _load_lms_api_key() {
    export LMSTUDIO_API_KEY="${LMSTUDIO_API_KEY:=$(op read "op://jrew5nqtk5aqdgupcoxqjuevwu/rbbgcx424dsim3tblf2s3kca34/credential")}"
  }

  function _discover_lms_models() {
    local response
    response=$(curl -sf -H "Authorization: Bearer $LMSTUDIO_API_KEY" "$LMSTUDIO_BASEURL/models" 2>/dev/null) || return 0
    # shellcheck disable=SC2296
    LMSTUDIO_MODELS=("${(@f)$(echo "$response" | jq -r '.data[].id' 2>/dev/null)}")
  }

  LMSTUDIO_MODELS=()
  _lms_discovered=0

  function _ensure_lms_discovered() {
    if (( _lms_discovered )); then return; fi
    _load_lms_api_key
    _discover_lms_models
    _lms_discovered=1
  }

  function _sbx_model_for_dir() {
    local dir="$PWD"
    local model=""
    while true; do
      if [[ -f "$dir/.sbx-model" ]]; then
        model="$(cat "$dir/.sbx-model" 2>/dev/null)"
        break
      fi
      if [[ "$dir" == "$HOME" ]]; then
        break
      fi
      local parent="${dir:h}"
      if [[ "$parent" == "$dir" ]]; then
        break
      fi
      dir="$parent"
    done
    if [[ -n "$model" ]]; then
      print -r -- "$model"
      return 0
    fi
    return 1
  }

  function _sbx_model_available() {
    local model="$1"
    if (( ${#LMSTUDIO_MODELS} == 0 )); then
      return 0
    fi
    if [[ -n "${LMSTUDIO_MODELS[(r)$model]}" ]]; then
      return 0
    fi
    return 1
  }

  function _sbx_ide_xml_query() {
    local file="$1"
    local query="$2"
    xq -x "$query" "$file" 2>/dev/null
  }

  function _sbx_ide_workspace_dirs() {
    if ! command -v xq >/dev/null 2>&1; then
      return 1
    fi

    local dir="$PWD"
    local ide=""
    while true; do
      if [[ -d "$dir/.idea" ]]; then
        ide="${dir}/.idea"
        break
      fi
      if [[ "$dir" == "$HOME" ]]; then
        break
      fi
      local parent="${dir:h}"
      if [[ "$parent" == "$dir" ]]; then
        break
      fi
      dir="$parent"
    done
    if [[ -z "$ide" ]]; then
      return 1
    fi

    local -a files=()
    local f
    # zsh expands unmatched globs to nothing instead of erroring (nomatch)
    setopt null_glob
    for f in "$ide"/*.xml "$ide"/*.iml "$ide"/modules/*.xml "$ide"/modules/*.iml; do
      if [[ -e "$f" ]]; then
        files+=("$f")
      fi
    done
    if (( ${#files[@]} == 0 )); then
      return 1
    fi

    local -a mounts=()
    local -A seen=()
    local fdir url cr resolved stripped m
    local -a urls=()
    local token="\$MODULE_DIR\$"
    local home_token="\$USER_HOME\$"
    for f in "${files[@]}"; do
      fdir="${f:h}"
      urls=()
      cr="$(_sbx_ide_xml_query "$f" '//option[@name="contentRoot"]/@value')"
      while IFS= read -r url; do
        [[ -n "$url" ]] && urls+=("$url")
      done <<< "$cr"
      cr="$(_sbx_ide_xml_query "$f" '//content/@url')"
      while IFS= read -r url; do
        [[ -n "$url" ]] && urls+=("$url")
      done <<< "$cr"

      for url in "${urls[@]}"; do
        resolved="$url"
        resolved="${resolved#file://}"
        stripped="${resolved#"$token"}"
        if [[ "$stripped" != "$resolved" ]]; then
          if [[ -n "$stripped" ]]; then
            resolved="${fdir}${stripped}"
          else
            resolved="${fdir:h}"
          fi
        fi
        stripped="${resolved#"$home_token"}"
        if [[ "$stripped" != "$resolved" ]]; then
          resolved="${HOME}${stripped}"
        fi
        if [[ -n "$resolved" && -d "$resolved" ]]; then
          if [[ -z "${seen[$resolved]:-}" ]]; then
            seen[$resolved]=1
            mounts+=("$resolved")
          fi
        fi
      done
    done

    for m in "${mounts[@]}"; do
      print -r -- "$m"
    done
    if (( ${#mounts[@]} > 0 )); then
      return 0
    fi
    return 1
  }

  # shellcheck disable=SC2154
  function _sbx_run() {
    _ensure_lms_discovered
    local provider="$1"
    local cmd="$2"
    local model=""
    local pass_args=()
    local i=3
    local explicit=0

    while (( i <= $# )); do
      if [[ ${argv[i]} == "--model" && $((i+1 <= $#)) ]]; then
        model="${argv[i+1]}"
        explicit=1
        (( i += 2 ))
      else
        pass_args+=("${argv[i]}")
        (( i += 1 ))
      fi
    done

    if (( ! explicit )); then
      local dir_model
      dir_model="$(_sbx_model_for_dir)"
      if [[ -n "$dir_model" ]]; then
        model="$dir_model"
      fi
    fi

    if [[ -z "$model" ]]; then
      model="${LMSTUDIO_MODELS[1]:-}"
    fi

    if ! _sbx_model_available "$model"; then
      local fallback="${LMSTUDIO_MODELS[1]:-}"
      print -u2 "sbx: model '${model}' not available in LM Studio, falling back to '${fallback}'"
      model="$fallback"
    fi

    local -a ide_mounts=()
    local ide_mount_list
    local d
    ide_mount_list="$(_sbx_ide_workspace_dirs)"
    while IFS= read -r d; do
      [[ -n "$d" ]] && ide_mounts+=("$d")
    done <<< "$ide_mount_list"

    # ensure the current directory is the first ide mount
    local -a final_ide_mounts=()
    final_ide_mounts+=("$PWD")
    local m
    for m in "${ide_mounts[@]}"; do
      if [[ "$m" == "$PWD" ]]; then
        continue
      fi
      final_ide_mounts+=("$m")
    done

    # add references for additional ide mounts to the primary workspace's opencode.json
    local primary="$PWD"
    local -a extra_mounts=()
    local fm
    local -i fidx=0
    local found_extra=0
    for fm in "${final_ide_mounts[@]}"; do
      (( fidx += 1 ))
      if (( fidx == 1 )); then
        primary="$fm"
      else
        extra_mounts+=("$fm")
        found_extra=1
      fi
    done
    if (( found_extra )); then
      local refs_json='{"references":{'
      local -i ri=1
      local first=1
      local em key mount_path entry key_json
      for em in "${extra_mounts[@]}"; do
        key="${em:t}"
        mount_path="$em"
        key_json="$(jq -c -n --arg k "$key" '$k')"
        entry="$(jq -c -n --arg p "$mount_path" '{path: $p, description: "Ide workspace mount"}')"
        if (( first )); then
          first=0
        else
          refs_json="${refs_json},"
        fi
        refs_json="${refs_json}${key_json}:${entry}"
        (( ri += 1 ))
      done
      refs_json="${refs_json}}}"

      local opencode_file="${primary}/opencode.json"
      local tmp_file="${opencode_file}.tmp"
      if [[ -f "$opencode_file" ]]; then
        jq --argjson r "$refs_json" '.references = ((.references // {}) * $r.references)' "$opencode_file" > "$tmp_file" && mv "$tmp_file" "$opencode_file"
      else
        printf '%s' "$refs_json" > "$opencode_file"
      fi
    fi

    sbx run --provider "$provider" --model "$model" "$cmd" "${final_ide_mounts[@]}" -- "${pass_args[@]}"
  }

  function sbxopencode() {
    _sbx_run lms-openai opencode "$@"
  }

  function sbxclaude() {
    _sbx_run lms-anthropic claude "$@"
  }

  function sbxcodex() {
    _sbx_run lms-openai sbx/codex-kit:latest "$@"
  }

  function sbx-models() {
    _ensure_lms_discovered
    if (( ${#LMSTUDIO_MODELS} > 0 )); then
      print -l "${LMSTUDIO_MODELS[@]}"
    else
      print -u2 "no models available"
    fi
  }

  function sbx-global() {
    _ensure_lms_discovered
    if (( $# == 0 )); then
      local model=""
      model="$(cat "$HOME/.sbx-model" 2>/dev/null)"
      if [[ -n "$model" ]]; then
        print -r -- "$model"
        return 0
      fi
      print -u2 "sbx_global: no global model set in ~/.sbx-model"
      return 1
    fi
    local model="$1"
    if ! _sbx_model_available "$model"; then
      print -u2 "sbx_global: '${model}' is not a valid LM Studio model"
      return 1
    fi
    print "$model" > "$HOME/.sbx-model"
    print -r -- "$model"
  }

  function sbx-local() {
    _ensure_lms_discovered
    if (( $# == 0 )); then
      local dir_model
      dir_model="$(_sbx_model_for_dir)"
      if [[ -n "$dir_model" ]]; then
        print -r -- "$dir_model"
        return 0
      fi
      print -u2 "sbx_local: no local model set (.sbx-model)"
      return 1
    fi
    local model="$1"
    if ! _sbx_model_available "$model"; then
      print -u2 "sbx_local: '${model}' is not a valid LM Studio model"
      return 1
    fi
    print "$model" > "$PWD/.sbx-model"
    print -r -- "$model"
  }

  # shellcheck disable=SC2154
  function _sbx_model_complete() {
    _ensure_lms_discovered
    if [[ ${words[CURRENT-1]} == "--model" ]]; then
      compadd -Q -- "${LMSTUDIO_MODELS[@]}"
    elif [[ ${words[CURRENT]} == -* ]]; then
      compadd -Q -- "--model"
    fi
  }
  compdef _sbx_model_complete sbxopencode sbxclaude sbxcodex
fi
