-- Untradeable drops have no value: stats.claim_achievement takes a null value for them and announces them whenever the manifest lists them, while a tradeable drop still needs the minimum value.

SET local check_function_bodies = off;

ALTER TABLE "stats"."achievements"
  DROP CONSTRAINT "achievements_kind_check";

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
    IF NOT COALESCE(v_announcements -> 'drops', '[]'::jsonb) @> jsonb_build_array(p_item) THEN
      RAISE EXCEPTION 'The script doesn''t announce item %', p_item USING errcode = '23514';
    END IF;
    IF p_quantity IS NULL OR p_quantity < 1 OR p_value < 0 THEN
      RAISE EXCEPTION 'A drop needs a quantity, and a value unless it is untradeable' USING errcode = '22023';
    END IF;
    IF p_value IS NOT NULL AND p_value < v_config.achievement_min_drop_value THEN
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

ALTER TABLE "stats"."achievements"
  ADD CONSTRAINT "achievements_kind_check" CHECK ((((kind = 'level'::stats.achievement_kind) AND (skill IS NOT NULL) AND (level IS
    NOT NULL) AND (item_id IS NULL) AND (quantity IS NULL) AND (value IS NULL)) OR ((kind = 'drop'::stats.achievement_kind) AND (skill IS NULL) AND (level IS NULL) AND (item_id IS
    NOT NULL) AND (quantity >= 1) AND ((value IS NULL) OR (value >= 0)))));

COMMENT ON COLUMN "stats"."config"."achievement_min_drop_value" IS 'The least a tradeable drop, in gp for the whole stack, must be worth to be announced in the Discord achievements channel. Untradeable drops, which have no value, need only be listed.';
