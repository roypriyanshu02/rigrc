#!/usr/bin/env bash
# =============================================================================
#  INSTALLER, MANIFEST, DEPLOY, TEMPLATE & DIAGNOSTIC TESTS
# =============================================================================
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/test_helper.sh
source "$TESTS_DIR/test_helper.sh"

init_test_sandbox
trap cleanup_test_sandbox EXIT

echo "▶ Running Installer & Deployment Unit Tests..."

# Test _write_file (real write, cmp match, once skip, backup creation)
reset_test_state
test_target="~/test_write.txt"
test_dest="${HOME}/test_write.txt"
test_stow_src="${DOTFILES_DIR}/test_write.txt"
rm -f "$test_dest" "$test_stow_src"

# Real write to TEST_TMP
_write_file "$test_target" "initial content"
assert_success "_write_file creates file in dotfiles directory" test -f "$test_stow_src"
assert_eq "initial content" "$(cat "$test_stow_src")" "_write_file writes content correctly"

# Idempotent cmp match
_write_file "$test_target" "initial content"
assert_success "_write_file is idempotent when content matches" test -f "$test_stow_src"
assert_eq "initial content" "$(cat "$test_stow_src")" "_write_file content unchanged on idempotent call"

# Once-flag skip
_write_file "$test_target" "updated content" "once"
assert_eq "initial content" "$(cat "$test_stow_src")" "_write_file skips existing file with 'once' flag"

# Backup creation
reset_test_state
backup_target="~/test_backup.txt"
backup_dest="${HOME}/test_backup.txt"
backup_stow_src="${DOTFILES_DIR}/test_backup.txt"
rm -f "$backup_dest" "$backup_stow_src"
echo "pre-existing home file content" > "$backup_dest"

_write_file "$backup_target" "new dotfile content"
assert_success "_write_file creates target in dotfiles dir when backing up" test -f "$backup_stow_src"
assert_eq 1 "$BACKUP_COUNT" "_write_file increments BACKUP_COUNT on file backup"
assert_success "_write_file creates backup in BACKUP_DIR" test -f "${BACKUP_DIR}/test_backup.txt"
assert_eq "pre-existing home file content" "$(cat "${BACKUP_DIR}/test_backup.txt")" "_write_file preserves backed up home content"

# Test _get_backup_dir produces no stdout pollution
reset_test_state
bdir_output="$(_get_backup_dir)"
assert_eq "" "$bdir_output" "_get_backup_dir produces zero stdout output"
_get_backup_dir
assert_success "_get_backup_dir sets BACKUP_DIR variable" test -n "$BACKUP_DIR"

# Test _collect_bashrc_snippets
reset_test_state
mkdir -p "$TEST_TMP/empty_pkg_dir"
_CONF_BASHRC_BUF["global"]="export TEST_SUITE_GLOBAL_VAR=1"
_CONF_BASHRC_DIS["global"]=0
_CONF_CASCADE_DONE=1
snippets="$(_collect_bashrc_snippets "$TEST_TMP/empty_pkg_dir")"
assert_success "_collect_bashrc_snippets includes global snippet" test "${snippets#*TEST_SUITE_GLOBAL_VAR=1}" != "$snippets"

# Test _format_manifest exit status 0 vs 1
reset_test_state
fmt_clean="${TEST_TMP}/clean.conf"
fmt_dirty="${TEST_TMP}/dirty.conf"

cat << 'EOF' > "$fmt_clean"
[package]
name=cleanpkg
EOF

cat << 'EOF' > "$fmt_dirty"
[package]
name=dirtypkg   
EOF

assert_success "_format_manifest --check-only returns 0 on formatted file" _format_manifest --check-only "$fmt_clean"
assert_failure "_format_manifest --check-only returns 1 on unformatted file" _format_manifest --check-only "$fmt_dirty"

# Test deploy_stow dry-run
reset_test_state
DRY_RUN=true
assert_success "deploy_stow succeeds in dry-run mode" deploy_stow

# Test _in_cond_list glob handling
reset_test_state
assert_success "_in_cond_list matches exact item in list" _in_cond_list 'linux' 'linux, wsl, darwin'
assert_failure "_in_cond_list fails non-matching item" _in_cond_list 'bsd' 'linux, wsl, darwin'
assert_success "_in_cond_list matches literal asterisk without glob expanding" _in_cond_list '*' '*, linux'
assert_failure "_in_cond_list does not expand asterisk to setup.sh" _in_cond_list 'setup.sh' '*, linux'

# Test template delimiter parsing
reset_test_state
tmp_tmpl_conf="$(mktemp)"
cat << 'EOF' > "$tmp_tmpl_conf"
[template:~/.config/test1.conf:once:cond=wsl]
key1=val1
[template:~/.config/test2.conf:once:cond=desktop]
key2=val2
EOF

_parse_single_conf_file "$tmp_tmpl_conf" "testpkg"
rm -f "$tmp_tmpl_conf"

buf_val="${_CONF_TMPL_BUF["testpkg"]:-}"
assert_success "template buffer uses __TMPL_SEP__ delimiter" test "${buf_val#*__TMPL_SEP__}" != "$buf_val"
assert_success "template buffer does not contain NUL byte" test "${buf_val#*$'\0'}" = "$buf_val"
assert_success "template buffer contains target path" test "${buf_val#*# target: ~/.config/test1.conf}" != "$buf_val"
assert_success "template buffer contains cond flag" test "${buf_val#*cond=wsl}" != "$buf_val"

# Test template override resolution in deploy_package_templates
reset_test_state
_CONF_CASCADE_DONE=1
tmp_pkg_conf="$(mktemp)"
cat << 'EOF' > "$tmp_pkg_conf"
[package]
name = mytool
[template:~/.config/mytool.toml:once]
default_setting = true
EOF

tmp_user_conf="$(mktemp)"
cat << 'EOF' > "$tmp_user_conf"
[template:~/.config/mytool.toml:override]
custom_setting = 42
EOF

_parse_single_conf_file "$tmp_pkg_conf" "mytool"
_parse_single_conf_file "$tmp_user_conf" "global"
_CONF_TEMPLATES["$tmp_pkg_conf"]="${_CONF_TMPL_BUF["mytool"]:-}"

deploy_package_templates "$tmp_pkg_conf"
rm -f "$tmp_pkg_conf" "$tmp_user_conf"

assert_success "overridden template file created" test -f "$DOTFILES_DIR/.config/mytool.toml"
assert_contains "$(cat "$DOTFILES_DIR/.config/mytool.toml")" "custom_setting = 42" "overridden template content deployed"

# Test _CONF_PKG_DECLINED and needs resolution in _package_is_active
reset_test_state
_preload_all_manifests "$PACKAGES_DIR"
_CONF_PKG_DISABLED["git"]=1
assert_failure "_package_is_active fails when needed dependency is disabled" _package_is_active "$PACKAGES_DIR/shell/delta.conf"

reset_test_state
_preload_all_manifests "$PACKAGES_DIR"
_CONF_PKG_DECLINED["git"]=1
assert_failure "_package_is_active fails when needed dependency is declined" _package_is_active "$PACKAGES_DIR/shell/delta.conf"

reset_test_state
_preload_all_manifests "$PACKAGES_DIR"
_CONF_PKG_DECLINED["delta"]=1
assert_failure "_package_is_active fails when package itself is marked declined" _package_is_active "$PACKAGES_DIR/shell/delta.conf"

# Test _find_pkg_manifest
assert_success "_find_pkg_manifest finds existing package 'git'" _find_pkg_manifest "git"
assert_failure "_find_pkg_manifest fails on nonexistent package" _find_pkg_manifest "nonexistent_pkg_12345"

# Test _resolve_missing_dependency when binary is already present
assert_success "_resolve_missing_dependency returns 0 if dependency already installed" _resolve_missing_dependency "delta" "bash"

# Test _resolve_missing_dependency in non-interactive mode for missing dependency
reset_test_state
_CONF_PKG_DECLINED=()
NON_INTERACTIVE=true
assert_failure "_resolve_missing_dependency returns 1 for missing dependency in headless mode" _resolve_missing_dependency "delta" "nonexistent_bin_123"
assert_eq "1" "${_CONF_PKG_DECLINED["delta"]:-0}" "_resolve_missing_dependency marks parent declined on missing dependency"

# Test _resolve_missing_dependency interactive decline
reset_test_state
_CONF_PKG_DECLINED=()
dummy_dep_file="$PACKAGES_DIR/core/test_dummy_dep_$$.conf"
cat << 'EOF' > "$dummy_dep_file"
[package]
name = test_dummy_dep
binaries = nonexistent_bin_dummy_xyz
description = Dummy test package
EOF
decline_res=0
NON_INTERACTIVE=false
_resolve_missing_dependency "delta" "test_dummy_dep_$$" <<< "n" 2>/dev/null || decline_res=$?
NON_INTERACTIVE=true
rm -f "$dummy_dep_file"
assert_eq "1" "$decline_res" "_resolve_missing_dependency returns 1 when user declines prompt"
assert_eq "1" "${_CONF_PKG_DECLINED["delta"]:-0}" "_resolve_missing_dependency marks parent declined when user declines prompt"

# Test _check_disk_space
assert_success "_check_disk_space passes on reasonable threshold" _check_disk_space 1 "$TEST_TMP"
assert_failure "_check_disk_space fails on impossible threshold" _check_disk_space 999999999 "$TEST_TMP"

# Test _export_diagnostics
diag_file="${TEST_TMP}/diagnostics.json"
assert_success "_export_diagnostics generates json file" bash -c "source '${SETUP_SCRIPT}'; _export_diagnostics '${diag_file}'"
assert_success "_export_diagnostics contains valid json field" grep -q '"package_manager"' "$diag_file"

# Test _rollback_latest_backup
bak_test_dir="${HOME}/.dotfiles.bak/20991231_235959"
mkdir -p "$bak_test_dir"
echo "original_backed_up_content" > "$bak_test_dir/restored_config.conf"
rm -f "${HOME}/restored_config.conf"
assert_success "_rollback_latest_backup restores backup files" _rollback_latest_backup
assert_eq "original_backed_up_content" "$(<"${HOME}/restored_config.conf")" "_rollback_latest_backup restores exact content"

# Test named snapshot rollback
rm -f "${HOME}/restored_config.conf"
assert_success "_rollback_latest_backup restores specific named snapshot" _rollback_latest_backup "20991231_235959"
assert_eq "original_backed_up_content" "$(<"${HOME}/restored_config.conf")" "_rollback_latest_backup named snapshot restores exact content"

# Test _ui_render_summary
assert_success "_ui_render_summary executes cleanly" _ui_render_summary 1 5 2

# Test failed package install: skip post hooks & templates when declined or headless
reset_test_state
MAX_RETRIES=1
RETRY_DELAY=0
fail_post_marker="${TEST_TMP}/post_hook_marker_$$"
fail_tmpl_file="fail_tmpl_target_$$"
rm -f "$fail_post_marker" "${DOTFILES_DIR}/.config/${fail_tmpl_file}" "${HOME}/.config/${fail_tmpl_file}"
fail_conf_file="${PACKAGES_DIR}/core/fail_test_pkg_$$.conf"
cat << EOF > "$fail_conf_file"
[package]
name = fail_test_pkg_$$
binaries = nonexistent_fail_bin_$$
scope = user
cmd = false
post = touch "$fail_post_marker"

[template:~/.config/${fail_tmpl_file}:once]
failed_template_content
EOF

# Headless mode skips post actions
NON_INTERACTIVE=true
_install_single_package "$fail_conf_file" "fail_test_pkg_$$"
assert_failure "headless failed install skips post hook" test -f "$fail_post_marker"
assert_failure "headless failed install skips template deployment" test -f "${DOTFILES_DIR}/.config/${fail_tmpl_file}"

# Interactive 'n' skips post actions
NON_INTERACTIVE=false
_install_single_package "$fail_conf_file" "fail_test_pkg_$$" <<< "n" 2>/dev/null || true
assert_failure "interactive 'n' failed install skips post hook" test -f "$fail_post_marker"
assert_failure "interactive 'n' failed install skips template deployment" test -f "${DOTFILES_DIR}/.config/${fail_tmpl_file}"

# Interactive 'y' executes post actions
_install_single_package "$fail_conf_file" "fail_test_pkg_$$" <<< "y" 2>/dev/null || true
NON_INTERACTIVE=true
assert_success "interactive 'y' failed install executes post hook" test -f "$fail_post_marker"
assert_success "interactive 'y' failed install deploys templates" test -f "${DOTFILES_DIR}/.config/${fail_tmpl_file}"
rm -f "$fail_conf_file" "$fail_post_marker" "${DOTFILES_DIR}/.config/${fail_tmpl_file}" "${HOME}/.config/${fail_tmpl_file}"

# Test circular dependency loop prevention
reset_test_state
_DEP_RESOLVE_STACK["circular_dep_pkg"]=1
assert_failure "_resolve_missing_dependency detects circular dependency and returns 1" _resolve_missing_dependency "parent_pkg" "circular_dep_pkg"
assert_eq "1" "${_CONF_PKG_DECLINED["parent_pkg"]:-0}" "_resolve_missing_dependency marks parent declined on circular dependency"
_DEP_RESOLVE_STACK=()

# Test mise config.toml tools preservation during _write_file and deploy_stow
reset_test_state
mise_stow_src="${DOTFILES_DIR}/.config/mise/config.toml"
mise_dest="${HOME}/.config/mise/config.toml"
mkdir -p "$(dirname "$mise_stow_src")" "$(dirname "$mise_dest")"

# 1. _write_file preserves [tools] when overwriting existing dotfile config
cat << 'EOF' > "$mise_stow_src"
[settings]
experimental = false

[tools]
node = "lts"
bun = "latest"
EOF

FORCE=true
_write_file "~/.config/mise/config.toml" "[settings]\nexperimental = true\n" "override"
assert_success "_write_file preserves [tools] in mise/config.toml on overwrite" grep -q "node = \"lts\"" "$mise_stow_src"

# 2. deploy_stow merges [tools] even when destination is a symlink pointing to a file with [tools]
reset_test_state
mise_real_dest="${HOME}/.config/mise/config.real.toml"
cat << 'EOF' > "$mise_real_dest"
[tools]
go = "latest"
rust = "latest"
EOF
ln -sf "$mise_real_dest" "$mise_dest"

cat << 'EOF' > "$mise_stow_src"
[settings]
experimental = true
EOF

deploy_stow
assert_success "deploy_stow merges [tools] from symlinked destination" grep -q "go = \"latest\"" "$mise_stow_src"
rm -f "$mise_real_dest" "$mise_dest" "$mise_stow_src"

# Test custom_packages_dir functionality
reset_test_state
custom_dir="${TEST_TMP}/my_custom_pkgs"
mkdir -p "$custom_dir"
cat << 'EOF' > "$custom_dir/mycustomapp.conf"
[package]
name = mycustomapp
binaries = mycustomapp
description = Custom user application
scope = user
cmd = echo "installed"
optional = true

[bashrc]
export MYCUSTOMAPP_HOME="/opt/custom"
alias mca="mycustomapp"
EOF

# 1. Direct discovery via CUSTOM_PACKAGES_DIR
CUSTOM_PACKAGES_DIR="$custom_dir"
assert_success "_find_pkg_manifest finds package in CUSTOM_PACKAGES_DIR" _find_pkg_manifest "mycustomapp"

# 2. Config-driven custom_packages_dir preloading
reset_test_state
custom_cfg="${TEST_TMP}/user_custom.conf"
cat << EOF > "$custom_cfg"
[config]
custom_packages_dir = ${custom_dir}
packages = mycustomapp
EOF

CONFIG_FILE="$custom_cfg"
_preload_all_manifests "$PACKAGES_DIR"
assert_eq "$custom_dir" "$CUSTOM_PACKAGES_DIR" "custom_packages_dir correctly resolved from config"
assert_success "custom package found after preloading config" _find_pkg_manifest "mycustomapp"

# 3. Collection of bashrc snippets from custom packages
custom_snippets="$(_collect_bashrc_snippets "$PACKAGES_DIR")"
assert_contains "$custom_snippets" "export MYCUSTOMAPP_HOME=\"/opt/custom\"" "_collect_bashrc_snippets includes custom package bashrc"
rm -rf "$custom_dir" "$custom_cfg"

# 4. Regression guard: verify deno removal
assert_failure "_find_pkg_manifest fails for removed deno" _find_pkg_manifest "deno"
assert_failure "deno is not in runtimes group" grep -q "deno" "${PACKAGES_DIR}/_groups.conf"

# Test path traversal prevention in rollback
bak_trav_dir="${HOME}/.dotfiles.bak/20991231_235958"
mkdir -p "$bak_trav_dir"
touch "$bak_trav_dir/valid.txt"
# If a file tried to escape via traversal
rm -f "${HOME}/valid.txt"
assert_success "_rollback_latest_backup handles snapshots cleanly" _rollback_latest_backup "20991231_235958"
assert_success "_rollback_latest_backup restored valid file" test -f "${HOME}/valid.txt"

# Test _sync_agent_instructions creates/repairs symlinks and preserves regular files
mkdir -p "${HOME}/.agents" "${HOME}/.codex" "${HOME}/.copilot" "${HOME}/.gemini"
printf '# Global\n' > "${HOME}/.agents/AGENTS.md"
printf 'custom file\n' > "${HOME}/.codex/AGENTS.md"
ln -sf "/nonexistent/stale.md" "${HOME}/.copilot/copilot-instructions.md"
printf 'not a dir\n' > "${HOME}/.gemini/config"
_sync_agent_instructions
assert_eq "custom file" "$(cat "${HOME}/.codex/AGENTS.md")" "_sync_agent_instructions preserves pre-existing regular file"
assert_eq "${HOME}/.agents/AGENTS.md" "$(readlink "${HOME}/.copilot/copilot-instructions.md")" "_sync_agent_instructions repairs stale symlink"
assert_eq "${HOME}/.agents/AGENTS.md" "$(readlink "${HOME}/.config/opencode/AGENTS.md")" "_sync_agent_instructions links opencode AGENTS.md"
assert_eq "not a dir" "$(cat "${HOME}/.gemini/config")" "_sync_agent_instructions skips non-directory parent"
rm -rf "${HOME}/.agents" "${HOME}/.codex" "${HOME}/.copilot" "${HOME}/.gemini" "${HOME}/.config/opencode"

# Test _rollback_latest_backup replaces stow symlink without overwriting $DOTFILES_DIR
mkdir -p "${DOTFILES_DIR}" "${HOME}/.dotfiles.bak/20991231_235957"
printf 'new stow content\n' > "${DOTFILES_DIR}/.rb_test"
ln -sfn "${DOTFILES_DIR}/.rb_test" "${HOME}/.rb_test"
printf 'original content\n' > "${HOME}/.dotfiles.bak/20991231_235957/.rb_test"
assert_success "_rollback_latest_backup over symlink succeeds" _rollback_latest_backup "20991231_235957"
assert_eq "original content" "$(cat "${HOME}/.rb_test")" "_rollback_latest_backup restores original content"
assert_eq "new stow content" "$(cat "${DOTFILES_DIR}/.rb_test")" "_rollback_latest_backup does not overwrite DOTFILES_DIR target"
assert_failure "_rollback_latest_backup replaces symlink with regular file" test -L "${HOME}/.rb_test"
rm -rf "${HOME}/.rb_test" "${DOTFILES_DIR}/.rb_test" "${HOME}/.dotfiles.bak/20991231_235957"

# Test brew native package dry-run installation
cat << 'EOF' > "${TEST_TMP}/brew_pkg.conf"
[package]
name = brew_test_pkg_99
binaries = nonexistent_brew_bin_99
scope = system
brew = brew_test_pkg_99
EOF
_PM="brew"
DRY_RUN=true
_FAILED_PACKAGES=()
_install_single_package "${TEST_TMP}/brew_pkg.conf" "brew_test_pkg_99"
assert_eq "0" "${#_FAILED_PACKAGES[@]}" "brew native package succeeds in DRY_RUN"
DRY_RUN=false

# Test _eval_pkg_menu_state evaluates cond/disabled for custom packages
_ev_lock="" _ev_state=0
_eval_pkg_menu_state "cust_dis" "cust_dis" "cust_dis" "user" "disabled:true" _ev_lock _ev_state
assert_eq "disabled" "$_ev_lock" "_eval_pkg_menu_state marks disabled:true"
assert_eq "0" "$_ev_state" "_eval_pkg_menu_state sets state=0 for disabled"
_eval_pkg_menu_state "cust_cond" "cust_cond" "cust_cond" "user" "cond:nonexistent_arch_xyz" _ev_lock _ev_state
assert_contains "$_ev_lock" "unsupported:" "_eval_pkg_menu_state marks unmet cond unsupported"

# Test deploy_global_templates executes post= hook with colons
_CONF_TMPL_BUF["global"]="# target: ~/.post_hook_test flags: once post=printf 'ok:colon' > '${TEST_TMP}/hook_out.txt'"$'\n'"hello"$'\n'"__TMPL_SEP__"
deploy_global_templates
assert_eq "ok:colon" "$(cat "${TEST_TMP}/hook_out.txt" 2>/dev/null || true)" "deploy_global_templates runs post= hook preserving colons"
rm -f "${DOTFILES_DIR}/.post_hook_test" "${TEST_TMP}/hook_out.txt"

# Test SHOW_DIFF=true outputs unified diff when template content changes
printf 'old line\n' > "${DOTFILES_DIR}/.diff_test"
SHOW_DIFF=true DRY_RUN=true _write_file "~/.diff_test" $'new line\n' "override" 2>"${TEST_TMP}/diff_out.txt"
assert_contains "$(cat "${TEST_TMP}/diff_out.txt")" "-old line" "SHOW_DIFF prints removed line in unified diff"
assert_contains "$(cat "${TEST_TMP}/diff_out.txt")" "+new line" "SHOW_DIFF prints added line in unified diff"
rm -f "${DOTFILES_DIR}/.diff_test" "${TEST_TMP}/diff_out.txt"

# Test _install_skills in DRY_RUN and when bunx/npx are absent
_CONF_PKG_KEYS["global:skills"]="roypriyanshu02/promptweave, vercel-labs/agent-skills"
DRY_RUN=true _install_skills 2>"${TEST_TMP}/skills_dry.txt"
assert_contains "$(cat "${TEST_TMP}/skills_dry.txt")" "Would install skill: roypriyanshu02/promptweave" "_install_skills dry-run logs first skill"
assert_contains "$(cat "${TEST_TMP}/skills_dry.txt")" "Would install skill: vercel-labs/agent-skills" "_install_skills dry-run logs second skill"
( _refresh_path() { :; }; PATH="/nonexistent" DRY_RUN=false _install_skills 2>"${TEST_TMP}/skills_norun.txt" )
assert_contains "$(cat "${TEST_TMP}/skills_norun.txt")" "bunx" "_install_skills warns when bunx/npx missing"
unset '_CONF_PKG_KEYS[global:skills]'
rm -f "${TEST_TMP}/skills_dry.txt" "${TEST_TMP}/skills_norun.txt"

# Test agents_md config key writes directly to ~/.agents/AGENTS.md (not $DOTFILES_DIR) and symlinks harness targets
reset_test_state
printf '# Custom Agents\n' > "${TEST_TMP}/custom_agents.md"
_CONF_PKG_KEYS["global:agents_md"]="${TEST_TMP}/custom_agents.md"
mkdir -p "${HOME}/.codex"
_sync_agent_instructions
assert_eq "# Custom Agents" "$(cat "${HOME}/.agents/AGENTS.md")" "agents_md deploys to ~/.agents/AGENTS.md"
assert_success "agents_md deploys ~/.agents/AGENTS.md as a regular file (not symlink)" test ! -L "${HOME}/.agents/AGENTS.md"
assert_success "agents_md does not stage into DOTFILES_DIR/.agents" test ! -e "${DOTFILES_DIR}/.agents/AGENTS.md"
assert_eq "${HOME}/.agents/AGENTS.md" "$(readlink "${HOME}/.codex/AGENTS.md")" "agents_md links to ~/.codex/AGENTS.md"
local_bak_before="$BACKUP_COUNT"
_sync_agent_instructions
assert_eq "$local_bak_before" "$BACKUP_COUNT" "agents_md re-sync is idempotent without extra backup"
unset '_CONF_PKG_KEYS[global:agents_md]'
rm -rf "${HOME}/.agents" "${HOME}/.codex" "${DOTFILES_DIR}/.agents" "${TEST_TMP}/custom_agents.md"

# Test _write_file unfolds pre-existing symlinked ~/.agents without mutating DOTFILES_DIR/.agents
reset_test_state
mkdir -p "${DOTFILES_DIR}/.agents/skills/keep-skill"
printf '# Old Dotfiles Agents\n' > "${DOTFILES_DIR}/.agents/AGENTS.md"
printf '# Keep Skill\n' > "${DOTFILES_DIR}/.agents/skills/keep-skill/SKILL.md"
ln -sfn "${DOTFILES_DIR}/.agents" "${HOME}/.agents"
_write_file "~/.agents/AGENTS.md" "# Updated Agents" "override"
assert_success "_write_file unfolds symlinked ~/.agents into real dir" test -d "${HOME}/.agents" -a ! -L "${HOME}/.agents"
assert_eq "# Updated Agents" "$(cat "${HOME}/.agents/AGENTS.md")" "_write_file updates ~/.agents/AGENTS.md directly"
assert_eq "# Old Dotfiles Agents" "$(cat "${DOTFILES_DIR}/.agents/AGENTS.md")" "_write_file does not overwrite DOTFILES_DIR/.agents/AGENTS.md"
assert_eq "# Keep Skill" "$(cat "${HOME}/.agents/skills/keep-skill/SKILL.md")" "_unfold_agent_symlinks preserves existing skills"
assert_success "_unfold_agent_symlinks converts skills to real files" test ! -L "${HOME}/.agents/skills/keep-skill/SKILL.md"
_write_file "~/.agents/AGENTS.md" "# Should Skip Once" "once"
assert_eq "# Updated Agents" "$(cat "${HOME}/.agents/AGENTS.md")" "_write_file respects once flag for ~/.agents/*"
mkdir -p "${TEST_TMP}/dir_target"
ln -sfn "${TEST_TMP}/dir_target" "${HOME}/.agents/AGENTS.md"
_write_file "~/.agents/AGENTS.md" "# Replaced Symlink" "override"
assert_success "_write_file replaces leaf dir symlink at ~/.agents/AGENTS.md" test -f "${HOME}/.agents/AGENTS.md" -a ! -L "${HOME}/.agents/AGENTS.md"
assert_eq "# Replaced Symlink" "$(cat "${HOME}/.agents/AGENTS.md")" "_write_file writes content after replacing symlink"
rm -rf "${HOME}/.agents" "${DOTFILES_DIR}/.agents" "${TEST_TMP}/dir_target"

# Test deploy_stow ignores .agents (even with commented .stow-local-ignore) and preserves existing ~/.agents files
reset_test_state
mkdir -p "${DOTFILES_DIR}/.agents/skills/demo-skill" "${HOME}/.agents/skills/live-skill"
printf '# Demo Skill\n' > "${DOTFILES_DIR}/.agents/skills/demo-skill/SKILL.md"
printf '# Live Skill\n' > "${HOME}/.agents/skills/live-skill/SKILL.md"
printf '# ^/\.agents(/.*)?$\n^\.agents(/.*)?$\n' > "${DOTFILES_DIR}/.stow-local-ignore"
bak_before_stow="$BACKUP_COUNT"
deploy_stow
assert_success "deploy_stow does not symlink .agents from DOTFILES_DIR into HOME" test ! -e "${HOME}/.agents/skills/demo-skill/SKILL.md"
assert_eq "# Live Skill" "$(cat "${HOME}/.agents/skills/live-skill/SKILL.md")" "deploy_stow preserves existing ~/.agents files"
assert_eq "$bak_before_stow" "$BACKUP_COUNT" "deploy_stow does not back up existing ~/.agents files"
rm -rf "${HOME}/.agents" "${DOTFILES_DIR}/.agents" "${DOTFILES_DIR}/.stow-local-ignore"

# Test skills group manifest, skill: provider dry-run, and ~/ binaries check
reset_test_state
assert_success "_find_pkg_manifest finds frontend-design skill" _find_pkg_manifest "frontend-design"
DRY_RUN=true
_FAILED_PACKAGES=()
_install_single_package "$PACKAGES_DIR/skills/frontend-design.conf" "frontend-design"
assert_eq "0" "${#_FAILED_PACKAGES[@]}" "skill: provider succeeds in DRY_RUN"
DRY_RUN=false
mkdir -p "${HOME}/.agents/skills/frontend-design"
printf '# skill\n' > "${HOME}/.agents/skills/frontend-design/SKILL.md"
assert_success "_check_bins_scoped detects ~/ skill SKILL.md" _check_bins_scoped "~/.agents/skills/frontend-design/SKILL.md" "user"
rm -rf "${HOME}/.agents"

# Test security/portability hardening regressions
reset_test_state
assert_failure "_write_file rejects .. path traversal" _write_file "~/.ssh/../../etc/cron.d/pwn" "bad"
_write_file "~/.ssh/test_priv" "secret" "override"
_ssh_mode="$(stat -c '%a' "${DOTFILES_DIR}/.ssh/test_priv" 2>/dev/null || stat -f '%Lp' "${DOTFILES_DIR}/.ssh/test_priv" 2>/dev/null)"
assert_eq "600" "$_ssh_mode" "_write_file sets 600 permissions on .ssh files"
rm -rf "${DOTFILES_DIR}/.ssh"

# Test _rollback_latest_backup DRY_RUN, out-of-root rejection, and file..txt support
reset_test_state
mkdir -p "${HOME}/.dotfiles.bak/20260101_000000"
printf 'restored\n' > "${HOME}/.dotfiles.bak/20260101_000000/file..txt"
DRY_RUN=true
_rollback_latest_backup "20260101_000000"
assert_success "DRY_RUN rollback does not create file..txt" test ! -e "${HOME}/file..txt"
DRY_RUN=false
assert_failure "_rollback_latest_backup rejects arbitrary directory path" _rollback_latest_backup "/tmp"
_rollback_latest_backup "20260101_000000"
assert_eq "restored" "$(cat "${HOME}/file..txt")" "_rollback_latest_backup restores filenames containing .."
rm -rf "${HOME}/.dotfiles.bak" "${HOME}/file..txt"

# Test _run_script fails closed when VERIFY_SCRIPTS=true and NON_INTERACTIVE=true
reset_test_state
VERIFY_SCRIPTS=true
NON_INTERACTIVE=true
assert_failure "_run_script fails closed with VERIFY_SCRIPTS=true and NON_INTERACTIVE=true" _run_script "echo should_not_run" "test"
VERIFY_SCRIPTS=false

echo "  Section Results: ${PASSED_COUNT} passed, ${FAILED_COUNT} failed."
[[ $FAILED_COUNT -eq 0 ]] || exit 1
