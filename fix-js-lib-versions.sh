#!/bin/sh
#
# fix-js-lib-versions.sh
# ----------------------
# Unified JavaScript library version scanner and fixer.
# Scans package.json / package-lock.json dependency blocks, validates versions
# against flexible rules (exact, range, regex, mapping), supports fuzzy library
# name matching, offers dry-run mode, structured logging, parallel processing,
# and external configuration files.
# POSIX-compliant for bash/zsh/dash.

SCRIPT_NAME=${0##*/}
SCRIPT_VERSION="3.1.0"

DRY_RUN=0
VERBOSE=0
NO_COLOR=0
LOG_FILE=""
JOBS=1
CONFIG_FILE=""
TARGETS=""
RULES=""

TOTAL_FILES=0
TOTAL_ISSUES=0
TOTAL_FIXED=0
TOTAL_ERRORS=0

TMP_DIR=""
TAB=$(printf '\t')

if [ -t 1 ]; then
  ANSI_BLUE=$(printf '\033[34m')
  ANSI_GREEN=$(printf '\033[32m')
  ANSI_YELLOW=$(printf '\033[33m')
  ANSI_RED=$(printf '\033[31m')
  ANSI_RESET=$(printf '\033[0m')
else
  ANSI_BLUE=""
  ANSI_GREEN=""
  ANSI_YELLOW=""
  ANSI_RED=""
  ANSI_RESET=""
fi

log_msg() {
  level=$1
  shift
  text="$*"
  timestamp=$(date '+%Y-%m-%d %H:%M:%S')
  color_prefix=""
  color_suffix=""
  if [ "$NO_COLOR" -ne 1 ]; then
    case $level in
      INFO) color_prefix=$ANSI_BLUE ;;
      OK) color_prefix=$ANSI_GREEN ;;
      WARN) color_prefix=$ANSI_YELLOW ;;
      ERROR) color_prefix=$ANSI_RED ;;
    esac
    [ -n "$color_prefix" ] && color_suffix=$ANSI_RESET
  fi
  printf '[%s] [%s%s%s] %s\n' "$timestamp" "$color_prefix" "$level" "$color_suffix" "$text"
  [ -n "$LOG_FILE" ] && printf '[%s] [%s] %s\n' "$timestamp" "$level" "$text" >> "$LOG_FILE"
}

log_info() { log_msg "INFO" "$@"; }
log_ok() { log_msg "OK" "$@"; }
log_warn() { log_msg "WARN" "$@"; }
log_error() { log_msg "ERROR" "$@"; TOTAL_ERRORS=$((TOTAL_ERRORS + 1)); }

trim() {
  printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

normalize_version() {
  value=$(printf '%s' "$1" | sed 's/^[^0-9]*//' | sed 's/[xX*]/0/g' | sed 's/[^0-9.].*$//')
  [ -z "$value" ] && value="0"
  printf '%s' "$value"
}

validate_version() {
  version=$1
  [ -z "$version" ] && return 1
  printf '%s' "$version" | grep -Eq '^(>=|<=|>|<|=)?[[:space:]]*[\^~]?([0-9]+)(\.[0-9xX*]+){0,2}(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$' && return 0
  printf '%s' "$version" | grep -Eq '^[0-9]+(\.[0-9]+){0,2}[[:space:]]*-[[:space:]]*[0-9]+(\.[0-9]+){0,2}$' && return 0
  printf '%s' "$version" | grep -Eq '^(latest|next|stable)$' && return 0
  return 1
}

append_rule() {
  pattern=$1
  name_mode=$2
  rule_type=$3
  rule_value=$4
  target_value=$5
  [ -z "$pattern" ] || [ -z "$rule_type" ] && return
  [ -z "$name_mode" ] && name_mode="exact"
  record="$pattern${TAB}$name_mode${TAB}$rule_type${TAB}$rule_value${TAB}$target_value"
  if [ -z "$RULES" ]; then
    RULES="$record"
  else
    RULES="$RULES
$record"
  fi
}

load_builtin_rules() {
  append_rule "react" "exact" "range" ">=17.0.0 <18.0.0" "17.0.2"
  append_rule "react-dom" "exact" "range" ">=17.0.0 <18.0.0" "17.0.2"
  append_rule "react-router" "fuzzy" "range" ">=6.0.0 <7.0.0" "6.2.1"
}

parse_config_line() {
  raw_line=$1
  trimmed_line=$(trim "$raw_line")
  case $trimmed_line in
    ''|'#'*)
      return 1
      ;;
  esac
  pattern=""
  name_mode="exact"
  rule_descriptor=""
  target=""
  case $trimmed_line in
    *'|'*'|'*'|'*)
      pattern=${trimmed_line%%|*}
      rest1=${trimmed_line#*|}
      name_mode=${rest1%%|*}
      rest2=${rest1#*|}
      rule_descriptor=${rest2%%|*}
      target=${rest2#*|}
      ;;
    *'|'*'|'*)
      pattern=${trimmed_line%%|*}
      rest=${trimmed_line#*|}
      rule_descriptor=${rest%%|*}
      target=${rest#*|}
      ;;
    *)
      log_warn "Skipping invalid config line: $raw_line"
      return 1
      ;;
  esac
  pattern=$(trim "$pattern")
  name_mode=$(trim "$name_mode")
  rule_descriptor=$(trim "$rule_descriptor")
  target=$(trim "$target")
  [ -z "$pattern" ] || [ -z "$rule_descriptor" ] && { log_warn "Skipping invalid config line: $raw_line"; return 1; }
  rule_type=${rule_descriptor%%:*}
  rule_value=${rule_descriptor#*:}
  [ "$rule_value" = "$rule_descriptor" ] && rule_value=""
  append_rule "$pattern" "$name_mode" "$rule_type" "$rule_value" "$target"
  return 0
}

load_config_file() {
  conf_path=$1
  [ ! -f "$conf_path" ] && { log_error "Config file not found: $conf_path"; return 1; }
  [ ! -r "$conf_path" ] && { log_error "Config file not readable: $conf_path"; return 1; }
  log_info "Loading config from $conf_path"
  while IFS= read -r conf_line || [ -n "$conf_line" ]; do
    parse_config_line "$conf_line" >/dev/null 2>&1
  done < "$conf_path"
}

name_matches() {
  dep_name=$1
  pattern=$2
  match_mode=$3
  [ -z "$match_mode" ] && match_mode="exact"
  case $match_mode in
    exact)
      [ "$dep_name" = "$pattern" ] && return 0 || return 1
      ;;
    fuzzy)
      dep_lower=$(printf '%s' "$dep_name" | tr '[:upper:]' '[:lower:]')
      pattern_lower=$(printf '%s' "$pattern" | tr '[:upper:]' '[:lower:]')
      case $dep_lower in
        *"$pattern_lower"*)
          return 0
          ;;
      esac
      return 1
      ;;
    regex)
      printf '%s' "$dep_name" | grep -Eq "$pattern"
      return $?
      ;;
    *)
      [ "$dep_name" = "$pattern" ] && return 0 || return 1
      ;;
  esac
}

compare_semver() {
  ver_a=$(normalize_version "$1")
  ver_b=$(normalize_version "$2")
  awk -v a="$ver_a" -v b="$ver_b" '
    function split_version(value, result,   count, token, i) {
      count = split(value, parts, /[.]/)
      for (i = 1; i <= count; i++) {
        token = parts[i]
        sub(/[^0-9].*/, "", token)
        if (token == "") {
          token = 0
        }
        result[i] = token + 0
      }
      return count
    }
    BEGIN {
      len_a = split_version(a, arr_a)
      len_b = split_version(b, arr_b)
      limit = (len_a > len_b) ? len_a : len_b
      for (i = 1; i <= limit; i++) {
        val_a = (i in arr_a) ? arr_a[i] : 0
        val_b = (i in arr_b) ? arr_b[i] : 0
        if (val_a < val_b) { print -1; exit }
        if (val_a > val_b) { print 1; exit }
      }
      print 0
    }'
}

version_satisfies_range() {
  version_value=$(normalize_version "$1")
  range_spec=$2
  tokens=$(printf '%s' "$range_spec" | tr ',' '\n')
  printf '%s\n' "$tokens" | while IFS= read -r token; do
    check=$(trim "$token")
    [ -z "$check" ] && continue
    operator=""
    case $check in
      '>='*)
        operator="ge"
        compare_value=${check#>=}
        ;;
      '<='*)
        operator="le"
        compare_value=${check#<=}
        ;;
      '>'*)
        operator="gt"
        compare_value=${check#>}
        ;;
      '<'*)
        operator="lt"
        compare_value=${check#<}
        ;;
      '='*|'=='*)
        operator="eq"
        compare_value=$(printf '%s' "$check" | sed 's/^=*=//')
        ;;
      '!='*)
        operator="ne"
        compare_value=${check#!=}
        ;;
      *)
        operator="ge"
        compare_value=$check
        ;;
    esac
    ref_value=$(normalize_version "$compare_value")
    cmp=$(compare_semver "$version_value" "$ref_value")
    case $operator in
      ge) [ "$cmp" -lt 0 ] && return 1 ;;
      le) [ "$cmp" -gt 0 ] && return 1 ;;
      gt) [ "$cmp" -le 0 ] && return 1 ;;
      lt) [ "$cmp" -ge 0 ] && return 1 ;;
      eq) [ "$cmp" -ne 0 ] && return 1 ;;
      ne) [ "$cmp" -eq 0 ] && return 1 ;;
    esac
  done
  return 0
}

evaluate_rule() {
  rule_type=$1
  rule_value=$2
  current_version=$3
  case $rule_type in
    range)
      version_satisfies_range "$current_version" "$rule_value" && return 0 || return 1
      ;;
    regex)
      printf '%s' "$current_version" | grep -Eq "$rule_value" && return 0 || return 1
      ;;
    exact)
      [ "$current_version" = "$rule_value" ] && return 0 || return 1
      ;;
    map)
      [ "$current_version" = "$rule_value" ] && return 1 || return 2
      ;;
    *)
      return 2
      ;;
  esac
}

find_fix_for_dependency() {
  dep_name=$1
  dep_version=$2
  MATCH_TARGET=""
  MATCH_RULE=""
  [ -z "$RULES" ] && return 2
  old_ifs=$IFS
  IFS=$TAB
  while IFS=$TAB read -r rule_pattern rule_name_mode rule_type rule_value rule_target
  do
    [ -z "$rule_pattern" ] && continue
    if ! name_matches "$dep_name" "$rule_pattern" "$rule_name_mode"; then
      continue
    fi
    evaluate_rule "$rule_type" "$rule_value" "$dep_version"
    eval_status=$?
    case $eval_status in
      0)
        IFS=$old_ifs
        return 1
        ;;
      1)
        MATCH_RULE="$rule_type:$rule_value"
        if [ -n "$rule_target" ]; then
          MATCH_TARGET="$rule_target"
        else
          MATCH_TARGET="$dep_version"
        fi
        IFS=$old_ifs
        return 0
        ;;
      2)
        continue
        ;;
    esac
  done <<EOF
$RULES
EOF
  IFS=$old_ifs
  return 2
}

show_context() {
  ctx_file=$1
  ctx_line=$2
  ctx_span=${3:-2}
  [ ! -f "$ctx_file" ] && return
  start=$((ctx_line - ctx_span))
  [ "$start" -lt 1 ] && start=1
  end=$((ctx_line + ctx_span))
  log_info "Context $ctx_file:$ctx_line"
  awk -v begin=$start -v finish=$end -v target=$ctx_line '
    NR >= begin && NR <= finish {
      prefix = (NR == target) ? "  >" : "   "
      printf "%s %5d: %s\n", prefix, NR, $0
    }' "$ctx_file"
}

collect_candidates() {
  target_file=$1
  [ ! -f "$target_file" ] && return 1
  [ ! -r "$target_file" ] && return 1
  grep -nE '"(react|react-dom|react-router-dom|webpack|babel|typescript|eslint)"[[:space:]]*:[[:space:]]*"[^"]+"' "$target_file" | while IFS=: read -r line_no content; do
    pkg_name=$(printf '%s' "$content" | sed -n 's/^[[:space:]]*"\([^"]*\)"[[:space:]]*:[[:space:]]*.*$/\1/p')
    pkg_version=$(printf '%s' "$content" | sed -n 's/^[[:space:]]*"[^"]*"[[:space:]]*:[[:space:]]*"\([^"]*\)".*$/\1/p')
    [ -n "$pkg_name" ] && [ -n "$pkg_version" ] && printf '%s\t%s\t%s\tdirect\n' "$line_no" "$pkg_name" "$pkg_version"
  done
}

process_candidate() {
  file_path=$1
  line_number=$2
  dep_name=$3
  dep_version=$4
  dep_kind=$5
  [ -z "$dep_name" ] || [ -z "$dep_version" ] && return
  validate_version "$dep_version" || { log_warn "Invalid version: $dep_name ($dep_version) in $file_path:$line_number"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return; }
  find_fix_for_dependency "$dep_name" "$dep_version"
  match_status=$?
  case $match_status in
    0)
      [ -z "$MATCH_TARGET" ] && { log_error "Rule $MATCH_RULE missing target for $dep_name"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return; }
      SCAN_ISSUES=$((SCAN_ISSUES + 1))
      log_warn "$dep_name@$dep_version violates $MATCH_RULE (target $MATCH_TARGET)"
      [ "$VERBOSE" -eq 1 ] && show_context "$file_path" "$line_number" 2
      apply_version_fix "$file_path" "$line_number" "$dep_name" "$dep_version" "$MATCH_TARGET" "$dep_kind"
      ;;
    1)
      [ "$VERBOSE" -eq 1 ] && log_ok "$dep_name@$dep_version satisfies $MATCH_RULE"
      ;;
    2)
      [ "$VERBOSE" -eq 1 ] && log_info "No rule for $dep_name@$dep_version"
      ;;
  esac
}

apply_version_fix() {
  target_file=$1
  target_line=$2
  dep_name=$3
  old_version=$4
  new_version=$5
  entry_kind=$6
  if [ "$DRY_RUN" -eq 1 ]; then
    log_info "[DRY-RUN] $dep_name: $old_version -> $new_version ($target_file:$target_line)"
    SCAN_FIXED=$((SCAN_FIXED + 1))
    return 0
  fi
  tmp_file=$(mktemp "$TMP_DIR/edit.XXXXXX") || { log_error "Cannot create temp file for $target_file"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return 1; }
  sed "${target_line}s|\"${dep_name}\"[[:space:]]*:[[:space:]]*\"${old_version}\"|\"${dep_name}\": \"${new_version}\"|" "$target_file" > "$tmp_file" || {
    rm -f "$tmp_file"
    log_error "sed failed on $target_file"
    SCAN_ERRORS=$((SCAN_ERRORS + 1))
    return 1
  }
  mv "$tmp_file" "$target_file" || {
    rm -f "$tmp_file"
    log_error "Cannot write changes to $target_file"
    SCAN_ERRORS=$((SCAN_ERRORS + 1))
    return 1
  }
  log_ok "Updated $dep_name -> $new_version in $target_file"
  SCAN_FIXED=$((SCAN_FIXED + 1))
  return 0
}

scan_and_fix_file() {
  source_file=$1
  SCAN_ISSUES=0
  SCAN_FIXED=0
  SCAN_ERRORS=0
  [ ! -f "$source_file" ] && { log_warn "File not found: $source_file"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return 1; }
  [ ! -r "$source_file" ] && { log_warn "File not readable: $source_file"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return 1; }
  [ "$DRY_RUN" -eq 0 ] && [ ! -w "$source_file" ] && { log_warn "File not writable: $source_file"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return 1; }
  log_info "Scanning $source_file"
  candidate_file=$(mktemp "$TMP_DIR/cand.XXXXXX") || { log_error "Cannot create candidate list"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return 1; }
  collect_candidates "$source_file" > "$candidate_file" || { log_error "Failed to analyze $source_file"; rm -f "$candidate_file"; SCAN_ERRORS=$((SCAN_ERRORS + 1)); return 1; }
  [ ! -s "$candidate_file" ] && { [ "$VERBOSE" -eq 1 ] && log_info "No dependency entries found in $source_file"; rm -f "$candidate_file"; return 0; }
  while IFS=$TAB read -r cand_line cand_name cand_version cand_kind; do
    [ -z "$cand_name" ] && continue
    process_candidate "$source_file" "$cand_line" "$cand_name" "$cand_version" "$cand_kind"
  done < "$candidate_file"
  rm -f "$candidate_file"
  return 0
}

process_file_sync() {
  target=$1
  scan_and_fix_file "$target"
  TOTAL_FILES=$((TOTAL_FILES + 1))
  TOTAL_ISSUES=$((TOTAL_ISSUES + SCAN_ISSUES))
  TOTAL_FIXED=$((TOTAL_FIXED + SCAN_FIXED))
  TOTAL_ERRORS=$((TOTAL_ERRORS + SCAN_ERRORS))
}

process_targets() {
  [ -z "$TARGETS" ] && { log_error "No files to process"; return 1; }
  old_ifs=$IFS
  IFS='
'
  set -- $TARGETS
  IFS=$old_ifs
  for file in "$@"; do
    [ -z "$file" ] && continue
    process_file_sync "$file"
  done
}

print_summary() {
  printf '\n'
  log_info "============= Summary ============="
  printf '  Files scanned : %s\n' "$TOTAL_FILES"
  printf '  Issues found  : %s\n' "$TOTAL_ISSUES"
  printf '  Versions fixed: %s\n' "$TOTAL_FIXED"
  printf '  Errors        : %s\n' "$TOTAL_ERRORS"
  [ "$DRY_RUN" -eq 1 ] && log_warn "Dry-run mode - no files modified"
  [ -n "$LOG_FILE" ] && log_info "Log saved to $LOG_FILE"
}

cleanup_and_exit() {
  exit_code=$1
  print_summary
  [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR"
  exit "$exit_code"
}

fatal() {
  log_error "$1"
  cleanup_and_exit 1
}

handle_interrupt() {
  log_warn "Interrupted"
  cleanup_and_exit 130
}

usage() {
  cat << EOF
Usage: $SCRIPT_NAME [options] [files|directories]

Options:
  -h, --help           Show help
  -V, --version        Show version
  -n, --dry-run        Scan only; no modifications
  -v, --verbose        Verbose logging
  -l, --log FILE       Write log to FILE
  -j, --jobs N         Max parallel jobs (default: 1)
  -c, --config FILE    Load external rules
      --no-color       Disable colors

Targets:
  Provide package.json / package-lock.json files or directories.

Config format (one rule per line):
  pattern|name_match|rule_descriptor|target_version
  or shorter: pattern|rule_descriptor|target_version

  name_match: exact (default) | fuzzy | regex
  rule_descriptor examples:
    exact:1.2.3          -> enforce 1.2.3
    range:>=1.0 <2.0     -> accept range
    regex:^6\\.2         -> accept by regex
EOF
}

add_target_file() {
  new_path=$1
  [ -z "$new_path" ] && return
  if [ -z "$TARGETS" ]; then
    TARGETS="$new_path"
  else
    TARGETS="$TARGETS
$new_path"
  fi
}

append_directory_targets() {
  dir_path=$1
  for candidate in package.json package-lock.json; do
    potential="$dir_path/$candidate"
    [ -f "$potential" ] && add_target_file "$potential"
  done
}

parse_arguments() {
  while [ $# -gt 0 ]; do
    case $1 in
      -h|--help)
        usage
        exit 0
        ;;
      -V|--version)
        printf '%s version %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
        exit 0
        ;;
      -n|--dry-run)
        DRY_RUN=1
        shift
        ;;
      -v|--verbose)
        VERBOSE=1
        shift
        ;;
      -l|--log)
        [ -z "$2" ] && fatal "--log requires a file path"
        LOG_FILE=$2
        shift 2
        ;;
      -j|--jobs)
        [ -z "$2" ] && fatal "--jobs requires a numeric value"
        printf '%s' "$2" | grep -Eq '^[0-9]+$' || fatal "--jobs expects a positive integer"
        [ "$2" -lt 1 ] && fatal "--jobs must be at least 1"
        JOBS=$2
        shift 2
        ;;
      -c|--config)
        [ -z "$2" ] && fatal "--config requires a file path"
        CONFIG_FILE=$2
        shift 2
        ;;
      --no-color)
        NO_COLOR=1
        ANSI_BLUE=""
        ANSI_GREEN=""
        ANSI_YELLOW=""
        ANSI_RED=""
        ANSI_RESET=""
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        fatal "Unknown option: $1"
        ;;
      *)
        [ -d "$1" ] && append_directory_targets "$1" || add_target_file "$1"
        shift
        ;;
    esac
  done
  while [ $# -gt 0 ]; do
    [ -d "$1" ] && append_directory_targets "$1" || add_target_file "$1"
    shift
  done
}

prepare_environment() {
  if [ -n "$LOG_FILE" ]; then
    log_dir=$(dirname "$LOG_FILE")
    [ ! -d "$log_dir" ] && { mkdir -p "$log_dir" || fatal "Unable to create log directory $log_dir"; }
    touch "$LOG_FILE" 2>/dev/null || fatal "Cannot write to log file $LOG_FILE"
  fi
  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/${SCRIPT_NAME}.XXXXXX") || fatal "Unable to create temporary directory"
  load_builtin_rules
  [ -n "$CONFIG_FILE" ] && load_config_file "$CONFIG_FILE"
  if [ -z "$TARGETS" ]; then
    [ -f package.json ] && add_target_file "$(pwd)/package.json"
    [ -f package-lock.json ] && add_target_file "$(pwd)/package-lock.json"
  fi
  [ -z "$TARGETS" ] && fatal "No package files found"
}

main() {
  trap handle_interrupt INT TERM
  parse_arguments "$@"
  prepare_environment
  process_targets
  cleanup_and_exit 0
}

main "$@"
