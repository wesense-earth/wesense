#!/bin/sh
# init-auth.sh — EMQX entrypoint wrapper
#
# Runs as root (user: "0:0" in docker-compose), then drops to PUID:PGID.
#
# Responsibilities:
#   1. Fixes data directory ownership (fresh deployments create them as root)
#   2. Optionally enables MQTT authentication when MQTT_USER + MQTT_PASSWORD are set
#   3. Drops privileges to PUID:PGID before starting EMQX
set -e

PUID="${PUID:-1000}"
PGID="${PGID:-1000}"
BOOTSTRAP_FILE="/opt/emqx/etc/auth-bootstrap.csv"

# --- Fix ownership ---
# Pre-create data subdirectories that EMQX expects to write to on startup.
# On fresh deployments, Docker creates the bind mount root as root:root.
# Without this, the first start can fail with "permission denied" when EMQX
# tries to write config snapshots before the directories exist.
mkdir -p /opt/emqx/data/configs /opt/emqx/log

# Fix ownership on writable directories only. The rest of /opt/emqx
# (binaries, plugins, Erlang runtime) is read-only and doesn't need chown.
# Recursively chowning the entire tree added 30-60s to every startup.
chown -R "$PUID:$PGID" /opt/emqx/data /opt/emqx/log 2>/dev/null || true

# Point HOME inside /opt/emqx so Erlang's cookie file and other runtime
# files land somewhere PUID:PGID owns, regardless of /etc/passwd.
export HOME=/opt/emqx

# Every login this station has made from .env and not yet removed, one per line. The broker's
# user can write to this folder, so it is only ever read and written as that user.
RECORD=/opt/emqx/data/station-logins
as_emqx() { setpriv --reuid="$PUID" --regid="$PGID" --clear-groups "$@"; }

# --- Make passwords in .env take effect on an existing install ---
# Runs in the background after EMQX starts. EMQX only applies the dashboard
# password and the bootstrap user when it first creates them.
sync_passwords() {
    api="http://127.0.0.1:18083"
    dash="${EMQX_DASHBOARD__DEFAULT_PASSWORD:-}"
    i=0
    until curl -sf -o /dev/null "$api/status"; do
        i=$((i + 1))
        if [ "$i" -ge 150 ]; then
            echo "init-auth: ERROR — EMQX API not up after 5 minutes; passwords from .env not re-applied" >&2
            return 1
        fi
        sleep 2
    done
    if [ -z "$dash" ] || [ "$dash" = "public" ]; then
        echo "init-auth: ERROR — set EMQX_DASHBOARD_PASSWORD in .env; a changed MQTT password cannot be applied without it" >&2
        return 1
    fi

    json() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
    login() {
        printf '{"username":"admin","password":"%s"}' "$(json "$dash")" |
            curl -sf -X POST "$api/api/v5/login" -H 'content-type: application/json' --data-binary @- |
            sed -n 's/.*"token":"\([^"]*\)".*/\1/p'
    }
    # Every byte percent-encoded, so any username is safe in the URL.
    url() { printf '%s' "$1" | od -v -A n -t x1 | tr -d ' \n' | sed 's/../%&/g'; }
    users="$api/api/v5/authentication/password_based%3Abuilt_in_database/users"
    # Delete a login, then disconnect whoever is still connected with it: deleting alone does not.
    remove_login() {
        code=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "$users/$(url "$1")" -H "authorization: Bearer $token")
        [ "$code" = "204" ] || [ "$code" = "404" ] || return 1
        for _ in 1 2 3 4 5; do
            found=$(curl -sf "$api/api/v5/clients?limit=1000&username=$(url "$1")" -H "authorization: Bearer $token") || return 1
            # Client IDs are passed back exactly as the API wrote them, already escaped for JSON.
            ids=$(printf '%s' "$found" | grep -oE '"clientid":"(\\.|[^"\\])*"' | sed 's/^"clientid"://' | paste -sd, -)
            [ -n "$ids" ] || return 0
            printf '[%s]' "$ids" | curl -sf -o /dev/null -X POST "$api/api/v5/clients/kickout/bulk" \
                -H "authorization: Bearer $token" -H 'content-type: application/json' --data-binary @- || return 1
            sleep 1
        done
        return 1
    }
    i=0
    while :; do
        token=$(login) || token=""
        if [ -z "$token" ]; then
            # The dashboard password in .env has changed. emqx ctl only takes it as
            # an argument (visible inside this container, which already has it in
            # its environment), so this runs only when the login fails.
            setpriv --reuid="$PUID" --regid="$PGID" --clear-groups \
                /opt/emqx/bin/emqx ctl admins passwd admin "$dash" >/dev/null 2>&1 || :
            token=$(login) || token=""
        fi
        # Fails until the bootstrap file has been imported, so retry
        if [ -n "$token" ] && printf '{"password":"%s"}' "$(json "$MQTT_PASSWORD")" |
            curl -sf -o /dev/null -X PUT "$users/$(url "$MQTT_USER")" \
                -H "authorization: Bearer $token" -H 'content-type: application/json' --data-binary @-; then
            # A public login turned off in .env stays in the database until removed.
            if [ "${MQTT_PUBLIC_SENSORS:-false}" != "true" ]; then
                code=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "$users/public-sensor" \
                    -H "authorization: Bearer $token")
                if [ "$code" != "204" ] && [ "$code" != "404" ]; then
                    echo "init-auth: ERROR — could not remove the public login (HTTP $code); it STILL WORKS. Restart this container, or delete the user public-sensor in the EMQX dashboard" >&2
                    return 1
                fi
            fi
            # MQTT_USER renamed: an old login keeps its old password until removed.
            keep=$MQTT_USER
            while IFS= read -r old; do
                case "$old" in "" | "$MQTT_USER" | public-sensor) continue ;; esac
                if remove_login "$old"; then
                    echo "init-auth: removed the old login '$old'"
                else
                    echo "init-auth: ERROR — could not remove the old login '$old'; it may STILL WORK. Restart this container, or delete that user in the EMQX dashboard" >&2
                    keep=$(printf '%s\n%s' "$keep" "$old")
                fi
            done <<EOF
$(as_emqx cat "$RECORD")
EOF
            as_emqx sh -c 'printf "%s\n" "$1" > "$2"' _ "$keep" "$RECORD"
            [ "$keep" = "$MQTT_USER" ] || return 1
            echo "init-auth: dashboard and MQTT passwords match .env"
            return 0
        fi
        i=$((i + 1))
        if [ "$i" -ge 30 ]; then
            echo "init-auth: ERROR — could not apply the passwords from .env (does EMQX_DASHBOARD_PASSWORD meet EMQX's rules: 8+ characters, letters and numbers?)" >&2
            return 1
        fi
        sleep 2
    done
}

# --- MQTT authentication (opt-in) ---
if [ -n "$MQTT_USER" ] && [ -n "$MQTT_PASSWORD" ]; then
    echo "init-auth: MQTT_USER and MQTT_PASSWORD are set — enabling authentication"

    # Generate bootstrap CSV with required header + data line.
    # EMQX parses the first line as column headers (map keys), so the header
    # MUST be present — without it the data line is treated as the header
    # and zero users are imported.
    # Column order: user_id,password_hash,salt,is_superuser
    # Random salt + SHA256 hash — each startup gets a unique salt so the
    # hash in Mnesia is never the same twice, defeating rainbow tables.
    SALT=$(head -c 16 /dev/urandom | od -A n -t x1 | tr -d ' \n')
    PASS_HASH=$(printf '%s%s' "$MQTT_PASSWORD" "$SALT" | sha256sum | cut -d' ' -f1)
    printf 'user_id,password_hash,salt,is_superuser\n%s,%s,%s,true\n' \
        "$MQTT_USER" "$PASS_HASH" "$SALT" > "$BOOTSTRAP_FILE"
    # Published on purpose: acl.conf lets it send readings and nothing else.
    if [ "${MQTT_PUBLIC_SENSORS:-false}" = "true" ]; then
        PUBLIC_HASH=$(printf '%s%s' "wesense-public" "$SALT" | sha256sum | cut -d' ' -f1)
        printf 'public-sensor,%s,%s,false\n' "$PUBLIC_HASH" "$SALT" >> "$BOOTSTRAP_FILE"
    fi
    chown "$PUID:$PGID" "$BOOTSTRAP_FILE"
    chmod 600 "$BOOTSTRAP_FILE"
    # Recorded before the broker can create it, so no login is made without being on the list.
    as_emqx sh -c 'grep -qxF -- "$1" "$2" 2>/dev/null || printf "%s\n" "$1" >> "$2"' _ "$MQTT_USER" "$RECORD"

    # Configure EMQX built-in DB authenticator via environment variable overrides
    export EMQX_AUTHENTICATION__1__MECHANISM="password_based"
    export EMQX_AUTHENTICATION__1__BACKEND="built_in_database"
    export EMQX_AUTHENTICATION__1__USER_ID_TYPE="username"
    export EMQX_AUTHENTICATION__1__PASSWORD_HASH_ALGORITHM__NAME="sha256"
    export EMQX_AUTHENTICATION__1__PASSWORD_HASH_ALGORITHM__SALT_POSITION="suffix"
    export EMQX_AUTHENTICATION__1__BOOTSTRAP_FILE="$BOOTSTRAP_FILE"
    export EMQX_AUTHENTICATION__1__BOOTSTRAP_TYPE="hash"

    # Leave the CSV in place: EMQX can report healthy before it has read it, and
    # deleting it then leaves an empty user database (it holds only a salted hash).

    # The bootstrap file only creates users that don't exist yet, so a password
    # changed in .env would be ignored. Re-apply it once EMQX is up.
    sync_passwords &
else
    echo "init-auth: MQTT_USER/MQTT_PASSWORD not set — anonymous access (no authentication)"
fi

# --- Drop privileges and hand off to the real EMQX entrypoint ---
echo "init-auth: starting EMQX as UID=$PUID GID=$PGID"
exec setpriv --reuid="$PUID" --regid="$PGID" --clear-groups \
    /usr/bin/docker-entrypoint.sh "$@"
