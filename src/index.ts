/**
 * OpenClaw + Cloudflare Sandbox Deployment
 *
 * This Worker runs OpenClaw in a Cloudflare Sandbox container.
 * It proxies all requests to the OpenClaw Gateway running on port 18789.
 *
 * Features:
 * - Health check at /api/status
 * - WebSocket support for real-time communication
 * - Loading page during cold starts
 * - Proxy to OpenClaw gateway
 */

import { Hono } from 'hono';
import { getSandbox, Sandbox } from '@cloudflare/sandbox';
import loadingPageHtml from './assets/loading.html';

const OPENCLAW_PORT = 18789;

interface Env {
  Sandbox: DurableObjectNamespace;
  ANTHROPIC_API_KEY?: string;
  OPENAI_API_KEY?: string;
  CLOUDFLARE_AI_GATEWAY_API_KEY?: string;
  CF_AI_GATEWAY_ACCOUNT_ID?: string;
  CF_AI_GATEWAY_GATEWAY_ID?: string;
  OPENCLAW_GATEWAY_TOKEN?: string;
  TELEGRAM_BOT_TOKEN?: string;
  DISCORD_BOT_TOKEN?: string;
  SLACK_BOT_TOKEN?: string;
  SLACK_APP_TOKEN?: string;
  R2_ACCESS_KEY_ID?: string;
  R2_SECRET_ACCESS_KEY?: string;
  CF_ACCOUNT_ID?: string;
  R2_BUCKET_NAME?: string;
  SANDBOX_SLEEP_AFTER?: string;
  FAST_BOOT?: string;
}

type Variables = {
  sandbox: Sandbox;
};

type AppEnv = { Bindings: Env; Variables: Variables };

export { Sandbox };

const app = new Hono<AppEnv>();

// Initialize sandbox for all requests
app.use('*', async (c, next) => {
  const sleepAfter = c.env.SANDBOX_SLEEP_AFTER?.toLowerCase() || 'never';
  const options = sleepAfter === 'never' ? { keepAlive: true } : { sleepAfter };
  const sandbox = getSandbox(c.env.Sandbox, 'openclaw', options);
  c.set('sandbox', sandbox);
  await next();
});

// Health check endpoint
app.get('/api/status', async (c) => {
  const sandbox = c.get('sandbox');
  const process = await findOpenClawProcess(sandbox);
  
  return c.json({
    status: 'ok',
    gateway: process ? 'running' : 'starting',
    timestamp: new Date().toISOString(),
  });
});

// Helper: Find OpenClaw gateway process
async function findOpenClawProcess(sandbox: Sandbox) {
  try {
    const processes = await sandbox.ps();
    return processes.find((p) => 
      p.command.includes('openclaw') && 
      p.command.includes('gateway') &&
      p.status === 'running'
    );
  } catch {
    return null;
  }
}

// Helper: Ensure OpenClaw gateway is running
async function ensureOpenClawGateway(sandbox: Sandbox, env: Env): Promise<void> {
  const existingProcess = await findOpenClawProcess(sandbox);
  
  if (existingProcess) {
    console.log('[Gateway] Already running, PID:', existingProcess.pid);
    return;
  }

  console.log('[Gateway] Starting OpenClaw gateway...');

  // Map Worker env vars to container env vars
  const containerEnv: Record<string, string> = {
    OPENCLAW_GATEWAY_TOKEN: env.OPENCLAW_GATEWAY_TOKEN || '',
    ANTHROPIC_API_KEY: env.ANTHROPIC_API_KEY || '',
    OPENAI_API_KEY: env.OPENAI_API_KEY || '',
    CLOUDFLARE_AI_GATEWAY_API_KEY: env.CLOUDFLARE_AI_GATEWAY_API_KEY || '',
    CF_AI_GATEWAY_ACCOUNT_ID: env.CF_AI_GATEWAY_ACCOUNT_ID || '',
    CF_AI_GATEWAY_GATEWAY_ID: env.CF_AI_GATEWAY_GATEWAY_ID || '',
    TELEGRAM_BOT_TOKEN: env.TELEGRAM_BOT_TOKEN || '',
    DISCORD_BOT_TOKEN: env.DISCORD_BOT_TOKEN || '',
    SLACK_BOT_TOKEN: env.SLACK_BOT_TOKEN || '',
    SLACK_APP_TOKEN: env.SLACK_APP_TOKEN || '',
    R2_ACCESS_KEY_ID: env.R2_ACCESS_KEY_ID || '',
    R2_SECRET_ACCESS_KEY: env.R2_SECRET_ACCESS_KEY || '',
    CF_ACCOUNT_ID: env.CF_ACCOUNT_ID || '',
    R2_BUCKET_NAME: env.R2_BUCKET_NAME || 'openclaw-data',
    FAST_BOOT: env.FAST_BOOT || 'false',
  };

  try {
    await sandbox.spawn('/usr/local/bin/start-openclaw.sh', [], { env: containerEnv });
    console.log('[Gateway] Spawn command sent');

    // Wait for gateway to be ready (max 180s for cold start)
    const startTime = Date.now();
    const timeout = 180000; // 3 minutes

    while (Date.now() - startTime < timeout) {
      const process = await findOpenClawProcess(sandbox);
      if (process && process.status === 'running') {
        console.log('[Gateway] Ready after', Math.round((Date.now() - startTime) / 1000), 'seconds');
        return;
      }
      await new Promise((resolve) => setTimeout(resolve, 1000));
    }

    throw new Error('Gateway failed to start within timeout');
  } catch (error) {
    console.error('[Gateway] Start failed:', error);
    throw error;
  }
}

// Catch-all: Proxy to OpenClaw gateway
app.all('*', async (c) => {
  const sandbox = c.get('sandbox');
  const request = c.req.raw;
  const url = new URL(request.url);

  // Check if gateway is ready
  const existingProcess = await findOpenClawProcess(sandbox);
  const isGatewayReady = existingProcess !== null && existingProcess.status === 'running';

  // For browser requests, show loading page if gateway isn't ready
  const isWebSocketRequest = request.headers.get('Upgrade')?.toLowerCase() === 'websocket';
  const acceptsHtml = request.headers.get('Accept')?.includes('text/html');

  if (!isGatewayReady && !isWebSocketRequest && acceptsHtml) {
    console.log('[Proxy] Gateway not ready, serving loading page');
    
    // Start gateway in background
    c.executionCtx.waitUntil(
      ensureOpenClawGateway(sandbox, c.env).catch((err: Error) => {
        console.error('[Proxy] Background gateway start failed:', err);
      })
    );

    return c.html(loadingPageHtml);
  }

  // Ensure gateway is running
  await ensureOpenClawGateway(sandbox, c.env);

  // Handle WebSocket upgrade
  if (isWebSocketRequest) {
    console.log('[WS] Proxying WebSocket connection');
    
    // Inject gateway token if not present
    let wsRequest = request;
    if (c.env.OPENCLAW_GATEWAY_TOKEN && !url.searchParams.has('token')) {
      const tokenUrl = new URL(url.toString());
      tokenUrl.searchParams.set('token', c.env.OPENCLAW_GATEWAY_TOKEN);
      wsRequest = new Request(tokenUrl.toString(), request);
    }

    return await sandbox.wsConnect(wsRequest, OPENCLAW_PORT);
  }

  // Proxy HTTP request
  console.log('[HTTP] Proxying:', url.pathname);
  return await sandbox.containerFetch(request, OPENCLAW_PORT);
});

export default {
  fetch: app.fetch,
};
