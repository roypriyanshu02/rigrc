# shellcheck shell=bash
# =============================================================================
#  INSTALLER ENGINE (Package Managers & Batch Queue)
# =============================================================================

_is_file_locked() {
    local f="$1"
    [[ ! -f "$f" ]] && return 1

    # Check if file contains a numeric PID and whether that PID is alive
    if [[ -r "$f" ]]; then
        local pid_val=""
        IFS= read -r pid_val < "$f" 2>/dev/null || true
        pid_val="${pid_val#"${pid_val%%[![:space:]]*}"}"; pid_val="${pid_val%"${pid_val##*[![:space:]]}"}"
        if [[ -n "$pid_val" && "$pid_val" =~ ^[0-9]+$ ]]; then
            if kill -0 "$pid_val" 2>/dev/null || { sudo -n true 2>/dev/null && sudo kill -0 "$pid_val" 2>/dev/null; }; then
                return 0
            else
                # Stale PID file left behind by crashed/abruptly killed process
                return 1
            fi
        fi
    fi

    # 2. Check fuser: verify non-empty PID output (BSD fuser returns 0 even on no match)
    if command -v fuser >/dev/null 2>&1; then
        local fuser_out=""
        fuser_out="$(fuser "$f" 2>/dev/null || true)"
        if [[ -z "$fuser_out" ]] && sudo -n true 2>/dev/null; then
            fuser_out="$(sudo -n fuser "$f" 2>/dev/null || true)"
        fi
        [[ -n "$fuser_out" ]] && return 0
        return 1
    fi

    # 3. Check flock (standard utility for flock/fcntl locks)
    if command -v flock >/dev/null 2>&1; then
        if ! flock -n "$f" -c true >/dev/null 2>&1; then
            return 0
        fi
        return 1
    fi

    return 1
}

_wait_for_pm_lock() {
    local pm="${1:-${_PM:-}}"
    local max_wait="${2:-30}"
    local waited=0
    [[ "$DRY_RUN" == true || -z "$pm" || "$pm" == "unknown" ]] && return 0

    local lock_files=()
    case "$pm" in
        apt|apt-get)
            lock_files=(
                "/var/lib/dpkg/lock-frontend"
                "/var/lib/dpkg/lock"
                "/var/lib/apt/lists/lock"
                "/var/cache/apt/archives/lock"
            ) ;;
        pacman)
            lock_files=("/var/lib/pacman/db.lck") ;;
        dnf)
            lock_files=("/var/run/dnf.pid" "/var/lib/dnf/lock") ;;
        apk)
            lock_files=("/lib/apk/db/lock") ;;
        zypper)
            lock_files=("/var/run/zypp.pid") ;;
        *) return 0 ;;
    esac

    while [[ $waited -lt $max_wait ]]; do
        local locked=false lf
        if [[ "$pm" == "pacman" && -f "/var/lib/pacman/db.lck" ]]; then
            if command -v pgrep >/dev/null 2>&1 && ! pgrep -x pacman >/dev/null 2>&1; then
                log_warn "Stale pacman lock file detected (/var/lib/pacman/db.lck with no active pacman process). Proceeding."
                return 0
            fi
            locked=true
        else
            for lf in "${lock_files[@]}"; do
                if _is_file_locked "$lf"; then
                    locked=true
                    break
                fi
            done
        fi

        [[ "$locked" == false ]] && return 0
        [[ $waited -eq 0 ]] && log_warn "Waiting for package manager lock to release (${pm})..."
        sleep 2
        waited=$(( waited + 2 ))
    done

    log_warn "Package manager lock still held after ${max_wait}s. Proceeding anyway."
    return 0
}

# Wrapper: eval a script-method install command with retry and timeout.
_run_script() {
    local raw_cmd="$1"
    local label="${2:-Script install}"
    local timeout_val="${3:-}"
    [[ -z "$timeout_val" || ! "$timeout_val" =~ ^[0-9]+$ ]] && timeout_val="${INSTALL_TIMEOUT:-300}"
    local SPINNER_INDENT="${SPINNER_INDENT:-      }"
    if [[ "$VERIFY_SCRIPTS" == true || "${REVIEW_INSTALL_SCRIPTS:-false}" == true ]]; then
        log_info "Script target: $label"
        log_info "Command: $raw_cmd"
        if [[ "$NON_INTERACTIVE" == true ]]; then
            log_error "--verify-scripts cannot be bypassed in non-interactive mode (-y)."
            return 1
        fi
        _ui_bell
        local _confirm=""
        if [[ -c /dev/tty ]]; then
            read -r -p "Run this installation script? [y/N] " _confirm < /dev/tty || _confirm="n"
        else
            read -r -p "Run this installation script? [y/N] " _confirm || _confirm="n"
        fi
        if [[ "$_confirm" != [yY]* ]]; then
            log_warn "Skipped $label script."
            return 0
        fi
    fi
    local runner=()
    if command -v timeout >/dev/null 2>&1; then
        if timeout -k 1 1 true >/dev/null 2>&1; then
            runner=(timeout -k 10 "${timeout_val}")
        else
            runner=(timeout "${timeout_val}")
        fi
    elif command -v gtimeout >/dev/null 2>&1; then
        runner=(gtimeout -k 10 "${timeout_val}")
    fi
    local s_rc=0
    _refresh_path
    _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "$label" ${runner[@]+"${runner[@]}"} bash -c "set -eo pipefail; $raw_cmd" </dev/null || s_rc=$?
    if [[ $s_rc -eq 124 && -z "${_LAST_CMD_ERROR:-}" ]]; then
        _LAST_CMD_ERROR="Command timed out after ${timeout_val}s"
    fi
    [[ $s_rc -eq 0 ]] && _refresh_path
    return $s_rc
}



# ---------------------------------------------------------------------------
# Package installation
# Reads packages.conf; installs missing packages in batch per group.
# ---------------------------------------------------------------------------

# Update package manager index and upgrade installed packages.
_upgrade_system() {
    [[ "${SKIP_UPGRADE:-false}" == true ]] && { log_info "Skipping package upgrade (--skip-upgrade)."; return 0; }
    _PM="${_PM:-$(_detect_pm)}"
    [[ "$_PM" == unknown ]] && return 0

    if [[ "$DRY_RUN" == true ]]; then
        log_action "Would update, upgrade, and clean packages via ${_PM}"
        return 0
    fi

    _wait_for_pm_lock "$_PM"

    case "$_PM" in
        apt|apt-get)
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Updating package index (${_PM})" _sudo apt update -qq || true
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Upgrading packages (${_PM})" _sudo apt upgrade -y -qq
            _run_with_spinner "Removing unused packages (${_PM})" _sudo apt autoremove -y -qq || true
            ;;
        dnf)
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Upgrading packages (${_PM})" _sudo dnf upgrade -y
            _run_with_spinner "Removing unused packages (${_PM})" _sudo dnf autoremove -y || true
            ;;
        pacman)
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Updating package index (${_PM})" _sudo pacman -Sy --noconfirm || true
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Upgrading packages (${_PM})" _sudo pacman -Su --noconfirm
            ;;
        apk)
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Updating package index (${_PM})" _sudo apk update || true
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Upgrading packages (${_PM})" _sudo apk upgrade --no-cache
            ;;
        zypper)
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Updating package index (${_PM})" _sudo zypper ref || true
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Upgrading packages (${_PM})" _sudo zypper dup -y
            ;;
        brew)
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Updating package index (${_PM})" brew update || true
            _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "Upgrading packages (${_PM})" brew upgrade
            ;;
    esac
}

_find_pkg_manifest() {
    local target="$1"
    local pdir="${PACKAGES_DIR:-$SCRIPT_DIR/packages}"
    local cand

    # Check custom packages directory first if configured
    if [[ -n "${CUSTOM_PACKAGES_DIR:-}" && -d "$CUSTOM_PACKAGES_DIR" ]]; then
        if [[ -f "$CUSTOM_PACKAGES_DIR/${target}.conf" ]]; then
            REPLY="$CUSTOM_PACKAGES_DIR/${target}.conf"
            printf '%s' "$REPLY"
            return 0
        fi
        for cand in "$CUSTOM_PACKAGES_DIR"/*/"${target}.conf"; do
            if [[ -f "$cand" ]]; then
                REPLY="$cand"
                printf '%s' "$cand"
                return 0
            fi
        done
    fi

    if [[ "$target" == */* && -f "$pdir/${target}.conf" ]]; then
        REPLY="$pdir/${target}.conf"
        printf '%s' "$REPLY"
        return 0
    fi
    for cand in "$pdir"/*/"${target}.conf"; do
        if [[ -f "$cand" ]]; then
            REPLY="$cand"
            printf '%s' "$cand"
            return 0
        fi
    done
    REPLY=""
    return 1
}

_resolve_missing_dependency() {
    local parent_pkg="$1"
    local dep="$2"

    if _check_bins_scoped "$dep" "any"; then
        return 0
    fi

    if [[ "${_DEP_RESOLVE_STACK["$dep"]:-0}" -eq 1 ]]; then
        log_warn "Circular dependency detected resolving '${dep}' for '${parent_pkg}'. Skipping."
        _CONF_PKG_DECLINED["$parent_pkg"]=1
        return 1
    fi

    local dep_conf
    dep_conf="$(_find_pkg_manifest "$dep")" || dep_conf=""

    if [[ -z "$dep_conf" ]]; then
        log_warn "Skipping '${parent_pkg}': required external dependency '${dep}' is not installed."
        _CONF_PKG_DECLINED["$parent_pkg"]=1
        return 1
    fi

    if [[ -n "${_CONF_PKG_OPTS["$dep_conf"]:-}" ]] && ! _eval_cond "" "${_CONF_PKG_OPTS["$dep_conf"]}"; then
        log_warn "Skipping '${parent_pkg}': required dependency '${dep}' is unavailable in current environment."
        _CONF_PKG_DECLINED["$parent_pkg"]=1
        return 1
    fi

    if [[ "${NON_INTERACTIVE:-false}" == true ]]; then
        log_warn "Skipping '${parent_pkg}': required dependency '${dep}' is not installed."
        _CONF_PKG_DECLINED["$parent_pkg"]=1
        return 1
    fi

    _ui_bell
    if _prompt_confirm "'${parent_pkg}' requires '${dep}' (skipped). Install '${dep}' now?" true; then
        log_info "Installing missing prerequisite '${dep}' for '${parent_pkg}'..."
        _CONF_PKG_DECLINED["$dep"]=0
        _CONF_PKG_DISABLED["$dep"]=0
        _DEP_RESOLVE_STACK["$parent_pkg"]=1
        _DEP_RESOLVE_STACK["$dep"]=1
        _install_single_package "$dep_conf" "$dep"
        _DEP_RESOLVE_STACK["$dep"]=0
        _DEP_RESOLVE_STACK["$parent_pkg"]=0
        if _check_bins_scoped "$dep" "any"; then
            return 0
        else
            log_warn "Prerequisite '${dep}' installation failed. Skipping '${parent_pkg}'."
            _CONF_PKG_DECLINED["$parent_pkg"]=1
            return 1
        fi
    else
        log_warn "Skipping '${parent_pkg}' because prerequisite '${dep}' was declined."
        _CONF_PKG_DECLINED["$parent_pkg"]=1
        return 1
    fi
}

_get_pkg_key() {
    local pkg_id="$1" cpkg="$2" target_key="$3" key="$4"
    REPLY=""
    if [[ "${_CONF_PKG_DELETED["${pkg_id}:${key}"]:-0}" -eq 1 \
       || "${_CONF_PKG_DELETED["${cpkg}:${key}"]:-0}" -eq 1 \
       || "${_CONF_PKG_DELETED["${target_key}:${key}"]:-0}" -eq 1 ]]; then
        return 0
    fi
    if [[ "${_CONF_PKG_OVERRIDDEN["$pkg_id"]:-0}" -eq 1 || "${_CONF_PKG_OVERRIDDEN["$cpkg"]:-0}" -eq 1 ]]; then
        REPLY="${_CONF_PKG_KEYS["${pkg_id}:${key}"]:-${_CONF_PKG_KEYS["${cpkg}:${key}"]:-}}"
    else
        REPLY="${_CONF_PKG_KEYS["${pkg_id}:${key}"]:-${_CONF_PKG_KEYS["${cpkg}:${key}"]:-${_CONF_PKG_KEYS["${target_key}:${key}"]:-}}}"
    fi
}

_install_single_package() {
    local conf_file="$1"
    local cpkg="$2"
    [[ ! -f "$conf_file" ]] && return 0

    _parse_manifest_file "$conf_file" "$cpkg"

    local pkg_id="$pkg_name"
    local bin="${pkg_bin:-$pkg_id}"
    local scope="$pkg_scope"
    local rest="${pkg_install}${pkg_install:+ }${pkg_opts}"

    local pm_key="${_PM:-}"
    [[ "$pm_key" == "apt-get" ]] && pm_key="apt"
    local group="${conf_file%/*}"; group="${group##*/}"
    local target_key="${group}/${pkg_id}"
    _get_pkg_key "$pkg_id" "$cpkg" "$target_key" "${pm_key}.cmd"; local pm_cmd="$REPLY"
    if [[ -z "$pm_cmd" ]]; then _get_opt "${pm_key}.cmd" "$rest" >/dev/null || true; pm_cmd="$OPT_REPLY"; fi
    local scmd="$pm_cmd"
    if [[ -z "$scmd" ]]; then
        _get_pkg_key "$pkg_id" "$cpkg" "$target_key" "cmd"; scmd="$REPLY"
    fi
    if [[ -z "$scmd" ]]; then _get_opt cmd "$rest" >/dev/null || true; scmd="$OPT_REPLY"; fi
    _get_opt mise "$rest" >/dev/null || true; local mise_spec="$OPT_REPLY"
    _get_opt uv "$rest" >/dev/null || true; local uv_spec="$OPT_REPLY"
    _get_opt cargo "$rest" >/dev/null || true; local cargo_spec="$OPT_REPLY"
    _get_opt go "$rest" >/dev/null || true; local go_spec="$OPT_REPLY"
    _get_opt bun "$rest" >/dev/null || true; local bun_spec="$OPT_REPLY"
    _get_opt npm "$rest" >/dev/null || true; local npm_spec="$OPT_REPLY"
    _get_opt flatpak "$rest" >/dev/null || true; local flatpak_spec="$OPT_REPLY"
    _get_opt brew "$rest" >/dev/null || true; local brew_spec="$OPT_REPLY"
    _get_opt skill "$rest" >/dev/null || true; local skill_spec="$OPT_REPLY"

    _validate_provider_spec() {
        local _spec="$1" _pname="$2"
        if [[ "$_spec" =~ [';|&`$<>'$'\n'$'\r'] ]]; then
            log_error "Unsafe shell metacharacters in ${_pname} spec for '${pkg_id}'."
            return 1
        fi
        return 0
    }

    local provider="script"
    if [[ -z "$scmd" ]]; then
        if [[ -n "$mise_spec" ]]; then
            provider="mise"
            _validate_provider_spec "$mise_spec" "$provider" || return 1
            [[ "$mise_spec" != *":"* && "$mise_spec" == *"/"* ]] && mise_spec="github:${mise_spec}"
            scmd="command -v mise >/dev/null 2>&1 && mise use -g ${mise_spec} || \"\$HOME/.local/bin/mise\" use -g ${mise_spec}"
        elif [[ -n "$uv_spec" ]]; then
            provider="uv"
            _validate_provider_spec "$uv_spec" "$provider" || return 1
            scmd="\"${HOME}/.local/bin/uv\" tool install ${uv_spec} 2>/dev/null || uv tool install ${uv_spec}"
        elif [[ -n "$cargo_spec" ]]; then
            provider="cargo"
            _validate_provider_spec "$cargo_spec" "$provider" || return 1
            scmd="if command -v cargo-binstall >/dev/null 2>&1; then cargo binstall --no-confirm ${cargo_spec}; else cargo install ${cargo_spec}; fi"
        elif [[ -n "$go_spec" ]]; then
            provider="go"
            _validate_provider_spec "$go_spec" "$provider" || return 1
            [[ "$go_spec" != *"@"* ]] && go_spec="${go_spec}@latest"
            scmd="go install ${go_spec}"
        elif [[ -n "$bun_spec" ]]; then
            provider="bun"
            _validate_provider_spec "$bun_spec" "$provider" || return 1
            scmd="bun add -g ${bun_spec}"
        elif [[ -n "$npm_spec" ]]; then
            provider="npm"
            _validate_provider_spec "$npm_spec" "$provider" || return 1
            scmd="npm install -g ${npm_spec}"
        elif [[ -n "$flatpak_spec" ]]; then
            provider="flatpak"
            _validate_provider_spec "$flatpak_spec" "$provider" || return 1
            scmd="flatpak install --user -y ${flatpak_spec}"
        elif [[ -n "$brew_spec" ]]; then
            provider="brew"
            _validate_provider_spec "$brew_spec" "$provider" || return 1
            scmd="brew install ${brew_spec}"
        elif [[ -n "$skill_spec" ]]; then
            provider="skill"
            _validate_provider_spec "$skill_spec" "$provider" || return 1
            scmd="if command -v bunx >/dev/null 2>&1; then CI=true bunx skills add ${skill_spec} -g -y </dev/null; elif command -v npx >/dev/null 2>&1; then CI=true npx -y skills add ${skill_spec} -g -y </dev/null; else echo 'skills: bunx or npx (bun/node) is required' >&2; exit 1; fi"
        fi
    fi

    # Determine native vs script
    local is_native=false
    local resolved=""
    case "$scope" in
        system|native)
            if [[ -z "$pm_cmd" ]]; then
                _get_opt "$pm_key" "$rest" >/dev/null || true
                local pm_pkg="$OPT_REPLY"
                if [[ -n "$pm_pkg" || -z "$scmd" ]]; then
                    resolved="$(_resolve_pkg "$pkg_id" "$rest" "$_PM")"
                    if [[ "$resolved" != "none" && "$resolved" != ":none" && "$resolved" != "skip" && "$resolved" != "!"* ]]; then
                        is_native=true
                    fi
                fi
            fi
            ;;
    esac

    # Check needs dependency prerequisites with forgiving interactive fallback
    _get_opt needs "$rest" >/dev/null || true
    local needs_spec="$OPT_REPLY"
    if [[ -n "$needs_spec" ]]; then
        local -a _needs_arr=()
        local need_item
        IFS=',' read -ra _needs_arr <<< "$needs_spec"
        for need_item in "${_needs_arr[@]}"; do
            need_item="${need_item#"${need_item%%[![:space:]]*}"}"
            need_item="${need_item%"${need_item##*[![:space:]]}"}"
            [[ -z "$need_item" ]] && continue
            if ! _resolve_missing_dependency "$pkg_id" "$need_item"; then
                return 0
            fi
        done
    fi

    # 1. Install package if binary is not present in declared scope
    if ! _check_bins_scoped "$bin" "$scope"; then
        # Run prep hook if present
        _get_pkg_key "$pkg_id" "$cpkg" "$target_key" "${pm_key}.prep"; local prep_cmd="$REPLY"
        [[ -z "$prep_cmd" ]] && { _get_pkg_key "$pkg_id" "$cpkg" "$target_key" "prep"; prep_cmd="$REPLY"; }
        if [[ -z "$prep_cmd" ]]; then _get_opt "${pm_key}.prep" "$rest" >/dev/null || true; prep_cmd="$OPT_REPLY"; fi
        if [[ -z "$prep_cmd" ]]; then _get_opt prep "$rest" >/dev/null || true; prep_cmd="$OPT_REPLY"; fi
        if [[ -n "$prep_cmd" ]]; then
            if [[ "$DRY_RUN" == true ]]; then
                [[ "$VERBOSE" == true ]] && log_action "    prep: $prep_cmd"
            else
                SPINNER_INDENT="      " _run_script "$prep_cmd" "prep: $prep_cmd" || log_warn "Prep hook failed for '$pkg_id'."
            fi
        fi

        local install_success=false
        if [[ "$is_native" == true ]]; then
            local -a install_cmd=()
            case "$_PM" in
                apt|apt-get) install_cmd=(_sudo apt install -y -qq) ;;
                dnf)         install_cmd=(_sudo dnf install -y) ;;
                pacman)      install_cmd=(_sudo pacman -Sy --noconfirm) ;;
                zypper)      install_cmd=(_sudo zypper install -y) ;;
                apk)         install_cmd=(_sudo apk add --no-cache) ;;
                brew)        install_cmd=(brew install) ;;
            esac
            if [[ "$DRY_RUN" == true ]]; then
                log_success "$pkg_id (${_PM})"
                install_success=true
            else
                if [[ ${#install_cmd[@]} -gt 0 ]]; then
                    if [[ "$resolved" == -* ]]; then
                        log_error "Invalid native package name '$resolved' for '${pkg_id}'."
                    else
                        _wait_for_pm_lock "$_PM"
                        if SPINNER_INDENT="  " _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "${pkg_id} (${_PM})" "${install_cmd[@]}" "$resolved"; then
                            install_success=true
                        else
                            log_warn "Failed to install '${pkg_id}' via ${_PM}."
                        fi
                    fi
                fi
            fi
        fi

        # Script or fallback installation
        if [[ "$install_success" == false && -n "$scmd" ]]; then
            if [[ "$DRY_RUN" == true ]]; then
                log_success "$pkg_id (${provider})"
                install_success=true
            else
                _get_pkg_key "$pkg_id" "$cpkg" "$target_key" "timeout"; local pkg_timeout="$REPLY"
                if [[ -z "$pkg_timeout" ]]; then _get_opt timeout "$rest" >/dev/null || true; pkg_timeout="$OPT_REPLY"; fi
                if SPINNER_INDENT="  " _run_script "$scmd" "${pkg_id} (${provider})" "${pkg_timeout:-$INSTALL_TIMEOUT}"; then
                    install_success=true
                else
                    log_warn "Failed to install '${pkg_id}' via ${provider}."
                fi
            fi
        fi

        _get_pkg_key "$pkg_id" "$cpkg" "$target_key" "${pm_key}.post"; local post_cmd="$REPLY"
        [[ -z "$post_cmd" ]] && { _get_pkg_key "$pkg_id" "$cpkg" "$target_key" "post"; post_cmd="$REPLY"; }
        if [[ -z "$post_cmd" ]]; then _get_opt "${pm_key}.post" "$rest" >/dev/null || true; post_cmd="$OPT_REPLY"; fi
        if [[ -z "$post_cmd" ]]; then _get_opt post "$rest" >/dev/null || true; post_cmd="$OPT_REPLY"; fi

        local proceed_post=true
        if [[ "$install_success" == false && "$DRY_RUN" != true ]]; then
            _FAILED_PACKAGES+=("$pkg_id")
            _FAILURE_REASONS["$pkg_id"]="${_LAST_CMD_ERROR:-Installation failed}"
            _CONF_PKG_DECLINED["$pkg_id"]=1

            local tmpl_check="${_CONF_TEMPLATES["$conf_file"]:-}"
            if [[ -n "$post_cmd" || -n "$tmpl_check" ]]; then
                if [[ "$DRY_RUN" == true ]]; then
                    proceed_post=true
                elif [[ "${NON_INTERACTIVE:-false}" == true ]]; then
                    proceed_post=false
                    log_info "Skipping post-installation and configuration templates for failed package '$pkg_id'."
                else
                    _ui_bell
                    if _prompt_confirm "Installation of '${pkg_id}' failed. Proceed with post-installation hooks and configuration templates?" false; then
                        proceed_post=true
                    else
                        proceed_post=false
                        log_info "Skipped post-installation and configuration templates for '$pkg_id'."
                    fi
                fi
            else
                proceed_post=false
            fi
        fi

        if [[ "$proceed_post" == true ]]; then
            # Run post hook if present (before verification so symlinks/wrappers exist)
            if [[ -n "$post_cmd" ]]; then
                if [[ "$DRY_RUN" == true ]]; then
                    [[ "$VERBOSE" == true ]] && log_action "    post: $post_cmd"
                else
                    SPINNER_INDENT="      " _run_script "$post_cmd" "post: $post_cmd" || log_warn "Post hook failed for '$pkg_id'."
                fi
            fi

            # Deploy templates and configs for this package
            LOG_INDENT="      " SPINNER_INDENT="      " deploy_package_templates "$conf_file"
        fi

        # Post-install scope monitoring & verification
        if [[ "$install_success" == true ]]; then
            _INSTALLED_PACKAGES_COUNT=$((_INSTALLED_PACKAGES_COUNT + 1))
            if [[ "$DRY_RUN" != true ]]; then
                hash -r 2>/dev/null || true
                _refresh_path
                if ! _check_bins_scoped "$bin" "$scope" && [[ "$scope" != "script" ]]; then
                    log_warn "'${pkg_id}' binary not found in ${scope} PATH after installation."
                    _FAILED_PACKAGES+=("$pkg_id")
                    _FAILURE_REASONS["$pkg_id"]="Binary not found in ${scope} PATH"
                    _CONF_PKG_DECLINED["$pkg_id"]=1
                    _INSTALLED_PACKAGES_COUNT=$((_INSTALLED_PACKAGES_COUNT - 1))
                fi
            fi
        fi
    else
        _INSTALLED_PACKAGES_COUNT=$((_INSTALLED_PACKAGES_COUNT + 1))
        log_success "$pkg_id"
        # Deploy templates and configs for this package
        LOG_INDENT="      " SPINNER_INDENT="      " deploy_package_templates "$conf_file"
    fi
}

_eval_pkg_menu_state() {
    local pkg="$1" pkg_id="$2" bin="$3" scope="$4" rest="$5"
    local -n _out_lock="$6" _out_state="$7"

    _get_opt needs "$rest" >/dev/null || true
    local needs_spec="$OPT_REPLY"
    local needs_missing=""
    if [[ -n "$needs_spec" ]]; then
        local -a _needs_arr=()
        local need_item
        IFS=',' read -ra _needs_arr <<< "$needs_spec"
        for need_item in "${_needs_arr[@]}"; do
            need_item="${need_item#"${need_item%%[![:space:]]*}"}"
            need_item="${need_item%"${need_item##*[![:space:]]}"}"
            [[ -z "$need_item" ]] && continue
            if [[ "${_CONF_PKG_DISABLED["$need_item"]:-0}" -eq 1 || "${_CONF_PKG_DECLINED["$need_item"]:-0}" -eq 1 ]]; then
                needs_missing="$need_item"
                break
            elif ! _check_bins_scoped "$need_item" "any"; then
                local has_active_manifest=false
                if _find_pkg_manifest "$need_item" >/dev/null 2>&1 && [[ -n "${REPLY:-}" && -f "$REPLY" ]]; then
                    if _package_is_active "$REPLY" 2>/dev/null; then
                        has_active_manifest=true
                    fi
                fi
                if [[ "$has_active_manifest" == false ]]; then
                    needs_missing="$need_item"
                    break
                fi
            fi
        done
    fi

    _get_opt disabled "$rest" >/dev/null || true
    local is_disabled_opt="$OPT_REPLY"
    if [[ "${_CONF_PKG_DISABLED["$pkg"]:-0}" -eq 1 || "${_CONF_PKG_DISABLED["$pkg_id"]:-0}" -eq 1 ]]; then
        _out_lock="disabled:config"
        _out_state=0
    elif [[ "$is_disabled_opt" == true ]]; then
        _out_lock="disabled"
        _out_state=0
    elif ! _eval_cond "" "$rest"; then
        local cond_reason
        cond_reason="$(_get_failed_cond_reason "" "$rest")"
        _out_lock="unsupported:${cond_reason:-unmet}"
        _out_state=0
    elif [[ -n "$needs_missing" ]]; then
        if _find_pkg_manifest "$needs_missing" >/dev/null 2>&1; then
            _out_lock="alt:needs ${needs_missing}"
            _out_state=0
        else
            _out_lock="disabled:missing ${needs_missing}"
            _out_state=0
        fi
    elif _check_bins_scoped "$bin" "$scope"; then
        _out_lock="installed:${REPLY_PATH:-$REPLY}"
        _out_state=1
    else
        _get_opt alt "$rest" >/dev/null || true; local alt_target="$OPT_REPLY"
        local alt_installed=false
        if [[ -n "$alt_target" ]] && _check_bins_scoped "$alt_target" "$scope"; then
            alt_installed=true
        fi
        _get_opt optional "$rest" >/dev/null || true; local is_opt="$OPT_REPLY"
        _get_opt recommended "$rest" >/dev/null || true; local is_rec="$OPT_REPLY"

        local is_opt_explicit=0
        if [[ ${#OPTIONAL_PACKAGES[@]} -gt 0 ]]; then
            local op
            for op in "${OPTIONAL_PACKAGES[@]}"; do
                [[ "$op" == "$pkg" || "$op" == "$pkg_id" ]] && is_opt_explicit=1 && break
            done
        fi

        if [[ "$is_opt_explicit" -eq 1 ]]; then
            _out_lock="config"
            _out_state=1
        elif [[ "$is_opt" != true && -z "$alt_target" ]]; then
            _out_lock="required"
            _out_state=1
        elif [[ -n "$alt_target" ]]; then
            if [[ "$alt_installed" == true ]]; then
                _out_lock="alt:${alt_target} installed"
                _out_state=0
            else
                _out_lock="alt:${alt_target}"
                _out_state=1
            fi
        elif [[ "$is_rec" == true ]]; then
            _out_lock="recommended"
            _out_state=1
        else
            _out_lock="optional"
            if [[ ${#OPTIONAL_PACKAGES[@]} -gt 0 ]]; then
                _out_state=0
            else
                _out_state=1
            fi
        fi
    fi
}

install_packages() {
    local pdir="${1:-$PACKAGES_DIR}"
    [[ ! -d "$pdir" ]] && { log_warn "Packages directory not found. Skipping package installation."; return 0; }
    _preload_all_manifests "$pdir"
    _PM="${_PM:-$(_detect_pm)}"

    # 1. Group Multi-Selector
    local grp_ids=() grp_labels=() grp_descs=() grp_states=() grp_locks=()
    local g
    while IFS= read -r g; do
        [[ -z "$g" ]] && continue
        local is_opt
        is_opt="$(_get_group_meta "$g" "optional")"
        local desc
        desc="$(_get_group_meta "$g" "description")"

        grp_ids+=("$g")
        grp_labels+=("$g")
        grp_descs+=("$desc")

        if [[ "$is_opt" == "false" || "$g" == "core" ]]; then
            grp_locks+=("required")
            grp_states+=(1)
        elif _group_selected "$g"; then
            grp_locks+=("config")
            grp_states+=(1)
        else
            grp_locks+=("optional")
            grp_states+=(0)
        fi
    done < <(_get_groups)

    local selected_groups_raw
    selected_groups_raw="$(_ui_multiselect "Select package groups" grp_ids grp_labels grp_descs grp_states grp_locks)"
    local -a active_groups=()
    read -ra active_groups <<< "$selected_groups_raw"
    INSTALL_GROUPS=(${active_groups[@]+"${active_groups[@]}"})

    # Mark unselected groups as declined
    local ag
    for ag in "${grp_ids[@]}"; do
        local g_active=0
        for g in ${active_groups[@]+"${active_groups[@]}"}; do
            [[ "$g" == "$ag" ]] && { g_active=1; break; }
        done
        if [[ $g_active -eq 0 ]]; then
            local unsel_pkg
            while IFS= read -r unsel_pkg; do
                [[ -n "$unsel_pkg" ]] && _CONF_PKG_DECLINED["$unsel_pkg"]=1
            done < <(_get_group_packages "$ag")
        fi
    done

    # 2. Iterate each selected group: Package Multi-Selector & Package-by-Package Lifecycle
    local current_group
    for current_group in ${active_groups[@]+"${active_groups[@]}"}; do
        [[ -z "$current_group" ]] && continue

        local pkg_ids=() pkg_labels=() pkg_descs=() pkg_states=() pkg_locks=()
        local pkg
        while IFS= read -r pkg; do
            [[ -z "$pkg" ]] && continue
            local conf_file="$pdir/$current_group/$pkg.conf"
            [[ ! -f "$conf_file" ]] && continue

            _parse_manifest_file "$conf_file" "$pkg"

            local pkg_id="$pkg_name"
            local bin="${pkg_bin:-$pkg_id}"
            local scope="$pkg_scope"
            local desc="$pkg_desc"
            local rest="${pkg_install}${pkg_install:+ }${pkg_opts}"

            pkg_ids+=("$pkg")
            pkg_labels+=("$pkg_id")
            pkg_descs+=("$desc")

            local _ev_lock="" _ev_state=0
            _eval_pkg_menu_state "$pkg" "$pkg_id" "$bin" "$scope" "$rest" _ev_lock _ev_state
            pkg_locks+=("$_ev_lock")
            pkg_states+=("$_ev_state")
        done < <(_get_group_packages "$current_group")

        if [[ ${#pkg_ids[@]} -gt 0 ]]; then
            local chosen_pkgs_raw
            chosen_pkgs_raw="$(_ui_multiselect "Packages in [${current_group}]" pkg_ids pkg_labels pkg_descs pkg_states pkg_locks)"
            local -a chosen_pkgs=()
            read -ra chosen_pkgs <<< "$chosen_pkgs_raw"

            # Track declined packages in this group
            local pid
            for pid in "${pkg_ids[@]}"; do
                local is_chosen=0 c
                for c in ${chosen_pkgs[@]+"${chosen_pkgs[@]}"}; do
                    [[ "$c" == "$pid" ]] && { is_chosen=1; break; }
                done
                if [[ $is_chosen -eq 0 ]]; then
                    _CONF_PKG_DECLINED["$pid"]=1
                fi
            done

            # Execute package-by-package lifecycle: install -> config/templates -> post hook -> next package
            local cpkg
            for cpkg in ${chosen_pkgs[@]+"${chosen_pkgs[@]}"}; do
                [[ -z "$cpkg" ]] && continue
                local conf_file="$pdir/$current_group/$cpkg.conf"
                [[ ! -f "$conf_file" ]] && continue

                _install_single_package "$conf_file" "$cpkg"
            done
        fi
    done

    # 3. Custom packages from CUSTOM_PACKAGES_DIR
    if [[ -n "${CUSTOM_PACKAGES_DIR:-}" && -d "$CUSTOM_PACKAGES_DIR" ]]; then
        local custom_candidates=()
        if [[ ${#OPTIONAL_PACKAGES[@]} -gt 0 ]]; then
            local op
            for op in "${OPTIONAL_PACKAGES[@]}"; do
                [[ -z "$op" ]] && continue
                local cconf=""
                cconf="$(_find_pkg_manifest "$op")" || true
                if [[ -n "$cconf" && "$cconf" == "$CUSTOM_PACKAGES_DIR"* ]]; then
                    custom_candidates+=("$op")
                fi
            done
        else
            local f
            for f in "$CUSTOM_PACKAGES_DIR"/*.conf "$CUSTOM_PACKAGES_DIR"/*/*.conf; do
                if [[ -f "$f" && "${f##*/}" != _* ]]; then
                    local bname="${f##*/}"
                    custom_candidates+=("${bname%.conf}")
                fi
            done
        fi

        local c_pkg_ids=() c_pkg_labels=() c_pkg_descs=() c_pkg_states=() c_pkg_locks=()
        local -A c_pkg_confs=()
        local c_pkg
        for c_pkg in ${custom_candidates[@]+"${custom_candidates[@]}"}; do
            [[ -z "$c_pkg" ]] && continue
            local cconf=""
            cconf="$(_find_pkg_manifest "$c_pkg")" || continue
            [[ ! -f "$cconf" ]] && continue
            c_pkg_confs["$c_pkg"]="$cconf"

            _parse_manifest_file "$cconf" "$c_pkg"
            local pkg_id="$pkg_name"
            local bin="${pkg_bin:-$pkg_id}"
            local scope="$pkg_scope"
            local desc="$pkg_desc"
            local rest="${pkg_install}${pkg_install:+ }${pkg_opts}"

            c_pkg_ids+=("$c_pkg")
            c_pkg_labels+=("$pkg_id")
            c_pkg_descs+=("$desc")

            local _ev_lock="" _ev_state=0
            _eval_pkg_menu_state "$c_pkg" "$pkg_id" "$bin" "$scope" "$rest" _ev_lock _ev_state
            c_pkg_locks+=("$_ev_lock")
            c_pkg_states+=("$_ev_state")
        done

        if [[ ${#c_pkg_ids[@]} -gt 0 ]]; then
            local chosen_custom_raw
            chosen_custom_raw="$(_ui_multiselect "Custom Packages" c_pkg_ids c_pkg_labels c_pkg_descs c_pkg_states c_pkg_locks)"
            local -a chosen_custom=()
            read -ra chosen_custom <<< "$chosen_custom_raw"

            local c_item
            for c_item in ${chosen_custom[@]+"${chosen_custom[@]}"}; do
                [[ -z "$c_item" ]] && continue
                local conf_file="${c_pkg_confs["$c_item"]:-}"
                [[ -z "$conf_file" || ! -f "$conf_file" ]] && continue

                _install_single_package "$conf_file" "$c_item"
            done
        fi
    fi

    return 0
}

_install_skills() {
    local raw_skills="${_CONF_PKG_KEYS["global:skills"]:-}"
    [[ -z "$raw_skills" ]] && return 0
    raw_skills="${raw_skills//[()]/}"

    local -a skill_list=() _raw_arr=()
    local sk
    IFS=',' read -ra _raw_arr <<< "$raw_skills"
    for sk in "${_raw_arr[@]}"; do
        sk="${sk#"${sk%%[![:space:]]*}"}"
        sk="${sk%"${sk##*[![:space:]]}"}"
        [[ -n "$sk" ]] && skill_list+=("$sk")
    done
    [[ ${#skill_list[@]} -eq 0 ]] && return 0

    if [[ "${OFFLINE:-false}" == true ]]; then
        log_warn "Offline mode: skipping skills installation."
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        for sk in "${skill_list[@]}"; do
            log_action "Would install skill: ${sk}"
        done
        return 0
    fi

    _refresh_path
    local -a runner=()
    if command -v bunx >/dev/null 2>&1; then
        runner=(bunx)
    elif command -v npx >/dev/null 2>&1; then
        runner=(npx -y)
    else
        log_warn "Skipping skills: 'bunx' or 'npx' (bun/node) is required."
        return 0
    fi

    for sk in "${skill_list[@]}"; do
        if _run_retry "$MAX_RETRIES" "$RETRY_DELAY" "skill: ${sk}" env CI=true "${runner[@]}" skills add "$sk" -g -y </dev/null; then
            log_success "skill: ${sk}"
        else
            log_warn "Failed to install skill '${sk}'."
            _FAILED_PACKAGES+=("skill:${sk}")
            _FAILURE_REASONS["skill:${sk}"]="${_LAST_CMD_ERROR:-skills add failed}"
        fi
    done
}
