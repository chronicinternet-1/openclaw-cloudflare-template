#!/bin/bash
# Optimized OpenClaw startup script for Cloudflare Sandbox
# 
# This script:
# 1. Restores config/workspace/skills from R2 in parallel (if configured)
# 2. Runs openclaw onboard --non-interactive to configure from env vars
# 3. Patches config for channels and gateway auth
# 4. Starts a background sync loop (safe: uses rclone copy, not sync)
# 5. Starts the gateway
#
# Boot optimization features:
# - Parallel R2 restores (config + workspace + skills simultaneously)
# - Conditional doctor run (skip if config is clean)
# - FAST_BOOT=true mode skips doctor and skills restore
# - Timing instrumentation for each phase

set -e

# Track total boot time
BOOT_START=$SECONDS

if pgrep -f "openclaw gateway" > /dev/null 2>&1; then
    echo "OpenClaw gateway is already running, exiting."
    exit 0
fi

CONFIG_DIR="/root/.openclaw"
CONFIG_FILE="$CONFIG_DIR/openclaw.json"
WORKSPACE_DIR="/root/workspace"
SKILLS_DIR="/root/workspace/skills"
RCLONE_CONF="/root/.config/rclone/rclone.conf"
LAST_SYNC_FILE="/tmp/.last-sync"

echo "[BOOT] Starting OpenClaw deployment"
echo "[BOOT] Config directory: $CONFIG_DIR"
echo "[BOOT] Workspace directory: $WORKSPACE_DIR"
echo "[BOOT] Fast boot mode: ${FAST_BOOT:-false}"

mkdir -p "$CONFIG_DIR"

# ============================================================
# PHASE 1: RCLONE SETUP
# ============================================================
PHASE_START=$SECONDS

r2_configured() {
    [ -n "$R2_ACCESS_KEY_ID" ] && [ -n "$R2_SECRET_ACCESS_KEY" ] && [ -n "$CF_ACCOUNT_ID" ]
}

R2_BUCKET="${R2_BUCKET_NAME:-openclaw-data}"

setup_rclone() {
    mkdir -p "$(dirname "$RCLONE_CONF")"
    cat > "$RCLONE_CONF" << EOF
[r2]
type = s3
provider = Cloudflare
access_key_id = $R2_ACCESS_KEY_ID
secret_access_key = $R2_SECRET_ACCESS_KEY
endpoint = https://${CF_ACCOUNT_ID}.r2.cloudflarestorage.com
acl = private
no_check_bucket = true
EOF
    touch /tmp/.rclone-configured
    echo "[BOOT] Rclone configured for bucket: $R2_BUCKET"
}

RCLONE_FLAGS="--transfers=16 --fast-list --s3-no-check-bucket"

echo "[BOOT] Phase 1: Rclone setup took $((SECONDS - PHASE_START))s"

# ============================================================
# PHASE 2: PARALLEL R2 RESTORE
# ============================================================
PHASE_START=$SECONDS

if r2_configured; then
    setup_rclone

    echo "[BOOT] Checking R2 for existing backup..."
    
    # Start all restores in parallel
    (
        if rclone ls "r2:${R2_BUCKET}/openclaw/openclaw.json" $RCLONE_FLAGS 2>/dev/null | grep -q openclaw.json; then
            echo "[BOOT] Restoring config from R2..."
            rclone copy "r2:${R2_BUCKET}/openclaw/" "$CONFIG_DIR/" $RCLONE_FLAGS -v 2>&1 || echo "WARNING: config restore failed"
            echo "[BOOT] Config restored"
        else
            echo "[BOOT] No config backup found in R2"
        fi
    ) &
    CONFIG_PID=$!

    (
        if [ "$FAST_BOOT" != "true" ]; then
            REMOTE_WS_COUNT=$(rclone ls "r2:${R2_BUCKET}/workspace/" $RCLONE_FLAGS 2>/dev/null | wc -l)
            if [ "$REMOTE_WS_COUNT" -gt 0 ]; then
                echo "[BOOT] Restoring workspace from R2 ($REMOTE_WS_COUNT files)..."
                mkdir -p "$WORKSPACE_DIR"
                rclone copy "r2:${R2_BUCKET}/workspace/" "$WORKSPACE_DIR/" $RCLONE_FLAGS -v 2>&1 || echo "WARNING: workspace restore failed"
                echo "[BOOT] Workspace restored"
            fi
        fi
    ) &
    WORKSPACE_PID=$!

    (
        if [ "$FAST_BOOT" != "true" ]; then
            REMOTE_SK_COUNT=$(rclone ls "r2:${R2_BUCKET}/skills/" $RCLONE_FLAGS 2>/dev/null | wc -l)
            if [ "$REMOTE_SK_COUNT" -gt 0 ]; then
                echo "[BOOT] Restoring skills from R2 ($REMOTE_SK_COUNT files)..."
                mkdir -p "$SKILLS_DIR"
                rclone copy "r2:${R2_BUCKET}/skills/" "$SKILLS_DIR/" $RCLONE_FLAGS -v 2>&1 || echo "WARNING: skills restore failed"
                echo "[BOOT] Skills restored"
            fi
        fi
    ) &
    SKILLS_PID=$!

    # Wait for all parallel restores to complete
    wait $CONFIG_PID $WORKSPACE_PID $SKILLS_PID
    echo "[BOOT] All R2 restores complete"
else
    echo "[BOOT] R2 not configured, starting fresh"
fi

echo "[BOOT] Phase 2: R2 restore took $((SECONDS - PHASE_START))s"

# ============================================================
# PHASE 3: ONBOARD (only if no config exists)
# ============================================================
PHASE_START=$SECONDS

if [ ! -f "$CONFIG_FILE" ]; then
    echo "[BOOT] No existing config found, running openclaw onboard..."

    AUTH_ARGS=""
    if [ -n "$CLOUDFLARE_AI_GATEWAY_API_KEY" ] && [ -n "$CF_AI_GATEWAY_ACCOUNT_ID" ] && [ -n "$CF_AI_GATEWAY_GATEWAY_ID" ]; then
        AUTH_ARGS="--auth-choice cloudflare-ai-gateway-api-key \
            --cloudflare-ai-gateway-account-id $CF_AI_GATEWAY_ACCOUNT_ID \
            --cloudflare-ai-gateway-gateway-id $CF_AI_GATEWAY_GATEWAY_ID \
            --cloudflare-ai-gateway-api-key $CLOUDFLARE_AI_GATEWAY_API_KEY"
    elif [ -n "$ANTHROPIC_API_KEY" ]; then
        AUTH_ARGS="--auth-choice apiKey --anthropic-api-key $ANTHROPIC_API_KEY"
    elif [ -n "$OPENAI_API_KEY" ]; then
        AUTH_ARGS="--auth-choice openai-api-key --openai-api-key $OPENAI_API_KEY"
    fi

    openclaw onboard --non-interactive --accept-risk \
        --mode local \
        $AUTH_ARGS \
        --gateway-port 18789 \
        --gateway-bind lan \
        --skip-channels \
        --skip-skills \
        --skip-health

    echo "[BOOT] Onboard completed"
else
    echo "[BOOT] Using existing config"
fi

echo "[BOOT] Phase 3: Onboard took $((SECONDS - PHASE_START))s"

# ============================================================
# PHASE 4: CONFIG PATCHING
# ============================================================
PHASE_START=$SECONDS

node << 'EOFPATCH'
const fs = require('fs');

const configPath = '/root/.openclaw/openclaw.json';
console.log('[BOOT] Patching config at:', configPath);
let config = {};

try {
    config = JSON.parse(fs.readFileSync(configPath, 'utf8'));
} catch (e) {
    console.log('[BOOT] Starting with empty config');
}

config.gateway = config.gateway || {};
config.channels = config.channels || {};

// Gateway configuration
config.gateway.port = 18789;
config.gateway.mode = 'local';
config.gateway.trustedProxies = ['10.1.0.0'];

// Gateway auth: use token if OPENCLAW_GATEWAY_TOKEN is set
if (process.env.OPENCLAW_GATEWAY_TOKEN) {
    config.gateway.auth = { mode: 'token', token: process.env.OPENCLAW_GATEWAY_TOKEN };
} else {
    config.gateway.auth = { mode: 'none' };
}

// Add your agent configuration here
// Example:
// config.agents = config.agents || {};
// config.agents.list = [
//   {
//     id: 'my-agent',
//     name: 'My Agent',
//     default: true,
//     workspace: '/root/workspace',
//     model: { primary: 'anthropic/claude-sonnet-4' }
//   }
// ];

// Telegram configuration
if (process.env.TELEGRAM_BOT_TOKEN) {
    const dmPolicy = process.env.TELEGRAM_DM_POLICY || 'pairing';
    config.channels.telegram = {
        botToken: process.env.TELEGRAM_BOT_TOKEN,
        enabled: true,
        dmPolicy: dmPolicy,
    };
    if (process.env.TELEGRAM_DM_ALLOW_FROM) {
        config.channels.telegram.allowFrom = process.env.TELEGRAM_DM_ALLOW_FROM.split(',');
    } else if (dmPolicy === 'open') {
        config.channels.telegram.allowFrom = ['*'];
    }
}

// Discord configuration
if (process.env.DISCORD_BOT_TOKEN) {
    const dmPolicy = process.env.DISCORD_DM_POLICY || 'pairing';
    const dm = { policy: dmPolicy };
    if (dmPolicy === 'open') {
        dm.allowFrom = ['*'];
    }
    config.channels.discord = {
        token: process.env.DISCORD_BOT_TOKEN,
        enabled: true,
        dm: dm,
    };
}

// Slack configuration
if (process.env.SLACK_BOT_TOKEN && process.env.SLACK_APP_TOKEN) {
    config.channels.slack = {
        botToken: process.env.SLACK_BOT_TOKEN,
        appToken: process.env.SLACK_APP_TOKEN,
        enabled: true,
    };
}

fs.writeFileSync(configPath, JSON.stringify(config, null, 2));
console.log('[BOOT] Configuration patched successfully');
EOFPATCH

echo "[BOOT] Phase 4: Config patch took $((SECONDS - PHASE_START))s"

# ============================================================
# PHASE 5: CONDITIONAL DOCTOR RUN
# ============================================================
PHASE_START=$SECONDS

if [ "$FAST_BOOT" != "true" ]; then
    # Check if config has legacy keys that need migration
    NEEDS_DOCTOR=$(node -e "
        try {
            const c = JSON.parse(require('fs').readFileSync('$CONFIG_FILE', 'utf8'));
            // Check for common legacy keys
            const hasLegacy = c.clawdbot || c.moltbot || (c.gateway && c.gateway.token);
            console.log(hasLegacy ? 'yes' : 'no');
        } catch (e) {
            console.log('no');
        }
    " 2>/dev/null)

    if [ "$NEEDS_DOCTOR" = "yes" ]; then
        echo "[BOOT] Running openclaw doctor --fix (legacy config detected)..."
        openclaw doctor --fix 2>&1 || echo "WARNING: openclaw doctor --fix returned non-zero"
    else
        echo "[BOOT] Skipping openclaw doctor (config is clean)"
    fi
else
    echo "[BOOT] Skipping openclaw doctor (fast boot mode)"
fi

echo "[BOOT] Phase 5: Doctor took $((SECONDS - PHASE_START))s"

# ============================================================
# PHASE 6: BACKGROUND SYNC LOOP
# ============================================================
PHASE_START=$SECONDS

if r2_configured; then
    echo "[BOOT] Starting background R2 sync loop (safe mode: copy, not sync)..."
    (
        MARKER=/tmp/.last-sync-marker
        LOGFILE=/tmp/r2-sync.log
        touch "$MARKER"

        while true; do
            sleep 30

            CHANGED=/tmp/.changed-files
            {
                find "$CONFIG_DIR" -newer "$MARKER" -type f -printf '%P\n' 2>/dev/null
                find "$WORKSPACE_DIR" -newer "$MARKER" \
                    -not -path '*/node_modules/*' \
                    -not -path '*/.git/*' \
                    -type f -printf '%P\n' 2>/dev/null
            } > "$CHANGED"

            COUNT=$(wc -l < "$CHANGED" 2>/dev/null || echo 0)

            if [ "$COUNT" -gt 0 ]; then
                # Safety check: don't upload if config looks like a bare fresh install
                if [ -f "$CONFIG_FILE" ]; then
                    AGENT_COUNT=$(node -e "try{const c=JSON.parse(require('fs').readFileSync('$CONFIG_FILE','utf8'));console.log((c.agents&&c.agents.list&&c.agents.list.length)||0)}catch(e){console.log(0)}" 2>/dev/null)
                    if [ "$AGENT_COUNT" -lt 1 ]; then
                        echo "[sync] SKIPPED: config has no agents configured (fresh install?). Refusing to overwrite R2." >> "$LOGFILE"
                        touch "$MARKER"
                        continue
                    fi
                else
                    echo "[sync] SKIPPED: no openclaw.json found. Refusing to upload to R2." >> "$LOGFILE"
                    touch "$MARKER"
                    continue
                fi

                echo "[sync] Uploading changes ($COUNT files) at $(date)" >> "$LOGFILE"
                rclone copy "$CONFIG_DIR/" "r2:${R2_BUCKET}/openclaw/" \
                    $RCLONE_FLAGS --exclude='*.lock' --exclude='*.log' --exclude='*.tmp' --exclude='.git/**' 2>> "$LOGFILE"
                if [ -d "$WORKSPACE_DIR" ]; then
                    rclone copy "$WORKSPACE_DIR/" "r2:${R2_BUCKET}/workspace/" \
                        $RCLONE_FLAGS --exclude='skills/**' --exclude='.git/**' --exclude='node_modules/**' 2>> "$LOGFILE"
                fi
                if [ -d "$SKILLS_DIR" ]; then
                    rclone copy "$SKILLS_DIR/" "r2:${R2_BUCKET}/skills/" \
                        $RCLONE_FLAGS 2>> "$LOGFILE"
                fi
                date -Iseconds > "$LAST_SYNC_FILE"
                touch "$MARKER"
                echo "[sync] Complete at $(date)" >> "$LOGFILE"
            fi
        done
    ) &
    echo "[BOOT] Background sync loop started (PID: $!)"
fi

echo "[BOOT] Phase 6: Sync loop setup took $((SECONDS - PHASE_START))s"

# ============================================================
# PHASE 7: START GATEWAY
# ============================================================
PHASE_START=$SECONDS

echo "[BOOT] Starting OpenClaw Gateway..."
echo "[BOOT] Gateway will be available on port 18789"

rm -f /tmp/openclaw-gateway.lock 2>/dev/null || true
rm -f "$CONFIG_DIR/gateway.lock" 2>/dev/null || true

echo "[BOOT] Total boot time: $((SECONDS - BOOT_START))s"

if [ -n "$OPENCLAW_GATEWAY_TOKEN" ]; then
    echo "[BOOT] Starting gateway with token auth (via OPENCLAW_GATEWAY_TOKEN env)..."
else
    echo "[BOOT] WARNING: No OPENCLAW_GATEWAY_TOKEN set"
fi

exec openclaw gateway --port 18789 --verbose --allow-unconfigured --bind lan
