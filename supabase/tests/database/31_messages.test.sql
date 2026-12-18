BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(43);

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
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000005', 'admin2', 'administrator');

SELECT lives_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', '  Welcome  ', '  Thanks for testing.  ', 0, false)$$,
  'an administrator can send a message without credits');

SELECT is((SELECT microcredits FROM payments.accounts WHERE user_id = '00000000-0000-0000-0000-000000000003'), 0::bigint,
  'a message without credits leaves the balance alone');

SELECT is((SELECT count(*) FROM payments.credits_ledger WHERE user_id = '00000000-0000-0000-0000-000000000003'), 0::bigint,
  'a message without credits writes no ledger row');

SELECT lives_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', 'Sorry', 'Here is something for the outage.', 2000000, false)$$,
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

SELECT throws_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000003', 'Hi', 'Hello', 0, false)$$,
  '42501', 'only administrators can send messages', 'a moderator cannot send messages');
SELECT throws_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', 'Hi', 'Hello', -1, false)$$,
  '22023', NULL, 'a message cannot take credits');
SELECT throws_ok($$SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', '  ', 'Hello', 0, false)$$,
  '23514', NULL, 'a message needs a title');

SET LOCAL ROLE authenticated;
SELECT pg_temp.act_as('00000000-0000-0000-0000-000000000004');
SELECT is((SELECT count(*) FROM info.messages), 0::bigint, 'nobody sees another user''s messages');
SELECT is(info.read_messages(9223372036854775807), 0, 'nobody marks another user''s messages read');

SELECT pg_temp.act_as('00000000-0000-0000-0000-000000000003');
SELECT is(info.read_messages((SELECT min(activity) FROM info.messages)), 1, 'reading stops at the newest message the inbox showed');
SELECT results_eq(
  $$SELECT title, read_at IS NOT NULL FROM info.messages ORDER BY id$$,
  $$VALUES ('Welcome', true), ('Sorry', false)$$,
  'the owner reads their messages and which are read');

SELECT throws_ok($$SELECT sent_by FROM info.messages$$, '42501', NULL, 'the sender stays hidden');

RESET ROLE;
SELECT info.send_message('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', 'Question', 'How is the loader working for you?', 0, true);
CREATE TEMP TABLE ids AS SELECT
  (SELECT id FROM info.messages WHERE title = 'Question') AS question,
  (SELECT id FROM info.messages WHERE title = 'Welcome') AS welcome;
GRANT SELECT ON ids TO authenticated;

SET LOCAL ROLE authenticated;
SELECT pg_temp.act_as('00000000-0000-0000-0000-000000000003');
SELECT is((SELECT conversation FROM info.messages WHERE id = (SELECT question FROM ids)), true, 'the owner sees that the message takes replies');
SELECT throws_ok($$SELECT info.reply_message((SELECT welcome FROM ids), 'Thanks')$$, 'P0002', NULL, 'a message without Conversation takes no reply');
SELECT throws_ok($$SELECT info.reply_message((SELECT question FROM ids), '   ')$$, '23514', NULL, 'a reply needs text');
SELECT lives_ok($$SELECT info.reply_message((SELECT question FROM ids), '  Works well.  ')$$, 'the owner replies to a conversation');
SELECT results_eq(
  $$SELECT from_team, body FROM info.message_replies$$,
  $$VALUES (false, 'Works well.')$$,
  'the owner reads the trimmed reply');
SELECT throws_ok($$SELECT author_id FROM info.message_replies$$, '42501', NULL, 'reply authors stay hidden');
SELECT is((SELECT read_at IS NOT NULL FROM info.messages WHERE id = (SELECT question FROM ids)) IS NOT TRUE, true, 'the owner''s own reply changes nothing on their side');

SELECT pg_temp.act_as('00000000-0000-0000-0000-000000000004');
SELECT throws_ok($$SELECT info.reply_message((SELECT question FROM ids), 'Hijack')$$, 'P0002', NULL, 'nobody replies to another user''s conversation');
SELECT is((SELECT count(*) FROM info.message_replies), 0::bigint, 'nobody reads another user''s replies');

RESET ROLE;
SELECT is((SELECT sender_unread FROM info.messages WHERE id = (SELECT question FROM ids)), (SELECT max(id) FROM info.message_replies), 'the reply is unread for the sender');
SELECT is(info.read_replies('00000000-0000-0000-0000-000000000005', (SELECT question FROM ids), 9223372036854775807), false, 'another administrator doesn''t clear the sender''s mark');
SELECT is(info.read_replies('00000000-0000-0000-0000-000000000001', (SELECT question FROM ids), (SELECT max(id) FROM info.message_replies) - 1), false, 'a reply newer than the ones shown stays unread');
SELECT is(info.read_replies('00000000-0000-0000-0000-000000000001', (SELECT question FROM ids), (SELECT max(id) FROM info.message_replies)), true, 'the sender reads the replies');
SELECT is((SELECT sender_unread FROM info.messages WHERE id = (SELECT question FROM ids)), NULL, 'reading clears the sender''s mark');

SELECT throws_ok($$SELECT info.answer_message('00000000-0000-0000-0000-000000000002', (SELECT question FROM ids), 'Hi')$$, '42501', NULL, 'a moderator cannot answer');
SELECT throws_ok($$SELECT info.answer_message('00000000-0000-0000-0000-000000000001', (SELECT welcome FROM ids), 'Hi')$$, 'P0002', NULL, 'only conversations are answered');

UPDATE info.messages SET read_at = now() WHERE id = (SELECT question FROM ids);
CREATE TEMP TABLE seen AS SELECT activity FROM info.messages WHERE id = (SELECT question FROM ids);
GRANT SELECT ON seen TO authenticated;
SELECT lives_ok($$SELECT info.answer_message('00000000-0000-0000-0000-000000000005', (SELECT question FROM ids), 'Glad to hear it.')$$, 'any administrator answers');
SELECT results_eq(
  $$SELECT read_at IS NULL, activity > (SELECT activity FROM seen), sender_unread IS NULL FROM info.messages WHERE id = (SELECT question FROM ids)$$,
  $$VALUES (true, true, true)$$,
  'an answer makes the conversation unread for the user again, and not for the sender');

SET LOCAL ROLE authenticated;
SELECT pg_temp.act_as('00000000-0000-0000-0000-000000000003');
SELECT info.read_messages((SELECT activity FROM seen));
SELECT is((SELECT read_at FROM info.messages WHERE id = (SELECT question FROM ids)), NULL, 'an answer newer than the inbox showed stays unread');
SELECT is(info.read_messages((SELECT max(activity) FROM info.messages)), 1, 'reading up to the newest activity reads the answer');

RESET ROLE;
SELECT throws_ok($$SELECT info.close_conversation('00000000-0000-0000-0000-000000000001', (SELECT welcome FROM ids), true)$$, 'P0002', NULL, 'only conversations close');
SELECT lives_ok($$SELECT info.close_conversation('00000000-0000-0000-0000-000000000001', (SELECT question FROM ids), true)$$, 'an administrator closes a conversation');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT info.reply_message((SELECT question FROM ids), 'One more thing')$$, '55000', 'this conversation is closed', 'a closed conversation takes no reply');
RESET ROLE;
SELECT lives_ok($$SELECT info.close_conversation('00000000-0000-0000-0000-000000000001', (SELECT question FROM ids), false)$$, 'an administrator reopens it');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT info.reply_message((SELECT question FROM ids), 'One more thing')$$, 'a reopened conversation takes replies');

DO $$
BEGIN
  FOR i IN 1..28 LOOP
    PERFORM info.reply_message((SELECT question FROM ids), 'Reply ' || i);
  END LOOP;
END;
$$;
SELECT throws_ok($$SELECT info.reply_message((SELECT question FROM ids), 'Too fast')$$, '54000', 'too many replies', 'a user sends at most 30 replies in 10 minutes');

RESET ROLE;
UPDATE info.message_replies SET created_at = now() - interval '1 hour';
INSERT INTO info.message_replies (message_id, author_id, from_team, body)
SELECT (SELECT question FROM ids), '00000000-0000-0000-0000-000000000001', true, 'Filler ' || i FROM generate_series(1, 200 - (SELECT count(*) FROM info.message_replies)) i;
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT info.reply_message((SELECT question FROM ids), 'Still there?')$$, '54000', 'this conversation is full', 'a conversation holds at most 200 replies');

RESET ROLE;
UPDATE profiles.profiles SET banned_at = now() WHERE id = '00000000-0000-0000-0000-000000000003';
DELETE FROM info.message_replies WHERE body LIKE 'Filler%';
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT info.reply_message((SELECT question FROM ids), 'Let me back')$$, '42501', NULL, 'a banned user cannot reply');

SELECT * FROM finish();
ROLLBACK;
