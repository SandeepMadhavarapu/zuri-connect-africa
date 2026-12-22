import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const read = (p) => readFileSync(resolve(process.cwd(), p), 'utf8');
const sql = read('supabase/migrations/20261222090000_ledger_integrity_v2.sql');
const webhook = read('supabase/functions/webhook-handler/index.ts');

// Behaviour is covered by supabase/tests/ledger_integrity.sql, which needs a
// real Postgres. These guard the parts that would be easy to undo by accident.
describe('ledger integrity v2: source contracts', () => {
  it('takes the chain-head lock before reading idempotency or balances', () => {
    const body = sql.slice(sql.indexOf('FUNCTION public.post_double_entry'));
    const lock = body.indexOf("chain_scope = 'global' FOR UPDATE");
    expect(lock).toBeGreaterThan(-1);
    expect(lock).toBeLessThan(body.indexOf('INTO v_cached'));
    expect(lock).toBeLessThan(body.indexOf('balance_after'));
  });

  it('never trusts caller-supplied balances', () => {
    expect(sql).not.toMatch(/->>'balance_(before|after)'/);
  });

  it('removes the two-argument overload that skipped the chain', () => {
    expect(sql).toMatch(/DROP FUNCTION IF EXISTS public\.post_double_entry\(JSONB, JSONB\);/);
  });

  it('keeps the write path service_role only and the helper internal', () => {
    expect(sql).toMatch(/GRANT EXECUTE ON FUNCTION public\.post_double_entry\(JSONB, JSONB, NUMERIC\) TO service_role/);
    expect(sql).toMatch(/append_ledger_leg\(.*\) FROM PUBLIC, anon, authenticated, service_role/);
    expect(sql).toMatch(/REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public\.ledger_entries/);
  });

  it('webhook leaves balance calculation to the database', () => {
    expect(webhook).toMatch(/rpc\('post_double_entry', \{\s*\.\.\.args,\s*p_expect_debit_balance_before: null,/);
  });
});
