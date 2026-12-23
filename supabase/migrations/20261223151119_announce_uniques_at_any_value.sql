-- A manifest can list items under announcements.uniques: stats.claim_achievement announces those at any value, while drops keeps the minimum value.

SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION scripts.valid_manifest (
  manifest jsonb
)
  RETURNS boolean
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
DECLARE
  v_goals jsonb := COALESCE(manifest -> 'goals', '[]'::jsonb);
  v_settings jsonb := manifest -> 'settings';
  v_announcements jsonb := manifest -> 'announcements';
  v_goal jsonb;
  v_field jsonb;
  v_list text;
BEGIN
  IF manifest IS NULL THEN
    RETURN true;
  END IF;

  IF jsonb_typeof(manifest) <> 'object' OR octet_length(manifest::text) > 524288 THEN
    RETURN false;
  END IF;

  IF EXISTS (SELECT 1 FROM jsonb_object_keys(manifest) k WHERE k NOT IN ('queueable', 'goals', 'settings', 'finish_grace_minutes', 'auto_forward', 'announcements')) THEN
    RETURN false;
  END IF;

  IF v_announcements IS NOT NULL THEN
    IF jsonb_typeof(v_announcements) <> 'object'
       OR EXISTS (SELECT 1 FROM jsonb_object_keys(v_announcements) k WHERE k NOT IN ('skills', 'drops', 'uniques')) THEN
      RETURN false;
    END IF;

    IF v_announcements ? 'skills' THEN
      IF jsonb_typeof(v_announcements -> 'skills') <> 'array' OR jsonb_array_length(v_announcements -> 'skills') > 24 THEN
        RETURN false;
      END IF;

      IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_announcements -> 'skills') s
        WHERE CASE WHEN jsonb_typeof(s) = 'string'
          THEN NOT lower(s #>> '{}') = ANY (ARRAY[
            'attack', 'defence', 'strength', 'hitpoints', 'ranged', 'prayer', 'magic', 'cooking',
            'woodcutting', 'fletching', 'fishing', 'firemaking', 'crafting', 'smithing', 'mining', 'herblore',
            'agility', 'thieving', 'slayer', 'farming', 'runecraft', 'hunter', 'construction', 'sailing'])
          ELSE true END
      ) THEN
        RETURN false;
      END IF;

      IF (SELECT count(DISTINCT lower(s #>> '{}')) FROM jsonb_array_elements(v_announcements -> 'skills') s) <> jsonb_array_length(v_announcements -> 'skills') THEN
        RETURN false;
      END IF;
    END IF;

    FOREACH v_list IN ARRAY ARRAY['drops', 'uniques'] LOOP
      CONTINUE WHEN NOT v_announcements ? v_list;

      IF jsonb_typeof(v_announcements -> v_list) <> 'array' OR jsonb_array_length(v_announcements -> v_list) > 500 THEN
        RETURN false;
      END IF;

      IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_announcements -> v_list) d
        WHERE CASE WHEN jsonb_typeof(d) = 'number'
          THEN (d::text)::numeric % 1 <> 0 OR (d::text)::numeric NOT BETWEEN 1 AND 2147483647
          ELSE true END
      ) THEN
        RETURN false;
      END IF;

      IF (SELECT count(DISTINCT (d::text)::numeric) FROM jsonb_array_elements(v_announcements -> v_list) d) <> jsonb_array_length(v_announcements -> v_list) THEN
        RETURN false;
      END IF;
    END LOOP;

    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(COALESCE(v_announcements -> 'drops', '[]'::jsonb)) d
      JOIN jsonb_array_elements(COALESCE(v_announcements -> 'uniques', '[]'::jsonb)) u ON (d::text)::numeric = (u::text)::numeric
    ) THEN
      RETURN false;
    END IF;
  END IF;

  IF manifest ? 'queueable' AND jsonb_typeof(manifest -> 'queueable') <> 'boolean' THEN
    RETURN false;
  END IF;

  IF manifest ? 'auto_forward' AND jsonb_typeof(manifest -> 'auto_forward') <> 'boolean' THEN
    RETURN false;
  END IF;

  IF manifest ? 'finish_grace_minutes' THEN
    IF jsonb_typeof(manifest -> 'finish_grace_minutes') <> 'number' THEN
      RETURN false;
    END IF;

    IF (manifest ->> 'finish_grace_minutes')::numeric NOT BETWEEN 1 AND 120
       OR (manifest ->> 'finish_grace_minutes')::numeric % 1 <> 0 THEN
      RETURN false;
    END IF;
  END IF;

  IF jsonb_typeof(v_goals) <> 'array' THEN
    RETURN false;
  END IF;

  IF jsonb_array_length(v_goals) > 16 THEN
    RETURN false;
  END IF;

  FOR v_goal IN SELECT * FROM jsonb_array_elements(v_goals) LOOP
    IF jsonb_typeof(v_goal) <> 'object' THEN
      RETURN false;
    END IF;

    IF (SELECT count(*) FROM jsonb_object_keys(v_goal)) <> 2
       OR jsonb_typeof(v_goal -> 'id') IS DISTINCT FROM 'string'
       OR jsonb_typeof(v_goal -> 'label') IS DISTINCT FROM 'string'
       OR v_goal ->> 'id' !~ '^[a-z][a-z0-9_]{0,31}$'
       OR char_length(v_goal ->> 'label') NOT BETWEEN 1 AND 64 THEN
      RETURN false;
    END IF;
  END LOOP;

  IF (SELECT count(DISTINCT g ->> 'id') FROM jsonb_array_elements(v_goals) g) <> jsonb_array_length(v_goals) THEN
    RETURN false;
  END IF;

  IF v_settings IS NOT NULL THEN
    IF jsonb_typeof(v_settings) <> 'object' OR jsonb_typeof(v_settings -> 'fields') IS DISTINCT FROM 'array' THEN
      RETURN false;
    END IF;

    IF jsonb_array_length(v_settings -> 'fields') > 1000 THEN
      RETURN false;
    END IF;

    FOR v_field IN SELECT * FROM jsonb_array_elements(v_settings -> 'fields') LOOP
      IF jsonb_typeof(v_field) <> 'object' THEN
        RETURN false;
      END IF;
    END LOOP;
  END IF;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION stats.claim_achievement (
  p_user     uuid,
  p_session  uuid,
  p_skill    text    DEFAULT NULL::text,
  p_level    integer DEFAULT NULL::integer,
  p_item     integer DEFAULT NULL::integer,
  p_quantity bigint  DEFAULT NULL::bigint,
  p_value    bigint  DEFAULT NULL::bigint
)
  RETURNS TABLE (
    user_discord   text,
    author_discord text,
    author_name    text,
    title          text,
    url            text
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_session payments.sessions%ROWTYPE;
  v_config stats.config%ROWTYPE;
  v_announcements jsonb;
  v_min_level integer;
  v_unique boolean;
BEGIN
  IF (p_skill IS NULL) = (p_item IS NULL) THEN
    RAISE EXCEPTION 'An achievement is either a level or a drop' USING errcode = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('stats.achievements.' || p_user::text));

  SELECT * INTO v_session FROM payments.sessions s
  WHERE s.id = p_session AND s.user_id = p_user AND s.ended_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'No open session %', p_session USING errcode = 'P0002';
  END IF;

  IF profiles.is_banned(p_user) THEN
    RAISE EXCEPTION 'The account is banned' USING errcode = '42501';
  END IF;

  SELECT v.manifest -> 'announcements' INTO v_announcements FROM scripts.versions v
  WHERE v.id = v_session.script_id AND v.revision = v_session.revision;
  IF v_announcements IS NULL OR jsonb_typeof(v_announcements) <> 'object' THEN
    RAISE EXCEPTION 'The script doesn''t announce achievements' USING errcode = '23514';
  END IF;

  SELECT * INTO v_config FROM stats.config;

  IF p_skill IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(COALESCE(v_announcements -> 'skills', '[]'::jsonb)) s WHERE lower(s) = lower(p_skill)) THEN
      RAISE EXCEPTION 'The script doesn''t train %', p_skill USING errcode = '23514';
    END IF;
    SELECT l.min_level INTO v_min_level FROM stats.achievement_levels l WHERE l.skill = p_skill;
    IF NOT FOUND THEN
      RAISE EXCEPTION '% levels aren''t announced', p_skill USING errcode = '23514';
    END IF;
    IF p_level IS NULL OR p_level < v_min_level OR p_level > 99 THEN
      RAISE EXCEPTION 'Only % levels % to 99 are announced', p_skill, v_min_level USING errcode = '23514';
    END IF;
    IF EXISTS (SELECT 1 FROM stats.achievements a WHERE a.session_id = p_session AND a.skill = p_skill AND a.level >= p_level) THEN
      RAISE EXCEPTION 'This session already announced % level %', p_skill, p_level USING errcode = '23514';
    END IF;
  ELSE
    v_unique := COALESCE(v_announcements -> 'uniques', '[]'::jsonb) @> jsonb_build_array(p_item);
    IF NOT v_unique AND NOT COALESCE(v_announcements -> 'drops', '[]'::jsonb) @> jsonb_build_array(p_item) THEN
      RAISE EXCEPTION 'The script doesn''t announce item %', p_item USING errcode = '23514';
    END IF;
    IF p_quantity IS NULL OR p_quantity < 1 OR p_value < 0 THEN
      RAISE EXCEPTION 'A drop needs a quantity, and a value unless it is untradeable' USING errcode = '22023';
    END IF;
    IF NOT v_unique AND p_value IS NOT NULL AND p_value < v_config.achievement_min_drop_value THEN
      RAISE EXCEPTION 'Only drops worth % gp or more are announced', v_config.achievement_min_drop_value USING errcode = '23514';
    END IF;
  END IF;

  IF (SELECT count(*) FROM stats.achievements a WHERE a.user_id = p_user AND a.created_at > now() - interval '1 hour')
     >= v_config.achievements_per_hour THEN
    RAISE EXCEPTION 'At most % announcements an hour', v_config.achievements_per_hour USING errcode = '54000';
  END IF;

  INSERT INTO stats.achievements (user_id, session_id, script_id, revision, kind, skill, level, item_id, quantity, value)
  VALUES (
    p_user, p_session, v_session.script_id, v_session.revision,
    CASE WHEN p_skill IS NOT NULL THEN 'level'::stats.achievement_kind ELSE 'drop'::stats.achievement_kind END,
    p_skill,
    CASE WHEN p_skill IS NOT NULL THEN p_level END,
    p_item,
    CASE WHEN p_item IS NOT NULL THEN p_quantity END,
    CASE WHEN p_item IS NOT NULL THEN p_value END
  );

  RETURN QUERY
  SELECT profiles.get_provider_id(p_user, 'discord'),
         profiles.get_provider_id(v_session.author_id, 'discord'),
         p.username,
         s.title,
         s.url
  FROM scripts.scripts s
  LEFT JOIN profiles.profiles p ON p.id = v_session.author_id
  WHERE s.id = v_session.script_id;
END;
$function$;

COMMENT ON COLUMN "stats"."config"."achievement_min_drop_value" IS 'The least a tradeable drop, in gp for the whole stack, must be worth to be announced in the Discord achievements channel. Untradeable drops, which have no value, and the items a manifest lists under uniques need only be listed.';
