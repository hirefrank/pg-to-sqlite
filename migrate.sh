#!/bin/bash
set -euo pipefail

usage() {
    cat >&2 <<EOF
Usage:
  $0 <sqlite_database_file> [postgres_connection_string] [--reset]
  $0 --d1 [--d1-name <name> | --d1=<name>] <postgres_connection_string> [--project-dir <dir>] [--reset]

  --reset              Remove existing dump and database files before running
  --d1                 Run the Cloudflare D1 flow
  --d1-name <name>     D1 database name (or pass --d1=<name>, or set D1_DATABASE_NAME)
  --project-dir <dir>  Project root directory for D1 mode (default: ..)
EOF
    exit 1
}

confirm_action() {
    local prompt="$1"
    local reply
    read -r -p "$prompt [y/N]: " reply
    reply=$(echo "${reply:-n}" | tr '[:upper:]' '[:lower:]')
    [[ "$reply" =~ ^(y|yes)$ ]]
}

if [ "$#" -lt 1 ]; then
    usage
fi

START_TIME=$(date +%s)
LOG_FILE="migrate_postgres_to_sqlite3.log"
SQLITE_SCHEMA_FILE="./schema.sql"
echo "Starting migration process..." > "$LOG_FILE" # Create or overwrite log file

# Define an array of tables to exclude for the SQLite flow
EXCLUDE_TABLES=("__drizzle_migrations" "ar_internal_metadata" "schema_migrations" "pg_catalog")

# Option defaults
SQLITE_DATABASE_FILE=""
POSTGRES_CONN_STRING=""
RESET_FLAG=false
D1_MODE=false
D1_DATABASE_NAME="${D1_DATABASE_NAME:-}"
PROJECT_DIR=".."
POSITIONAL_ARGS=()

# Parse flags and positional arguments
while [ "$#" -gt 0 ]; do
    case "$1" in
        --reset)
            RESET_FLAG=true
            shift
            ;;
        --d1)
            D1_MODE=true
            shift
            ;;
        --d1=*)
            D1_MODE=true
            D1_DATABASE_NAME="${1#--d1=}"
            shift
            ;;
        --d1-name)
            if [ -z "${2:-}" ] || [[ "$2" == --* ]]; then
                echo "Error: --d1-name requires a database name." >&2
                usage
            fi
            D1_MODE=true
            D1_DATABASE_NAME="$2"
            shift 2
            ;;
        --d1-name=*)
            D1_MODE=true
            D1_DATABASE_NAME="${1#--d1-name=}"
            shift
            ;;
        --project-dir)
            if [ -z "${2:-}" ] || [[ "$2" == --* ]]; then
                echo "Error: --project-dir requires a directory path." >&2
                usage
            fi
            PROJECT_DIR="$2"
            shift 2
            ;;
        --project-dir=*)
            PROJECT_DIR="${1#--project-dir=}"
            shift
            ;;
        -h|--help)
            usage
            ;;
        --*)
            echo "Error: Unknown option '$1'." >&2
            usage
            ;;
        *)
            POSITIONAL_ARGS+=("$1")
            shift
            ;;
    esac
done

if $D1_MODE; then
    if [ "${#POSITIONAL_ARGS[@]}" -gt 1 ]; then
        usage
    fi
    POSTGRES_CONN_STRING="${POSITIONAL_ARGS[0]:-}"
    if [ -z "$POSTGRES_CONN_STRING" ]; then
        echo "Error: PostgreSQL connection string is required in D1 mode." >&2
        exit 1
    fi
    if [ -z "$D1_DATABASE_NAME" ]; then
        echo "Error: D1 database name not provided. Use --d1=<name>, --d1-name <name>, or set D1_DATABASE_NAME." >&2
        exit 1
    fi
    if [ ! -d "$PROJECT_DIR" ] || [ ! -f "$PROJECT_DIR/package.json" ] || { [ ! -f "$PROJECT_DIR/wrangler.toml" ] && [ ! -f "$PROJECT_DIR/wrangler.json" ] && [ ! -f "$PROJECT_DIR/wrangler.jsonc" ]; }; then
        echo "Error: '$PROJECT_DIR' does not appear to be a valid project directory (expected package.json and wrangler.toml/wrangler.json/wrangler.jsonc). Use --project-dir <dir> to specify the project root." >&2
        exit 1
    fi
    if ! MISSING_SCRIPTS=$(PROJECT_DIR="$PROJECT_DIR" node -e '
        let pkg;
        try {
            pkg = require(process.env.PROJECT_DIR + "/package.json");
        } catch (err) {
            process.exit(1);
        }
        const scripts = (pkg && pkg.scripts) || {};
        const missing = ["migrate:dev", "migrate:new", "migrate:prd"].filter((name) => !scripts[name]);
        process.stdout.write(missing.join(" "));
    ' 2>/dev/null); then
        echo "Error: Could not read scripts from '$PROJECT_DIR/package.json' (is the file valid JSON and is node installed?)." >&2
        exit 1
    fi
    if [ -n "$MISSING_SCRIPTS" ]; then
        echo "Error: package.json in '$PROJECT_DIR' is missing required script(s): $MISSING_SCRIPTS. Define migrate:dev, migrate:new and migrate:prd before running the D1 migration." >&2
        exit 1
    fi
else
    if [ "${#POSITIONAL_ARGS[@]}" -lt 1 ] || [ "${#POSITIONAL_ARGS[@]}" -gt 2 ]; then
        usage
    fi
    SQLITE_DATABASE_FILE="${POSITIONAL_ARGS[0]}"
    POSTGRES_CONN_STRING="${POSITIONAL_ARGS[1]:-}"
    POSTGRES_DUMP_FILE="$(basename "$SQLITE_DATABASE_FILE" .sqlite).dump"

    if $RESET_FLAG; then
        echo "Resetting environment (removing existing files)..." >> "$LOG_FILE"
        rm -f "$POSTGRES_DUMP_FILE" "$SQLITE_DATABASE_FILE" >> "$LOG_FILE" 2>&1
    fi
fi

# Determine required commands
CMDS=(pg_dump sed sqlite3)
if $D1_MODE; then
    CMDS+=(pnpm node)
fi
for cmd in "${CMDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: $cmd is not installed." >&2
        exit 1
    fi
done

if $D1_MODE; then
    # --- Cloudflare D1 flow ---
    D1_TEMP_DIR="$(mktemp -d)"
    POSTGRES_DUMP_FILE="$D1_TEMP_DIR/pgdb.dump.sql"
    TEMP_SQL_FILE="$D1_TEMP_DIR/converted_to_sqlite.sql"
    trap 'rm -rf "$D1_TEMP_DIR"' EXIT
    if $RESET_FLAG && [ -d "$PROJECT_DIR/.wrangler" ]; then
        rm -rf "$PROJECT_DIR/.wrangler"
        echo "Deleted directory $PROJECT_DIR/.wrangler to ensure a clean start."
    fi

    EXCLUDE_TABLES_OPTIONS=""
    for TABLE in public._prisma_migrations; do
        EXCLUDE_TABLES_OPTIONS+="--exclude-table=$TABLE --exclude-table-data=$TABLE "
    done

    echo "Creating PostgreSQL dump file '$POSTGRES_DUMP_FILE'..."
    PGTZ=UTC pg_dump -n public --data-only --attribute-inserts $EXCLUDE_TABLES_OPTIONS \
        "$POSTGRES_CONN_STRING" > "$POSTGRES_DUMP_FILE"

    echo "Converting PostgreSQL dump file to SQLite3 compatible SQL..."
    sed -E \
        -e 's/\\\\:/\:/g' \
        -e 's/\\\\//g' \
        -e 's/\\\\;/;/g' \
        -e '/^SET /d' \
        -e '/setval/d' \
        -e "s/'true'/1/g" \
        -e "s/'false'/0/g" \
        -e 's/public\.//' \
        -e '/^[[:space:]]*SELECT/d' \
        -e "s/'([0-9]{4}-[0-9]{2}-[0-9]{2}) ([0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?)\\+00(:00)?'/'\1T\2Z'/g" \
        "$POSTGRES_DUMP_FILE" > "$TEMP_SQL_FILE"

    {
        echo "PRAGMA defer_foreign_keys = on;"
        cat "$TEMP_SQL_FILE"
    } > "$TEMP_SQL_FILE.converted"
    mv "$TEMP_SQL_FILE.converted" "$TEMP_SQL_FILE"
    echo "Conversion to SQLite3 compatible SQL completed."

    if ! D1_LIST_JSON=$(pnpm --dir "$PROJECT_DIR" exec wrangler d1 list --json); then
        echo "Error: Failed to list D1 databases with wrangler." >&2
        exit 1
    fi
    DB_EXISTS=$(D1_LIST_JSON="$D1_LIST_JSON" D1_DATABASE_NAME="$D1_DATABASE_NAME" node -e '
        const list = JSON.parse(process.env.D1_LIST_JSON || "[]");
        const target = process.env.D1_DATABASE_NAME;
        const found = Array.isArray(list) && list.some((db) => db && db.name === target);
        process.stdout.write(found ? "1" : "0");
    ')
    if [[ "$DB_EXISTS" -eq 0 ]]; then
        echo "D1 database '$D1_DATABASE_NAME' does not exist. Creating it now..."
        pnpm --dir "$PROJECT_DIR" exec wrangler d1 create "$D1_DATABASE_NAME"
        echo "D1 database '$D1_DATABASE_NAME' created successfully."
        echo -e "\033[1;31m\033[1m\033[48;5;15m\n======================================================================\n  Before continuing, update wrangler config file with the DB binding.\n======================================================================\n\033[0m"
        read -p "Update your wrangler config file with the DB binding, then press [Enter] to continue..."
    else
        echo "D1 database '$D1_DATABASE_NAME' already exists."
        echo "Checking if D1 database '$D1_DATABASE_NAME' has any tables..."
        if ! TABLE_LIST_JSON=$(pnpm --dir "$PROJECT_DIR" exec wrangler d1 execute "$D1_DATABASE_NAME" --remote --command='PRAGMA table_list' --json); then
            echo "Error: Failed to inspect tables in D1 database '$D1_DATABASE_NAME'." >&2
            exit 1
        fi
        TABLE_COUNT=$(TABLE_LIST_JSON="$TABLE_LIST_JSON" node -e '
            const data = JSON.parse(process.env.TABLE_LIST_JSON || "[]");
            const first = Array.isArray(data) ? data[0] : data;
            const results = first && Array.isArray(first.results) ? first.results : [];
            const userTables = results.filter((row) => row && typeof row.name === "string" && !row.name.startsWith("_cf_") && !row.name.startsWith("sqlite_") && row.name !== "d1_migrations");
            process.stdout.write(String(userTables.length));
        ')
        if [[ "$TABLE_COUNT" -gt 0 ]]; then
            echo -e "\033[1;33mWARNING: D1 database '$D1_DATABASE_NAME' already contains tables ($TABLE_COUNT found).\033[0m"
            if ! confirm_action $'\033[1;33mWill need to delete and recreate your DB. Ok to proceed?\033[0m'; then
                echo "Aborting migration as requested by user."
                exit 0
            fi
            echo "Resetting D1 database: $D1_DATABASE_NAME"
            pnpm --dir "$PROJECT_DIR" exec wrangler d1 delete "$D1_DATABASE_NAME" -y
            pnpm --dir "$PROJECT_DIR" exec wrangler d1 create "$D1_DATABASE_NAME"
            echo -e "\033[1;31m\033[1m\033[48;5;15m\n===========================================================================\nBefore continuing, update wrangler config file with the new database ID.\n===========================================================================\n\033[0m"
            read -p "Update your wrangler config file with the new database ID, then press [Enter] to continue..."
        fi
    fi

    echo "Creating and then running an init Prisma migration to create tables in D1 database..."
    mkdir -p "$PROJECT_DIR/migrations"
    if [ -n "$(ls -A "$PROJECT_DIR/migrations")" ]; then
        if ! confirm_action "About to delete all existing files in '$PROJECT_DIR/migrations'. Continue?"; then
            echo "Aborting migration as requested by user."
            exit 0
        fi
        find "$PROJECT_DIR/migrations" -mindepth 1 -delete
    fi
    echo y | pnpm --dir "$PROJECT_DIR" run migrate:dev
    pnpm --dir "$PROJECT_DIR" run migrate:new init --no-apply
    echo y | pnpm --dir "$PROJECT_DIR" run migrate:dev
    if ! confirm_action "About to run 'pnpm --dir \"$PROJECT_DIR\" run migrate:prd' against production D1. Continue?"; then
        echo "Aborting migration as requested by user."
        exit 0
    fi
    echo y | pnpm --dir "$PROJECT_DIR" run migrate:prd

    echo "Importing SQL statements into local D1 database to validate the converted SQL..."
    pnpm --dir "$PROJECT_DIR" exec wrangler d1 execute "$D1_DATABASE_NAME" --local --file "$TEMP_SQL_FILE" -y
    if ! confirm_action "About to import the data into the remote (production) D1 database '$D1_DATABASE_NAME'. Continue?"; then
        echo "Aborting migration as requested by user."
        exit 0
    fi
    echo "Importing SQL statements into remote D1 database..."
    pnpm --dir "$PROJECT_DIR" exec wrangler d1 execute "$D1_DATABASE_NAME" --remote --file "$TEMP_SQL_FILE" -y
else
    # --- SQLite flow ---
    EXCLUDE_TABLES_OPTIONS=""
    for TABLE in "${EXCLUDE_TABLES[@]}"; do
        EXCLUDE_TABLES_OPTIONS+="--exclude-table=$TABLE "
    done

    if [ -f "$POSTGRES_DUMP_FILE" ]; then
        echo "Using existing PostgreSQL dump file: $POSTGRES_DUMP_FILE" >> "$LOG_FILE"
    else
        if [ -n "$POSTGRES_CONN_STRING" ]; then
            echo "PostgreSQL dump file '$POSTGRES_DUMP_FILE' not found, creating a new one." >> "$LOG_FILE"
            pg_dump --data-only --attribute-inserts $EXCLUDE_TABLES_OPTIONS "$POSTGRES_CONN_STRING" > "$POSTGRES_DUMP_FILE" 2>> "$LOG_FILE"
        else
            echo "Skipping PostgreSQL dump file creation (no connection string provided)." >> "$LOG_FILE"
        fi
    fi

    TEMP_SQL_FILE="$(mktemp)"
    trap 'rm -f "$TEMP_SQL_FILE"' EXIT
    echo "Converting PostgreSQL dump file to SQLite3 compatible SQL..."
    sed \
        -e 's/\\\\:/\:/g' \
        -e 's/\\\\//g' \
        -e 's/\\\\;/;/g' \
        -e '/^SET /d' \
        -e '/setval/d' \
        -e "s/'true'/1/g" \
        -e "s/'false'/0/g" \
        -e 's/public\.//' \
        -e '/^[[:space:]]*SELECT/d' \
        "$POSTGRES_DUMP_FILE" > "$TEMP_SQL_FILE"
    echo "Conversion to SQLite3 compatible SQL completed."
    echo "BEGIN TRANSACTION;" > "$TEMP_SQL_FILE.converted"
    cat "$TEMP_SQL_FILE" >> "$TEMP_SQL_FILE.converted"
    echo "COMMIT;" >> "$TEMP_SQL_FILE.converted"
    mv "$TEMP_SQL_FILE.converted" "$TEMP_SQL_FILE"

    echo "Creating SQLite3 database: $SQLITE_DATABASE_FILE" >> "$LOG_FILE"
    rm -f "$SQLITE_DATABASE_FILE" >> "$LOG_FILE" 2>&1
    touch "$SQLITE_DATABASE_FILE" >> "$LOG_FILE" 2>&1
    if [ ! -f "$SQLITE_SCHEMA_FILE" ]; then
        echo "SQLite schema file '$SQLITE_SCHEMA_FILE' not found."
        exit 1
    fi
    echo "Creating schema in SQLite3 database from file: $SQLITE_SCHEMA_FILE"
    sqlite3 "$SQLITE_DATABASE_FILE" < "$SQLITE_SCHEMA_FILE"
    echo "Disabling foreign key checks for the import..."
    sqlite3 "$SQLITE_DATABASE_FILE" "PRAGMA foreign_keys=OFF;"
    echo "Importing SQL statements into SQLite3 database..."
    sqlite3 "$SQLITE_DATABASE_FILE" < "$TEMP_SQL_FILE"
    echo "Re-enabling foreign key checks..."
    sqlite3 "$SQLITE_DATABASE_FILE" "PRAGMA foreign_keys=ON;"
fi

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))
echo "Import completed successfully in $((DURATION / 60)) minutes and $((DURATION % 60)) seconds."
