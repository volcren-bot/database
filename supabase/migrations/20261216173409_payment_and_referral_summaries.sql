SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION payments.payment_summary()
  RETURNS TABLE (
    month    date,
    payments bigint,
    payers   bigint,
    amount   bigint,
    bonus    bigint
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  SELECT m.month, count(*), count(DISTINCT m.user_id), COALESCE(sum(m.amount), 0)::bigint, COALESCE(sum(m.bonus), 0)::bigint
  FROM (
    SELECT date_trunc('month', p.paid_at AT TIME ZONE 'UTC')::date AS month, p.user_id, p.amount, p.bonus
    FROM payments.payments p
    WHERE p.status = 'paid'::payments.payment_status
  ) m
  GROUP BY GROUPING SETS ((m.month), ());
$function$;

CREATE OR REPLACE FUNCTION payments.referral_summary()
  RETURNS TABLE (
    referrer  uuid,
    referrers bigint,
    invited   bigint,
    eligible  bigint,
    qualified bigint,
    gifts     bigint,
    payers    bigint,
    paid      bigint,
    earned    bigint
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  SELECT r.referrer, count(DISTINCT r.referrer), count(*), count(*) FILTER (WHERE r.eligible),
         count(*) FILTER (WHERE cardinality(r.runtime_scripts) > 0 OR r.topped_up),
         count(r.gift_at), count(p.paid), COALESCE(sum(p.paid), 0)::bigint, COALESCE(sum(r.earned), 0)::bigint
  FROM payments.referrals r
  LEFT JOIN (
    SELECT t.user_id, sum(t.amount) AS paid
    FROM payments.payments t
    WHERE t.status = 'paid'::payments.payment_status
    GROUP BY t.user_id
  ) p ON p.user_id = r.invitee
  GROUP BY GROUPING SETS ((r.referrer), ());
$function$;

REVOKE ALL ON FUNCTION "payments"."payment_summary"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "payments"."payment_summary"() TO "postgres", "service_role";

REVOKE ALL ON FUNCTION "payments"."referral_summary"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "payments"."referral_summary"() TO "postgres", "service_role";
