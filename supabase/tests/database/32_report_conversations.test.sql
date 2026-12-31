BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(53);

CREATE FUNCTION pg_temp.signup(p_id uuid, p_name text, p_role profiles.roles DEFAULT 'user') RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data)
  VALUES (p_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_name || '@example.com',
          '{"provider":"discord"}', jsonb_build_object('full_name', p_name));
  UPDATE profiles.profiles SET role = p_role WHERE id = p_id;
END;
$$;

CREATE FUNCTION pg_temp.act(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', p_id, 'role', 'authenticated')::text, true);
END;
$$;

CREATE FUNCTION pg_temp.service() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '', true);
END;
$$;

CREATE FUNCTION pg_temp.make_script(p_id uuid, p_author uuid) RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.act(p_author);
  INSERT INTO scripts.scripts (id, title, description, content, published) VALUES (p_id, 'S ' || p_id, 'd', 'c', true);
  UPDATE scripts.metadata SET stage = 'stable', type = 'free', price = 0 WHERE id = p_id;
  INSERT INTO scripts.versions (id, files) VALUES (p_id, ARRAY['main.luau']);
  INSERT INTO storage.objects (bucket_id, name) VALUES ('scripts', p_id || '/000000001/main.luau');
  INSERT INTO scripts.version_keys (id, revision, key) VALUES (p_id, 1, decode(repeat('ab', 32), 'hex'));
  PERFORM scripts.register_injector('test', 1);
  PERFORM scripts.record_check(p_id, 1, 'test', NULL);
  SET LOCAL ROLE authenticated;
  PERFORM scripts.publish_version(p_id, 1);
  PERFORM pg_temp.service();
END;
$$;

SELECT pg_temp.signup('00000000-0000-0000-0000-000000000001', 'author', 'scripter');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000002', 'tester', 'tester');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000003', 'assignee', 'tester');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000004', 'runner');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000005', 'stranger');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000006', 'admin', 'administrator');
SELECT pg_temp.make_script('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001');

CREATE TEMP TABLE s (id uuid);
CREATE TEMP TABLE r (name text PRIMARY KEY, id uuid);
GRANT SELECT ON r TO authenticated;
INSERT INTO s SELECT session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001');

CREATE FUNCTION pg_temp.unread(p_report text) RETURNS text[] LANGUAGE sql AS $$
  SELECT COALESCE(array_agg(p.username ORDER BY p.username), '{}')
  FROM feedback.report_unread n JOIN profiles.profiles p ON p.id = n.user_id
  WHERE n.report_id = (SELECT id FROM r WHERE name = p_report);
$$;

CREATE FUNCTION pg_temp.send(p_description text, p_log text DEFAULT NULL) RETURNS uuid LANGUAGE sql AS $$
  SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s), 'bug', 'script', p_description, p_log, NULL, NULL, NULL, NULL);
$$;

INSERT INTO r SELECT 'run', pg_temp.send('wrong tree');
SELECT is(pg_temp.unread('run'), ARRAY['author'], 'a new script report is unread for the script''s author only');
INSERT INTO r SELECT 'client', feedback.file_report('00000000-0000-0000-0000-000000000004', 'bug', 'client', 'crashes', NULL, NULL, NULL, NULL, NULL);
SELECT is(pg_temp.unread('client'), ARRAY['admin'], 'a new client report is unread for administrators');
INSERT INTO r SELECT 'own', feedback.file_report('00000000-0000-0000-0000-000000000006', 'feature', 'website', 'dark mode', NULL, NULL, NULL, NULL, NULL);
SELECT is(pg_temp.unread('own'), '{}', 'nobody is told about their own report');

SELECT is((SELECT (bug_answered, feature_answered) FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004')), ((false, false)), 'a report starts unanswered');
SELECT is(pg_temp.send('wrong rock'), (SELECT id FROM r WHERE name = 'run'), 'sending again updates the report');
SELECT is((SELECT description FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'run')), 'wrong rock', 'and replaces the description');
SELECT is((SELECT count(*) FROM feedback.report_messages), 0::bigint, 'without writing in the thread');

SELECT pg_temp.act('00000000-0000-0000-0000-000000000005');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'run'), 'hi')$$, 'P0002', 'report not found', 'a stranger cannot reply');
SELECT is((SELECT count(*) FROM feedback.list_messages((SELECT id FROM r WHERE name = 'run'))), 0::bigint, 'nor read the thread');
SELECT throws_ok($$SELECT * FROM feedback.report_messages$$, '42501', NULL, 'and nobody reads the table directly');
SELECT throws_ok($$INSERT INTO feedback.report_unread VALUES ('00000000-0000-0000-0000-000000000004', (SELECT id FROM r WHERE name = 'run'), 0)$$, '42501', NULL, 'or marks a report unread');
SELECT pg_temp.service();
SET LOCAL ROLE anon;
SELECT throws_ok($$SELECT feedback.post_message('10000000-0000-0000-0000-000000000001', 'hi')$$, '42501', NULL, 'anonymous visitors cannot reply');
SELECT throws_ok($$SELECT * FROM feedback.list_messages('10000000-0000-0000-0000-000000000001')$$, '42501', NULL, 'or read');
SELECT throws_ok($$SELECT * FROM feedback.report_unread$$, '42501', NULL, 'or see unread marks');
SELECT pg_temp.service();

SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'run'), E'  ')$$, '23514', 'write a message', 'a reply needs text');
SELECT throws_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'run'), repeat('x', 2001))$$, '23514', NULL, 'of at most 2000 characters');
SELECT lives_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'run'), '  which world?  ')$$, 'a tester replies');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), ARRAY['author', 'runner'], 'which tells the reporter and the author, not other testers');
SELECT is((SELECT bug_answered FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004')), true, 'recent_sessions says the report has replies');

SELECT pg_temp.act('00000000-0000-0000-0000-000000000004');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM feedback.report_unread), 1::bigint, 'the reporter sees their own mark only');
SELECT results_eq($$SELECT username, by_script_author, body, status::text FROM feedback.list_messages((SELECT id FROM r WHERE name = 'run'))$$,
  $$VALUES ('tester', false, 'which world?', NULL::text)$$, 'and reads the trimmed reply');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_unread => true)), 1::bigint, 'list_reports filters by unread');
SELECT is((SELECT count(*) FROM feedback.list_reports() WHERE unread_message IS NULL), 1::bigint, 'and says which are read');
DELETE FROM feedback.report_unread WHERE report_id = (SELECT id FROM r WHERE name = 'run') AND message_id <= 0;
SELECT is((SELECT count(*) FROM feedback.report_unread), 1::bigint, 'reading up to an older message keeps the mark');
DELETE FROM feedback.report_unread WHERE report_id = (SELECT id FROM r WHERE name = 'run')
  AND message_id <= (SELECT max(id) FROM feedback.list_messages((SELECT id FROM r WHERE name = 'run')));
SELECT is((SELECT count(*) FROM feedback.report_unread), 0::bigint, 'reading up to the newest clears it');
SELECT lives_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'run'), 'world 301')$$, 'the reporter answers');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), ARRAY['author', 'tester'], 'which tells the tester who wrote before');

SELECT is(pg_temp.send('wrong rock', 'new log'), (SELECT id FROM r WHERE name = 'run'), 'the run can still be reported again');
SELECT is((SELECT count(*) FROM feedback.report_messages), 2::bigint, 'the same description adds nothing');
SELECT is(pg_temp.send('  now it stands still  ', 'newest log'), (SELECT id FROM r WHERE name = 'run'), 'nor does a new one make another report');
SELECT is((SELECT (description, log) FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'run')), (('wrong rock'::text, 'newest log'::text)), 'the description stays and the log is replaced');
SELECT results_eq($$SELECT author_id, body FROM feedback.report_messages ORDER BY id DESC LIMIT 1$$,
  $$VALUES ('00000000-0000-0000-0000-000000000004'::uuid, 'now it stands still')$$, 'the new text joins the thread');

DELETE FROM feedback.report_unread;
SELECT pg_temp.act('00000000-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
UPDATE feedback.reports SET assigned_to = '00000000-0000-0000-0000-000000000003' WHERE id = (SELECT id FROM r WHERE name = 'run');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), '{}', 'assigning tells nobody');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
UPDATE feedback.reports SET status = 'resolved' WHERE id = (SELECT id FROM r WHERE name = 'run');
UPDATE feedback.reports SET status = 'resolved' WHERE id = (SELECT id FROM r WHERE name = 'run');
SELECT results_eq($$SELECT username, by_script_author, body, status::text FROM feedback.list_messages((SELECT id FROM r WHERE name = 'run')) OFFSET 3$$,
  $$VALUES ('author', true, NULL::text, 'resolved')$$, 'a status change joins the thread once');
SELECT is((SELECT status_by FROM feedback.list_reports(p_id => (SELECT id FROM r WHERE name = 'run'))), 'author', 'list_reports says who set the status');
SELECT is((SELECT status_by FROM feedback.list_reports(p_id => (SELECT id FROM r WHERE name = 'client'))), NULL, 'and nobody for a status never changed');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), ARRAY['runner'], 'and tells the reporter only');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'run'), 'fixed')$$, 'the author replies to a resolved report');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), ARRAY['assignee', 'runner', 'tester'], 'which tells the assignee too');

DELETE FROM feedback.report_unread;
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
UPDATE feedback.reports SET target = 'client' WHERE id = (SELECT id FROM r WHERE name = 'run');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), ARRAY['admin'], 'a report moved off the script is new to administrators');
DELETE FROM feedback.report_unread;
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
UPDATE feedback.reports SET target = 'sdk' WHERE id = (SELECT id FROM r WHERE name = 'run');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), '{}', 'moving it from there to the SDK tells nobody again');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
UPDATE feedback.reports SET target = 'script' WHERE id = (SELECT id FROM r WHERE name = 'run');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), ARRAY['author'], 'and moving it back makes it new to the author');

INSERT INTO feedback.report_unread
  SELECT '00000000-0000-0000-0000-000000000006', id, CASE name WHEN 'run' THEN 5 WHEN 'client' THEN 7 ELSE 0 END FROM r;
SELECT pg_temp.act('00000000-0000-0000-0000-000000000006');
SET LOCAL ROLE authenticated;
SELECT feedback.read_reports(ARRAY(SELECT id FROM r WHERE name IN ('run', 'client')), 6);
SELECT results_eq($$SELECT r.name FROM feedback.report_unread n JOIN r ON r.id = n.report_id ORDER BY r.name$$,
  $$VALUES ('client'), ('own')$$, 'read_reports clears the given reports up to the message shown');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('run'), ARRAY['author'], 'and only the caller''s marks');
SET LOCAL ROLE anon;
SELECT throws_ok($$SELECT feedback.read_reports('{}', 0)$$, '42501', NULL, 'anonymous visitors cannot mark reports read');
SELECT pg_temp.service();

DELETE FROM feedback.report_unread;
SELECT pg_temp.act('00000000-0000-0000-0000-000000000004');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'client'), 'it also freezes')$$, 'the reporter adds to a client report');
SELECT pg_temp.service();
SELECT is(pg_temp.unread('client'), ARRAY['admin'], 'which tells administrators');

UPDATE profiles.profiles SET role = 'user' WHERE id = '00000000-0000-0000-0000-000000000006';
SELECT pg_temp.act('00000000-0000-0000-0000-000000000006');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM feedback.report_unread), 0::bigint, 'a mark is hidden once its user loses access to the report');
SELECT pg_temp.service();

INSERT INTO feedback.report_messages (report_id, author_id, body)
  SELECT (SELECT id FROM r WHERE name = 'client'), '00000000-0000-0000-0000-000000000002', 'm' FROM generate_series(1, 30);
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'client'), 'x')$$, '54000', 'too many messages', 'the 31st message in 10 minutes is refused');
SELECT pg_temp.service();
UPDATE profiles.profiles SET banned_at = now() WHERE id = '00000000-0000-0000-0000-000000000004';
SELECT pg_temp.act('00000000-0000-0000-0000-000000000004');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT feedback.post_message((SELECT id FROM r WHERE name = 'client'), 'x')$$, '42501', 'not allowed', 'a banned account cannot reply');
SELECT pg_temp.service();
DELETE FROM auth.users WHERE id = '00000000-0000-0000-0000-000000000002';
SELECT is((SELECT count(*) FROM feedback.report_messages WHERE author_id IS NULL AND body IS NOT NULL), 31::bigint, 'a deleted account''s messages stay');
DELETE FROM feedback.reports;
SELECT is((SELECT count(*) FROM feedback.report_messages), 0::bigint, 'deleting a report deletes its thread');
SELECT is((SELECT count(*) FROM feedback.report_unread), 0::bigint, 'and its marks');

SELECT * FROM finish();
ROLLBACK;
