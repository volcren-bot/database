BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(121);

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

-- A stable, published, free script with a live revision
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
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000003', 'mod', 'moderator');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000004', 'runner');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000005', 'stranger');
SELECT pg_temp.make_script('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001');
SELECT pg_temp.make_script('10000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000001');

-- the runner's extra instances need a credit of balance for the fee
SELECT payments.post_credits('00000000-0000-0000-0000-000000000004', 'adjustment', 1000000);
SELECT payments.post_credits('00000000-0000-0000-0000-000000000005', 'adjustment', 100);
CREATE TEMP TABLE s (name text PRIMARY KEY, id uuid);
INSERT INTO s SELECT 'open', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001');
INSERT INTO s SELECT 'ended', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001');
INSERT INTO s SELECT 'old', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000002');
INSERT INTO s SELECT 'other', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000005', '10000000-0000-0000-0000-000000000001');
SELECT payments.end_session((SELECT id FROM s WHERE name = 'ended'), 'stopped');
SELECT payments.end_session((SELECT id FROM s WHERE name = 'old'), 'stopped');
UPDATE payments.sessions SET started_at = now() - interval '26 hours', ended_at = now() - interval '25 hours' WHERE id = (SELECT id FROM s WHERE name = 'old');

-- recent sessions (service_role)
SELECT set_eq(
  $$SELECT session_id, score, scorable, bug_reported, feature_requested FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004')$$,
  $$SELECT id, NULL::smallint, false AS scorable, false AS bug_reported, false AS feature_requested FROM s WHERE name IN ('open', 'ended')$$,
  'recent_sessions lists the open and the just ended session, not the one from yesterday or another account''s'
);
SELECT is((SELECT title FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004') LIMIT 1), 'S 10000000-0000-0000-0000-000000000001', 'with the script title');

-- scoring
SELECT throws_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 7)$$, '55000', 'session shorter than an hour', 'a session that billed under an hour cannot be scored');
UPDATE payments.sessions SET charged_minutes = 60 WHERE id IN (SELECT id FROM s WHERE name IN ('open', 'ended', 'old'));
SELECT is((SELECT bool_and(scorable) FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004')), true, 'once it billed an hour recent_sessions says it can be scored');
SELECT lives_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 7)$$, 'a running session can be scored');
SELECT is((SELECT score FROM feedback.scores WHERE user_id = '00000000-0000-0000-0000-000000000004'), 7::smallint, 'the score is stored');
SELECT lives_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'ended'), 9)$$, 'an ended session within 24 hours can be scored');
SELECT is((SELECT count(*) FROM feedback.scores WHERE user_id = '00000000-0000-0000-0000-000000000004'), 1::bigint, 'scoring the same script again keeps one row');
SELECT is((SELECT (score, session_id) FROM feedback.scores WHERE user_id = '00000000-0000-0000-0000-000000000004'), ((9::smallint, (SELECT id FROM s WHERE name = 'ended'))), 'with the new score and session');
SELECT is((SELECT score FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004') WHERE session_id = (SELECT id FROM s WHERE name = 'open')), 9::smallint, 'recent_sessions shows the script''s score on every session of it');
SELECT throws_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 11)$$, '23514', 'score must be 1 to 10', 'a score above 10 is refused');
SELECT throws_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 0)$$, '23514', 'score must be 1 to 10', 'a score below 1 is refused');
SELECT throws_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'other'), 5)$$, 'P0002', 'session not found', 'another account''s session looks like a missing one');
SELECT throws_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-00000000dead', 5)$$, 'P0002', 'session not found', 'an unknown session is not found');
SELECT throws_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'old'), 5)$$, '22023', 'session too old', 'a session that ended over 24 hours ago cannot be scored');
SELECT set_config('request.jwt.claims', '', true);
INSERT INTO feedback.scores (script_id, user_id, session_id, revision, score)
VALUES ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000005', (SELECT id FROM s WHERE name = 'other'), 1, 6);
SET LOCAL ROLE service_role;
SELECT results_eq($$SELECT script_id, title, count, average FROM feedback.script_scores() ORDER BY script_id$$,
  $$VALUES ('10000000-0000-0000-0000-000000000001'::uuid, 'S 10000000-0000-0000-0000-000000000001', 2::bigint, 7.50),
           ('10000000-0000-0000-0000-000000000002'::uuid, 'S 10000000-0000-0000-0000-000000000002', 0::bigint, NULL::numeric)$$,
  'script_scores averages each script and keeps the unscored ones');
RESET ROLE;
DELETE FROM feedback.scores WHERE user_id = '00000000-0000-0000-0000-000000000005';
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT * FROM feedback.script_scores()$$, '42501', NULL, 'clients cannot read every script''s scores');
RESET ROLE;
SELECT ok(NOT has_function_privilege('anon', 'feedback.script_scores()', 'EXECUTE'), 'nor can visitors');

-- reporting
CREATE TEMP TABLE r (name text PRIMARY KEY, id uuid);
GRANT SELECT ON r TO authenticated;
INSERT INTO r SELECT 'first', feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'script', '  it clicked the wrong tree  ', 'line 1' || E'\n' || 'line 2', '[00:00:01:000][Agent]: loaded', '{"position": {"x": 1, "y": 2}}', '{"loader": "2026.11.04-abcdef0"}', '{"trees": "Oak"}');
SELECT is((SELECT description FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'first')), 'it clicked the wrong tree', 'the description is stored trimmed');
SELECT is((SELECT (kind::text, target::text, script_id, user_id, revision, status::text, assigned_to) FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'first')),
  (('bug'::text, 'script'::text, '10000000-0000-0000-0000-000000000001'::uuid, '00000000-0000-0000-0000-000000000004'::uuid, 1, 'open'::text, NULL::uuid)), 'the report takes its script and revision from the session and starts open');
SELECT is((SELECT bug_reported FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004') WHERE session_id = (SELECT id FROM s WHERE name = 'open')), true, 'recent_sessions says the session is reported');
SELECT is(feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'script', 'it clicked the wrong rock', 'line 3', '[00:00:02:000][Input]: click', '{"position": {"x": 1, "y": 2}}', '{"loader": "2026.11.04-abcdef0"}', '{"trees": "Oak"}'), (SELECT id FROM r WHERE name = 'first'), 'reporting the session again keeps its report');
SELECT is((SELECT array_agg((description, log, agent_log)::text) FROM feedback.reports WHERE session_id = (SELECT id FROM s WHERE name = 'open')), ARRAY[('it clicked the wrong rock', 'line 3', '[00:00:02:000][Input]: click')::text], 'and replaces its description and attachments');
UPDATE feedback.reports SET log = 'line 1' || E'\n' || 'line 2', agent_log = '[00:00:01:000][Agent]: loaded' WHERE id = (SELECT id FROM r WHERE name = 'first');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'feature', 'script', '  ', NULL, NULL, NULL, NULL, NULL)$$, '23514', 'describe the feature', 'a feature request needs a description');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'website', 'x', NULL, NULL, NULL, NULL, NULL)$$, '22023', 'a run is reported against its script, the SDK or the client', 'a run cannot be reported against the website');
INSERT INTO r SELECT 'feature', feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'feature', 'sdk', 'a pathing helper', NULL, NULL, NULL, NULL, NULL);
SELECT isnt((SELECT id FROM r WHERE name = 'feature'), (SELECT id FROM r WHERE name = 'first'), 'a feature request on the same run is a report of its own');
SELECT is((SELECT (kind::text, target::text, script_id, revision) FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'feature')),
  (('feature'::text, 'sdk'::text, '10000000-0000-0000-0000-000000000001'::uuid, 1)), 'about the SDK, still naming the run''s script');
SELECT is((SELECT (bug_reported, feature_requested) FROM feedback.recent_sessions('00000000-0000-0000-0000-000000000004') WHERE session_id = (SELECT id FROM s WHERE name = 'open')), ((true, true)), 'recent_sessions says both were sent');
SELECT is(feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'feature', 'script', 'a pathing helper please', NULL, NULL, NULL, NULL, NULL), (SELECT id FROM r WHERE name = 'feature'), 'resending the feature request keeps its report');
SELECT is((SELECT (target::text, description) FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'feature')), (('sdk'::text, 'a pathing helper please'::text)), 'with the new description and the target it had');
DELETE FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'feature');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'other'), 'bug', 'script', 'x', NULL, NULL, NULL, NULL, NULL)$$, 'P0002', 'session not found', 'a report on another account''s session is refused');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'old'), 'bug', 'script', 'x', NULL, NULL, NULL, NULL, NULL)$$, '22023', 'session too old', 'a report on yesterday''s session is refused');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'script', repeat('x', 2001), NULL, NULL, NULL, NULL, NULL)$$, '23514', NULL, 'a description over 2000 characters is refused');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'script', 'x', repeat('x', 262145), NULL, NULL, NULL, NULL)$$, '23514', NULL, 'a log over 256 KiB is refused');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'script', 'x', NULL, repeat('x', 262145), NULL, NULL, NULL)$$, '23514', NULL, 'an agent log over 256 KiB is refused');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'script', 'x', NULL, NULL, NULL, NULL, jsonb_build_object('notes', repeat(md5(random()::text), 1000)))$$, '23514', NULL, 'settings over 16 KiB are refused');
INSERT INTO s SELECT 'extra1', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001');
INSERT INTO s SELECT 'extra2', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001');
INSERT INTO s SELECT 'extra3', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001');
INSERT INTO s SELECT 'extra4', session_id FROM payments.start_session('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001');
SELECT lives_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', id, 'bug', 'script', '', NULL, NULL, NULL, NULL, NULL) FROM s WHERE name IN ('ended', 'extra1', 'extra2', 'extra3')$$, 'up to 5 reports an hour are accepted');
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'extra4'), 'bug', 'script', 'x', NULL, NULL, NULL, NULL, NULL)$$, '54000', 'too many reports', 'the sixth report in an hour is refused');
SELECT lives_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'extra1'), 'bug', 'script', 'more', NULL, NULL, NULL, NULL, NULL)$$, 'replacing a report is not a new one');
UPDATE feedback.reports SET created_at = now() - interval '2 hours' WHERE id <> (SELECT id FROM r WHERE name = 'first');
SELECT lives_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'extra4'), 'bug', 'script', 'x', NULL, NULL, NULL, NULL, NULL)$$, 'older reports do not count against the limit');
DELETE FROM feedback.reports WHERE id <> (SELECT id FROM r WHERE name = 'first');
SELECT payments.end_session(id, 'stopped') FROM s WHERE name LIKE 'extra%';
UPDATE profiles.profiles SET banned_at = now() WHERE id = '00000000-0000-0000-0000-000000000005';
SELECT throws_ok($$SELECT feedback.report_session('00000000-0000-0000-0000-000000000005', (SELECT id FROM s WHERE name = 'other'), 'bug', 'script', 'x', NULL, NULL, NULL, NULL, NULL)$$, '42501', 'account banned', 'a banned account cannot report');
SELECT throws_ok($$SELECT feedback.score_session('00000000-0000-0000-0000-000000000005', (SELECT id FROM s WHERE name = 'other'), 5)$$, '42501', 'account banned', 'or score');
UPDATE profiles.profiles SET banned_at = NULL WHERE id = '00000000-0000-0000-0000-000000000005';

-- anonymous visitors see nothing
SET LOCAL ROLE anon;
SELECT throws_ok('SELECT * FROM feedback.reports', '42501', NULL, 'anonymous visitors cannot read reports');
SELECT throws_ok('SELECT * FROM feedback.scores', '42501', NULL, 'anonymous visitors cannot read scores');
SELECT throws_ok($$SELECT * FROM feedback.list_reports()$$, '42501', NULL, 'nor list them');
SELECT pg_temp.service();

-- the reporter sees their own rows
SELECT pg_temp.act('00000000-0000-0000-0000-000000000004');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM feedback.reports), 1::bigint, 'the reporter sees their report');
SELECT is((SELECT log FROM feedback.reports), 'line 1' || E'\n' || 'line 2', 'with its log');
SELECT is((SELECT agent_log FROM feedback.reports), '[00:00:01:000][Agent]: loaded', 'and its agent log');
SELECT is((SELECT count(*) FROM feedback.scores), 1::bigint, 'and their own score');
SELECT throws_ok($$SELECT * FROM feedback.score_summary('10000000-0000-0000-0000-000000000001')$$, '42501', 'not allowed', 'but not the script''s score summary');
UPDATE feedback.reports SET status = 'resolved';
SELECT is((SELECT status::text FROM feedback.reports), 'open', 'and cannot change its status');
SELECT is((SELECT count(*) FROM feedback.list_testers()), 0::bigint, 'nor list testers');
SELECT pg_temp.service();

-- a stranger sees nothing
SELECT pg_temp.act('00000000-0000-0000-0000-000000000005');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM feedback.reports), 0::bigint, 'another user sees no reports');
SELECT is((SELECT count(*) FROM feedback.scores), 0::bigint, 'and no scores');
SELECT is((SELECT count(*) FROM feedback.list_reports()), 0::bigint, 'list_reports is empty for them');
DELETE FROM feedback.reports;
SELECT pg_temp.service();
SELECT is((SELECT count(*) FROM feedback.reports), 1::bigint, 'and their delete removed nothing');

-- the author sees aggregates and full reports with usernames
UPDATE feedback.reports SET created_at = created_at - interval '1 minute', updated_at = updated_at - interval '1 minute';
SELECT pg_temp.act('00000000-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT results_eq($$SELECT count, average, histogram FROM feedback.score_summary('10000000-0000-0000-0000-000000000001')$$,
  $$VALUES (1, 9.00::numeric, ARRAY[0, 0, 0, 0, 0, 0, 0, 0, 1, 0])$$, 'the author gets count, average and histogram');
SELECT results_eq($$SELECT count, average, histogram FROM feedback.score_summary('10000000-0000-0000-0000-000000000002')$$,
  $$VALUES (0, NULL::numeric, ARRAY[0, 0, 0, 0, 0, 0, 0, 0, 0, 0])$$, 'an unscored script has a zero summary');
SELECT is((SELECT count(*) FROM feedback.scores), 0::bigint, 'but no individual scores');
SELECT results_eq($$SELECT username, script_url, has_log, has_agent_log, has_snapshot, has_diagnostics, has_settings, assignee FROM feedback.list_reports()$$,
  $$VALUES ('runner', (SELECT url FROM scripts.scripts WHERE id = '10000000-0000-0000-0000-000000000001'), true, true, true, true, true, NULL::text)$$, 'list_reports names the reporter and says which attachments exist');
SELECT is((SELECT count(*) FROM feedback.list_reports('10000000-0000-0000-0000-000000000002')), 0::bigint, 'and filters by script');
SELECT is((SELECT snapshot FROM feedback.reports), '{"position": {"x": 1, "y": 2}}'::jsonb, 'the author reads the attachments from the table');
SELECT results_eq($$SELECT username FROM feedback.list_testers()$$, $$VALUES ('author'), ('mod'), ('tester')$$, 'the author can pick among tester+ accounts');
SELECT throws_ok($$UPDATE feedback.reports SET description = 'edited'$$, '42501', NULL, 'the description cannot be edited');
SELECT throws_ok($$UPDATE feedback.reports SET agent_log = 'edited'$$, '42501', NULL, 'nor the agent log');
SELECT throws_ok($$UPDATE feedback.reports SET assigned_to = '00000000-0000-0000-0000-000000000005'$$, '23514', 'reports can only be assigned to testers', 'a plain user cannot be assigned');
SELECT lives_ok($$UPDATE feedback.reports SET assigned_to = '00000000-0000-0000-0000-000000000002', status = 'in_progress'$$, 'the author assigns a tester and changes the status');
SELECT pg_temp.service();
SELECT is((SELECT (status::text, assigned_to) FROM feedback.reports), (('in_progress'::text, '00000000-0000-0000-0000-000000000002'::uuid)), 'and both are stored');
SELECT ok((SELECT updated_at > created_at FROM feedback.reports), 'updated_at moved');

-- the assigned tester works the report but cannot pass it on
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM feedback.list_reports()), 1::bigint, 'the assigned tester sees the report');
SELECT is((SELECT assignee FROM feedback.list_reports()), 'tester', 'with themselves as assignee');
SELECT lives_ok($$UPDATE feedback.reports SET status = 'resolved'$$, 'and can change its status');
SELECT throws_ok($$UPDATE feedback.reports SET assigned_to = '00000000-0000-0000-0000-000000000003'$$, '42501', 'only the author or a moderator can assign a report', 'but not reassign it');
SELECT is((SELECT count(*) FROM feedback.list_testers()), 0::bigint, 'a tester without scripts gets no tester list');
SELECT pg_temp.service();
UPDATE feedback.reports SET assigned_to = NULL;
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM feedback.reports), 1::bigint, 'once unassigned a tester still sees the report');
SELECT throws_ok($$UPDATE feedback.reports SET status = 'open'$$, '42501', 'only the assignee, the script''s author or a moderator can change the status', 'but cannot change its status');
SELECT pg_temp.service();

-- moderators see everything
SELECT pg_temp.act('00000000-0000-0000-0000-000000000003');
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*) FROM feedback.scores), 1::bigint, 'a moderator sees individual scores');
SELECT is((SELECT count(*) FROM feedback.list_reports()), 1::bigint, 'and every report');
SELECT lives_ok($$SELECT feedback.score_summary('10000000-0000-0000-0000-000000000001')$$, 'and any summary');
SELECT lives_ok($$UPDATE feedback.reports SET assigned_to = '00000000-0000-0000-0000-000000000003'$$, 'and can assign');
SELECT pg_temp.service();

-- an empty log is stored as none
INSERT INTO r SELECT 'nolog', feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'ended'), 'bug', 'script', 'x', '', '', NULL, NULL, NULL);
SELECT is((SELECT (log, agent_log) FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'nolog')), ((NULL::text, NULL::text)), 'an empty log or agent log is stored as NULL');
DELETE FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'nolog');

-- the reporter can withdraw the report
SELECT pg_temp.act('00000000-0000-0000-0000-000000000004');
SET LOCAL ROLE authenticated;
DELETE FROM feedback.reports;
SELECT pg_temp.service();
SELECT is((SELECT count(*) FROM feedback.reports), 0::bigint, 'the reporter deleted their report');

-- reports without a run
SELECT throws_ok($$SELECT feedback.file_report('00000000-0000-0000-0000-000000000004', 'bug', 'client', '   ', NULL, NULL, NULL, NULL, NULL)$$, '23514', 'describe the problem or the feature', 'a report without a run needs a description');
SELECT throws_ok($$SELECT feedback.file_report('00000000-0000-0000-0000-000000000004', 'feature', 'script', 'x', NULL, NULL, NULL, NULL, NULL)$$, '22023', 'only script reports name a script', 'a script report names its script');
SELECT throws_ok($$SELECT feedback.file_report('00000000-0000-0000-0000-000000000004', 'feature', 'sdk', 'x', NULL, NULL, NULL, NULL, '10000000-0000-0000-0000-000000000001')$$, '22023', 'only script reports name a script', 'and no other does');
SELECT throws_ok($$SELECT feedback.file_report('00000000-0000-0000-0000-000000000004', 'feature', 'script', 'x', NULL, NULL, NULL, NULL, '10000000-0000-0000-0000-00000000dead')$$, 'P0002', 'script not found', 'the script must be one the user can see');
INSERT INTO r SELECT 'injection', feedback.file_report('00000000-0000-0000-0000-000000000004', 'bug', 'client', 'injection fails', '', '[00:00:01:000][Agent]: hook failed', NULL, '{"loader": "2026.11.04-abcdef0"}', NULL);
SELECT is((SELECT (kind::text, target::text, script_id, session_id, revision, log, agent_log, diagnostics) FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'injection')),
  (('bug'::text, 'client'::text, NULL::uuid, NULL::uuid, NULL::integer, NULL::text, '[00:00:01:000][Agent]: hook failed'::text, '{"loader": "2026.11.04-abcdef0"}'::jsonb)), 'a client report needs no run and carries the agent log');
UPDATE profiles.profiles SET banned_at = now() WHERE id = '00000000-0000-0000-0000-000000000005';
SELECT throws_ok($$SELECT feedback.file_report('00000000-0000-0000-0000-000000000005', 'bug', 'client', 'x', NULL, NULL, NULL, NULL, NULL)$$, '42501', 'account banned', 'a banned account cannot file one');
UPDATE profiles.profiles SET banned_at = NULL WHERE id = '00000000-0000-0000-0000-000000000005';

SELECT pg_temp.act('00000000-0000-0000-0000-000000000005');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT feedback.submit_report('bug', 'client', 'x', NULL)$$, '22023', 'report bugs in scripts, the SDK and the client from the loader', 'the website takes no client bug reports');
SELECT throws_ok($$SELECT feedback.submit_report('bug', 'script', 'x', '10000000-0000-0000-0000-000000000001')$$, '22023', 'report bugs in scripts, the SDK and the client from the loader', 'nor script ones');
SELECT lives_ok($$SELECT feedback.submit_report('bug', 'website', 'the credits page is blank', NULL)$$, 'the website takes website bugs');
SELECT lives_ok($$SELECT feedback.submit_report('feature', 'script', 'bank at the nearer chest', '10000000-0000-0000-0000-000000000001')$$, 'and feature requests for a script');
SELECT is((SELECT count(*) FROM feedback.list_reports()), 2::bigint, 'the stranger sees the two they filed');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_kind => 'feature')), 1::bigint, 'list_reports filters by kind');
SELECT is((SELECT script_title FROM feedback.list_reports(p_targets => '{website}')), NULL, 'and by target, with no script for a website report');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_targets => '{website,script}')), 2::bigint, 'and by several targets');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_statuses => '{in_progress,resolved}')), 0::bigint, 'and by status, leaving out the open ones');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_statuses => '{open,in_progress}')), 2::bigint, 'and keeping the statuses asked for');
SELECT is((SELECT kind::text FROM feedback.list_reports(p_search => 'CREDITS page')), 'bug', 'and searches the description, ignoring case');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_search => 'stranger')), 2::bigint, 'and the reporter''s name');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_search => '%')), 0::bigint, 'and matches wildcards literally');
SELECT is((SELECT target::text FROM feedback.list_reports(p_id => (SELECT id FROM feedback.reports WHERE kind = 'feature'))), 'script', 'and by id');
SELECT pg_temp.service();
SELECT throws_ok($$SELECT feedback.submit_report('feature', 'website', 'x', NULL)$$, '42501', 'not allowed', 'submit_report needs a signed-in user');
DELETE FROM feedback.reports WHERE user_id = '00000000-0000-0000-0000-000000000005';

-- testers see every report and move it between targets
INSERT INTO r SELECT 'moved', feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'ended'), 'bug', 'script', 'stuck at the bank', NULL, NULL, NULL, NULL, NULL);
SELECT pg_temp.act('00000000-0000-0000-0000-000000000004');
SET LOCAL ROLE authenticated;
UPDATE feedback.reports SET target = 'client' WHERE id = (SELECT id FROM r WHERE name = 'moved');
SELECT is((SELECT target::text FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'moved')), 'script', 'the reporter cannot move their report');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SELECT is((SELECT count(*) FROM feedback.list_reports()), 2::bigint, 'a tester sees every report, with no script of theirs or assignment');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_involved => true)), 0::bigint, 'none of which involve them');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_involved => false)), 2::bigint, 'and list_reports can ask for only those');
SELECT lives_ok($$UPDATE feedback.reports SET target = 'client' WHERE id = (SELECT id FROM r WHERE name = 'moved')$$, 'a tester moves a script report to the client');
SELECT throws_ok($$UPDATE feedback.reports SET target = 'script' WHERE id = (SELECT id FROM r WHERE name = 'injection')$$, '23514', NULL, 'but a report without a script cannot become a script report');
SELECT lives_ok($$UPDATE feedback.reports SET kind = 'feature' WHERE id = (SELECT id FROM r WHERE name = 'injection')$$, 'and can make a bug a feature request');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000001');
SELECT is((SELECT target::text FROM feedback.list_reports() WHERE id = (SELECT id FROM r WHERE name = 'moved')), 'client', 'the script''s author still sees the moved report');
SELECT throws_ok($$UPDATE feedback.reports SET status = 'resolved' WHERE id = (SELECT id FROM r WHERE name = 'moved')$$, '42501', 'only the assignee, the script''s author or a moderator can change the status', 'but can no longer change its status');
SELECT throws_ok($$UPDATE feedback.reports SET assigned_to = '00000000-0000-0000-0000-000000000002' WHERE id = (SELECT id FROM r WHERE name = 'moved')$$, '42501', 'only the author or a moderator can assign a report', 'nor assign it');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_involved => true)), 1::bigint, 'though it still involves them');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000003');
SELECT lives_ok($$UPDATE feedback.reports SET status = 'in_progress', assigned_to = '00000000-0000-0000-0000-000000000002' WHERE id = (SELECT id FROM r WHERE name = 'moved')$$, 'a moderator manages a client report');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SELECT results_eq($$SELECT id FROM feedback.list_reports(p_involved => true)$$, $$SELECT id FROM r WHERE name = 'moved'$$, 'a report involves its assignee');
SELECT pg_temp.act('00000000-0000-0000-0000-000000000004');
SELECT ok((SELECT count(*) > 0 AND count(*) = (SELECT count(*) FROM feedback.reports) FROM feedback.list_reports(p_involved => true)), 'and its reporter');
SELECT is((SELECT count(*) FROM feedback.list_reports(p_involved => false)), 0::bigint, 'who sees no report that does not involve them');
SELECT pg_temp.service();

-- attachments expire
INSERT INTO r SELECT 'aged', feedback.report_session('00000000-0000-0000-0000-000000000004', (SELECT id FROM s WHERE name = 'open'), 'bug', 'script', 'kept', 'log', 'agent log', '{}', '{}', '{}');
UPDATE feedback.reports SET created_at = now() - interval '91 days' WHERE id = (SELECT id FROM r WHERE name = 'aged');
SELECT is(feedback.clear_old_attachments(), 1, 'clear_old_attachments clears the old report');
SELECT is((SELECT (description, log, agent_log, snapshot, diagnostics, settings) FROM feedback.reports WHERE id = (SELECT id FROM r WHERE name = 'aged')), (('kept'::text, NULL::text, NULL::text, NULL::jsonb, NULL::jsonb, NULL::jsonb)), 'keeping the description');
SELECT is(feedback.clear_old_attachments(), 0, 'and has nothing to do the second time');

SELECT * FROM finish();
ROLLBACK;
