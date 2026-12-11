#!/bin/bash
# Bench initialization script for Frappe (embedded in operator, executed in bench init jobs)

set -e

# Setup user for OpenShift compatibility (fixes getpwuid() error)
if ! whoami &>/dev/null; then
  export USER=frappe
  export LOGNAME=frappe
  # Try to add user to /etc/passwd if writable
  if [ -w /etc/passwd ]; then
    echo "frappe:x:$(id -u):0:frappe user:/home/frappe:/sbin/nologin" >> /etc/passwd
  fi
fi

cd /home/frappe/frappe-bench

echo "Checking directory permissions..."
id

echo "Configuring Frappe bench..."

# The PVC is mounted directly at /home/frappe/frappe-bench/sites
# Frappe expects this directory structure for proper operation
mkdir -p sites

# Test write access to the mounted volume
if ! touch sites/.permission_test 2>/dev/null; then
    echo "ERROR: sites directory is NOT writable by $(whoami) (UID $(id -u), GID $(id -g))."
    ls -ld sites
    exit 1
fi
rm sites/.permission_test

# Create apps.txt from existing apps
if [ -d "apps" ]; then
    echo "Creating apps.txt..."
    # Write to sites/apps.txt since that is the shared volume
    ls -1 apps > sites/apps.txt || { echo "ERROR: Failed to write to sites/apps.txt"; exit 1; }
fi

# Synchronize shared bench assets and common_site_config safely using a lock file on the shared PVC
mkdir -p sites/assets
(
    flock -w 120 200 || { echo "ERROR: Timed out waiting for asset sync lock"; exit 1; }

    # Create or update common_site_config.json atomically
    echo "Creating common_site_config.json..."
    cat > sites/common_site_config.json.tmp <<EOF
{
  "redis_cache": "redis://{{.RedisCacheAddress}}",
  "redis_queue": "redis://{{.RedisQueueAddress}}",
  "socketio_port": 9000
}
EOF
    mv -f sites/common_site_config.json.tmp sites/common_site_config.json

    # Sync assets from the image cache to the Persistent Volume atomically
    if [ -d "/home/frappe/assets_cache" ]; then
        echo "Syncing pre-built assets from image to PVC atomically..."
        rm -rf sites/assets_staging
        mkdir -p sites/assets_staging
        # -RL dereferences symlinks into real files; ignore errors from broken symlinks in image cache
        cp -RL /home/frappe/assets_cache/* sites/assets_staging/ 2>/dev/null || true

        # Copy bundle folders first, then atomically swap assets.json last
        # Copy bundle folders first (replacing any legacy symlinks at destination), then atomically swap assets.json last
        for item in sites/assets_staging/*; do
            [ -e "$item" ] || continue
            name=$(basename "$item")
            [ "$name" = "assets.json" ] || [ "$name" = "assets-rtl.json" ] && continue
            [ -L "sites/assets/$name" ] && rm -f "sites/assets/$name"
            cp -rf "$item" sites/assets/
        done        
        [ -f sites/assets_staging/assets.json ] && mv -f sites/assets_staging/assets.json sites/assets/assets.json
        [ -f sites/assets_staging/assets-rtl.json ] && mv -f sites/assets_staging/assets-rtl.json sites/assets/assets-rtl.json
        rm -rf sites/assets_staging

        # Prune dangling symlinks left by uninstalled apps (e.g. brandkit)
        find sites/assets -xtype l -delete

        # Clear cached asset manifests in Redis so Gunicorn loads the new assets.json immediately
        REDIS_CACHE_ADDR="{{.RedisCacheAddress}}"
        if [ -n "$REDIS_CACHE_ADDR" ]; then
            REDIS_HOST="${REDIS_CACHE_ADDR%%:*}"
            REDIS_PORT="${REDIS_CACHE_ADDR##*:}"
            redis-cli -h "$REDIS_HOST" -p "${REDIS_PORT:-6379}" DEL assets_json assets_rtl_json 2>/dev/null || true
        fi

        echo "✓ Assets synced cleanly."
    fi
) 200>/home/frappe/frappe-bench/sites/.bench_sync.lock

echo "Bench configuration complete"