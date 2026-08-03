import { describe, expect, test } from 'bun:test';
import { CATALOG } from '@kortix/llm-catalog';

import { resolveCatalogUpstream } from './provider-registry';

describe('runtime catalog provider resolution', () => {
  test('resolves a known OpenAI-compatible provider', () => {
    expect(resolveCatalogUpstream('groq')).toMatchObject({
      kind: 'openai-compat',
      envVar: 'GROQ_API_KEY',
    });
  });

  // Pins the exact host the openai-compat transport's max_tokens ->
  // max_completion_tokens translation keys off of (see
  // packages/llm-gateway/src/transports/openai-compat/index.ts). If this ever
  // resolves to something other than the real api.openai.com host, that
  // translation silently stops firing for genuine OpenAI BYOK traffic.
  test('resolves OpenAI to the genuine api.openai.com host', () => {
    expect(resolveCatalogUpstream('openai')).toMatchObject({
      kind: 'openai-compat',
      envVar: 'OPENAI_API_KEY',
      baseUrl: 'https://api.openai.com/v1',
    });
  });

  // models.dev publishes NO `api` for the `anthropic` entry itself, so this
  // provider — and ONLY this one — resolves through the ANTHROPIC_BASE_URL
  // fallback. Pins that the fix below never moves genuine Anthropic traffic.
  test('resolves Anthropic with its native transport', () => {
    expect(CATALOG.providers.find((p) => p.id === 'anthropic')?.api).toBeFalsy();
    expect(resolveCatalogUpstream('anthropic')).toMatchObject({
      kind: 'anthropic',
      envVar: 'ANTHROPIC_API_KEY',
      baseUrl: 'https://api.anthropic.com/v1',
    });
  });

  // Regression coverage (2026-08-03 defect report): `minimax-coding-plan/
  // MiniMax-M3` failed every turn with upstream 401 `invalid x-api-key` and
  // an Anthropic-format `request_id` (req_011C…), against a key that answers
  // 200 on api.minimax.io. Cause: this resolver pinned the WHOLE
  // `kind === 'anthropic'` class to ANTHROPIC_BASE_URL and never read the
  // provider's own catalog `api`, so a valid MiniMax key was presented to
  // api.anthropic.com. `kind` comes from the models.dev `npm` field, which
  // names a wire protocol, not a host.
  test('resolves an Anthropic-compatible third party to its OWN catalog host, not api.anthropic.com', () => {
    expect(resolveCatalogUpstream('minimax-coding-plan')).toMatchObject({
      kind: 'anthropic',
      envVar: 'MINIMAX_API_KEY',
      baseUrl: 'https://api.minimax.io/anthropic/v1',
    });
  });

  // The defect was class-wide, so the guard is class-wide: every catalogued
  // provider that publishes an `api` must resolve to exactly that host, for
  // every kind. A future catalog entry on `@ai-sdk/anthropic` (or any other
  // package) is covered the day it lands, with no new test.
  test('every catalogued provider with an `api` resolves to exactly that host', () => {
    const mismatched = CATALOG.providers
      .filter((provider) => Boolean(provider.api))
      .map((provider) => ({ id: provider.id, upstream: resolveCatalogUpstream(provider.id) }))
      .filter(({ upstream }) => upstream !== null && upstream.kind !== 'bedrock')
      .filter(({ id, upstream }) => {
        const provider = CATALOG.providers.find((p) => p.id === id);
        return (upstream as { baseUrl: string }).baseUrl !== provider?.api;
      })
      .map(({ id }) => id);
    expect(mismatched).toEqual([]);
  });

  // Bedrock is a STANDALONE BYOK provider (not the cloud-only managed/credits
  // path): the bearer-token API key secret, resolved here so the normal BYOK
  // flow can build a kind:'bedrock' descriptor from a project's own key.
  // models.dev gives amazon-bedrock no `api` base and an env[0] of
  // AWS_ACCESS_KEY_ID — both wrong for this transport — so envVar is resolved
  // explicitly, not via the generic single-key fallback. Deliberately NO
  // baseUrl here: the runtime endpoint is region-scoped and the region is the
  // PROJECT's own AWS_REGION secret, not deployment config — this function has
  // no project context, so resolve-candidates.ts resolves the region-aware
  // endpoint per-request instead (see its `byok.kind === 'bedrock'` branch).
  test('resolves Amazon Bedrock as a standalone BYOK provider (bearer-token env var, no static baseUrl)', () => {
    expect(resolveCatalogUpstream('amazon-bedrock')).toEqual({
      kind: 'bedrock',
      envVar: 'AWS_BEARER_TOKEN_BEDROCK',
      // models.dev `npm` (for the ai-sdk engine's provider selection); still NO
      // static baseUrl — the region-scoped endpoint is resolved per-request.
      npm: '@ai-sdk/amazon-bedrock',
    });
  });

  test('returns null for an unknown provider', () => {
    expect(resolveCatalogUpstream('definitely-not-a-provider')).toBeNull();
  });

  // Regression coverage (2026-07-17 defect report): a BYOK OpenRouter call to
  // a model NOT individually catalogued by models.dev (OpenRouter's dynamic/
  // no-catalog-price auto-router, `openrouter/openrouter/fusion`, among
  // hundreds of other models OpenRouter proxies) 502ed with an "Invalid URL"
  // upstream error — consistent with `descriptor.baseUrl` ending up empty for
  // that call. `resolveCatalogUpstream` is this codebase's ONE source of
  // BYOK baseUrl resolution (see resolve-candidates.ts's `byok.baseUrl`), and
  // its signature takes ONLY a `providerId` — there is no model parameter to
  // key off of, so it structurally cannot special-case "is this exact model
  // individually catalogued." A connected provider's baseUrl is therefore the
  // same regardless of which model id a caller passes through it, including
  // one models.dev has never heard of. Live re-verified against dev
  // (2026-07-17): both the in-process gateway and the standalone gateway pod
  // now reach OpenRouter and bill non-zero upstream cost for exactly this
  // model, streaming and non-streaming alike.
  test('OpenRouter resolves a real, non-empty baseUrl — independent of any specific model id', () => {
    const upstream = resolveCatalogUpstream('openrouter');
    expect(upstream).not.toBeNull();
    expect(upstream?.kind).toBe('openai-compat');
    expect(upstream?.envVar).toBe('OPENROUTER_API_KEY');
    // `kind !== 'bedrock'` narrows CatalogUpstream's discriminated union to the
    // branch that actually carries `baseUrl` (bedrock has none — see the type's
    // doc comment above).
    if (upstream?.kind === 'bedrock') throw new Error('expected openai-compat, got bedrock');
    expect(upstream?.baseUrl).toBe('https://openrouter.ai/api/v1');
    expect(upstream?.baseUrl).toBeTruthy();
  });
});
