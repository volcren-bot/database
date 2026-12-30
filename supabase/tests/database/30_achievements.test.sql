BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(46);

CREATE FUNCTION pg_temp.signup(p_id uuid, p_name text, p_discord text, p_role profiles.roles DEFAULT 'user') RETURNS void
    LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data)
  VALUES (p_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', p_name || '@example.com',
          '{"provider":"discord"}', jsonb_build_object('full_name', p_name));
  UPDATE profiles.profiles SET role = p_role WHERE id = p_id;
  IF p_discord IS NOT NULL THEN
    INSERT INTO auth.identities (provider_id, user_id, identity_data, provider) VALUES (p_discord, p_id, '{}'::jsonb, 'discord');
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.act(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', p_id, 'role', 'authenticated')::text, true);
END;
$$;

CREATE FUNCTION pg_temp.valid(p_manifest text) RETURNS boolean LANGUAGE sql AS $$
  SELECT scripts.valid_manifest(p_manifest::jsonb);
$$;

CREATE FUNCTION pg_temp.level(p_session uuid, p_skill text, p_level integer, p_user uuid DEFAULT '00000000-0000-0000-0000-000000000002') RETURNS text
    LANGUAGE sql AS $$
  SELECT row(c.*)::text FROM stats.claim_achievement(p_user, p_session, p_skill => p_skill, p_level => p_level) c;
$$;

CREATE FUNCTION pg_temp.drop(p_session uuid, p_item integer, p_quantity bigint, p_value bigint) RETURNS text
    LANGUAGE sql AS $$
  SELECT row(c.*)::text FROM stats.claim_achievement('00000000-0000-0000-0000-000000000002', p_session, p_item => p_item, p_quantity => p_quantity, p_value => p_value) c;
$$;

SELECT ok(pg_temp.valid('{"announcements": {"skills": ["Mining", "Sailing"], "drops": [4151, 2147483647]}}'), 'announcements with skills and drops are valid');
SELECT ok(pg_temp.valid('{"announcements": {}}'), 'announcements may list nothing');
SELECT ok(NOT pg_temp.valid('{"announcements": []}'), 'announcements is an object');
SELECT ok(NOT pg_temp.valid('{"announcements": {"levels": ["Mining"]}}'), 'announcements has only skills, drops and uniques');
SELECT ok(pg_temp.valid('{"announcements": {"drops": [4151], "uniques": [12922, 2147483647]}}'), 'uniques list item ids');
SELECT ok(NOT pg_temp.valid('{"announcements": {"uniques": ["12922"]}}'), 'a unique is an item id like a drop');
SELECT ok(NOT pg_temp.valid('{"announcements": {"drops": [4151], "uniques": [4151]}}'), 'an item is a drop or a unique, not both');
SELECT ok(pg_temp.valid('{"announcements": {"skills": ["mining", "SAILING"]}}'), 'skill names ignore case');
SELECT ok(NOT pg_temp.valid('{"announcements": {"skills": ["Minning"]}}'), 'a skill is one of the game''s names');
SELECT ok(NOT pg_temp.valid('{"announcements": {"skills": ["Mining", "mining"]}}'), 'skills are distinct whatever their case');
SELECT ok(NOT pg_temp.valid('{"announcements": {"skills": ["Mining", "Mining"]}}'), 'skills are distinct');
SELECT ok(NOT pg_temp.valid('{"announcements": {"skills": "Mining"}}'), 'skills is an array');
SELECT ok(NOT pg_temp.valid('{"announcements": {"drops": [0]}}'), 'an item id is at least 1');
SELECT ok(NOT pg_temp.valid('{"announcements": {"drops": [2147483648]}}'), 'an item id fits an integer');
SELECT ok(NOT pg_temp.valid('{"announcements": {"drops": [1.5]}}'), 'an item id is whole');
SELECT ok(NOT pg_temp.valid('{"announcements": {"drops": ["4151"]}}'), 'an item id is a number');
SELECT ok(NOT pg_temp.valid('{"announcements": {"drops": [4151, 4151]}}'), 'item ids are distinct');
SELECT ok(pg_temp.valid((SELECT jsonb_build_object('announcements', jsonb_build_object('drops', jsonb_agg(i))) FROM generate_series(1, 500) i)::text), 'a script can list 500 items');
SELECT ok(NOT pg_temp.valid((SELECT jsonb_build_object('announcements', jsonb_build_object('drops', jsonb_agg(i))) FROM generate_series(1, 501) i)::text), 'but not more');

SELECT pg_temp.signup('00000000-0000-0000-0000-000000000001', 'author', '111', 'scripter');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000002', 'runner', '222');
SELECT pg_temp.signup('00000000-0000-0000-0000-000000000003', 'other', '333');

SELECT pg_temp.act('00000000-0000-0000-0000-000000000001');
INSERT INTO scripts.scripts (id, url, title, description, content, published) VALUES ('10000000-0000-0000-0000-000000000001', 'miner', 'Miner', 'd', 'c', true);
INSERT INTO scripts.scripts (id, title, description, content, published) VALUES ('10000000-0000-0000-0000-000000000002', 'Quiet', 'd', 'c', true);
SET LOCAL ROLE authenticated;
INSERT INTO scripts.versions (id, files, manifest) VALUES ('10000000-0000-0000-0000-000000000001', ARRAY['main.luau'],
  '{"announcements": {"skills": ["mining", "Smithing"], "drops": [4151], "uniques": [12922]}}');
INSERT INTO scripts.versions (id, files, manifest) VALUES ('10000000-0000-0000-0000-000000000002', ARRAY['main.luau'], '{}');
RESET ROLE;

INSERT INTO payments.sessions (id, user_id, script_id, author_id, revision, price) VALUES
  ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001', 1, 0),
  ('30000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000001', 1, 0),
  ('30000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-000000000003', '10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001', 1, 0);
INSERT INTO payments.sessions (id, user_id, script_id, author_id, revision, price, ended_at, end_reason) VALUES
  ('30000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001', 1, 0, now(), 'stopped');

SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);
SET LOCAL ROLE service_role;

SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 85)$$, '23514', 'Scripts before beta aren''t announced',
  'a prototype is never announced');
RESET ROLE;
UPDATE scripts.metadata SET stage = 'alpha' WHERE id = '10000000-0000-0000-0000-000000000001';
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 85)$$, '23514', 'Scripts before beta aren''t announced',
  'nor is a level in an alpha script');
SELECT throws_ok($$SELECT pg_temp.drop('30000000-0000-0000-0000-000000000001', 12922, 1, 1)$$, '23514', 'Scripts before beta aren''t announced',
  'nor a drop, even a unique');
RESET ROLE;
UPDATE scripts.metadata SET stage = 'beta' WHERE id IN ('10000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000002');
SET LOCAL ROLE service_role;

SELECT is(pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 85), '(222,111,author,Miner,miner)',
  'a listed skill, in any case, at its minimum or above is claimed and returns what the message needs');
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 85)$$, '23514', NULL,
  'the same level can not be announced twice in a session');
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 84)$$, '23514', NULL,
  'nor a lower one');
SELECT lives_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 86)$$, 'a higher one can');
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Smithing', 79)$$, '23514', NULL,
  'levels under the skill''s minimum are refused');
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Smithing', 100)$$, '23514', NULL,
  'levels over 99 are refused');
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Crafting', 90)$$, '23514', NULL,
  'a skill the script doesn''t list is refused');
DELETE FROM stats.achievement_levels WHERE skill = 'Smithing';
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Smithing', 90)$$, '23514', NULL,
  'a skill without a minimum level row is never announced');
UPDATE stats.achievement_levels SET min_level = 50 WHERE skill = 'Mining';
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 60)$$, '23514', NULL,
  'a per-skill minimum still can''t go under what the session announced');

SELECT is(pg_temp.drop('30000000-0000-0000-0000-000000000001', 4151, 1, 2000000), '(222,111,author,Miner,miner)',
  'a listed item worth the minimum is claimed');
SELECT throws_ok($$SELECT pg_temp.drop('30000000-0000-0000-0000-000000000001', 4151, 1, 999999)$$, '23514', NULL,
  'a drop worth less than the minimum is refused');
SELECT is(pg_temp.drop('30000000-0000-0000-0000-000000000001', 4151, 1, NULL), '(222,111,author,Miner,miner)',
  'a listed untradeable item, which has no value, is claimed');
SELECT is(pg_temp.drop('30000000-0000-0000-0000-000000000001', 12922, 1, 1), '(222,111,author,Miner,miner)',
  'a unique is claimed whatever it is worth');
SELECT throws_ok($$SELECT pg_temp.drop('30000000-0000-0000-0000-000000000001', 995, 1, 5000000)$$, '23514', NULL,
  'an item the script doesn''t list is refused');
SELECT throws_ok($$SELECT pg_temp.drop('30000000-0000-0000-0000-000000000001', 4151, 0, 5000000)$$, '22023', NULL,
  'a drop has a quantity');
SELECT throws_ok($$SELECT stats.claim_achievement('00000000-0000-0000-0000-000000000002', '30000000-0000-0000-0000-000000000001')$$, '22023', NULL,
  'an achievement is a level or a drop');

SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000002', 'Mining', 90)$$, 'P0002', NULL,
  'an ended session can''t announce');
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000004', 'Mining', 90)$$, 'P0002', NULL,
  'nor someone else''s');
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000003', 'Mining', 90)$$, '23514', NULL,
  'a script without announcements in its manifest can''t announce');

SELECT is((SELECT count(*)::int FROM stats.achievements WHERE user_id = '00000000-0000-0000-0000-000000000002'), 5, 'only what was claimed is logged');

UPDATE stats.config SET achievements_per_hour = 5;
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 95)$$, '54000', NULL,
  'a user can''t announce more than the hourly limit');
RESET ROLE;

UPDATE profiles.profiles SET banned_at = now() WHERE id = '00000000-0000-0000-0000-000000000002';
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 95)$$, '42501', NULL,
  'a banned account can''t announce');
RESET ROLE;

SELECT pg_temp.act('00000000-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT pg_temp.level('30000000-0000-0000-0000-000000000001', 'Mining', 95)$$, '42501', NULL,
  'clients can''t claim achievements');
SELECT throws_ok($$SELECT count(*) FROM stats.achievements$$, '42501', NULL, 'nor read the log');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
