BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(9);

CREATE FUNCTION pg_temp.paid(p_user uuid, p_ref text, p_amount bigint, p_bonus bigint, p_at timestamptz) RETURNS void LANGUAGE sql AS $$
  INSERT INTO payments.payments (user_id, provider, provider_id, status, microcredits, bonus, amount, paid_at)
  VALUES (p_user, 'bitcart', p_ref, 'paid', p_amount * 10000 + p_bonus, p_bonus, p_amount, p_at);
$$;

CREATE FUNCTION pg_temp.referred(p_referrer uuid, p_invitee uuid, p_eligible boolean, p_scripts integer, p_topped_up boolean, p_earned bigint, p_gift boolean) RETURNS void LANGUAGE sql AS $$
  INSERT INTO payments.referrals (referrer, invitee, discord_hash, eligible, runtime_scripts, topped_up, earned, gift_at)
  VALUES (p_referrer, p_invitee, p_invitee::text::bytea, p_eligible, array_fill(gen_random_uuid(), ARRAY[p_scripts]), p_topped_up, p_earned,
          CASE WHEN p_gift THEN now() END);
$$;

SET LOCAL ROLE service_role;
SELECT results_eq($$SELECT * FROM payments.payment_summary()$$, $$VALUES (NULL::date, 0::bigint, 0::bigint, 0::bigint, 0::bigint)$$,
  'with no payments the total is zero');
SELECT results_eq($$SELECT * FROM payments.referral_summary()$$,
  $$VALUES (NULL::uuid, 0::bigint, 0::bigint, 0::bigint, 0::bigint, 0::bigint, 0::bigint, 0::bigint, 0::bigint)$$,
  'with no referrals the total is zero');
RESET ROLE;

SELECT pg_temp.paid('00000000-0000-0000-0000-000000000003', 'a', 1000, 5000, '2026-10-31 23:30+00');
SELECT pg_temp.paid('00000000-0000-0000-0000-000000000003', 'b', 2000, 0, '2026-11-01 00:30+00');
SELECT pg_temp.paid('00000000-0000-0000-0000-000000000004', 'c', 500, 0, '2026-11-15 12:00+00');
INSERT INTO payments.payments (user_id, provider, provider_id, status, microcredits, amount)
VALUES ('00000000-0000-0000-0000-000000000005', 'bitcart', 'd', 'pending', 90000000, 9000),
       ('00000000-0000-0000-0000-000000000005', 'bitcart', 'e', 'expired', 90000000, 9000);

SELECT pg_temp.referred('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', true, 2, true, 1500000, true);
SELECT pg_temp.referred('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000005', true, 0, false, 0, true);
SELECT pg_temp.referred('00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000004', false, 0, false, 0, false);

SET LOCAL TIME ZONE 'Asia/Tokyo';
SET LOCAL ROLE service_role;
SELECT results_eq($$SELECT * FROM payments.payment_summary() WHERE month IS NULL$$,
  $$VALUES (NULL::date, 3::bigint, 2::bigint, 3500::bigint, 5000::bigint)$$, 'the total counts each payer once and only settled payments');
SELECT results_eq($$SELECT * FROM payments.payment_summary() WHERE month IS NOT NULL ORDER BY month$$,
  $$VALUES ('2026-10-01'::date, 1::bigint, 1::bigint, 1000::bigint, 5000::bigint),
           ('2026-11-01'::date, 2::bigint, 2::bigint, 2500::bigint, 0::bigint)$$, 'months are split in UTC by when a payment settled');
SELECT results_eq($$SELECT * FROM payments.referral_summary() WHERE referrer IS NULL$$,
  $$VALUES (NULL::uuid, 2::bigint, 3::bigint, 2::bigint, 1::bigint, 2::bigint, 2::bigint, 3500::bigint, 1500000::bigint)$$,
  'the referral total covers every referrer, and a payer''s several payments count as one invitee');
SELECT results_eq($$SELECT * FROM payments.referral_summary() WHERE referrer IS NOT NULL ORDER BY referrer$$,
  $$VALUES ('00000000-0000-0000-0000-000000000001'::uuid, 1::bigint, 2::bigint, 2::bigint, 1::bigint, 2::bigint, 1::bigint, 3000::bigint, 1500000::bigint),
           ('00000000-0000-0000-0000-000000000002'::uuid, 1::bigint, 1::bigint, 0::bigint, 0::bigint, 0::bigint, 1::bigint, 500::bigint, 0::bigint)$$,
  'each referrer has their own row');
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT * FROM payments.payment_summary()$$, '42501', NULL, 'clients cannot read the payment summary');
SELECT throws_ok($$SELECT * FROM payments.referral_summary()$$, '42501', NULL, 'clients cannot read the referral summary');
RESET ROLE;

SELECT ok(NOT has_function_privilege('anon', 'payments.payment_summary()', 'EXECUTE') AND NOT has_function_privilege('anon', 'payments.referral_summary()', 'EXECUTE'),
  'nor can visitors');

SELECT * FROM finish();
ROLLBACK;
