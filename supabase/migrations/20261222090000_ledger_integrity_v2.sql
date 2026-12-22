-- =============================================================================
-- Ledger integrity v2. Forward-only: no existing row is rewritten.
--
-- Fixes, each reproduced in supabase/tests/ledger_integrity.sql:
--   1. Entry hashes were computed from caller text ("100") but verified from the
--      stored NUMERIC(18,4) ("100.0000"), so untouched payments failed
--      verification. New rows hash the stored form. Old rows verify in either.
--   2. Two payments from one account could both read the same balance. Balances
--      are now computed here, under the chain-head lock, not by the caller.
--   3. Reusing an idempotency key for a different payment returned the first
--      payment's result. It now raises LEDGER_IDEMPOTENCY_CONFLICT.
--   4. verify_ledger_chain could not see deleted trailing rows. It now compares
--      the last row with the chain head.
--   5. Description, owner, accounts, chain position and time were not hashed.
--   6. TRUNCATE bypassed the append-only trigger; mixed currencies were accepted.
--
-- Deploy this BEFORE the webhook-handler function that stops sending
-- p_expect_debit_balance_before. The signature and JSON result are unchanged.
-- Overdrafts stay allowed: this ledger mirrors money already moved by M-PESA.
-- =============================================================================

ALTER TABLE public.ledger_entries
  ADD COLUMN IF NOT EXISTS hash_version SMALLINT;
ALTER TABLE public.ledger_idempotency_keys
  ADD COLUMN IF NOT EXISTS request_hash TEXT;

COMMENT ON COLUMN public.ledger_entries.hash_version IS
  'NULL = v1 hash (compute_ledger_entry_hash). 2 = compute_ledger_entry_hash_v2.';

-- ── 1. Canonical hash over the stored row ───────────────────────────────────
-- jsonb_build_array gives unambiguous field boundaries and distinguishes NULL.

CREATE OR REPLACE FUNCTION public.compute_ledger_entry_hash_v2(e public.ledger_entries)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT encode(extensions.digest(convert_to(jsonb_build_array(
    'zuri-ledger-v2', e.chain_scope, e.chain_index, e.previous_hash, e.id,
    e.transaction_ref, e.entry_type, e.amount::TEXT,
    e.balance_before::TEXT, e.balance_after::TEXT,
    e.account_id, e.debit_account_id, e.credit_account_id, e.account_phone,
    e.owner_id, e.idempotency_key, e.description, e.hash,
    trunc(extract(epoch FROM e.created_at) * 1000000)::BIGINT
  )::TEXT, 'UTF8'), 'sha256'), 'hex');
$$;

-- ── 1b. Latest balance, in constant time ─────────────────────────────────────
-- Reads one index row, so a till with a million entries costs the same as a new
-- wallet. The fallback only runs for accounts with no chained rows yet.

CREATE INDEX IF NOT EXISTS idx_ledger_entries_account_latest
  ON public.ledger_entries (account_id, chain_index DESC)
  WHERE chain_index IS NOT NULL;

CREATE OR REPLACE FUNCTION public.latest_ledger_balance(p_account_id UUID, p_phone TEXT)
RETURNS NUMERIC
LANGUAGE plpgsql
VOLATILE  -- must see rows committed while the caller waited for the lock
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_balance NUMERIC;
BEGIN
  SELECT l.balance_after INTO v_balance
  FROM public.ledger_entries l
  WHERE l.account_id = p_account_id AND l.chain_index IS NOT NULL
  ORDER BY l.chain_index DESC
  LIMIT 1;
  IF FOUND THEN RETURN v_balance; END IF;

  SELECT l.balance_after INTO v_balance
  FROM public.ledger_entries l
  WHERE l.account_id = p_account_id
     OR (l.account_id IS NULL AND l.account_phone = p_phone)
  ORDER BY l.created_at DESC, l.id DESC
  LIMIT 1;
  RETURN COALESCE(v_balance, 0);
END;
$$;

REVOKE ALL ON FUNCTION public.latest_ledger_balance(UUID, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;

-- ── 2. Append one leg. Caller must hold the chain-head lock. ────────────────

CREATE OR REPLACE FUNCTION public.append_ledger_leg(
  p_leg        JSONB,
  p_entry_type TEXT,
  p_account_id UUID,
  p_amount     NUMERIC,
  p_not_before TIMESTAMPTZ DEFAULT NULL
)
RETURNS public.ledger_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  e      public.ledger_entries%ROWTYPE;
  v_slot RECORD;
BEGIN
  SELECT * INTO v_slot FROM public.claim_ledger_chain_slot('global');

  e.id              := gen_random_uuid();
  e.transaction_ref := p_leg->>'transaction_ref';
  e.entry_type      := p_entry_type;
  e.amount          := p_amount;
  e.account_phone   := p_leg->>'account_phone';
  e.description     := COALESCE(p_leg->>'description', '');
  e.hash            := COALESCE(p_leg->>'hash', '');
  e.owner_id        := p_leg->>'owner_id';
  e.idempotency_key := p_leg->>'idempotency_key';
  e.account_id      := p_account_id;
  e.chain_scope     := 'global';
  e.chain_index     := v_slot.chain_index;
  e.previous_hash   := v_slot.previous_hash;
  e.hash_version    := 2;
  -- Taken after the lock so created_at order always matches chain order.
  e.created_at      := GREATEST(clock_timestamp(), p_not_before + interval '1 microsecond');

  e.balance_before := public.latest_ledger_balance(p_account_id, e.account_phone);

  IF p_entry_type = 'debit' THEN
    e.debit_account_id := p_account_id;
    e.balance_after    := e.balance_before - p_amount;
  ELSE
    e.credit_account_id := p_account_id;
    e.balance_after     := e.balance_before + p_amount;
  END IF;

  e.entry_hash := public.compute_ledger_entry_hash_v2(e);
  INSERT INTO public.ledger_entries SELECT e.*;
  PERFORM public.advance_ledger_chain_head('global', e.entry_hash);
  RETURN e;
END;
$$;

-- Internal only: post_double_entry is the single write path.
REVOKE ALL ON FUNCTION public.append_ledger_leg(JSONB, TEXT, UUID, NUMERIC, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;

-- ── 3. post_double_entry ─────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.post_double_entry(
  p_debit                       JSONB,
  p_credit                      JSONB,
  p_expect_debit_balance_before NUMERIC DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tx_ref     TEXT := NULLIF(p_debit->>'transaction_ref', '');
  v_amount     NUMERIC := (p_debit->>'amount')::NUMERIC;
  v_idem_key   TEXT;
  v_debit_acc  UUID;
  v_credit_acc UUID;
  v_request    TEXT;
  v_cached     public.ledger_idempotency_keys%ROWTYPE;
  v_debit_row  public.ledger_entries%ROWTYPE;
  v_credit_row public.ledger_entries%ROWTYPE;
  v_balance    NUMERIC;
  v_result     JSONB;
BEGIN
  IF v_tx_ref IS NULL OR NULLIF(p_credit->>'transaction_ref', '') IS NULL THEN
    RAISE EXCEPTION 'LEDGER_INVALID: missing transaction_ref';
  END IF;
  IF v_tx_ref <> p_credit->>'transaction_ref' THEN
    RAISE EXCEPTION 'LEDGER_PAIR: debit and credit transaction_ref must match';
  END IF;
  -- NULL-safe, and rejects NaN/Infinity and anything the column would round.
  IF v_amount IS NULL OR NOT (v_amount > 0 AND v_amount < 'Infinity'::NUMERIC)
     OR v_amount <> round(v_amount, 4) THEN
    RAISE EXCEPTION 'LEDGER_INVALID: amount must be positive with at most 4 decimals';
  END IF;
  IF v_amount IS DISTINCT FROM (p_credit->>'amount')::NUMERIC THEN
    RAISE EXCEPTION 'LEDGER_PAIR: debit amount % does not match credit amount %',
      p_debit->>'amount', p_credit->>'amount';
  END IF;

  v_idem_key := COALESCE(NULLIF(p_debit->>'idempotency_key', ''), v_tx_ref);

  -- One lock for the whole post. The chain already serialises every write, so
  -- taking its head first also protects balances and idempotency, with a single
  -- lock order and therefore no deadlocks.
  PERFORM 1 FROM public.ledger_chain_heads WHERE chain_scope = 'global' FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'LEDGER_CONFLICT: global chain head is missing';
  END IF;

  v_debit_acc  := public.resolve_ledger_leg_account(p_debit,  'debit');
  v_credit_acc := public.resolve_ledger_leg_account(p_credit, 'credit');
  IF (SELECT count(DISTINCT currency) FROM public.accounts
      WHERE id IN (v_debit_acc, v_credit_acc)) <> 1 THEN
    RAISE EXCEPTION 'LEDGER_PAIR: debit and credit accounts must share a currency';
  END IF;

  -- Balances are left out: a genuine retry may carry fresher ones.
  v_request := encode(extensions.digest(convert_to(jsonb_build_array(
    v_tx_ref, v_amount::NUMERIC(18,4)::TEXT, v_debit_acc, v_credit_acc
  )::TEXT, 'UTF8'), 'sha256'), 'hex');

  SELECT * INTO v_cached FROM public.ledger_idempotency_keys WHERE key = v_idem_key;
  IF FOUND AND (v_cached.transaction_ref <> v_tx_ref
                OR v_cached.request_hash <> v_request) THEN
    RAISE EXCEPTION 'LEDGER_IDEMPOTENCY_CONFLICT: key was already used for a different payment';
  END IF;
  IF v_cached.status = 'completed' AND v_cached.result IS NOT NULL THEN
    RETURN v_cached.result;
  END IF;

  SELECT * INTO v_debit_row  FROM public.ledger_entries
    WHERE transaction_ref = v_tx_ref AND entry_type = 'debit';
  SELECT * INTO v_credit_row FROM public.ledger_entries
    WHERE transaction_ref = v_tx_ref AND entry_type = 'credit';

  IF v_debit_row.id IS NULL AND v_credit_row.id IS NULL THEN
    IF p_expect_debit_balance_before IS NOT NULL THEN
      v_balance := public.latest_ledger_balance(v_debit_acc, p_debit->>'account_phone');
      IF v_balance <> p_expect_debit_balance_before THEN
        RAISE EXCEPTION
          'LEDGER_RACE: balance changed. Expected % but found %. Retry the transaction.',
          p_expect_debit_balance_before, v_balance;
      END IF;
    END IF;
    v_debit_row  := public.append_ledger_leg(p_debit,  'debit',  v_debit_acc,  v_amount);
    v_credit_row := public.append_ledger_leg(p_credit, 'credit', v_credit_acc, v_amount,
                                             v_debit_row.created_at);
  ELSIF v_debit_row.id IS NULL OR v_credit_row.id IS NULL
     OR v_debit_row.amount <> v_amount OR v_credit_row.amount <> v_amount
     OR COALESCE(v_debit_row.account_id,  v_debit_acc)  <> v_debit_acc
     OR COALESCE(v_credit_row.account_id, v_credit_acc) <> v_credit_acc THEN
    RAISE EXCEPTION 'LEDGER_CONFLICT: transaction_ref already exists with different or incomplete entries';
  END IF;

  v_result := jsonb_build_object(
    'ok',                 true,
    'transaction_ref',    v_tx_ref,
    'debit_id',           v_debit_row.id,
    'credit_id',          v_credit_row.id,
    'debit_account_id',   v_debit_acc,
    'credit_account_id',  v_credit_acc,
    'debit_chain_index',  v_debit_row.chain_index,
    'credit_chain_index', v_credit_row.chain_index
  );

  INSERT INTO public.ledger_idempotency_keys
    (key, transaction_ref, status, result, completed_at, request_hash)
  VALUES (v_idem_key, v_tx_ref, 'completed', v_result, now(), v_request)
  ON CONFLICT (key) DO UPDATE
    SET status = 'completed', result = EXCLUDED.result,
        completed_at = EXCLUDED.completed_at, request_hash = EXCLUDED.request_hash;

  RETURN v_result;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.post_double_entry(JSONB, JSONB, NUMERIC) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.post_double_entry(JSONB, JSONB, NUMERIC) TO service_role;

-- ── 4. verify_ledger_chain ───────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.verify_ledger_chain(p_chain_scope TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_scope    TEXT := COALESCE(NULLIF(trim(p_chain_scope), ''), 'global');
  v_genesis  TEXT := public.ledger_genesis_hash();
  v_prev     TEXT := public.ledger_genesis_hash();
  v_row      public.ledger_entries%ROWTYPE;
  v_expected TEXT;
  v_actual   TEXT;
  v_reason   TEXT;
  v_checked  BIGINT := 0;
  v_skipped  BIGINT;
  v_head     public.ledger_chain_heads%ROWTYPE;
  v_ref      TEXT;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'verify_ledger_chain is service_role only';
  END IF;

  -- Read the head first and check only up to it. Payments posted while this runs
  -- are left for the next check, so nothing has to be locked.
  SELECT * INTO v_head FROM public.ledger_chain_heads WHERE chain_scope = v_scope;

  SELECT count(*) INTO v_skipped FROM public.ledger_entries
  WHERE (p_chain_scope IS NULL OR chain_scope = v_scope)
    AND (chain_index IS NULL OR entry_hash IS NULL);

  FOR v_row IN
    SELECT * FROM public.ledger_entries
    WHERE chain_scope = v_scope AND chain_index <= COALESCE(v_head.last_chain_index, 0)
    ORDER BY chain_index, created_at, id
  LOOP
    v_expected := NULL; v_actual := NULL; v_reason := NULL;

    IF v_row.chain_index <> v_checked + 1 THEN
      v_reason := 'chain_index_gap';
      v_expected := (v_checked + 1)::TEXT; v_actual := v_row.chain_index::TEXT;
    ELSIF COALESCE(v_row.previous_hash, v_genesis) <> v_prev THEN
      v_reason := 'previous_hash_mismatch';
      v_expected := v_prev; v_actual := v_row.previous_hash;
    ELSE
      v_actual := v_row.entry_hash;
      IF v_row.hash_version = 2 THEN
        v_expected := public.compute_ledger_entry_hash_v2(v_row);
      ELSE
        v_expected := public.compute_ledger_entry_hash(
          v_row.transaction_ref, v_row.entry_type, v_row.amount,
          v_row.balance_before, v_row.balance_after, v_row.account_phone,
          v_row.account_id, v_row.idempotency_key, v_prev);
        -- v1 hashed the caller's text, which had no padded zeros.
        IF v_actual IS DISTINCT FROM v_expected
           AND v_actual = public.compute_ledger_entry_hash(
             v_row.transaction_ref, v_row.entry_type, trim_scale(v_row.amount),
             trim_scale(v_row.balance_before), trim_scale(v_row.balance_after),
             v_row.account_phone, v_row.account_id, v_row.idempotency_key, v_prev) THEN
          v_expected := v_actual;
        END IF;
      END IF;
      IF v_actual IS DISTINCT FROM v_expected THEN
        v_reason := 'entry_hash_mismatch';
      ELSIF v_row.hash_version = 2 AND v_row.balance_after <> v_row.balance_before
            + (CASE v_row.entry_type WHEN 'credit' THEN v_row.amount ELSE -v_row.amount END) THEN
        v_reason := 'balance_arithmetic';
      END IF;
    END IF;

    IF v_reason IS NOT NULL THEN
      RETURN jsonb_build_object('ok', false, 'broken_at_entry_id', v_row.id,
        'reason', v_reason, 'expected_hash', v_expected, 'actual_hash', v_actual,
        'checked_count', v_checked, 'skipped_legacy_count', v_skipped, 'chain_scope', v_scope);
    END IF;
    v_checked := v_checked + 1;
    v_prev    := v_row.entry_hash;
  END LOOP;

  IF COALESCE(v_head.last_chain_index, 0) <> v_checked
     OR COALESCE(v_head.last_entry_hash, v_genesis) <> v_prev
     -- One statement, one snapshot: no row may sit beyond the current head.
     OR EXISTS (SELECT 1 FROM public.ledger_entries e
                WHERE e.chain_scope = v_scope AND e.chain_index > COALESCE((
                  SELECT h.last_chain_index FROM public.ledger_chain_heads h
                  WHERE h.chain_scope = v_scope), 0)) THEN
    RETURN jsonb_build_object('ok', false, 'broken_at_entry_id', NULL,
      'reason', 'chain_head_mismatch', 'expected_hash', v_head.last_entry_hash,
      'actual_hash', v_prev, 'expected_index', v_head.last_chain_index,
      'checked_count', v_checked, 'skipped_legacy_count', v_skipped, 'chain_scope', v_scope);
  END IF;

  SELECT transaction_ref INTO v_ref FROM public.ledger_entries
  WHERE chain_scope = v_scope AND hash_version = 2 AND chain_index <= v_checked
  GROUP BY transaction_ref
  HAVING count(*) <> 2
      OR sum(CASE entry_type WHEN 'debit' THEN amount ELSE -amount END) <> 0
  LIMIT 1;
  IF v_ref IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'broken_at_entry_id', NULL,
      'reason', 'unbalanced_transaction', 'transaction_ref', v_ref,
      'checked_count', v_checked, 'skipped_legacy_count', v_skipped, 'chain_scope', v_scope);
  END IF;

  RETURN jsonb_build_object('ok', true, 'broken_at_entry_id', NULL,
    'expected_hash', NULL, 'actual_hash', NULL, 'checked_count', v_checked,
    'skipped_legacy_count', v_skipped, 'chain_scope', v_scope,
    -- Save these two OUTSIDE this database. See verify_ledger_checkpoint.
    'head_index', v_checked, 'head_hash', v_prev);
END;
$$;

REVOKE ALL ON FUNCTION public.verify_ledger_chain(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_ledger_chain(TEXT) TO service_role;

-- A database owner can rewrite rows AND recompute every hash. Only a head saved
-- somewhere they cannot edit exposes that, so compare against a saved one.
CREATE OR REPLACE FUNCTION public.verify_ledger_checkpoint(p_index BIGINT, p_hash TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'verify_ledger_checkpoint is service_role only';
  END IF;
  RETURN EXISTS (SELECT 1 FROM public.ledger_entries
    WHERE chain_scope = 'global' AND chain_index = p_index AND entry_hash = p_hash);
END;
$$;

REVOKE ALL ON FUNCTION public.verify_ledger_checkpoint(BIGINT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_ledger_checkpoint(BIGINT, TEXT) TO service_role;

-- ── 5. Append-only: cover TRUNCATE and hash_version ──────────────────────────

CREATE OR REPLACE FUNCTION public.prevent_ledger_entry_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP <> 'UPDATE' THEN
    RAISE EXCEPTION 'ledger_entries is append-only; % is not permitted', TG_OP;
  END IF;
  IF NEW IS DISTINCT FROM OLD THEN
    RAISE EXCEPTION 'ledger_entries is append-only; UPDATE is not permitted';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_ledger_entries_no_truncate ON public.ledger_entries;
CREATE TRIGGER trg_ledger_entries_no_truncate
  BEFORE TRUNCATE ON public.ledger_entries
  FOR EACH STATEMENT EXECUTE FUNCTION public.prevent_ledger_entry_mutation();

-- post_double_entry runs as its owner, so nothing else needs direct writes.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.ledger_entries FROM anon, authenticated, service_role;

-- ── 6. Remove the pre-chain overload ─────────────────────────────────────────
-- 20260512000200 added the 3-argument version beside this one instead of
-- replacing it, leaving a second write path that never touches the hash chain.
DROP FUNCTION IF EXISTS public.post_double_entry(JSONB, JSONB);
