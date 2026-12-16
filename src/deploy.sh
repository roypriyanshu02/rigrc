# shellcheck shell=bash
# =============================================================================
#  DEPLOYMENT MODULES (Atomic Writes, Templates, Stow, Rollback)
# =============================================================================

# Portable canonical path resolver (GNU realpath / readlink -f / POSIX fallback)
_realpath() {
    local p="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath "$p" 2>/dev/null && return 0
    fi
    if readlink -f "$p" >/dev/null 2>&1; then
        readlink -f "$p" 2>/dev/null && return 0
    fi
    if [[ -L "$p" ]]; then
        local dir base target
        dir="${p%/*}"; [[ "$dir" == "$p" ]] && dir="."
        base="${p##*/}"
        target="$(readlink "$p" 2>/dev/null || true)"
        if [[ -n "$target" ]]; then
            [[ "$target" != /* ]] && target="$dir/$target"
            _realpath "$target" && return 0
        fi
    fi
    if [[ -d "$p" ]]; then
        (cd "$p" 2>/dev/null && pwd -P) && return 0
    elif [[ -e "$p" ]]; then
        local d="${p%/*}"; [[ "$d" == "$p" ]] && d="."
        local b="${p##*/}"
        (cd "$d" 2>/dev/null && printf '%s/%s\n' "$(pwd -P)" "$b") && return 0
    fi
    return 1
}

# Merge [tools] entries from an existing mise config into $content (in-memory)
_merge_mise_tools_into_content() {
    local existing_mise="$1" content="$2"
    if [[ -n "$existing_mise" && -f "$existing_mise" ]] && grep -q "^\[tools\]" "$existing_mise"; then
        local tools_block
        tools_block="$(awk '/^\[tools(\..*)?\]/{flag=1; next} /^\[/{flag=0} flag && NF && !/^[[:space:]]*#/{print}' "$existing_mise")"
        if [[ -n "$tools_block" ]]; then
            if printf '%s' "$content" | grep -q "^\[tools\]"; then
                content="$(TOOLS_BLOCK="$tools_block" awk '
                    BEGIN {
                        n = split(ENVIRON["TOOLS_BLOCK"], tlines, "\n")
                    }
                    {
                        lines[NR] = $0
                        line = $0
                        sub(/^[[:space:]]+/, "", line)
                        if (match(line, /^[^[:space:]=]+[[:space:]]*=/)) {
                            k = line
                            sub(/[[:space:]]*=.*$/, "", k)
                            existing[k] = 1
                        }
                    }
                    END {
                        for (i = 1; i <= NR; i++) {
                            print lines[i]
                            if (lines[i] ~ /^\[tools\]/) {
                                for (j = 1; j <= n; j++) {
                                    tl = tlines[j]
                                    if (tl == "") continue
                                    tk = tl
                                    sub(/=.*/, "", tk)
                                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", tk)
                                    if (tk != "" && !(tk in existing)) {
                                        print tl
                                        existing[tk] = 1
                                    }
                                }
                            }
                        }
                    }
                ' <<< "$content")"$'\n'
            else
                content="${content%$'\n'}"$'\n\n[tools]\n'"${tools_block}"$'\n'
            fi
        fi
    fi
    printf '%s' "$content"
}

# ---------------------------------------------------------------------------
# Atomic File Writer & Backup Manager
# ---------------------------------------------------------------------------
_backup_file() {
    local dest="$1" rel="$2"
    _get_backup_dir
    if [[ "$rel" == */* ]]; then
        mkdir -p "$BACKUP_DIR/${rel%/*}"
    else
        mkdir -p "$BACKUP_DIR"
    fi
    mv "$dest" "$BACKUP_DIR/$rel"
    BACKUP_COUNT=$((BACKUP_COUNT + 1))
}

_write_file() {
    local target="$1" content="$2" flags="${3:-}"
    local dest="${target/#\~/$HOME}"

    if [[ "$dest" =~ (^|/)\.\.(/|$) ]]; then
        log_error "Refusing path traversal in target: ${target}"
        return 1
    fi

    # Ensure single trailing newline if missing while preserving template formatting
    if [[ -n "$content" && "$content" != *$'\n' ]]; then
        content+=$'\n'
    fi

    # System-scoped target path (e.g. /etc/sysctl.d/...) - direct root write bypassing stow
    if [[ "$dest" != "$HOME/"* && "$dest" != "$HOME" ]]; then
        if [[ "$flags" == *once* && "$FORCE" != true ]] && [[ -f "$dest" ]]; then
            log_info "Already exists, skipping: ${dest}"
            return
        fi
        if [[ -f "$dest" ]] && printf '%s' "$content" | cmp -s - "$dest"; then
            log_info "Up to date: ${dest}"
            return
        fi
        if [[ "$DRY_RUN" == true ]]; then
            log_action "Would write system file: ${dest}"
        else
            local tmp
            tmp="$(mktemp "${TMPDIR:-/tmp}/dotfiles_sys_XXXXXX")"
            _TRACKED_TMP_FILES+=("$tmp")
            printf '%s' "$content" > "$tmp"
            _sudo mkdir -p "${dest%/*}"
            _sudo install -m 644 "$tmp" "$dest"
            rm -f "$tmp"
            log_success "Wrote system file: ${dest}"
        fi
        return
    fi

    local rel="${dest#"$HOME/"}"
    while [[ "$rel" == /* ]]; do rel="${rel#/}"; done
    dest="$HOME/$rel"

    local direct_home=false write_target="$DOTFILES_DIR/$rel"
    if [[ "$rel" == ".agents/"* ]]; then
        direct_home=true
        write_target="$dest"
        _unfold_agent_symlinks
    fi

    # Preserve dynamic mise tools if overwriting config.toml
    if [[ "$direct_home" != true && "$rel" == ".config/mise/config.toml" ]]; then
        local existing_mise=""
        if [[ -f "$write_target" ]]; then
            existing_mise="$write_target"
        elif [[ -f "$dest" || -L "$dest" ]]; then
            local rdest
            rdest="$(_realpath "$dest" || true)"
            [[ -n "$rdest" && -f "$rdest" ]] && existing_mise="$rdest"
        fi
        if [[ -n "$existing_mise" ]]; then
            content="$(_merge_mise_tools_into_content "$existing_mise" "$content")"
            [[ -n "$content" && "$content" != *$'\n' ]] && content+=$'\n'
        fi
    fi

    # "once": create only if absent (bypassed if FORCE=true)
    if [[ "$flags" == *once* && "$FORCE" != true && -f "$write_target" && ( "$direct_home" != true || ! -L "$write_target" ) ]]; then
        log_info "Already exists, skipping: ${rel}"
    elif [[ -f "$write_target" && ( "$direct_home" != true || ! -L "$write_target" ) ]] && printf '%s' "$content" | cmp -s - "$write_target"; then
        log_info "Up to date: ${rel}"
    else
        if [[ "${SHOW_DIFF:-false}" == true && -f "$write_target" && ( "$direct_home" != true || ! -L "$write_target" ) ]]; then
            diff -u "$write_target" <(printf '%s' "$content") >&2 || true
        fi
        if [[ "$DRY_RUN" == true ]]; then
            if [[ "$direct_home" == true ]]; then
                if [[ -f "$dest" && ! -L "$dest" ]]; then
                    log_action "Would back up existing file: ${target}"
                elif [[ -L "$dest" ]]; then
                    log_action "Would remove obsolete symlink: ${target}"
                fi
            fi
            log_action "Would write template: ${target}"
        else
            if [[ "$direct_home" == true ]]; then
                if [[ -f "$dest" && ! -L "$dest" ]]; then
                    _backup_file "$dest" "$rel"
                    log_action "Backed up existing file: ${target}"
                elif [[ -L "$dest" ]]; then
                    rm -f "$dest"
                fi
            fi
            mkdir -p "$(dirname "$write_target")"
            local tmp
            tmp="$(mktemp "${write_target}.XXXXXX")"
            _TRACKED_TMP_FILES+=("$tmp")
            printf '%s' "$content" > "$tmp"
            case "$rel" in
                .ssh/*|.gnupg/*|.docker/*|.cloudflared/*)
                    chmod 600 "$tmp" 2>/dev/null || true
                    ;;
                *)
                    chmod 640 "$tmp" 2>/dev/null || true
                    ;;
            esac
            mv "$tmp" "$write_target"
            printf '%s%s %s\n' "${LOG_INDENT:-    }" "${CLR_MUTED}↳${RESET}" "${CLR_MUTED}${target}${RESET}" >&2
        fi
    fi

    [[ "$direct_home" == true ]] && return 0

    # Back up and clear pre-existing regular file in $HOME before stow symlinks it
    if [[ -f "$dest" && ! -L "$dest" ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            log_action "Would back up existing file: ${target}"
        else
            _backup_file "$dest" "$rel"
            log_action "Backed up existing file: ${target}"
        fi
    elif [[ -L "$dest" ]]; then
        local real_dest real_stow
        real_dest="$(_realpath "$dest" || true)"
        real_stow="$(_realpath "$write_target" || true)"
        if [[ -n "$real_stow" && "$real_dest" != "$real_stow" ]]; then
            if [[ "$DRY_RUN" == true ]]; then
                log_action "Would remove obsolete symlink: ${target}"
            else
                rm -f "$dest"
            fi
        fi
    fi
}

# ---------------------------------------------------------------------------
# Rollback Engine: Restores timestamped backup snapshots
# ---------------------------------------------------------------------------
_rollback_latest_backup() {
    local target_snap="${1:-}"
    local bak_root="$HOME/.dotfiles.bak"
    if [[ ! -d "$bak_root" ]]; then
        log_error "No backup directory found at ${bak_root}."
        return 1
    fi

    local snapshots=()
    local sdir
    while IFS= read -r sdir; do
        [[ -n "$sdir" && -d "$sdir" ]] && snapshots+=("$sdir")
    done < <(find "$bak_root" -mindepth 1 -maxdepth 1 -type d | sort -r)

    if [[ ${#snapshots[@]} -eq 0 ]]; then
        log_error "No backup snapshots found in ${bak_root}."
        return 1
    fi

    local chosen_bak=""
    if [[ -n "$target_snap" ]]; then
        if [[ "$target_snap" != */* && "$target_snap" != *".."* && -d "$bak_root/$target_snap" ]]; then
            chosen_bak="$bak_root/$target_snap"
        else
            log_error "Specified snapshot '$target_snap' does not exist in ${bak_root}."
            return 1
        fi
    elif [[ ${#snapshots[@]} -eq 1 || "${NON_INTERACTIVE:-false}" == true || ! -t 0 ]]; then
        chosen_bak="${snapshots[0]}"
    else
        local snap_names=()
        local s
        for s in "${snapshots[@]}"; do
            snap_names+=("${s##*/}")
        done
        local sel
        sel="$(_ui_select "Select backup snapshot to restore:" "${snap_names[@]}")"
        chosen_bak="$bak_root/$sel"
    fi

    log_info "Rolling back from snapshot: ${chosen_bak##*/}"
    local restored_count=0
    local bak_file
    while IFS= read -r -d '' bak_file; do
        local rel="${bak_file#"$chosen_bak/"}"
        [[ "$rel" == ".backup_manifest.json" ]] && continue
        if [[ "$rel" =~ (^|/)\.\.(/|$) || "$rel" == /* ]]; then
            log_warn "Skipping invalid snapshot file path: ${rel}"
            continue
        fi
        local dest="$HOME/$rel"
        if [[ "$rel" == etc/* ]]; then
            dest="/$rel"
            if [[ "$DRY_RUN" == true ]]; then
                log_action "Would restore: ${dest}"
            else
                _sudo mkdir -p "${dest%/*}"
                [[ -L "$dest" ]] && _sudo rm -f "$dest"
                _sudo cp -a "$bak_file" "$dest"
                log_success "Restored: ${dest}"
            fi
        else
            if [[ "$DRY_RUN" == true ]]; then
                log_action "Would restore: ~/${rel}"
            else
                [[ "$rel" == ".agents/"* ]] && _unfold_agent_symlinks
                mkdir -p "${dest%/*}"
                [[ -L "$dest" ]] && rm -f "$dest"
                cp -a "$bak_file" "$dest"
                log_success "Restored: ~/${rel}"
            fi
        fi
        restored_count=$((restored_count + 1))
    done < <(find "$chosen_bak" -type f -print0)

    if [[ $restored_count -eq 0 ]]; then
        log_warn "Backup snapshot was empty."
        return 0
    fi
    if [[ "$DRY_RUN" == true ]]; then
        log_action "Dry-run rollback: would restore ${restored_count} file(s) from ${chosen_bak##*/}."
    else
        log_success "Rollback complete. Restored ${restored_count} file(s) from ${chosen_bak##*/}."
    fi
    return 0
}

_run_tmpl_post_hook() {
    local tmpl_target="$1" tmpl_flags="$2"
    local post_hook=""
    if [[ "$tmpl_flags" =~ post=\"([^\"]+)\" ]]; then
        post_hook="${BASH_REMATCH[1]}"
    elif [[ "$tmpl_flags" =~ post=(.+)$ ]]; then
        post_hook="${BASH_REMATCH[1]}"
    fi
    if [[ -n "$post_hook" ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            log_action "Would run template post hook: $post_hook"
        else
            _run_script "$post_hook" "Running template hook: $tmpl_target" || log_warn "Template hook failed for '$tmpl_target'."
        fi
    fi
}

deploy_package_templates() {
    local conf_file="$1"
    [[ ! -f "$conf_file" ]] && return 0
    local LOG_INDENT="${LOG_INDENT:-    }"
    local SPINNER_INDENT="${SPINNER_INDENT:-    }"
    _preload_manifest_file "$conf_file"

    local tmpl_all="${_CONF_TEMPLATES["$conf_file"]:-}"
    [[ -z "$tmpl_all" ]] && return 0

    local rest="$tmpl_all"
    while [[ -n "$rest" ]]; do
        local template_content=""
        if [[ "$rest" == *"__TMPL_SEP__"* ]]; then
            template_content="${rest%%__TMPL_SEP__*}"
            rest="${rest#*__TMPL_SEP__}"
        else
            template_content="$rest"
            rest=""
        fi
        [[ -z "$template_content" ]] && continue

        local first_line tmpl_target="" tmpl_flags="" content=""
        first_line="${template_content%%$'\n'*}"
        if [[ "$first_line" =~ ^#[[:space:]]*target:[[:space:]]*([^[:space:]]+)([[:space:]]+flags:(.+))? ]]; then
            tmpl_target="${BASH_REMATCH[1]}"
            [[ -n "${BASH_REMATCH[3]:-}" ]] && tmpl_flags="${BASH_REMATCH[3]}"
            content="${template_content#*$'\n'}"
        else
            content="$template_content"
        fi

        if [[ -n "$tmpl_target" && "${_CONF_TMPL_DIS["$tmpl_target"]:-0}" -eq 1 ]]; then
            continue
        fi

        # Check if user config has an explicit override for this template target
        if [[ -n "$tmpl_target" && -n "${_CONF_TMPL_BUF["$tmpl_target"]:-}" ]]; then
            local raw_custom="${_CONF_TMPL_BUF["$tmpl_target"]}"
            while [[ -n "$raw_custom" ]]; do
                local cur_cblock=""
                if [[ "$raw_custom" == *"__TMPL_SEP__"* ]]; then
                    cur_cblock="${raw_custom%%__TMPL_SEP__*}"
                    raw_custom="${raw_custom#*__TMPL_SEP__}"
                else
                    cur_cblock="$raw_custom"
                    raw_custom=""
                fi
                [[ -z "$cur_cblock" ]] && continue
                local cur_cfirst="${cur_cblock%%$'\n'*}"
                if [[ "$cur_cfirst" =~ flags:.*override ]]; then
                    if [[ "$cur_cfirst" =~ ^#[[:space:]]*target:[[:space:]]*([^[:space:]]+)([[:space:]]+flags:(.+))? ]]; then
                        tmpl_target="${BASH_REMATCH[1]}"
                        [[ -n "${BASH_REMATCH[3]:-}" ]] && tmpl_flags="${BASH_REMATCH[3]}"
                        content="${cur_cblock#*$'\n'}"
                    fi
                    break
                fi
            done
        fi

        local tmpl_cond=""
        if [[ "$tmpl_flags" =~ cond=([^[:space:]]+) || "$tmpl_flags" =~ cond:([^[:space:]]+) ]]; then
            tmpl_cond="${BASH_REMATCH[1]}"
        fi
        if [[ -n "$tmpl_cond" ]]; then
            if ! _eval_cond "$tmpl_cond"; then
                log_info "Skipping template (unmet condition $tmpl_cond): $tmpl_target"
                continue
            fi
        fi

        local pkg_name="${conf_file##*/}"; pkg_name="${pkg_name%.conf}"
        local var_name="TEMPLATE_OVERRIDE_${pkg_name^^}"
        var_name="${var_name//[^A-Z0-9_]/_}"
        local override_content="${!var_name:-}"
        [[ -n "$override_content" ]] && content="$override_content"

        if [[ -n "$tmpl_target" ]]; then
            local write_flags="append"
            [[ "$tmpl_flags" == *"once"* ]] && write_flags="once"
            [[ "$tmpl_flags" == *"override"* ]] && write_flags="override"
            _write_file "$tmpl_target" "$content" "$write_flags"
            _run_tmpl_post_hook "$tmpl_target" "$tmpl_flags"
        fi
    done
}

# ---------------------------------------------------------------------------
# Deploy Standalone & Global Templates from User Config
# ---------------------------------------------------------------------------
deploy_global_templates() {
    local global_tmpls="${_CONF_TMPL_BUF["global"]:-}"
    [[ -z "$global_tmpls" ]] && return 0
    local rest="$global_tmpls"
    while [[ -n "$rest" ]]; do
        local template_content=""
        if [[ "$rest" == *"__TMPL_SEP__"* ]]; then
            template_content="${rest%%__TMPL_SEP__*}"
            rest="${rest#*__TMPL_SEP__}"
        else
            template_content="$rest"
            rest=""
        fi
        [[ -z "$template_content" ]] && continue

        local first_line tmpl_target="" tmpl_flags="" content=""
        first_line="${template_content%%$'\n'*}"
        if [[ "$first_line" =~ ^#[[:space:]]*target:[[:space:]]*([^[:space:]]+)([[:space:]]+flags:(.+))? ]]; then
            tmpl_target="${BASH_REMATCH[1]}"
            [[ -n "${BASH_REMATCH[3]:-}" ]] && tmpl_flags="${BASH_REMATCH[3]}"
            content="${template_content#*$'\n'}"
        else
            content="$template_content"
        fi

        case "$tmpl_target" in
            .profile|~/.profile|.bash_profile|~/.bash_profile|.bashrc|~/.bashrc|.inputrc|~/.inputrc)
                continue ;;
        esac

        if [[ -n "$tmpl_target" && "${_CONF_TMPL_DIS["$tmpl_target"]:-0}" -eq 1 ]]; then
            continue
        fi

        local tmpl_cond=""
        if [[ "$tmpl_flags" =~ cond=([^[:space:]]+) || "$tmpl_flags" =~ cond:([^[:space:]]+) ]]; then
            tmpl_cond="${BASH_REMATCH[1]}"
        fi
        if [[ -n "$tmpl_cond" ]]; then
            if ! _eval_cond "$tmpl_cond"; then
                log_info "Skipping template (unmet condition $tmpl_cond): $tmpl_target"
                continue
            fi
        fi

        if [[ -n "$tmpl_target" ]]; then
            local write_flags="append"
            [[ "$tmpl_flags" == *"once"* ]] && write_flags="once"
            [[ "$tmpl_flags" == *"override"* ]] && write_flags="override"
            _write_file "$tmpl_target" "$content" "$write_flags"
            _run_tmpl_post_hook "$tmpl_target" "$tmpl_flags"
        fi
    done
}

_ensure_stow_ignore() {
    [[ "$DRY_RUN" == true ]] && return
    local ignore_file="$DOTFILES_DIR/.stow-local-ignore"
    if [[ ! -f "$ignore_file" ]]; then
        mkdir -p "$DOTFILES_DIR"
        cat << 'EOF' > "$ignore_file"
^\.git(/.*)?$
^/\.agents(/.*)?$
^README.*$
^LICENSE.*$
EOF
    elif ! grep -Eq '^[[:space:]]*\^?/\\?\.agents' "$ignore_file" 2>/dev/null; then
        [[ -s "$ignore_file" && -n "$(tail -c 1 "$ignore_file" 2>/dev/null)" ]] && echo "" >> "$ignore_file"
        printf '%s\n' '^/\.agents(/.*)?$' >> "$ignore_file"
    fi
}

# Materialize legacy stowed symlinks at ~/.agents (or underneath it) pointing into $DOTFILES_DIR/.agents
_unfold_agent_symlinks() {
    local src_root="$DOTFILES_DIR/.agents"
    local dst_root="$HOME/.agents"
    local real_src_root
    real_src_root="$(readlink -f "$src_root" 2>/dev/null || printf '%s' "$src_root")"

    if [[ -L "$dst_root" ]]; then
        local raw_dst real_dst
        raw_dst="$(readlink "$dst_root" 2>/dev/null || true)"
        real_dst="$(readlink -f "$dst_root" 2>/dev/null || true)"
        if [[ "$real_dst" == "$real_src_root" || "$real_dst" == "$real_src_root/"* || "$raw_dst" == *".dotfiles/.agents"* ]]; then
            if [[ "${DRY_RUN:-false}" == true ]]; then
                log_action "Would convert symlinked ~/.agents into a real directory"
                return 0
            fi
            rm -f "$dst_root"
            mkdir -p "$dst_root"
            if [[ -d "$real_dst" ]]; then
                cp -a "$real_dst"/. "$dst_root"/ 2>/dev/null || true
            fi
        fi
    fi

    [[ -d "$dst_root" ]] || return 0

    local lnk raw_lnk real_lnk
    while IFS= read -r -d '' lnk; do
        raw_lnk="$(readlink "$lnk" 2>/dev/null || true)"
        real_lnk="$(readlink -f "$lnk" 2>/dev/null || true)"
        if [[ "$real_lnk" == "$real_src_root" || "$real_lnk" == "$real_src_root/"* || "$raw_lnk" == *".dotfiles/.agents"* ]]; then
            if [[ "${DRY_RUN:-false}" == true ]]; then
                log_action "Would materialize dotfile symlink: ~/.agents/${lnk#"$dst_root/"}"
            elif [[ -d "$real_lnk" ]]; then
                rm -f "$lnk"
                mkdir -p "$lnk"
                cp -a "$real_lnk"/. "$lnk"/ 2>/dev/null || true
            elif [[ -f "$real_lnk" ]]; then
                rm -f "$lnk"
                cp -pf "$real_lnk" "$lnk"
            else
                rm -f "$lnk"
            fi
        fi
    done < <(find "$dst_root" -type l -print0 2>/dev/null)
}

# ---------------------------------------------------------------------------
# Stow deployment: symlink dotfile configs from $DOTFILES_DIR into $HOME
# ---------------------------------------------------------------------------
deploy_stow() {
    [[ "$DRY_RUN" != true ]] && mkdir -p "$DOTFILES_DIR"
    _ensure_stow_ignore
    _unfold_agent_symlinks

    # Clean up and back up any pre-existing unlinked regular files in $HOME before stowing
    local file dest rel real_dest real_stow
    if [[ -d "$DOTFILES_DIR" ]]; then
    while IFS= read -r -d '' file; do
        rel="${file#"$DOTFILES_DIR/"}"
        [[ "$rel" == ".git" || "$rel" == ".git/"* || "$rel" == ".stow-local-ignore" || "$rel" == ".agents" || "$rel" == ".agents/"* ]] && continue
        dest="$HOME/$rel"
        if [[ -e "$dest" || -L "$dest" ]]; then
            # Merge dynamically added tools (e.g. from mise use -g) before backup and symlinking
            if [[ "$DRY_RUN" != true && "$rel" == ".config/mise/config.toml" && -f "$file" ]]; then
                local target_file="$dest"
                [[ -L "$dest" ]] && target_file="$(_realpath "$dest" || true)"
                if [[ -n "$target_file" && -f "$target_file" && "$target_file" != "$file" ]]; then
                    local existing_file_content merged_file_content
                    existing_file_content="$(<"$file")"
                    merged_file_content="$(_merge_mise_tools_into_content "$target_file" "$existing_file_content")"
                    if [[ "$merged_file_content" != "$existing_file_content" ]]; then
                        local _mtmp
                        _mtmp="$(mktemp "${file}.XXXXXX")"
                        _TRACKED_TMP_FILES+=("$_mtmp")
                        printf '%s\n' "${merged_file_content%$'\n'}" > "$_mtmp" && mv "$_mtmp" "$file"
                    fi
                fi
            fi

            if [[ -f "$dest" && ! -L "$dest" ]]; then
                if [[ "$DRY_RUN" == true ]]; then
                    log_action "Would back up existing file before stow: ${rel}"
                else
                    _backup_file "$dest" "$rel"
                    log_action "Backed up existing file before stow: ${rel}"
                fi
            elif [[ -L "$dest" ]]; then
                real_dest="$(_realpath "$dest" || true)"
                real_stow="$(_realpath "$file" || true)"
                if [[ -n "$real_stow" && "$real_dest" != "$real_stow" ]]; then
                    if [[ "$DRY_RUN" == true ]]; then
                        log_action "Would remove obsolete symlink before stow: ${rel}"
                    else
                        rm -f "$dest"
                    fi
                fi
            fi
        fi
    done < <(find "$DOTFILES_DIR" -type f -print0)
    fi

    _deploy_direct_symlinks() {
        [[ -d "$DOTFILES_DIR" ]] || return 0
        local file dest ignore_patterns=()
        if [[ -f "$DOTFILES_DIR/.stow-local-ignore" ]]; then
            local p
            while IFS= read -r p || [[ -n "$p" ]]; do
                p="${p#"${p%%[![:space:]]*}"}"
                p="${p%"${p##*[![:space:]]}"}"
                [[ -z "$p" || "$p" == '#'* ]] && continue
                ignore_patterns+=("$p")
            done < "$DOTFILES_DIR/.stow-local-ignore"
        fi

        while IFS= read -r -d '' file; do
            local rel="${file#"$DOTFILES_DIR/"}"
            [[ "$rel" == ".git" || "$rel" == ".git/"* || "$rel" == ".stow-local-ignore" || "$rel" == ".agents" || "$rel" == ".agents/"* ]] && continue
            local skip=false pat
            for pat in ${ignore_patterns[@]+"${ignore_patterns[@]}"}; do
                if [[ "$rel" =~ $pat || "/$rel" =~ $pat ]]; then
                    skip=true
                    break
                fi
            done
            [[ "$skip" == true ]] && continue

            dest="$HOME/$rel"
            if [[ -d "$dest" && ! -L "$dest" ]]; then
                log_warn "Skipping symlink for '${rel}': destination is an existing directory."
                continue
            fi
            if [[ "$DRY_RUN" == true ]]; then
                log_action "Would link $file to $dest"
            else
                mkdir -p "$(dirname "$dest")"
                ln -sfn "$file" "$dest"
            fi
        done < <(find "$DOTFILES_DIR" -type f -print0)
        if [[ "$DRY_RUN" != true ]]; then
            log_success "Linked dotfiles directly."
        fi
        return 0
    }

    if command -v stow >/dev/null 2>&1; then
        if [[ "$DRY_RUN" == true ]]; then
            log_action "Would link dotfiles with GNU Stow"
        else
            if stow --no-folding -R --target="$HOME" --dir="$DOTFILES_DIR" . 2>/dev/null; then
                log_success "Linked dotfiles with GNU Stow."
            else
                log_warn "GNU Stow encountered conflicts; falling back to direct symlinking..."
                _deploy_direct_symlinks
            fi
        fi
    else
        _deploy_direct_symlinks
    fi
}

# Symlink ~/.agents/AGENTS.md into supported AI CLI global config paths
_sync_agent_instructions() {
    local ag_src="$HOME/.agents/AGENTS.md"
    local ag_pending_dry=false
    local raw_am="${_CONF_PKG_KEYS["global:agents_md"]:-}"
    if [[ -n "$raw_am" ]]; then
        raw_am="${raw_am%\"}"; raw_am="${raw_am#\"}"
        raw_am="${raw_am%\'}"; raw_am="${raw_am#\'}"
        if [[ "$raw_am" == "~" ]]; then
            raw_am="$HOME"
        elif [[ "$raw_am" == "~/"* ]]; then
            raw_am="${HOME}/${raw_am#~/}"
        elif [[ "$raw_am" != /* ]]; then
            local base_dir="$PWD"
            [[ -n "${CONFIG_FILE:-}" && -f "$CONFIG_FILE" ]] && base_dir="$(cd "$(dirname "$CONFIG_FILE")" 2>/dev/null && pwd)"
            raw_am="${base_dir}/$raw_am"
        fi
        if [[ -f "$raw_am" ]]; then
            _write_file "~/.agents/AGENTS.md" "$(cat "$raw_am")" "override"
            [[ "${DRY_RUN:-false}" == true ]] && ag_pending_dry=true
        else
            log_warn "Configured agents_md file not found: ${raw_am}"
        fi
    fi
    [[ -f "$ag_src" || "$ag_pending_dry" == true ]] || return 0
    local ag_link ag_dir
    for ag_link in \
        "$HOME/.gemini/config/AGENTS.md" \
        "$HOME/.codex/AGENTS.md" \
        "$HOME/.config/opencode/AGENTS.md" \
        "$HOME/.copilot/copilot-instructions.md"; do
        ag_dir="${ag_link%/*}"
        [[ ( -e "$ag_dir" || -L "$ag_dir" ) && ! -d "$ag_dir" ]] && continue
        [[ -e "$ag_link" && ! -L "$ag_link" ]] && continue
        if [[ ! -L "$ag_link" || "$(readlink "$ag_link" 2>/dev/null || true)" != "$ag_src" ]]; then
            if [[ "${DRY_RUN:-false}" == true ]]; then
                log_action "Would link global agent instructions: ${ag_link}"
            else
                mkdir -p "$ag_dir" && ln -sfn "$ag_src" "$ag_link"
            fi
        fi
    done
}

# =============================================================================
#  SYSTEM & TOOL INTEGRATIONS (Git, SSH, WSL)
# =============================================================================

configure_git() {
    local name="${1:-${GIT_USER_NAME:-}}"
    local email="${2:-}"

    _git_set() {
        local key="$1" val="$2"
        if [[ "$DRY_RUN" == true ]]; then
            log_action "Would set git ${key}: ${val}"
        else
            git config --global "$key" "$val" || log_warn "Failed to set git config '${key}'."
        fi
    }

    _git_set_if_changed() {
        local key="$1" val="$2"
        [[ -z "$val" ]] && return 0
        local cur_val
        cur_val="$(git config --global "$key" 2>/dev/null || true)"
        if [[ "$val" != "$cur_val" ]]; then
            _git_set "$key" "$val"
            if [[ "$DRY_RUN" != true ]]; then log_success "Set git ${key}: ${val}"; fi
        else
            log_info "Git ${key} already set: ${val}"
        fi
    }

    _git_set_if_changed "user.name" "$name"
    _git_set_if_changed "user.email" "$email"
    [[ -n "${GIT_DEFAULT_BRANCH:-}" ]] && _git_set "init.defaultBranch" "$GIT_DEFAULT_BRANCH"
    [[ -n "${GIT_EDITOR:-}" ]] && _git_set "core.editor" "$GIT_EDITOR"

    if [[ -n "${GIT_SIGNING_KEY:-}" ]]; then
        _git_set "user.signingKey" "$GIT_SIGNING_KEY"
        _git_set "commit.gpgSign" "true"
        if [[ "$DRY_RUN" != true ]]; then log_info "Git commit signing enabled: ${GIT_SIGNING_KEY}"; fi
    fi
}

setup_github_ssh() {
    local email="${1:-}"

    local ssh_dir="$HOME/.ssh"
    local key_path="$ssh_dir/id_ed25519"
    local pub_key_path="${key_path}.pub"
    local key_to_use=""

    if [[ "$DRY_RUN" == true ]]; then
        log_action "Would check existing SSH keys in ${ssh_dir}"
        log_action "Would generate Ed25519 SSH key for '${email:-user@example.com}'"
        log_action "Would add github.com host key to ${ssh_dir}/known_hosts"
        log_action "Would upload public SSH key to GitHub via gh CLI"
        return 0
    fi

    mkdir -p -m 700 "$ssh_dir"

    local existing_key=""
    local k
    for k in "$ssh_dir/id_ed25519" "$ssh_dir/id_rsa" "$ssh_dir/id_ecdsa"; do
        if [[ -f "$k" && -f "${k}.pub" ]]; then
            existing_key="$k"
            break
        fi
    done

    if [[ -n "$existing_key" ]]; then
        log_info "Found existing SSH key: ${existing_key}"
        if _prompt_confirm "Use existing SSH key (${existing_key}) for GitHub?" true; then
            key_to_use="$existing_key"
        fi
    fi

    if [[ -z "$key_to_use" ]]; then
        if [[ -z "$email" ]]; then
            _WARNING_MESSAGES+=("Git email is not configured. SSH key generation was skipped.
    Configure it with: git config --global user.email \"you@example.com\"")
            return 0
        fi

        if [[ -f "$key_path" ]]; then
            log_warn "SSH key '${key_path}' already exists. Skipping key generation."
            key_to_use="$key_path"
        elif _prompt_confirm "Generate new Ed25519 SSH key for GitHub (${email})?" true; then
            ssh-keygen -t ed25519 -C "$email" -f "$key_path" -N "" || {
                log_error "Failed to generate SSH key."
                return 1
            }
            chmod 600 "$key_path"
            chmod 644 "$pub_key_path"
            log_success "Generated SSH key: ${key_path}"
            key_to_use="$key_path"
        else
            log_info "Skipped SSH key generation."
            return 0
        fi
    fi

    if [[ -n "$key_to_use" && -f "$key_to_use" ]]; then
        if command -v ssh-add >/dev/null 2>&1; then
            if [[ -z "${SSH_AUTH_SOCK:-}" ]]; then
                eval "$(ssh-agent -s)" >/dev/null 2>&1 || true
                [[ -n "${SSH_AGENT_PID:-}" ]] && _TRACKED_CHILD_PIDS+=("$SSH_AGENT_PID")
            fi
            ssh-add "$key_to_use" >/dev/null 2>&1 || true
        fi
    fi

    if command -v ssh-keyscan >/dev/null 2>&1 && ! ssh-keygen -F github.com -f "$ssh_dir/known_hosts" >/dev/null 2>&1; then
        log_info "Adding github.com to ${ssh_dir}/known_hosts"
        touch "$ssh_dir/known_hosts" && chmod 600 "$ssh_dir/known_hosts"
        ssh-keyscan -t ed25519,rsa github.com 2>/dev/null >> "$ssh_dir/known_hosts" || true
    fi

    if [[ -n "$key_to_use" && -f "${key_to_use}.pub" ]]; then
        local pub_key="${key_to_use}.pub"
        if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
            if _prompt_confirm "Upload public SSH key to your GitHub account using gh CLI?" true; then
                local title
                title="$(hostname -s 2>/dev/null || echo "dotfiles-key")"
                if gh ssh-key add "$pub_key" --title "$title"; then
                    log_success "SSH public key uploaded to GitHub."
                else
                    log_warn "Could not upload SSH key via gh CLI (key may already exist on GitHub)."
                fi
            fi
        else
            log_info "GitHub CLI (gh) not authenticated. Add key manually:"
            printf '\n  ┌─ %s ──────────────────────────────────────────\n' "${BOLD}Public SSH Key${RESET}"
            printf '  │  %s%s%s\n' "${CLR_ACCENT}" "$(cat "$pub_key")" "${RESET}"
            printf '  └────────────────────────────────────────────────────────\n'
            printf '  Add key to GitHub: %shttps://github.com/settings/ssh/new%s\n\n' "${CLR_PRIMARY}${UNDERLINE:-}" "${RESET}"
        fi
    fi
}

deploy_wsl_conf() {
    [[ ! -f "$SCRIPT_DIR/wsl.conf" ]] && return
    if [[ "$DRY_RUN" == true ]]; then
        log_action "Would deploy wsl.conf -> /etc/wsl.conf"; return
    fi
    if [[ -f /etc/wsl.conf && ! -L /etc/wsl.conf ]]; then
        _get_backup_dir
        mkdir -p "$BACKUP_DIR/etc"
        _sudo cp /etc/wsl.conf "$BACKUP_DIR/etc/wsl.conf"
    fi
    _sudo cp "$SCRIPT_DIR/wsl.conf" /etc/wsl.conf
    _sudo chown root:root /etc/wsl.conf 2>/dev/null || true
    _sudo chmod 644 /etc/wsl.conf
    log_success "Configured /etc/wsl.conf."
}
