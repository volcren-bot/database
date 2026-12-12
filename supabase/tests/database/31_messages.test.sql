BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(15);

CREATE FUNCTION pg_temp.signup(p_id uuid, p_name text, p_role profiles.roles DEFAULT 'user') RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data)
  VALUES (p_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_name || '@example.com',
          '{"provider":"discord"}', jsonb_build_object('full_name', p_name));
  UPDATE profiles.profiles SET role = p_role WHERE id = p_id;
END;
$$;

CREATE FUNCTION pg_temp.act_as(p_id uuid) RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', p_id, 'role', 'authenticated')::text, true);
END;
$$;

SELECT pg_temp.signup('00000000-0000-0000-0000-000000000001', 'admin', 'administrator');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000002', 'mod', 'moderator');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000003', 'user');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000004', 'other');

SELECT lives_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', '  Welcome  ', '  Thanks for testing.  ', 0)$$,
  'an administrator can send a message without credits');

SELECT is((SELECT microcredits FROM payments.accounts WHERE user_id = '00000000-0000-0000-0000-000000000003'), 0::bigint,
  'a message without credits leaves the balance alone');

SELECT is((SELECT count(*) FROM payments.credits_ledger WHERE user_id = '00000000-0000-0000-0000-000000000003'), 0::bigint,
  'a message without credits writes no ledger row');

SELECT lives_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', 'Sorry', 'Here is something for the outage.', 2000000)$$,
  'an administrator can send a message with credits');

SELECT results_eq(
  $$SELECT microcredits, bonus_microcredits FROM payments.accounts WHERE user_id = '00000000-0000-0000-0000-000000000003'$$,
  $$VALUES (2000000::bigint, 2000000::bigint)$$,
  'the credits land in the balance as bonus');

SELECT results_eq(
  $$SELECT kind::text, amount, bonus, granted_by, note FROM payments.credits_ledger WHERE user_id = '00000000-0000-0000-0000-000000000003'$$,
  $$SELECT 'adjustment', 2000000::bigint, 2000000::bigint, '00000000-0000-0000-0000-000000000001'::uuid, 'message ' || max(id) || ': Sorry' FROM info.messages$$,
  'the ledger names the administrator and the message');

SELECT results_eq(
  $$SELECT title, body FROM info.messages WHERE microcredits = 0$$,
  $$VALUES ('Welcome', 'Thanks for testing.')$$,
  'title and body are trimmed');

SELECT throws_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000003', 'Hi', 'Hello', 0)$$,
  '42501', 'only administrators can send messages', 'a moderator cannot send messages');
SELECT throws_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', 'Hi', 'Hello', -1)$$,
  '22023', NULL, 'a message cannot take credits');
SELECT throws_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', '  ', 'Hello', 0)$$,
  '23514', NULL, 'a message needs a title');

SET LOCAL ROLE authenticated;
SELECT pg_temp.act_as('00000000-0000-0000-0000-000000000004');
SELECT is((SELECT count(*) FROM info.messages), 0::bigint, 'nobody sees another user''s messages');
SELECT is(info.read_messages(9223372036854775807), 0, 'nobody marks another user''s messages read');

SELECT pg_temp.act_as('00000000-0000-0000-0000-000000000003');
SELECT is(info.read_messages((SELECT min(id) FROM info.messages)), 1, 'reading stops at the newest message the inbox showed');
SELECT results_eq(
  $$SELECT title, read_at IS NOT NULL FROM info.messages ORDER BY id$$,
  $$VALUES ('Welcome', true), ('Sorry', false)$$,
  'the owner reads their messages and which are read');

SELECT throws_ok($$SELECT sent_by FROM info.messages$$, '42501', NULL, 'the sender stays hidden');

SELECT * FROM finish();
ROLLBACK;
