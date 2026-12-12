SET local check_function_bodies = off;

ALTER TABLE "payments"."sessions"
  ADD COLUMN "charged" bigint NOT NULL DEFAULT 0;

ALTER TABLE "payments"."sessions"
  ADD COLUMN "bonus_charged" bigint NOT NULL DEFAULT 0;

CREATE OR REPLACE FUNCTION payments.charge_session (
  p_session uuid,
  p_minutes integer
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_session payments.sessions;
  v_account payments.accounts;
  v_accrued bigint;
  v_fee_due bigint;
  v_cost bigint;
  v_total bigint;
  v_charged bigint;
  v_fee_paid bigint;
  v_bonus bigint;
  v_share_accrued bigint;
  v_share bigint;
  v_lost bigint;
BEGIN
  SELECT * INTO v_session FROM payments.sessions WHERE id = p_session;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'session % not found', p_session;
  END IF;

  IF p_minutes <= 0 THEN
    RETURN 0;
  END IF;

  -- the fee accrues at the rank the session holds now, and a microcredit is charged for every month's worth of microcredit-minutes
  v_accrued := v_session.fee_accrued + payments.session_fee(v_session.user_id, payments.session_rank(p_session)) * p_minutes;
  v_fee_due := v_accrued / payments.minutes_per_month();
  UPDATE payments.sessions SET fee_accrued = v_accrued % payments.minutes_per_month() WHERE id = p_session;

  v_cost := ((v_session.charged_minutes + p_minutes) * v_session.price + 59) / 60 - (v_session.charged_minutes * v_session.price + 59) / 60;
  UPDATE payments.sessions SET charged_minutes = charged_minutes + p_minutes WHERE id = p_session;
  v_total := v_cost + v_fee_due;

  IF v_total = 0 THEN
    RETURN 0;
  END IF;

  -- lock the account so concurrent sessions can't both spend the same microcredits
  SELECT * INTO v_account FROM payments.accounts WHERE user_id = v_session.user_id FOR UPDATE;

  -- a deleted user can't pay: the whole cost is unpaid
  IF NOT FOUND THEN
    UPDATE payments.sessions SET unpaid = unpaid + v_total WHERE id = p_session;
    RETURN 0;
  END IF;

  v_charged := LEAST(v_total, v_account.microcredits);

  IF v_charged < v_total THEN
    UPDATE payments.sessions SET unpaid = unpaid + (v_total - v_charged) WHERE id = p_session;
  END IF;

  IF v_charged = 0 THEN
    RETURN 0;
  END IF;

  -- the script is paid first, the fee with what is left; bonus microcredits pay their share of the balance
  v_fee_paid := GREATEST(v_charged - v_cost, 0);
  v_bonus := v_charged * v_account.bonus_microcredits / v_account.microcredits;

  PERFORM payments.post_credits(v_session.user_id, 'usage', -v_charged, NULL, v_session.script_id, p_minutes, NULL, p_session, NULL, -v_bonus, v_fee_paid);

  UPDATE payments.sessions
  SET charged = charged + v_charged, bonus_charged = bonus_charged + v_bonus, fee_charged = fee_charged + v_fee_paid
  WHERE id = p_session;

  -- the author's share is of the script's part only, with fractions of a microcredit carried; the part paid with bonus microcredits is lost
  v_share_accrued := v_session.share_accrued + (v_charged - v_fee_paid) * (10000 - (SELECT platform_fee_bps FROM payments.config));
  v_share := v_share_accrued / 10000;
  UPDATE payments.sessions SET share_accrued = v_share_accrued % 10000 WHERE id = p_session;
  v_lost := v_share * v_bonus / v_charged;

  -- a deleted author has no account: the platform keeps the share
  IF v_share > 0 AND EXISTS (SELECT 1 FROM payments.accounts WHERE user_id = v_session.author_id) THEN
    PERFORM payments.post_earnings(v_session.author_id, 'sale', v_share - v_lost, v_session.script_id, p_minutes, NULL, p_session, v_lost);
  END IF;

  RETURN v_charged;
END;
$function$;

ALTER TABLE "payments"."sessions"
  ADD CONSTRAINT "sessions_charged_check" CHECK (((charged >= 0) AND (bonus_charged >= 0) AND (bonus_charged <= charged)));

CREATE INDEX credits_ledger_unsessioned_idx ON payments.credits_ledger USING btree (user_id, created_at DESC)
  WHERE (session_id IS NULL);

COMMENT ON TABLE "payments"."sessions" IS 'Usage sessions, in microcredits. price is microcredits per hour, fixed when the session starts (0 for free scripts and for the author and tester+); after n charged minutes the script has cost ceil(price x n / 60). unpaid is the part of a charge the balance could not cover. fee_accrued is the extra-session fee owed in microcredit-minutes (a microcredit is charged per 43200), fee_charged the fee microcredits charged so far. charged_minutes counts the minutes billed so far. charged is the microcredits taken from the balance so far, fee included, and bonus_charged the bonus part of it: the sums of the session''s credits_ledger rows, kept here so the balance history shows a session as one line. share_accrued is the author''s share not yet paid, in 1/10000 microcredits: a whole microcredit is paid once it adds up.';

UPDATE "payments"."sessions" s
SET "charged" = l."charged", "bonus_charged" = l."bonus_charged"
FROM (
  SELECT "session_id", -sum("amount") AS "charged", -sum("bonus") AS "bonus_charged"
  FROM "payments"."credits_ledger"
  WHERE "session_id" IS NOT NULL
  GROUP BY "session_id"
) l
WHERE s."id" = l."session_id";
