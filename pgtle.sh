#!/usr/bin/env bash
#
# pgtle.sh - Generate pg_tle registration SQL for PostgreSQL extensions
#
# Part of pgxntool: https://github.com/Postgres-Extensions/pgxntool
#
# SYNOPSIS
#   pgtle.sh --extension EXTNAME [--pgtle-version VERSION]
#   pgtle.sh --get-dir VERSION
#   pgtle.sh --get-version
#   pgtle.sh --run
#
# DESCRIPTION
#   Generates pg_tle (Trusted Language Extensions) registration SQL from
#   a pgxntool-based PostgreSQL extension. Reads the extension's .control
#   file and SQL files, wrapping them for pg_tle deployment in managed
#   environments like AWS RDS and Aurora.
#
#   pg_tle enables extension installation without filesystem access by
#   storing extension code in database tables. This script converts
#   traditional PostgreSQL extensions into pg_tle-compatible SQL.
#
# OPTIONS
#   --extension NAME
#       Extension name (required). Must match a .control file basename
#       in the current directory.
#
#   --pgtle-version RANGE
#       Generate for one pg_tle version range only (optional).
#       Must be exactly one of: 1.0.0-1.4.0, 1.4.0-1.5.0, or 1.5.0+
#       A plain pg_tle version (e.g. 1.5.2) is rejected, with a hint naming
#       the range it falls in.
#       Default: Generate all supported versions
#
#   --get-dir VERSION
#       Returns the directory path for the given pg_tle version.
#       Format: VERSION is a version string like "1.5.2"
#       Output: Directory path like "pg_tle/1.5.0+", "pg_tle/1.4.0-1.5.0", or "pg_tle/1.0.0-1.4.0"
#       This option is used by make to determine which directory to use
#
#   --get-version
#       Returns the installed pg_tle version from the database.
#       Output: Version string like "1.5.2" or empty if not installed
#       Exit status: 0 if pg_tle is installed, 1 if not installed
#
#   --run
#       Runs the generated pg_tle registration SQL files. This option:
#       - Detects the installed pg_tle version from the database
#       - Determines the appropriate directory using --get-dir logic
#       - Executes all SQL files in that directory via psql
#       - Assumes PG* environment variables are configured for psql
#
# ENVIRONMENT
#   PGXNTOOL_PGTLE_REREGISTER_VERSIONS
#       Space-separated versions to re-register on every run, unless the
#       extension is created (default: stable; empty means none). Applies to
#       a listed version and to upgrade paths that end at it. Entries may
#       contain only letters, digits and . _ + - . make exports it from base.mk.
#
#   PGXNTOOL_PGTLE_REGISTER_FUNCTION_NAME
#       Name of the pg_temp function the generated SQL registers through
#       (default, also when empty: pgxntool_pgtle_register_extension_script).
#       The generated SQL creates it, calls it once per version and upgrade
#       file, and drops it before COMMIT, so it must not clash with an
#       existing pg_temp function. Any name is accepted: it is double-quoted
#       in the SQL, with embedded double quotes doubled.
#
#   PGXNTOOL_PGTLE_FORCE
#       yes or no, case-insensitive (default: no; empty means no). With yes the
#       generated SQL replaces registered scripts whose SQL differs from the
#       files and warns instead of raising when it must keep one or when
#       requires/schema changed. The extension itself is never dropped. See
#       "Recovering when an old version is created" in README.asc.
#
# VERSION NOTATION
#   X.Y.Z+       Works on pg_tle >= X.Y.Z
#   X.Y.Z-A.B.C  Works on pg_tle >= X.Y.Z and < A.B.C
#
#   Note the boundary conditions:
#     1.5.0+       means >= 1.5.0 (includes 1.5.0)
#     1.4.0-1.5.0  means >= 1.4.0 and < 1.5.0 (excludes 1.5.0)
#     1.0.0-1.4.0  means >= 1.0.0 and < 1.4.0 (excludes 1.4.0)
#
# SUPPORTED VERSIONS
#   1.0.0-1.4.0  pg_tle 1.0.0 through 1.3.x: a new default version of an already
#                registered extension is added with install_extension_version_sql,
#                so requires and the comment are not refreshed; no schema parameter
#   1.4.0-1.5.0  pg_tle 1.4.0 through 1.4.x: a new default version is registered
#                with install_extension, which refreshes requires and the
#                comment; no schema parameter
#   1.5.0+       pg_tle 1.5.0 and later: as 1.4.0-1.5.0, plus the schema parameter
#
# EXAMPLES
#   # Generate all versions (default)
#   pgtle.sh --extension myext
#
#   # Generate only for pg_tle 1.5+
#   pgtle.sh --extension myext --pgtle-version 1.5.0+
#
#   # Get directory for a specific pg_tle version
#   pgtle.sh --get-dir 1.5.2
#   # Output: pg_tle/1.5.0+
#
#   pgtle.sh --get-dir 1.4.2
#   # Output: pg_tle/1.4.0-1.5.0
#
#   # Get installed pg_tle version from database
#   pgtle.sh --get-version
#   # Output: 1.5.2 (or empty if not installed)
#
#   # Run generated pg_tle registration SQL files
#   pgtle.sh --run
#
# OUTPUT
#   Creates files in version-specific subdirectories:
#     pg_tle/1.0.0-1.4.0/{extension}.sql
#     pg_tle/1.4.0-1.5.0/{extension}.sql
#     pg_tle/1.5.0+/{extension}.sql
#
#   Each file contains:
#     - All versions of the extension
#     - All upgrade paths between versions
#     - Default version configuration
#     - Complete installation instructions
#
#   For --get-dir: Outputs the directory path to stdout.
#
#   For --get-version: Outputs the installed pg_tle version to stdout, or empty if not installed.
#
#   For --run: Executes SQL files and outputs progress messages to stderr.
#
# REQUIREMENTS
#   - Must run from extension directory (where .control files are)
#   - Extension must use only trusted languages (PL/pgSQL, SQL, PL/Perl, etc.)
#   - No C code (module_pathname not supported by pg_tle)
#   - Versioned SQL files must exist: sql/{ext}--{version}.sql
#
# EXIT STATUS
#   0   Success
#   1   Error (missing files, validation failure, C code detected, etc.)
#
# SEE ALSO
#   pgxntool/README.asc, "pg_tle Support" section - Complete user guide
#   https://github.com/aws/pg_tle - pg_tle documentation
#

set -eo pipefail

# Source common library functions (error, die, debug)
PGXNTOOL_DIR="$(dirname "${BASH_SOURCE[0]}")"
source "$PGXNTOOL_DIR/lib.sh"

# Constants
PGTLE_DELIMITER='$_pgtle_wrap_delimiter_$'
# Name of the pg_temp function the generated SQL registers through, ready to sit
# inside double quotes; PGXNTOOL_PGTLE_REGISTER_FUNCTION_NAME overrides it.
REGISTER_FUNCTION="${PGXNTOOL_PGTLE_REGISTER_FUNCTION_NAME:-pgxntool_pgtle_register_extension_script}"
REGISTER_FUNCTION="${REGISTER_FUNCTION//\"/\"\"}"
PGTLE_VERSIONS=("1.0.0-1.4.0" "1.4.0-1.5.0" "1.5.0+")

# Supported pg_tle version ranges and their capabilities
# Use a function instead of associative array for compatibility with bash < 4.0
get_pgtle_capability() {
    local version="$1"
    case "$version" in
        "1.0.0-1.4.0")
            echo "no_uninstall_no_schema"
            ;;
        "1.4.0-1.5.0")
            echo "has_uninstall_no_schema"
            ;;
        "1.5.0+")
            echo "has_uninstall_has_schema"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

# Global variables (populated from control file)
EXTENSION=""
DEFAULT_VERSION=""
COMMENT=""
REQUIRES=""
SCHEMA=""
MODULE_PATHNAME=""
VERSION_FILES=()
UPGRADE_FILES=()

debug 30 "Global arrays initialized: VERSION_FILES=${#VERSION_FILES[@]}, UPGRADE_FILES=${#UPGRADE_FILES[@]}"
PGTLE_VERSION=""  # Empty = generate all
GET_DIR_VERSION=""  # For --get-dir option

# Arrays (populated from SQL discovery)
VERSION_FILES=()
UPGRADE_FILES=()

# Parse and validate a version string
# Extracts numeric version (major.minor.patch) from version strings
# Handles versions with suffixes like "1.5.0alpha1", "2.0beta", "1.2.3dev"
# Returns: numeric version string (e.g., "1.5.0") or exits with error
parse_version() {
    local version="$1"

    if [ -z "$version" ]; then
        die 1 "Version string is empty"
    fi

    # Extract numeric version part (major.minor.patch)
    # Matches: 1.5.0, 1.5, 10.2.1alpha, 2.0beta1, etc.
    # Pattern: start of string, then digits, dot, digits, optionally (dot digits), then anything
    local numeric_version
    if [[ "$version" =~ ^([0-9]+\.[0-9]+(\.[0-9]+)?) ]]; then
        numeric_version="${BASH_REMATCH[1]}"
    else
        die 1 "Cannot parse version string: '$version'
       Expected format: major.minor[.patch][suffix]
       Examples: 1.5.0, 1.5, 2.0alpha1, 10.2.3dev"
    fi

    # Ensure we have at least major.minor (add .0 if needed)
    if [[ ! "$numeric_version" =~ \. ]]; then
        die 1 "Invalid version format: '$version' (need at least major.minor)"
    fi

    # If we only have major.minor, add .0 for patch
    if [[ ! "$numeric_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        numeric_version="${numeric_version}.0"
    fi

    echo "$numeric_version"
}

# Convert version string to comparable integer
# Takes a numeric version string (major.minor.patch) and converts to integer
# Example: "1.5.0" -> 1005000
# Encoding scheme: major * 1000000 + minor * 1000 + patch
# This limits each component to 0-999 to prevent overflow
version_to_number() {
    local version="$1"

    # Parse major.minor.patch
    local major minor patch
    if [[ "$version" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        major="${BASH_REMATCH[1]}"
        minor="${BASH_REMATCH[2]}"
        patch="${BASH_REMATCH[3]}"
    else
        die 1 "version_to_number: Invalid numeric version format: '$version'"
    fi

    # Check for overflow in encoding scheme
    # Each component must be < 1000 to fit in the allocated space
    if [ "$major" -ge 1000 ]; then
        die 1 "version_to_number: Major version too large: $major (max 999)
       Version: $version"
    fi
    if [ "$minor" -ge 1000 ]; then
        die 1 "version_to_number: Minor version too large: $minor (max 999)
       Version: $version"
    fi
    if [ "$patch" -ge 1000 ]; then
        die 1 "version_to_number: Patch version too large: $patch (max 999)
       Version: $version"
    fi

    # Convert to comparable number: major * 1000000 + minor * 1000 + patch
    echo $(( major * 1000000 + minor * 1000 + patch ))
}

# Get directory for a given pg_tle version
# Takes a version string like "1.5.2" and returns the directory path
# Handles versions with suffixes (e.g., "1.5.0alpha1")
# Returns: "pg_tle/1.0.0-1.4.0", "pg_tle/1.4.0-1.5.0", or "pg_tle/1.5.0+"
get_version_dir() {
    local version="$1"

    if [ -z "$version" ]; then
        die 1 "Version required for --get-dir (got empty string)"
    fi

    # Parse and validate version
    local numeric_version
    numeric_version=$(parse_version "$version")

    # Check if the original version has a pre-release suffix
    # Pre-release versions (alpha, beta, rc, dev) are considered BEFORE the release
    # Example: 1.4.0alpha1 comes BEFORE 1.4.0, so it should use the 1.0.0-1.4.0 range
    local has_prerelease=0
    if [[ "$version" =~ (alpha|beta|rc|dev) ]]; then
        has_prerelease=1
    fi

    # Convert versions to comparable numbers
    local version_num
    local threshold_1_4_num
    local threshold_1_5_num
    version_num=$(version_to_number "$numeric_version")
    threshold_1_4_num=$(version_to_number "1.4.0")
    threshold_1_5_num=$(version_to_number "1.5.0")

    # Compare and return appropriate directory:
    # < 1.4.0 -> 1.0.0-1.4.0
    # >= 1.4.0 and < 1.5.0 -> 1.4.0-1.5.0
    # >= 1.5.0 -> 1.5.0+
    #
    # Special handling for pre-release versions:
    # If version equals a threshold but has a pre-release suffix, treat it as less than that threshold
    # Example: 1.4.0alpha1 is treated as < 1.4.0, so it uses 1.0.0-1.4.0
    if [ "$version_num" -lt "$threshold_1_4_num" ]; then
        echo "pg_tle/1.0.0-1.4.0"
    elif [ "$version_num" -eq "$threshold_1_4_num" ] && [ "$has_prerelease" -eq 1 ]; then
        # Pre-release of 1.4.0 is considered < 1.4.0
        echo "pg_tle/1.0.0-1.4.0"
    elif [ "$version_num" -lt "$threshold_1_5_num" ]; then
        echo "pg_tle/1.4.0-1.5.0"
    elif [ "$version_num" -eq "$threshold_1_5_num" ] && [ "$has_prerelease" -eq 1 ]; then
        # Pre-release of 1.5.0 is considered < 1.5.0
        echo "pg_tle/1.4.0-1.5.0"
    else
        echo "pg_tle/1.5.0+"
    fi
}

# Die unless $1 is exactly one of PGTLE_VERSIONS. If it parses as a plain
# pg_tle version instead, name the range --get-dir puts it in. --get-dir runs
# as a child process because get_version_dir relies on errexit to stop on a
# parse failure, and errexit is suspended inside an if condition.
validate_pgtle_range() {
    local range="$1"
    local r
    for r in "${PGTLE_VERSIONS[@]}"; do
        [ "$range" = "$r" ] && return 0
    done

    local msg="invalid pg_tle version range: '$range'
       Valid ranges: ${PGTLE_VERSIONS[*]}"
    local dir
    if dir=$("${BASH_SOURCE[0]}" --get-dir "$range" 2>/dev/null); then
        msg="$msg
       '$range' looks like a pg_tle version; did you mean ${dir#pg_tle/}?"
    fi
    die 1 "$msg"
}

# Get pg_tle version from installed extension
# Returns version string or empty if not installed
get_pgtle_version() {
    psql --no-psqlrc --tuples-only --no-align --command "SELECT extversion FROM pg_extension WHERE extname = 'pg_tle';" 2>/dev/null | tr -d '[:space:]' || echo ""
}

# Run pg_tle registration SQL files
# Detects installed pg_tle version and runs appropriate SQL files
run_pgtle_sql() {
    echo "Running pg_tle registration SQL files..." >&2
    
    # Get version from installed extension
    local pgtle_version=$(get_pgtle_version)
    if [ -z "$pgtle_version" ]; then
        die 1 "pg_tle extension is not installed
       Run 'CREATE EXTENSION pg_tle;' first, or use 'make check-pgtle' to verify"
    fi
    
    # Get directory for this version
    local pgtle_dir=$(get_version_dir "$pgtle_version")
    if [ -z "$pgtle_dir" ]; then
        die 1 "Failed to determine pg_tle directory for version $pgtle_version"
    fi
    
    echo "Using pg_tle files for version $pgtle_version (directory: $pgtle_dir)" >&2
    
    # Check if directory exists
    if [ ! -d "$pgtle_dir" ]; then
        die 1 "pg_tle directory $pgtle_dir does not exist
       Run 'make pgtle' first to generate files"
    fi
    
    # Run all SQL files in the directory
    local sql_file
    local found=0
    for sql_file in "$pgtle_dir"/*.sql; do
        if [ -f "$sql_file" ]; then
            found=1
            echo "Running $sql_file..." >&2
            psql --no-psqlrc -v ON_ERROR_STOP=1 --file="$sql_file" || exit 1
        fi
    done
    
    if [ "$found" -eq 0 ]; then
        die 1 "No SQL files found in $pgtle_dir
       Run 'make pgtle' first to generate files"
    fi
    
    echo "pg_tle registration complete" >&2
}

# Main logic
main() {
    # Handle --get-dir, --get-version, --test-function, and --run options first (early exit, before other validation)
    local args=("$@")
    local i=0
    while [ $i -lt ${#args[@]} ]; do
        if [ "${args[$i]}" = "--get-dir" ] && [ $((i+1)) -lt ${#args[@]} ]; then
            get_version_dir "${args[$((i+1))]}"
            exit 0
        elif [ "${args[$i]}" = "--get-version" ]; then
            local version=$(get_pgtle_version)
            if [ -n "$version" ]; then
                echo "$version"
                exit 0
            else
                exit 1
            fi
        elif [ "${args[$i]}" = "--test-function" ] && [ $((i+1)) -lt ${#args[@]} ]; then
            # Hidden option for testing internal functions
            # NOT a supported public interface - used only by the test suite
            # Usage: pgtle.sh --test-function FUNC_NAME [ARGS...]
            local func_name="${args[$((i+1))]}"
            shift $((i+2))  # Remove script name and --test-function and func_name

            # Check if function exists
            if ! declare -f "$func_name" >/dev/null 2>&1; then
                die 1 "Function '$func_name' does not exist"
            fi

            # Call the function with remaining arguments
            "$func_name" "${args[@]:$((i+2))}"
            exit $?
        elif [ "${args[$i]}" = "--run" ]; then
            run_pgtle_sql
            exit 0
        fi
        i=$((i+1))
    done
    
    # Parse other arguments
    parse_args "$@"
    
    validate_environment
    build_reregister_array
    build_force
    parse_control_file
    discover_sql_files

    if [ -z "$PGTLE_VERSION" ]; then
        # Generate all versions
        for version in "${PGTLE_VERSIONS[@]}"; do
            generate_pgtle_sql "$version"
        done
    else
        # Generate specific version
        generate_pgtle_sql "$PGTLE_VERSION"
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --extension)
                EXTENSION="$2"
                shift 2
                ;;
            --pgtle-version)
                validate_pgtle_range "$2"
                PGTLE_VERSION="$2"
                shift 2
                ;;
            --get-dir) # This case should ideally not be hit due to early exit
                GET_DIR_VERSION="$2"
                shift 2
                ;;
            --get-version) # This case should ideally not be hit due to early exit
                shift
                ;;
            --test-function) # Hidden option for testing - not documented, not supported
                shift 2  # Skip function name and --test-function
                ;;
            --run) # This case should ideally not be hit due to early exit
                shift
                ;;
            *)
                echo "Unknown option: $1" >&2
                exit 1
                ;;
        esac
    done

    if [ -z "$EXTENSION" ] && [ -z "$GET_DIR_VERSION" ]; then
        die 1 "--extension is required (unless using --get-dir, --get-version, --test-function, or --run)"
    fi
}

validate_environment() {
    # Check if control file exists
    if [ ! -f "${EXTENSION}.control" ]; then
        die 1 "Control file not found: ${EXTENSION}.control
       Must run from extension directory"
    fi
}

parse_control_file() {
    local control_file="${EXTENSION}.control"

    echo "Parsing control file: $control_file" >&2

    # Parse key = value or key = 'value' format
    while IFS= read -r line; do
        # Skip comments and empty lines
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue

        # Extract key = value
        if [[ "$line" =~ ^[[:space:]]*([a-z_]+)[[:space:]]*=[[:space:]]*(.*)[[:space:]]*$ ]]; then
            local key="${BASH_REMATCH[1]}"
            local value="${BASH_REMATCH[2]}"

            # Trim trailing comments and whitespace FIRST, then strip quotes.
            # Order matters: stripping quotes before removing comments leaves a rogue
            # trailing quote for values like 'version' # note. See issue #25.
            value="${value%%#*}"  # Remove trailing comments
            # Trim all trailing whitespace (spaces and tabs). The prior %% pattern with
            # a literal space only removed one character; multiple spaces or a tab before
            # the comment (e.g., 'value'   # note or 'value'$'\t'# note) would leave
            # stray whitespace that breaks the quote-strip below.
            if [[ "$value" =~ ^(.*[^[:space:]])[[:space:]]*$ ]]; then
                value="${BASH_REMATCH[1]}"
            else
                value=""
            fi

            # Strip quotes if present (both single and double)
            value="${value#\'}"
            value="${value%\'}"
            value="${value#\"}"
            value="${value%\"}"

            # Store in global variables
            case "$key" in
                default_version) DEFAULT_VERSION="$value" ;;
                comment) COMMENT="$value" ;;
                requires) REQUIRES="$value" ;;
                schema) SCHEMA="$value" ;;
                module_pathname) MODULE_PATHNAME="$value" ;;
            esac
        fi
    done < "$control_file"

    # Validate required fields
    if [ -z "$DEFAULT_VERSION" ]; then
        die 1 "Control file missing default_version"
    fi

    if [ -z "$COMMENT" ]; then
        echo "WARNING: Control file missing comment, using extension name" >&2
        COMMENT="$EXTENSION extension"
    fi

    # Warn about C code
    if [ -n "$MODULE_PATHNAME" ]; then
        cat >&2 <<-EOF
	WARNING: Extension uses module_pathname (C code)
	         pg_tle only supports trusted languages (PL/pgSQL, SQL, etc.)
	         Generated SQL will likely not work
	EOF
    fi

    echo "  default_version: $DEFAULT_VERSION" >&2
    echo "  comment: $COMMENT" >&2
    if [ -n "$REQUIRES" ]; then
        echo "  requires: $REQUIRES" >&2
    fi
    if [ -n "$SCHEMA" ]; then
        echo "  schema: $SCHEMA" >&2
    fi
}

discover_sql_files() {
    echo "Discovering SQL files for extension: $EXTENSION" >&2
    debug 30 "discover_sql_files: Starting discovery for extension: $EXTENSION"

    # Ensure default_version file exists and has content if base file exists
    # This handles the case where make all hasn't generated it yet, or it exists but is empty
    local default_version_file="sql/${EXTENSION}--${DEFAULT_VERSION}.sql"
    local base_file="sql/${EXTENSION}.sql"
    if [ -f "$base_file" ] && ([ ! -f "$default_version_file" ] || [ ! -s "$default_version_file" ]); then
        debug 40 "discover_sql_files: Creating default_version file from base file"
        cp "$base_file" "$default_version_file"
    fi

    # Find versioned files: sql/{ext}--{version}.sql
    # Use find to get proper null-delimited output, then filter out upgrade scripts
    VERSION_FILES=()  # Reset array
    debug 40 "discover_sql_files: Reset VERSION_FILES array"
    while IFS= read -r -d '' file; do
        local basename=$(basename "$file" .sql)
        local dash_count=$(echo "$basename" | grep -o -- "--" | wc -l | tr -d '[:space:]')
        # Skip upgrade scripts (they have 2 dashes)
        if [ "$dash_count" -ne 1 ]; then
            continue
        fi
        # Error on empty version files
        if [ ! -s "$file" ]; then
            die 1 "Empty version file found: $file"
        fi
        VERSION_FILES+=("$file")
    done < <(find sql/ -maxdepth 1 -name "${EXTENSION}--*.sql" -print0 2>/dev/null | sort -zV)

    # Find upgrade scripts: sql/{ext}--{ver1}--{ver2}.sql
    # These have TWO occurrences of "--" in the filename
    UPGRADE_FILES=()  # Reset array
    debug 40 "discover_sql_files: Reset UPGRADE_FILES array"
    while IFS= read -r -d '' file; do
        # Empty upgrade files are allowed (no-op upgrades)
        local basename=$(basename "$file" .sql)
        local dash_count=$(echo "$basename" | grep -o -- "--" | wc -l | tr -d '[:space:]')
        if [ "$dash_count" -eq 2 ]; then
            UPGRADE_FILES+=("$file")
        fi
    done < <(find sql/ -maxdepth 1 -name "${EXTENSION}--*--*.sql" -print0 2>/dev/null | sort -zV)

    if [ ${#VERSION_FILES[@]} -eq 0 ]; then
        die 1 "No versioned SQL files found for $EXTENSION
       Expected pattern: sql/${EXTENSION}--{version}.sql
       Run 'make' first to generate versioned files from sql/${EXTENSION}.sql"
    fi

    echo "  Found ${#VERSION_FILES[@]} version file(s):" >&2
    for f in "${VERSION_FILES[@]}"; do
        echo "    - $f" >&2
    done

    debug 40 "discover_sql_files: Checking UPGRADE_FILES array, count=${#UPGRADE_FILES[@]}"
    if array_not_empty "${#UPGRADE_FILES[@]}"; then
        echo "  Found ${#UPGRADE_FILES[@]} upgrade script(s):" >&2
        debug 30 "discover_sql_files: Iterating over ${#UPGRADE_FILES[@]} upgrade files"
        for f in "${UPGRADE_FILES[@]}"; do
            echo "    - $f" >&2
        done
    else
        debug 30 "discover_sql_files: No upgrade files found"
    fi
}

extract_version_from_filename() {
    local filename="$1"
    local basename=$(basename "$filename" .sql)

    # Match patterns:
    # - ext--1.0.0 → FROM_VERSION=1.0.0, TO_VERSION=""
    # - ext--1.0.0--2.0.0 → FROM_VERSION=1.0.0, TO_VERSION=2.0.0
    # - ext--stable → FROM_VERSION=stable, TO_VERSION="" (pg_tle treats
    #   versions as opaque strings; see check_valid_version_name() in
    #   pg_tle's tleextension.c, which only forbids empty strings, "--",
    #   and leading/trailing "-" — no numeric requirement)
    #
    # Each version segment is [^-]+(-[^-]+)* : one or more non-dash runs
    # joined by single dashes, so a segment can't be empty, start/end with
    # "-", or contain "--" (which is reserved as the FROM/TO delimiter).

    if [[ "$basename" =~ ^${EXTENSION}--([^-]+(-[^-]+)*)(--([^-]+(-[^-]+)*))?$ ]]; then
        FROM_VERSION="${BASH_REMATCH[1]}"
        TO_VERSION="${BASH_REMATCH[4]}"  # Empty for non-upgrade files
        return 0
    else
        die 1 "Cannot parse version from filename: $filename
       Expected format: ${EXTENSION}--{version}.sql or ${EXTENSION}--{ver1}--{ver2}.sql"
    fi
}

validate_delimiter() {
    local sql_file="$1"

    if grep -qF "$PGTLE_DELIMITER" "$sql_file"; then
        die 1 "SQL file contains reserved pg_tle delimiter: $sql_file
       Found: $PGTLE_DELIMITER
       This delimiter is used internally by pgtle.sh to wrap SQL content.
       You must modify your SQL to not contain this string. If this poses a
       serious problem, please open an issue at https://github.com/Postgres-Extensions/pgxntool/issues"
    fi
}

wrap_sql_content() {
    local sql_file="$1"

    validate_delimiter "$sql_file"

    # Output wrapped SQL with proper indentation
    # Empty files are valid (no-op upgrades)
    echo "  ${PGTLE_DELIMITER}"
    cat "$sql_file"
    echo "  ${PGTLE_DELIMITER}"
}

# Sets REREGISTER_ARRAY to the SQL array literal for
# PGXNTOOL_PGTLE_REREGISTER_VERSIONS ('stable' when unset; empty stays empty).
build_reregister_array() {
    local list="${PGXNTOOL_PGTLE_REREGISTER_VERSIONS-stable}" entry
    local entries=()
    # Bracket ranges follow locale collation; LC_ALL=C keeps the check ASCII-only.
    local LC_ALL=C
    set -f
    for entry in $list; do
        if [[ ! "$entry" =~ ^[A-Za-z0-9._+-]+$ ]]; then
            set +f
            die 1 "Invalid PGXNTOOL_PGTLE_REREGISTER_VERSIONS entry: $entry
       Entries may contain only letters, digits and . _ + -"
        fi
        entries+=("'${entry}'")
    done
    set +f
    if [ ${#entries[@]} -eq 0 ]; then
        REREGISTER_ARRAY="ARRAY[]::text[]"
    else
        local IFS=,
        REREGISTER_ARRAY="ARRAY[${entries[*]}]"
    fi
}

# Sets FORCE_SQL to the SQL boolean literal for PGXNTOOL_PGTLE_FORCE.
build_force() {
    local force="${PGXNTOOL_PGTLE_FORCE-}"
    # tr, not ${force,,}: bash 3.2 compatibility
    case "$(printf '%s' "$force" | tr '[:upper:]' '[:lower:]')" in
        yes) FORCE_SQL=true ;;
        no|"") FORCE_SQL=false ;;
        *) die 1 "Invalid PGXNTOOL_PGTLE_FORCE: $force
       Must be yes or no" ;;
    esac
}

build_requires_array() {
    # Input: "plpgsql, other_ext, another"
    # Output: 'plpgsql', 'other_ext', 'another'

    # Split on comma, trim whitespace, quote each element
    REQUIRES_ARRAY=$(echo "$REQUIRES" | \
        sed 's/[[:space:]]*,[[:space:]]*/\n/g' | \
        sed "s/^[[:space:]]*//;s/[[:space:]]*$//" | \
        sed "s/^/'/;s/$/'/" | \
        paste -sd, -)
}

generate_header() {
    local pgtle_version="$1"
    local output_file="$2"
    local version_count=${#VERSION_FILES[@]}
    local upgrade_count=${#UPGRADE_FILES[@]}

    # Determine version compatibility message
    local compat_msg
    if [[ "$pgtle_version" == *"+"* ]]; then
        local base_version="${pgtle_version%+}"
        compat_msg="--     Works on pg_tle >= ${base_version}"
    else
        local min_version="${pgtle_version%-*}"
        local max_version="${pgtle_version#*-}"
        compat_msg="--     Works on pg_tle >= ${min_version} and < ${max_version}"
    fi

    cat <<EOF
/*
 * Generated by pgxntool/pgtle.sh
 * Extension: ${EXTENSION}
 * Target pg_tle version: ${pgtle_version}
 * Generated: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
 *
 * This file contains complete pg_tle registration for ${EXTENSION}:
 *   - All versions: ${version_count} version(s)
 *   - Upgrade paths: ${upgrade_count} path(s)
 *   - Default version: ${DEFAULT_VERSION}
 *
 * Installation:
 *   Recommended: make run-pgtle
 *   (or: pgxntool/pgtle.sh --run)
 *
 *   This automatically detects your pg_tle version and runs the correct file.
 *
 *   Prerequisites:
 *   - pg_tle extension installed (CREATE EXTENSION pg_tle;)
 *   - pgtle_admin role (GRANT pgtle_admin TO your_username;)
 *
 *   After registration, create the extension:
 *      CREATE EXTENSION ${EXTENSION};
 *
 * Version compatibility:
 *   ${pgtle_version} means:
 *      ${compat_msg#--     }
 */

EOF
}

# Emit pg_temp."${REGISTER_FUNCTION}"(), which every registration call below goes
# through. It registers a version (or upgrade path) only when its script isn't
# registered yet, and raises if the script is registered with different SQL.
# Exception: a version (or upgrade path that ends at it) listed in
# PGXNTOOL_PGTLE_REREGISTER_VERSIONS has its one script dropped and registered
# again, unless the extension is created. With PGXNTOOL_PGTLE_FORCE the
# different-SQL and requires/schema errors become a script replacement, or a
# WARNING when the script can't be replaced. The extension itself is never
# uninstalled, because pg_tle can't unregister one that has been CREATEd.
# This extension's details are baked into the body so each call stays short.
# $1 is the pg_tle capability.
generate_register_function() {
    local capability="$1"
    local requires_sql="NULL::text[]"
    if [ -n "$REQUIRES" ]; then
        build_requires_array
        requires_sql="ARRAY[${REQUIRES_ARRAY}]"
    fi

    local default_clause="" install_args="" schema_check=false can_refresh=true
    if [ "$capability" != "no_uninstall_no_schema" ]; then
        default_clause="
        OR version = c_default_version"
    else
        can_refresh=false
    fi
    local schema_select="" schema_into="" schema_decls=""
    local check_condition="v_script_registered AND NOT v_reregister"
    # On 1.0.0-1.4.0 a changed requires is an error even before the default
    # version's script is registered: 1.0.0-1.0.4 can't call install_extension
    # for a second version, so requires can't be refreshed there.
    if [ "$capability" = "no_uninstall_no_schema" ]; then
        check_condition="(v_script_registered OR EXISTS (SELECT 1 FROM pgtle.available_extensions() WHERE name = c_ext))"
    fi
    if [ "$capability" = "has_uninstall_has_schema" ]; then
        schema_check=true
        local schema_sql="NULL"
        schema_select=", v.schema"
        schema_into=", v_reg_schema"
        install_args=", c_schema"
        [ -n "$SCHEMA" ] && schema_sql="'${SCHEMA}'"
        schema_decls="
  c_schema CONSTANT text := ${schema_sql};
  v_reg_schema text;"
    fi

    cat <<SQLEOF
-- Registers one version or upgrade path unless already registered
CREATE FUNCTION pg_temp."${REGISTER_FUNCTION}"(version text, sql text, update_from text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS \$pgxntool_pgtle_body\$
DECLARE
  c_ext CONSTANT text := '${EXTENSION}';
  c_default_version CONSTANT text := '${DEFAULT_VERSION}';
  c_comment CONSTANT text := '${COMMENT}';
  c_requires CONSTANT text[] := ${requires_sql};
  c_reregister_versions CONSTANT text[] := ${REREGISTER_ARRAY};
  c_force CONSTANT boolean := ${FORCE_SQL};
  c_can_refresh CONSTANT boolean := ${can_refresh};
  v_reregister boolean;
  v_script text;
  v_registered text;
  v_script_registered boolean;
  v_sql_differs boolean := false;
  v_control_differs boolean := false;
  v_replace boolean;
  v_kept boolean := false;
  a_reg_requires text[];${schema_decls}
  v_hint text := format('DROP EXTENSION IF EXISTS %I; SELECT pgtle.uninstall_extension(%L);', c_ext, c_ext)
    || ' Then register again. If the extension can''t be dropped, see PGXNTOOL_PGTLE_FORCE in the pgxntool README.';
BEGIN
  v_script := CASE WHEN update_from IS NULL
    THEN format('%s--%s.sql', c_ext, version)
    ELSE format('%s--%s--%s.sql', c_ext, update_from, version)
    END
  ;

  -- Not available_extension_versions(): it also lists upgrade-path-only versions, which have no script function.
  v_script_registered := to_regprocedure(format('pgtle.%I()', v_script)) IS NOT NULL;

  v_reregister := coalesce(version = ANY(c_reregister_versions), false)
    AND NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = c_ext)
  ;

  IF v_script_registered
  THEN
    EXECUTE format('SELECT pgtle.%I()', v_script) INTO v_registered;
    /* pg_tle never compares SQL (its install functions raise "already installed" even for identical SQL), so this comparison is ours. */
    v_sql_differs := v_registered IS DISTINCT FROM sql;
    IF v_sql_differs AND NOT v_reregister AND NOT c_force
    THEN
      RAISE EXCEPTION '% is already registered with different SQL', v_script
        USING HINT = v_hint
      ;
    END IF;
  END IF;

  IF update_from IS NULL AND version = c_default_version
     AND ${check_condition}
  THEN
    /*
     * pg_tle keeps one control function per extension, holding the current
     * control file's data, which an older version may not match. See
     * "Old Versions and the Current Control File" in pgxntool's README.asc.
     */
    SELECT array_remove(v.requires, 'pg_tle')${schema_select} INTO a_reg_requires${schema_into}
      FROM pgtle.available_extension_versions() v WHERE v.name = c_ext
      LIMIT 1
    ;
    IF coalesce((SELECT array_agg(r ORDER BY r) FROM unnest(a_reg_requires) r), '{}')
       IS DISTINCT FROM coalesce((SELECT array_agg(r ORDER BY r) FROM unnest(array_remove(c_requires, 'pg_tle')) r), '{}')
    THEN
      IF NOT c_force
      THEN
        RAISE EXCEPTION '% is registered with requires %, but the control file now has %',
          c_ext, coalesce(a_reg_requires, '{}'), coalesce(c_requires, '{}')
          USING HINT = v_hint
        ;
      END IF;
      v_control_differs := true;
    END IF;
SQLEOF
    if [ "$schema_check" = true ]; then
        cat <<SQLEOF
    IF v_reg_schema IS DISTINCT FROM c_schema
    THEN
      IF NOT c_force
      THEN
        RAISE EXCEPTION '% is registered with schema %, but the control file now has %', c_ext, v_reg_schema, c_schema
          USING HINT = v_hint
        ;
      END IF;
      v_control_differs := true;
    END IF;
SQLEOF
    fi
    cat <<SQLEOF
  END IF;

  v_replace := v_script_registered
    AND (v_reregister OR (c_force AND (v_sql_differs OR (v_control_differs AND c_can_refresh))))
  ;

  IF v_script_registered AND NOT v_replace
  THEN
    v_kept := true;
  ELSE
    BEGIN
      IF v_replace
      THEN
        IF update_from IS NOT NULL
        THEN
          PERFORM pgtle.uninstall_update_path(c_ext, update_from, version);
        ELSE
          /*
           * Last resort: pg_tle doesn't support dropping a script function directly and a future release could break this.
           * pgtle.uninstall_extension(name, version) won't do: it refuses to remove the default version when others exist,
           * and for any other version it also removes that version's update paths (before pg_tle 1.5.3 its pattern can
           * match other versions too, e.g. 1.0 matches 1.0.1).
           */
          EXECUTE format('DROP FUNCTION pgtle.%I()', v_script);
        END IF;
      END IF;

      IF update_from IS NOT NULL
      THEN
        PERFORM pgtle.install_update_path(c_ext, update_from, version, sql);
      ELSIF NOT EXISTS (SELECT 1 FROM pgtle.available_extensions() WHERE name = c_ext)${default_clause}
      THEN
        PERFORM pgtle.install_extension(c_ext, version, c_comment, sql, c_requires${install_args});
      ELSE
        PERFORM pgtle.install_extension_version_sql(c_ext, version, sql);
      END IF;
    EXCEPTION WHEN dependent_objects_still_exist OR duplicate_object THEN
      -- A script can't be replaced once the extension is created; force keeps the old one (the subtransaction restores it)
      IF NOT (v_replace AND c_force)
      THEN
        RAISE;
      END IF;
      v_kept := true;
    END;
  END IF;

  IF v_kept AND v_sql_differs
  THEN
    RAISE WARNING '%: kept the registered SQL, which differs from the file', v_script;
  END IF;
  IF v_control_differs AND (v_kept OR NOT c_can_refresh)
  THEN
    RAISE WARNING '%: the registered requires/schema stay as they are and differ from the control file', c_ext;
  END IF;
END
\$pgxntool_pgtle_body\$
;

SQLEOF
}

generate_register_version() {
    local sql_file="$1"

    extract_version_from_filename "$sql_file"

    echo "-- Register version $FROM_VERSION"
    echo "SELECT pg_temp.\"${REGISTER_FUNCTION}\"("
    echo "  '${FROM_VERSION}',"
    wrap_sql_content "$sql_file"
    echo ");"
    echo
}

generate_register_update_path() {
    local upgrade_file="$1"

    extract_version_from_filename "$upgrade_file"

    echo "-- Register upgrade path: $FROM_VERSION -> $TO_VERSION"
    echo "SELECT pg_temp.\"${REGISTER_FUNCTION}\"("
    echo "  '${TO_VERSION}',"
    wrap_sql_content "$upgrade_file"
    echo "  , '${FROM_VERSION}'"
    echo ");"
    echo
}

generate_pgtle_sql() {
    local pgtle_version="$1"
    debug 30 "generate_pgtle_sql: Starting for version $pgtle_version, extension $EXTENSION"
    
    # Get capability using function (compatible with bash < 4.0)
    local capability=$(get_pgtle_capability "$pgtle_version")
    local version_dir="pg_tle/${pgtle_version}"
    local output_file="${version_dir}/${EXTENSION}.sql"
    
    # Ensure arrays are initialized (defensive programming)
    # Arrays should already be initialized at top level, but ensure they exist
    debug 40 "generate_pgtle_sql: Checking array initialization"
    debug 30 "generate_pgtle_sql: VERSION_FILES is ${VERSION_FILES+set}, count=${#VERSION_FILES[@]}"
    debug 30 "generate_pgtle_sql: UPGRADE_FILES is ${UPGRADE_FILES+set}, count=${#UPGRADE_FILES[@]}"
    
    if [ -z "${VERSION_FILES+set}" ]; then
        echo "WARNING: VERSION_FILES not set, initializing" >&2
        VERSION_FILES=()
    fi
    if [ -z "${UPGRADE_FILES+set}" ]; then
        echo "WARNING: UPGRADE_FILES not set, initializing" >&2
        UPGRADE_FILES=()
    fi

    # Create version-specific output directory if needed
    mkdir -p "$version_dir"

    echo "Generating: $output_file (pg_tle $pgtle_version)" >&2

    # Generate SQL to file
    {
        generate_header "$pgtle_version" "$output_file"

        cat <<EOF
BEGIN;

EOF

        generate_register_function "$capability"

        # Register every version (base version first)
        if array_not_empty "${#VERSION_FILES[@]}"; then
            for version_file in "${VERSION_FILES[@]}"; do
                generate_register_version "$version_file"
            done
        fi

        # Install all upgrade paths
        local upgrade_count=${#UPGRADE_FILES[@]}
        debug 40 "generate_pgtle_sql: upgrade_count=$upgrade_count"
        if [ "$upgrade_count" -gt 0 ]; then
            debug 30 "generate_pgtle_sql: Processing $upgrade_count upgrade path(s)"
            local i=0
            while [ "$i" -lt "$upgrade_count" ]; do
                debug 50 "generate_pgtle_sql: Processing upgrade file $i: ${UPGRADE_FILES[$i]}"
                generate_register_update_path "${UPGRADE_FILES[$i]}"
                i=$((i + 1))
            done
        else
            debug 30 "generate_pgtle_sql: No upgrade paths to process"
        fi

        cat <<EOF
-- Set default version
SELECT pgtle.set_default_version('${EXTENSION}', '${DEFAULT_VERSION}');

DROP FUNCTION pg_temp."${REGISTER_FUNCTION}"(text, text, text);

COMMIT;
EOF
    } > "$output_file"

    echo "  ✓ Generated: $output_file" >&2
}

main "$@"

