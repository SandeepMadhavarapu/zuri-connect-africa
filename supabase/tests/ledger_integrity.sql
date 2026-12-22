-- Behaviour tests for post_double_entry / verify_ledger_chain.
-- Run ONLY against a disposable database with all migrations applied:
--   psql "$TEST_DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/ledger_integrity.sql
-- Everything happens in one transaction that is rolled back.
BEGIN;
SET LOCAL client_min_messages = notice;
SELECT set_config('request.jwt.claim.role', 'service_role', true);

CREATE FUNCTION pg_temp.leg(ref TEXT, amt TEXT, phone TEXT, idem TEXT, cur TEXT DEFAULT 'KES')
RETURNS JSONB LANGUAGE sql AS $$
  SELECT jsonb_build_object('transaction_ref', ref, 'amount', amt, 'account_phone', phone,
    'idempotency_key', idem, 'currency', cur, 'hash', 'x',
    'balance_before', '777', 'balance_after', '888'); -- deliberately wrong
$$;
CREATE FUNCTION pg_temp.pay(ref TEXT, amt TEXT, a TEXT, b TEXT, idem TEXT DEFAULT NULL, cur_b TEXT DEFAULT 'KES')
RETURNS JSONB LANGUAGE sql AS $$
  SELECT public.post_double_entry(pg_temp.leg(ref, amt, a, COALESCE(idem, ref)),
                                  pg_temp.leg(ref, amt, b, COALESCE(idem, ref), cur_b));
$$;
CREATE FUNCTION pg_temp.fails(stmt TEXT, expected TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE stmt;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%' || expected || '%' THEN RAISE NOTICE 'ok   rejects: %', expected; RETURN; END IF;
    RAISE EXCEPTION 'FAIL wrong error for %: %', stmt, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL was accepted: %', stmt;
END $$;
CREATE FUNCTION pg_temp.is(label TEXT, got TEXT, want TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FAIL %: got %, want %', label, got, want; END IF;
  RAISE NOTICE 'ok   %', label;
END $$;
-- Tamper as a database owner, verify, then undo.
CREATE FUNCTION pg_temp.tamper(stmt TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE r TEXT;
BEGIN
  BEGIN
    ALTER TABLE public.ledger_entries DISABLE TRIGGER USER;
    EXECUTE stmt;
    r := public.verify_ledger_chain()->>'reason';
    RAISE EXCEPTION 'undo';
  EXCEPTION WHEN raise_exception THEN RETURN r;
  END;
END $$;

DO $$
DECLARE a TEXT := '254700900001'; b TEXT := '254700900002'; r1 JSONB; r2 JSONB; v JSONB;
BEGIN
  r1 := pg_temp.pay('ITEST-1', '100', a, b);
  PERFORM pg_temp.pay('ITEST-2', '0.5', a, b);
  PERFORM pg_temp.is('unpadded amounts verify', public.verify_ledger_chain()->>'ok', 'true');
  PERFORM pg_temp.is('balances come from the database, not the caller',
    (SELECT balance_after::TEXT FROM public.ledger_entries WHERE transaction_ref = 'ITEST-2' AND entry_type = 'debit'), '-100.5000');

  r2 := pg_temp.pay('ITEST-1', '100.00', a, b);
  PERFORM pg_temp.is('a true retry returns the first result', r2::TEXT, r1::TEXT);
  PERFORM pg_temp.pay('ITEST-SELF', '10', a, a);
  PERFORM pg_temp.is('self transfer nets to zero',
    (SELECT balance_after::TEXT FROM public.ledger_entries WHERE transaction_ref = 'ITEST-SELF' AND entry_type = 'credit'), '-100.5000');

  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,%L,%L,%L,%L)', 'ITEST-3', '9', a, b, 'ITEST-1'), 'LEDGER_IDEMPOTENCY_CONFLICT');
  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,%L,%L,%L)', 'ITEST-1', '101', a, b), 'LEDGER_IDEMPOTENCY_CONFLICT');
  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,%L,%L,%L,%L)', 'ITEST-1', '101', a, b, 'NEWKEY'), 'LEDGER_CONFLICT');
  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,%L,%L,%L,NULL,%L)', 'ITEST-4', '9', a, b, 'USD'), 'share a currency');
  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,%L,%L,%L)', 'ITEST-5', '-5', a, b), 'LEDGER_INVALID');
  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,%L,%L,%L)', 'ITEST-5', 'NaN', a, b), 'LEDGER_INVALID');
  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,NULL,%L,%L)', 'ITEST-5', a, b), 'LEDGER_INVALID');
  PERFORM pg_temp.fails(format('SELECT pg_temp.pay(%L,%L,%L,%L)', 'ITEST-5', '1.00001', a, b), 'LEDGER_INVALID');
  PERFORM pg_temp.fails('UPDATE public.ledger_entries SET amount = 1', 'append-only');
  PERFORM pg_temp.fails('DELETE FROM public.ledger_entries', 'append-only');
  PERFORM pg_temp.fails('TRUNCATE public.ledger_entries', 'append-only');
  PERFORM pg_temp.is('rejected posts leave the chain intact', public.verify_ledger_chain()->>'ok', 'true');

  PERFORM pg_temp.is('detects edited amount', pg_temp.tamper($q$UPDATE public.ledger_entries SET amount = 1 WHERE transaction_ref = 'ITEST-1' AND entry_type = 'debit'$q$), 'entry_hash_mismatch');
  PERFORM pg_temp.is('detects edited description', pg_temp.tamper($q$UPDATE public.ledger_entries SET description = 'forged' WHERE transaction_ref = 'ITEST-1'$q$), 'entry_hash_mismatch');
  PERFORM pg_temp.is('detects edited date', pg_temp.tamper($q$UPDATE public.ledger_entries SET created_at = created_at - interval '1 year' WHERE transaction_ref = 'ITEST-1'$q$), 'entry_hash_mismatch');
  PERFORM pg_temp.is('detects downgraded hash version', pg_temp.tamper($q$UPDATE public.ledger_entries SET hash_version = NULL WHERE transaction_ref = 'ITEST-1'$q$), 'entry_hash_mismatch');
  PERFORM pg_temp.is('detects deleted middle rows', pg_temp.tamper($q$DELETE FROM public.ledger_entries WHERE transaction_ref = 'ITEST-1'$q$), 'chain_index_gap');
  PERFORM pg_temp.is('detects deleted last rows', pg_temp.tamper($q$DELETE FROM public.ledger_entries WHERE transaction_ref = 'ITEST-SELF'$q$), 'chain_head_mismatch');

  v := public.verify_ledger_chain();
  PERFORM pg_temp.is('checkpoint matches', public.verify_ledger_checkpoint((v->>'head_index')::BIGINT, v->>'head_hash')::TEXT, 'true');
  PERFORM pg_temp.is('forged checkpoint fails', public.verify_ledger_checkpoint((v->>'head_index')::BIGINT, 'bad')::TEXT, 'false');
END $$;

SET LOCAL ROLE service_role;
SELECT pg_temp.fails('INSERT INTO public.ledger_entries DEFAULT VALUES', 'permission denied');
SELECT pg_temp.fails($$SELECT public.append_ledger_leg('{}', 'debit', gen_random_uuid(), 1)$$, 'permission denied');
SELECT pg_temp.is('service_role can still post', pg_temp.pay('ITEST-SR', '1', '254700900001', '254700900002')->>'ok', 'true');
ROLLBACK;
