# shellcheck shell=bash
# =============================================================================
#  DEVELOPER & QA TOOLS (Fmt, Lint, Doctor, Symlinks)
# =============================================================================

_format_manifest() {
    local mode="format"
    local targets=()
    local arg
    for arg in "$@"; do
        if [[ "$arg" == "--check-only" ]]; then
            mode="--check-only"
        elif [[ -n "$arg" ]]; then
            targets+=("$arg")
        fi
    done

    if [[ ${#targets[@]} -eq 0 ]]; then
        targets=("$SCRIPT_DIR/packages/"*/*.conf "$GROUPS_CONF" "$SCRIPT_DIR/"*.conf)
    fi
    local unformatted=0

    # Format packages/*/*.conf, _groups.conf and root *.conf files
    local cfg
    for cfg in "${targets[@]}"; do
        [[ -f "$cfg" ]] || continue
        if [[ "$mode" == "--check-only" ]]; then
            if grep -q '[[:space:]]$' "$cfg" 2>/dev/null || { [[ -s "$cfg" ]] && [[ -n "$(tail -c 1 "$cfg" 2>/dev/null)" ]]; }; then
                unformatted=$((unformatted + 1))
            fi
            continue
        fi
        local tmp_cfg
        tmp_cfg="$(umask 077 && mktemp "${cfg}.XXXXXX")"
        _TRACKED_TMP_FILES+=("$tmp_cfg")
        sed 's/[[:space:]]*$//' "$cfg" > "$tmp_cfg"
        [[ -n "$(tail -c 1 "$tmp_cfg" 2>/dev/null)" ]] && echo "" >> "$tmp_cfg"

        if ! cmp -s "$cfg" "$tmp_cfg"; then
            chmod 644 "$tmp_cfg" 2>/dev/null || true
            mv "$tmp_cfg" "$cfg"
            log_success "Formatted ${cfg##*/}"
        fi
        rm -f "$tmp_cfg"
    done

    if [[ "$mode" == "--check-only" ]]; then
        [[ "$unformatted" -gt 0 ]] && return 1 || return 0
    else
        log_success "Formatting complete."
        exit 0
    fi
}


_lint_manifest() {
    [[ ! -d "$PACKAGES_DIR" ]] && { log_error "Packages directory not found."; exit 1; }
    _ui_header "Running Static Lint Checks"
    local errors=0
    local NON_INTERACTIVE=true

    _preload_all_manifests "$PACKAGES_DIR"

    local valid_groups=() gdir conf_file
    for gdir in "$PACKAGES_DIR"/*; do
        [[ ! -d "$gdir" ]] && continue
        valid_groups+=("$(basename "$gdir")")
    done

    for gdir in "$PACKAGES_DIR"/*; do
        [[ ! -d "$gdir" ]] && continue
        for conf_file in "$gdir"/*.conf; do
            [[ ! -f "$conf_file" ]] && continue
            local rel_file="${conf_file#"$SCRIPT_DIR/"}"
            
            local in_tmpl=false
            while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
                line="${raw_line#"${raw_line%%[![:space:]]*}"}"
                line="${line%"${line##*[![:space:]]}"}"
                if [[ "$in_tmpl" == true && "$line" == "[/template]" ]]; then
                    in_tmpl=false
                    continue
                fi
                if [[ "$line" =~ ^\[(.*)\]$ ]]; then
                    local header="${BASH_REMATCH[1]}"
                    local sec_type="" sec_ident="" sec_mod="" is_valid=0
                    _parse_section_header "$header" sec_type sec_ident sec_mod is_valid
                    if [[ "$is_valid" -eq 0 ]]; then
                        if [[ "$sec_type" == "template" ]]; then
                            in_tmpl=true
                        else
                            in_tmpl=false
                        fi
                    elif [[ "$in_tmpl" == false ]]; then
                        log_error "$rel_file: Invalid section header or modifier syntax: '[$header]'"
                        errors=$((errors + 1))
                    fi
                fi
            done < "$conf_file"

            local bashrc_content="${_CONF_BASHRC["$conf_file"]:-}"
            if [[ -n "$bashrc_content" ]]; then
                if ! bash -n <<< "$bashrc_content" 2>/dev/null; then
                    log_error "$rel_file: [bashrc] block contains syntax errors."
                    errors=$((errors + 1))
                fi
            fi

            local p_scope="${_CONF_PKG_SCOPE["$conf_file"]:-system}"
            case "$p_scope" in
                system|native|user|script) ;;
                *)
                    log_error "$rel_file: Invalid scope '$p_scope'. Allowed scopes: system, native, user, script."
                    errors=$((errors + 1))
                    ;;
            esac
        done
    done

    local -a cfg_list=()
    for cfg in "$SCRIPT_DIR/"*.conf; do
        [[ -f "$cfg" ]] && cfg_list+=("$cfg")
    done
    if [[ -n "${CONFIG_FILE:-}" && -f "${CONFIG_FILE:-}" ]]; then
        local already_in=false
        for c in ${cfg_list[@]+"${cfg_list[@]}"}; do
            [[ "$c" == "$CONFIG_FILE" ]] && already_in=true && break
        done
        [[ "$already_in" == false ]] && cfg_list+=("$CONFIG_FILE")
    fi

    local cfg
    for cfg in ${cfg_list[@]+"${cfg_list[@]}"}; do
        local fname
        fname="$(basename "$cfg")"

        local raw_line line in_tmpl=false cur_sec=""
        while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
            line="${raw_line#"${raw_line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            if [[ "$in_tmpl" == true && "$line" == "[/template]" ]]; then
                in_tmpl=false
                cur_sec=""
                continue
            fi
            if [[ "$line" =~ ^\[(.*)\]$ ]]; then
                local header="${BASH_REMATCH[1]}"
                local sec_type="" sec_ident="" sec_mod="" is_valid=0
                _parse_section_header "$header" sec_type sec_ident sec_mod is_valid
                if [[ "$is_valid" -eq 0 ]]; then
                    cur_sec="$sec_type"
                    if [[ "$sec_type" == "template" ]]; then
                        in_tmpl=true
                    else
                        in_tmpl=false
                    fi
                elif [[ "$in_tmpl" == false ]]; then
                    log_error "Config $fname: Invalid section header or modifier syntax: '[$header]'"
                    errors=$((errors + 1))
                fi
            elif [[ "$cur_sec" == "config" && "$in_tmpl" == false && "$line" == *"="* ]]; then
                [[ -z "$line" || "$line" == '#'* ]] && continue
                local raw_k="${line%%=*}"
                raw_k="${raw_k#"${raw_k%%[![:space:]]*}"}"; raw_k="${raw_k%"${raw_k##*[![:space:]]}"}"
                local k_lower="${raw_k,,}"
                case "$k_lower" in
                    groups|packages|exclude|cond|disable_cond|custom_packages_dir|skills|agents_md|git_user_name|git_email|git_default_branch)
                        if [[ "$raw_k" != "$k_lower" ]]; then
                            log_warn "Config $fname: '$raw_k' in [config] should be lowercase '$k_lower'."
                        fi
                        ;;
                    install_groups)
                        log_error "Config $fname: '$raw_k' is invalid in [config]. Use 'groups = ...' instead."
                        errors=$((errors + 1))
                        ;;
                    install_packages)
                        log_error "Config $fname: '$raw_k' is invalid in [config]. Use 'packages = ...' instead."
                        errors=$((errors + 1))
                        ;;
                    exclude_packages)
                        log_error "Config $fname: '$raw_k' is invalid in [config]. Use 'exclude = ...' instead."
                        errors=$((errors + 1))
                        ;;
                    *)
                        log_error "Config $fname: Unrecognized key '$raw_k' in [config]. Allowed: groups, packages, exclude, cond, disable_cond, custom_packages_dir, skills, agents_md, git_user_name, git_email, git_default_branch."
                        errors=$((errors + 1))
                        ;;
                esac
            fi
        done < "$cfg"
    done

    if [[ -n "${_CONF_PKG_KEYS["global:groups"]:-}" ]]; then
        local raw_ig="${_CONF_PKG_KEYS["global:groups"]//[()]/}"
        local _ig_arr=() g
        read -ra _ig_arr <<< "${raw_ig//,/ }"
        for g in "${_ig_arr[@]}"; do
            [[ -z "$g" ]] && continue
            if [[ " ${valid_groups[*]+"${valid_groups[*]}"} " != *" $g "* ]]; then
                log_error "Configuration references unknown package group: '$g'"
                errors=$((errors + 1))
            fi
        done
    fi

    # Validate packages list
    local -a declared_pkgs=()
    if [[ -n "${_CONF_PKG_KEYS["global:packages"]:-}" ]]; then
        local raw_pkgs="${_CONF_PKG_KEYS["global:packages"]//[()]/}"
        local _pk_arr=() p
        read -ra _pk_arr <<< "${raw_pkgs//,/ }"
        for p in "${_pk_arr[@]}"; do
            [[ -z "$p" ]] && continue
            declared_pkgs+=("$p")
            if ! _find_pkg_manifest "$p" >/dev/null 2>&1; then
                log_error "Configuration references unknown package in 'packages': '$p'"
                errors=$((errors + 1))
            fi
        done
    fi

    # Validate exclude list and check conflicts
    if [[ -n "${_CONF_PKG_KEYS["global:exclude"]:-}" ]]; then
        local raw_ex="${_CONF_PKG_KEYS["global:exclude"]//[()]/}"
        local _ex_arr=() ep
        read -ra _ex_arr <<< "${raw_ex//,/ }"
        for ep in "${_ex_arr[@]}"; do
            [[ -z "$ep" ]] && continue
            if ! _find_pkg_manifest "$ep" >/dev/null 2>&1; then
                log_error "Configuration references unknown package in 'exclude': '$ep'"
                errors=$((errors + 1))
            fi
            if [[ " ${declared_pkgs[*]:-} " == *" $ep "* ]]; then
                log_error "Configuration conflict: Package '$ep' is listed in both 'packages' and 'exclude'."
                errors=$((errors + 1))
            fi
        done
    fi

    if ! _format_manifest "$PACKAGES_DIR"/*/*.conf "$GROUPS_CONF" "$SCRIPT_DIR"/*.conf --check-only; then
        log_warn "Configuration files need formatting. Run './rigrc.sh --format' to fix."
        errors=$((errors + 1))
    fi

    if [[ "${LINT_ONLINE:-false}" == true ]]; then
        if ! command -v curl >/dev/null 2>&1; then
            log_error "curl is required for --lint --online URL checks."
            errors=$((errors + 1))
        else
            log_info "Probing external package installer URLs..."
            local -A _seen_urls=()
            local u_file u_line u_url
            for u_file in "$PACKAGES_DIR"/*/*.conf; do
                [[ -f "$u_file" ]] || continue
                while IFS= read -r u_line; do
                    [[ "$u_line" =~ ^[[:space:]]*(cmd|prep|post|[a-z]+\.(cmd|prep|post))[[:space:]]*= ]] || continue
                    while [[ "$u_line" =~ (https://[^[:space:]\"\'\;\|\&\)]+) ]]; do
                        u_url="${BASH_REMATCH[1]}"
                        local u_prefix="${u_line%%"$u_url"*}"
                        u_line="${u_line#*"$u_url"}"
                        [[ "$u_url" == *'$'* || "$u_url" == *'{'* || "$u_url" == *'%'* ]] && continue
                        [[ "$u_prefix" =~ (^|[[:space:]\'\"])deb(-src)?[[:space:]]+(\[[^]]*\][[:space:]]+)?$ ]] && continue
                        [[ -n "${_seen_urls["$u_url"]:-}" ]] && continue
                        _seen_urls["$u_url"]=1
                        if ! curl -fsSLI --proto '=https' --tlsv1.2 --connect-timeout 5 --max-time 10 -o /dev/null "$u_url" 2>/dev/null \
                          && ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 5 --max-time 10 --range 0-0 -o /dev/null "$u_url" 2>/dev/null; then
                            log_error "Unreachable URL in ${u_file#"$SCRIPT_DIR/"}: $u_url"
                            errors=$((errors + 1))
                        fi
                    done
                done < "$u_file"
            done
        fi
    fi

    if [[ "$errors" -eq 0 ]]; then
        log_success "Lint passed with 0 errors."
        exit 0
    else
        log_error "Lint found ${errors} error(s)."
        exit 1
    fi
}


_doctor_check() {
    _ui_header "System Diagnostics"
    local warnings=0 errors=0

    # 1. Shell & Prerequisites
    printf "\n  %s[1/6]%s %s\n" "${CLR_MUTED}" "${RESET}" "${BOLD}Shell and Core Tools${RESET}"
    if [[ "${BASH_VERSINFO[0]}" -ge 4 ]]; then
        log_success "Bash version: ${BASH_VERSION}"
    else
        log_error "Bash version ${BASH_VERSION} is not supported. Bash 4.0 or newer is required."
        errors=$((errors + 1))
    fi

    local tool
    for tool in git curl stow awk tar gzip; do
        if command -v "$tool" >/dev/null 2>&1; then
            log_success "Available: $tool (${CLR_MUTED}$(command -v "$tool")${RESET})"
        else
            log_warn "Missing: $tool"
            warnings=$((warnings + 1))
        fi
    done

    # 2. Package Managers & Lock State
    printf "\n  %s[2/6]%s %s\n" "${CLR_MUTED}" "${RESET}" "${BOLD}Package Managers & Lock State${RESET}"
    local pm_found=0 pm
    for pm in apt dnf pacman apk brew mise; do
        if command -v "$pm" >/dev/null 2>&1; then
            log_success "Package manager found: ${BOLD}$pm${RESET}"
            pm_found=$((pm_found + 1))
        fi
    done
    [[ $pm_found -eq 0 ]] && { log_warn "No supported package manager found (apt/dnf/pacman/apk/brew/mise)."; warnings=$((warnings + 1)); }

    # 3. Network & GitHub API Reachability
    printf "\n  %s[3/6]%s %s\n" "${CLR_MUTED}" "${RESET}" "${BOLD}Network & Rate-Limit Diagnostics${RESET}"
    if _check_network; then
        log_success "Internet connectivity: reachable"
    else
        log_warn "Internet connectivity: unreachable or restricted"
        warnings=$((warnings + 1))
    fi

    if command -v curl >/dev/null 2>&1; then
        local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
        local gh_resp
        if [[ -n "$token" ]]; then
            gh_resp="$(curl --proto '=https' --tlsv1.2 -sSL -i --connect-timeout 3 --max-time 5 -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") https://api.github.com/rate_limit 2>/dev/null || true)"
        else
            gh_resp="$(curl --proto '=https' --tlsv1.2 -sSL -i --connect-timeout 3 --max-time 5 https://api.github.com/rate_limit 2>/dev/null || true)"
        fi
        if [[ -n "$gh_resp" ]]; then
            local rem_limit="" total_limit=""
            if [[ "$gh_resp" =~ [Xx]-[Rr]atelimit-[Rr]emaining:[[:space:]]*([0-9]+) ]]; then
                rem_limit="${BASH_REMATCH[1]}"
            fi
            if [[ "$gh_resp" =~ [Xx]-[Rr]atelimit-[Ll]imit:[[:space:]]*([0-9]+) ]]; then
                total_limit="${BASH_REMATCH[1]}"
            fi
            if [[ -n "$rem_limit" ]]; then
                local limit_info="${rem_limit}"
                [[ -n "$total_limit" ]] && limit_info="${rem_limit}/${total_limit}"
                if [[ "$rem_limit" -gt 0 ]]; then
                    log_success "GitHub API reachable (Rate limit remaining: ${limit_info})"
                else
                    log_warn "GitHub API rate limit exhausted (0 remaining). Set GITHUB_TOKEN to resolve."
                    warnings=$((warnings + 1))
                fi
            else
                log_success "GitHub API reachable"
            fi
        else
            log_warn "GitHub API unreachable or timed out."
            warnings=$((warnings + 1))
        fi
    fi

    # 4. Environment & Directories
    printf "\n  %s[4/6]%s %s\n" "${CLR_MUTED}" "${RESET}" "${BOLD}Environment and Directories${RESET}"
    if [[ ":${_ORIG_PATH:-$PATH}:" == *":$HOME/.local/bin:"* ]]; then
        log_success "PATH contains $HOME/.local/bin"
    else
        log_warn "PATH does not include $HOME/.local/bin"
        warnings=$((warnings + 1))
    fi

    local d
    for d in "$HOME/.local/bin" "${XDG_CONFIG_HOME:-$HOME/.config}" "${XDG_DATA_HOME:-$HOME/.local/share}" "${XDG_CACHE_HOME:-$HOME/.cache}" "${XDG_STATE_HOME:-$HOME/.local/state}"; do
        if [[ -d "$d" ]]; then
            log_success "Directory exists: ${d}"
        else
            if [[ "${1:-}" == "--fix" || "${2:-}" == "--fix" ]]; then
                mkdir -p "$d"
                log_success "Created missing directory: ${d}"
            else
                log_warn "Directory missing: ${d}"
                warnings=$((warnings + 1))
            fi
        fi
    done

    # 5. Broken Symlink Check
    printf "\n  %s[5/6]%s %s\n" "${CLR_MUTED}" "${RESET}" "${BOLD}Symlink Integrity${RESET}"
    local broken_links=() link target_l
    while IFS= read -r -d '' link; do
        if [[ ! -e "$link" ]]; then
            target_l="$(readlink "$link" 2>/dev/null || true)"
            if [[ "$target_l" == "$DOTFILES_DIR"* || "$target_l" == *"/.dotfiles/"* ]]; then
                broken_links+=("$link")
            fi
        fi
    done < <(find "$HOME" -maxdepth 1 -type l -print0 2>/dev/null; [[ -d "${XDG_CONFIG_HOME:-$HOME/.config}" ]] && find "${XDG_CONFIG_HOME:-$HOME/.config}" -maxdepth 4 -type l -print0 2>/dev/null)

    if [[ ${#broken_links[@]} -eq 0 ]]; then
        log_success "No broken symlinks found."
    else
        if [[ "${1:-}" == "--fix" || "${2:-}" == "--fix" ]]; then
            for link in "${broken_links[@]}"; do
                rm -f "$link"
                log_success "Removed broken symlink: $link"
            done
        else
            log_warn "Found ${#broken_links[@]} broken symlink(s):"
            for link in "${broken_links[@]}"; do
                printf "    %s %s\n" "${CLR_MUTED}${SYM_BULLET}${RESET}" "$link"
            done
            log_info "Run './rigrc.sh --doctor --fix' or './rigrc.sh --clean-symlinks' to remove them."
            warnings=$((warnings + 1))
        fi
    fi

    # 6. Manifest Inventory Audit
    printf "\n  %s[6/6]%s %s\n" "${CLR_MUTED}" "${RESET}" "${BOLD}Package Inventory Audit${RESET}"
    if [[ -d "$PACKAGES_DIR" ]]; then
        local total_pkgs=0 installed_pkgs=0 sys_total=0 sys_inst=0 usr_total=0 usr_inst=0
        local gdir conf_file pkg bin scope
        for gdir in "$PACKAGES_DIR"/*; do
            [[ ! -d "$gdir" ]] && continue
            for conf_file in "$gdir"/*.conf; do
                [[ ! -f "$conf_file" ]] && continue
                total_pkgs=$((total_pkgs + 1))
                pkg="${conf_file##*/}"; pkg="${pkg%.conf}"
                _parse_manifest_file "$conf_file" "$pkg"
                bin="${pkg_bin:-$pkg}"
                scope="$pkg_scope"
                if [[ "$scope" == "user" ]]; then
                    usr_total=$((usr_total + 1))
                    if _check_bins_scoped "$bin" "user"; then
                        usr_inst=$((usr_inst + 1))
                        installed_pkgs=$((installed_pkgs + 1))
                    fi
                elif [[ "$scope" == "system" ]]; then
                    sys_total=$((sys_total + 1))
                    if _check_bins_scoped "$bin" "system"; then
                        sys_inst=$((sys_inst + 1))
                        installed_pkgs=$((installed_pkgs + 1))
                    fi
                else
                    if _check_bins "$bin"; then
                        installed_pkgs=$((installed_pkgs + 1))
                    fi
                fi
            done
        done
        log_info "Package inventory: ${installed_pkgs}/${total_pkgs} installed (system: ${sys_inst}/${sys_total}, user: ${usr_inst}/${usr_total})."
    else
        log_warn "Packages directory not found. Skipping inventory audit."
        warnings=$((warnings + 1))
    fi

    _ui_header "Diagnostic Results"
    if [[ $errors -eq 0 ]]; then
        log_success "Diagnostics passed: ${warnings} warning(s), 0 error(s)."
        exit 0
    else
        log_error "Diagnostics failed: ${errors} error(s), ${warnings} warning(s)."
        exit 1
    fi
}

_clean_broken_symlinks() {
    log_info "Scanning for broken dotfile symlinks..."
    local link target_l count=0
    while IFS= read -r -d '' link; do
        if [[ ! -e "$link" ]]; then
            target_l="$(readlink "$link" 2>/dev/null || true)"
            if [[ "$target_l" == "$DOTFILES_DIR"* || "$target_l" == *"/.dotfiles/"* ]]; then
                if [[ "$DRY_RUN" == true ]]; then
                    log_action "Would remove broken symlink: ${link}"
                else
                    log_info "Removing broken symlink: ${link}"
                    rm -f "$link"
                fi
                count=$((count + 1))
            fi
        fi
    done < <(find "$HOME" -maxdepth 1 -type l -print0 2>/dev/null; [[ -d "${XDG_CONFIG_HOME:-$HOME/.config}" ]] && find "${XDG_CONFIG_HOME:-$HOME/.config}" -maxdepth 4 -type l -print0 2>/dev/null)
    if [[ "$DRY_RUN" == true ]]; then
        log_action "Dry-run: would remove ${count} broken symlink(s)."
    else
        log_success "Removed ${count} broken symlink(s)."
    fi
    exit 0
}

_json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

_export_diagnostics() {
    local outfile="${1:-dotfiles-diagnostics.json}"
    local distro arch pm conds env_val ts
    ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date)"
    distro="$(_get_distro_name)"
    arch="$(_get_arch)"
    pm="$(_detect_pm)"
    conds="$(_get_detected_conds)"
    env_val="$(_get_env)"

    cat << EOF > "$outfile"
{
  "timestamp": "$(_json_escape "$ts")",
  "rigrc_version": "$(_json_escape "$RIGRC_VERSION")",
  "distro": "$(_json_escape "$distro")",
  "arch": "$(_json_escape "$arch")",
  "package_manager": "$(_json_escape "$pm")",
  "conditions": "$(_json_escape "$conds")",
  "environment": "$(_json_escape "$env_val")",
  "bash_version": "$(_json_escape "$BASH_VERSION")",
  "failed_packages": [
$(local i=0; for fp in ${_FAILED_PACKAGES[@]+"${_FAILED_PACKAGES[@]}"}; do
    local r="${_FAILURE_REASONS["$fp"]:-unknown}"
    [[ $i -gt 0 ]] && printf ',\n'
    printf '    {"package": "%s", "reason": "%s"}' "$(_json_escape "$fp")" "$(_json_escape "$r")"
    i=$((i+1))
  done)
  ]
}
EOF
    log_success "Exported diagnostics to ${outfile}"
    exit 0
}
