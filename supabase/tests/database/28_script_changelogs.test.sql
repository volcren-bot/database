BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(9);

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

CREATE FUNCTION pg_temp.pass(p_script uuid, p_revision integer) RETURNS void LANGUAGE sql SECURITY DEFINER AS $$
  SELECT scripts.register_injector('test', 1);
  SELECT scripts.record_check(p_script, p_revision, 'test', NULL);
$$;

CREATE FUNCTION pg_temp.publish(p_script uuid, p_revision integer) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO storage.objects (bucket_id, name) VALUES ('scripts', p_script::text || '/' || lpad(p_revision::text, 9, '0') || '/main.luau');
  PERFORM scripts.set_version_key(p_script, p_revision, repeat('ab', 32));
  PERFORM pg_temp.pass(p_script, p_revision);
  PERFORM scripts.publish_version(p_script, p_revision);
END;
$$;

SELECT pg_temp.signup('00000000-0000-0000-0000-000000000001', 'author', 'scripter');

SELECT pg_temp.act('00000000-0000-0000-0000-000000000001');
INSERT INTO scripts.scripts (id, title, description, content, published) VALUES ('10000000-0000-0000-0000-000000000001', 'Bosses', 'd', 'c', true);

SET LOCAL ROLE authenticated;
SELECT throws_ok($$INSERT INTO scripts.versions (id, files, changelog) VALUES ('10000000-0000-0000-0000-000000000001', ARRAY['main.luau'], '')$$,
  '23514', NULL, 'an empty changelog is refused');
SELECT throws_ok($$INSERT INTO scripts.versions (id, files, changelog) VALUES ('10000000-0000-0000-0000-000000000001', ARRAY['main.luau'], ' Faster banking')$$,
  '23514', NULL, 'a changelog is stored trimmed');
SELECT throws_ok($$INSERT INTO scripts.versions (id, files, changelog) VALUES ('10000000-0000-0000-0000-000000000001', ARRAY['main.luau'], repeat('x', 2001))$$,
  '23514', NULL, 'a changelog is at most 2000 characters');
SELECT lives_ok($$INSERT INTO scripts.versions (id, files, changelog) VALUES ('10000000-0000-0000-0000-000000000001', ARRAY['main.luau'], 'Faster banking')$$,
  'the author inserts a revision with its changelog');
SELECT is((SELECT changelog FROM scripts.protected WHERE id = '10000000-0000-0000-0000-000000000001'), NULL, 'a pending revision does not show its changelog');
SELECT pg_temp.publish('10000000-0000-0000-0000-000000000001', 1);
SELECT is((SELECT changelog FROM scripts.protected WHERE id = '10000000-0000-0000-0000-000000000001'), 'Faster banking', 'publishing copies the changelog to the script');

INSERT INTO scripts.versions (id, files) VALUES ('10000000-0000-0000-0000-000000000001', ARRAY['main.luau']);
SELECT pg_temp.publish('10000000-0000-0000-0000-000000000001', 2);
SELECT is((SELECT changelog FROM scripts.protected WHERE id = '10000000-0000-0000-0000-000000000001'), NULL, 'a revision without a changelog clears the last one');

SELECT throws_ok($$UPDATE scripts.protected SET announced_at = now() WHERE id = '10000000-0000-0000-0000-000000000001'$$,
  '42501', NULL, 'the author cannot mark the script as announced');
RESET ROLE;

SET LOCAL ROLE anon;
SELECT is((SELECT announced_at FROM scripts.protected WHERE id = '10000000-0000-0000-0000-000000000001'), NULL, 'a new script starts unannounced');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
