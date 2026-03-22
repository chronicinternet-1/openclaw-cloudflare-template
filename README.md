# OpenClaw + Cloudflare Deployment Template

Deploy [OpenClaw](https://github.com/OpenClawAI/openclaw) on Cloudflare Workers + Containers with persistent R2 storage.

This template provides a clean, optimized deployment that:
- ✅ Survives cold starts (parallel R2 restores, conditional migrations)
- ✅ Persists state to R2 (config, workspace, conversations)
- ✅ Supports multiple AI providers (Anthropic, OpenAI, Cloudflare AI Gateway)
- ✅ Integrates chat channels (Telegram, Discord, Slack)
- ✅ Stays under Cloudflare's 180s cold start timeout

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                    Cloudflare Worker                        │
│  ┌──────────────────────────────────────────────────────┐   │
│  │  Hono Router                                         │   │
│  │  • /api/status  → Health check                       │   │
│  │  • /*           → Proxy to container                 │   │
│  │  • WebSocket    → Real-time gateway connection       │   │
│  └──────────────────────────────────────────────────────┘   │
│                           ↓                                  │
│  ┌──────────────────────────────────────────────────────┐   │
│  │  Cloudflare Sandbox Container                        │   │
│  │  ┌────────────────────────────────────────────────┐  │   │
│  │  │  Node 22 + rclone                              │  │   │
│  │  │  OpenClaw 2026.3.13                            │  │   │
│  │  │  Gateway on :18789                             │  │   │
│  │  └────────────────────────────────────────────────┘  │   │
│  └──────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────┘
                           ↕
                    R2 Bucket Storage
         (config, workspace, skills, conversations)
```

## Prerequisites

1. **Cloudflare Account** with Workers plan
2. **R2 Bucket** (create via Cloudflare dashboard)
3. **AI Provider** (at least one):
   - Anthropic API key, or
   - OpenAI API key, or
   - Cloudflare AI Gateway credentials
4. **Node.js 18+** and **npm**

## Quick Start

### 1. Clone the Repository

```bash
git clone https://github.com/chronicinternet-1/openclaw-cloudflare-template.git
cd openclaw-cloudflare-template
```

### 2. Install Dependencies

```bash
npm install
```

### 3. Configure Secrets

Set required secrets via `wrangler secret put`:

```bash
# Gateway authentication token (generate with: openssl rand -hex 32)
wrangler secret put OPENCLAW_GATEWAY_TOKEN

# AI Provider - choose ONE of these options:

# Option A: Anthropic direct
wrangler secret put ANTHROPIC_API_KEY

# Option B: OpenAI direct
wrangler secret put OPENAI_API_KEY

# Option C: Cloudflare AI Gateway (recommended)
wrangler secret put CLOUDFLARE_AI_GATEWAY_API_KEY
wrangler secret put CF_AI_GATEWAY_ACCOUNT_ID
wrangler secret put CF_AI_GATEWAY_GATEWAY_ID

# R2 Storage (optional but recommended)
wrangler secret put R2_ACCESS_KEY_ID
wrangler secret put R2_SECRET_ACCESS_KEY
wrangler secret put CF_ACCOUNT_ID

# Chat Channels (optional)
wrangler secret put TELEGRAM_BOT_TOKEN
wrangler secret put DISCORD_BOT_TOKEN
wrangler secret put SLACK_BOT_TOKEN
wrangler secret put SLACK_APP_TOKEN
```

### 4. Update wrangler.jsonc

Edit `wrangler.jsonc` and update:
- `name`: Your worker name
- `r2_buckets.bucket_name`: Your R2 bucket name

### 5. Deploy

```bash
npm run deploy
```

Your OpenClaw instance will be available at `https://your-worker-name.your-subdomain.workers.dev`

## Configuration

### Agent Identity

Create these files in your workspace (stored in R2):

- **SOUL.md** - Agent personality and behavioral guidelines
- **USER.md** - Information about you (the operator)
- **AGENTS.md** - Multi-agent orchestration rules
- **MEMORY.md** - Long-term strategic context

Example workflow:
1. Deploy the template
2. Access the gateway web UI
3. Use the file editor to create workspace files
4. Configure agent settings via the control dashboard

### Adding Chat Channels

#### Telegram

```bash
wrangler secret put TELEGRAM_BOT_TOKEN
# Optional: set DM policy
wrangler secret put TELEGRAM_DM_POLICY  # pairing, open, or closed
```

#### Discord

```bash
wrangler secret put DISCORD_BOT_TOKEN
# Optional: set DM policy
wrangler secret put DISCORD_DM_POLICY  # pairing, open, or closed
```

#### Slack

```bash
wrangler secret put SLACK_BOT_TOKEN
wrangler secret put SLACK_APP_TOKEN
```

### Custom Agent Configuration

Edit `start-openclaw.sh` and modify the config patch section:

```javascript
// Add your agent configuration here
config.agents = config.agents || {};
config.agents.list = [
  {
    id: 'my-agent',
    name: 'My Agent',
    default: true,
    workspace: '/root/workspace',
    model: { primary: 'anthropic/claude-sonnet-4' }
  }
];
```

Rebuild and redeploy:

```bash
npm run deploy
```

## Performance Tuning

### Cold Start Optimization

The startup script includes several optimizations:

1. **Parallel R2 Restores** - Config, workspace, and skills download simultaneously
2. **Conditional Doctor** - Skips migration check if config is clean
3. **Fast Boot Mode** - Set `FAST_BOOT=true` to skip doctor and skills restore

```bash
wrangler secret put FAST_BOOT
# Enter: true
```

### Container Lifecycle

Control how long the container stays alive:

```bash
# Keep container always-on (recommended, avoids cold starts)
wrangler secret put SANDBOX_SLEEP_AFTER
# Enter: never

# Or set a duration to reduce costs (increases cold start frequency)
# Enter: 10m (or 1h, 30s, etc.)
```

### Keep-Alive Cron (Recommended)

Add a cron trigger to `wrangler.jsonc` to prevent cold starts:

```jsonc
"triggers": {
  "crons": ["*/5 * * * *"]  // Every 5 minutes
}
```

Add a cron handler to `src/index.ts`:

```typescript
export default {
  fetch: app.fetch,
  async scheduled(event: ScheduledEvent, env: Env, ctx: ExecutionContext) {
    // Ping the health check to keep container warm
    const url = `https://your-worker-name.your-subdomain.workers.dev/api/status`;
    await fetch(url);
  }
};
```

## Troubleshooting

### Cold Start Timeout (180s exceeded)

**Symptoms:** Container fails to start, 503 errors

**Solutions:**
1. Enable `FAST_BOOT=true` to skip doctor and skills restore
2. Reduce workspace size (move large files out of R2 sync)
3. Add cron trigger to keep container warm
4. Check R2 restore times in container logs

### Gateway Not Responding

**Symptoms:** Loading page shows indefinitely

**Check:**
```bash
# View worker logs
wrangler tail

# Look for:
# [Gateway] Starting OpenClaw gateway...
# [Gateway] Ready after X seconds
```

**Common causes:**
- Missing AI provider credentials
- Invalid `OPENCLAW_GATEWAY_TOKEN`
- R2 restore failure (check logs for rclone errors)

### R2 Sync Issues

**Symptoms:** Workspace changes not persisting

**Check:**
- R2 credentials are set correctly
- Bucket name matches `wrangler.jsonc`
- Container logs show sync activity: `wrangler tail | grep sync`

**Safety note:** The sync script uses `rclone copy` (not `sync`) to prevent wiping R2 on container restart.

### Configuration Errors

**Symptoms:** Gateway fails to start with config validation errors

**Solutions:**
1. Check for legacy keys: `wrangler tail | grep legacy`
2. Let doctor run (remove `FAST_BOOT` temporarily)
3. Manually fix `openclaw.json` in R2 bucket

## Local Development

```bash
# Create .dev.vars file with secrets
cp .env.example .dev.vars
# Edit .dev.vars and fill in values

# Run locally
npm run start
```

## Architecture Details

### Boot Sequence

1. **Phase 1:** Rclone setup (< 1s)
2. **Phase 2:** Parallel R2 restore (10-30s depending on workspace size)
3. **Phase 3:** Onboard if no config exists (5-10s)
4. **Phase 4:** Config patching (< 1s)
5. **Phase 5:** Conditional doctor run (5-10s if needed)
6. **Phase 6:** Background sync loop start (< 1s)
7. **Phase 7:** Gateway start (5-10s)

**Total:** 25-60s typical, 90-120s worst case (well under 180s limit)

### R2 Sync Strategy

- **On startup:** Restore config, workspace, skills (parallel)
- **During runtime:** Every 30s, check for file changes and upload to R2
- **Safety:** Uses `rclone copy`, never deletes R2 data
- **Skip logic:** Won't upload if config has no agents (prevents overwriting R2 with fresh install)

### Security

- Gateway token authentication (set via `OPENCLAW_GATEWAY_TOKEN`)
- Secrets managed via Wrangler (encrypted at rest)
- R2 credentials isolated to container environment
- No secrets in logs or client-side code

## Contributing

Issues and PRs welcome at [github.com/chronicinternet-1/openclaw-cloudflare-template](https://github.com/chronicinternet-1/openclaw-cloudflare-template)

## License

Apache-2.0

## Credits

Built on:
- [OpenClaw](https://github.com/OpenClawAI/openclaw) - AI agent framework
- [Cloudflare Workers](https://workers.cloudflare.com/) - Edge compute
- [Cloudflare Containers](https://developers.cloudflare.com/workers/runtime-apis/containers/) - Sandbox runtime
- [Hono](https://hono.dev/) - Web framework
