BEGIN;
SELECT plan(2);

SELECT lives_ok(
  $$SELECT public.generate_hmac('secret\', jsonb_build_object('changelog', E'- one\n- "two"')::text)$$,
  'signs a payload holding escaped characters'
);

SELECT is(
  public.generate_hmac('key', E'a\\nb'),
  encode(extensions.hmac(convert_to(E'a\\nb', 'UTF8'), convert_to('key', 'UTF8'), 'sha256'), 'base64'),
  'signs the text''s own bytes, backslashes included'
);

SELECT * FROM finish();
ROLLBACK;
