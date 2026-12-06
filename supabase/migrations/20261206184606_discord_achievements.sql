-- Discord achievement announcements: the manifest's announcements key, per-skill minimum levels, limits, the log of posted achievements and stats.claim_achievement, which the API calls before it posts one.

SET local check_function_bodies = off;

CREATE TABLE "stats"."achievement_levels" (
  "skill"     text    NOT NULL,
  "min_level" integer NOT NULL DEFAULT 80,
  CONSTRAINT "achievement_levels_min_level_check" CHECK (((min_level >= 1) AND (min_level <= 99))),
  CONSTRAINT "achievement_levels_pkey" PRIMARY KEY (skill)
);

ALTER TABLE "stats"."achievement_levels"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "stats"."achievements" (
  "id"         bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "user_id"    uuid                     NOT NULL,
  "session_id" uuid                     NOT NULL,
  "script_id"  uuid                     NOT NULL,
  "revision"   integer                  NOT NULL,
  "skill"      text,
  "level"      integer,
  "item_id"    integer,
  "quantity"   bigint,
  "value"      bigint,
  "created_at" timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "achievements_pkey" PRIMARY KEY (id)
);

ALTER TABLE "stats"."achievements"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "stats"."config" (
  "id"                         boolean NOT NULL DEFAULT true,
  "achievement_min_drop_value" bigint  NOT NULL DEFAULT 1000000,
  "achievements_per_hour"      integer NOT NULL DEFAULT 10,
  CONSTRAINT "config_achievements_check" CHECK (((achievement_min_drop_value >= 0) AND (achievements_per_hour > 0))),
  CONSTRAINT "config_pkey" PRIMARY KEY (id),
  CONSTRAINT "config_singleton" CHECK (id)
);

ALTER TABLE "stats"."config"
  ENABLE ROW LEVEL SECURITY;

CREATE TYPE "stats"."achievement_kind" AS ENUM (
  'level',
  'drop'
);

ALTER TABLE "stats"."achievements"
  ADD COLUMN "kind" stats.achievement_kind NOT NULL;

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
       OR EXISTS (SELECT 1 FROM jsonb_object_keys(v_announcements) k WHERE k NOT IN ('skills', 'drops')) THEN
      RETURN false;
    END IF;

    IF v_announcements ? 'skills' THEN
      IF jsonb_typeof(v_announcements -> 'skills') <> 'array' OR jsonb_array_length(v_announcements -> 'skills') > 24 THEN
        RETURN false;
      END IF;

      IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_announcements -> 'skills') s
        WHERE CASE WHEN jsonb_typeof(s) = 'string'
          THEN NOT (s #>> '{}') = ANY (ARRAY[
            'Attack', 'Defence', 'Strength', 'Hitpoints', 'Ranged', 'Prayer', 'Magic', 'Cooking',
            'Woodcutting', 'Fletching', 'Fishing', 'Firemaking', 'Crafting', 'Smithing', 'Mining', 'Herblore',
            'Agility', 'Thieving', 'Slayer', 'Farming', 'Runecraft', 'Hunter', 'Construction', 'Sailing'])
          ELSE true END
      ) THEN
        RETURN false;
      END IF;

      IF (SELECT count(DISTINCT s) FROM jsonb_array_elements(v_announcements -> 'skills') s) <> jsonb_array_length(v_announcements -> 'skills') THEN
        RETURN false;
      END IF;
    END IF;

    IF v_announcements ? 'drops' THEN
      IF jsonb_typeof(v_announcements -> 'drops') <> 'array' OR jsonb_array_length(v_announcements -> 'drops') > 500 THEN
        RETURN false;
      END IF;

      IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_announcements -> 'drops') d
        WHERE CASE WHEN jsonb_typeof(d) = 'number'
          THEN (d::text)::numeric % 1 <> 0 OR (d::text)::numeric NOT BETWEEN 1 AND 2147483647
          ELSE true END
      ) THEN
        RETURN false;
      END IF;

      IF (SELECT count(DISTINCT (d::text)::numeric) FROM jsonb_array_elements(v_announcements -> 'drops') d) <> jsonb_array_length(v_announcements -> 'drops') THEN
        RETURN false;
      END IF;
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
    IF NOT COALESCE(v_announcements -> 'skills', '[]'::jsonb) @> jsonb_build_array(p_skill) THEN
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
    IF p_quantity IS NULL OR p_quantity < 1 OR p_value IS NULL THEN
      RAISE EXCEPTION 'A drop needs a quantity and a value' USING errcode = '22023';
    END IF;
    IF p_value < v_config.achievement_min_drop_value THEN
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
    NOT NULL) AND (quantity >= 1) AND (value >= 0))));

ALTER TABLE "stats"."achievements"
  ADD CONSTRAINT "achievements_script_id_fkey" FOREIGN KEY (script_id) REFERENCES scripts.scripts(id) ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE "stats"."achievements"
  ADD CONSTRAINT "achievements_session_id_fkey" FOREIGN KEY (session_id) REFERENCES payments.sessions(id) ON DELETE CASCADE;

ALTER TABLE "stats"."achievements"
  ADD CONSTRAINT "achievements_user_id_fkey" FOREIGN KEY (user_id) REFERENCES profiles.profiles(id) ON UPDATE CASCADE ON DELETE CASCADE;

CREATE INDEX achievements_script_id_idx ON stats.achievements USING btree (script_id);

CREATE INDEX achievements_session_id_skill_idx ON stats.achievements USING btree (session_id, skill);

CREATE INDEX achievements_user_id_created_at_idx ON stats.achievements USING btree (user_id, created_at);

COMMENT ON COLUMN "stats"."config"."achievement_min_drop_value" IS 'The least a drop, in gp for the whole stack, must be worth to be announced in the Discord achievements channel.';

COMMENT ON COLUMN "stats"."config"."achievements_per_hour" IS 'Announcements a user can post in any hour.';

COMMENT ON TABLE "stats"."achievement_levels" IS 'The lowest level announced per skill. A skill without a row is never announced.';

COMMENT ON TABLE "stats"."achievements" IS 'Achievements posted to the Discord achievements channel, written only by stats.claim_achievement.';

REVOKE ALL ON FUNCTION "stats"."claim_achievement"(uuid, uuid, text, integer, integer, bigint, bigint) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "stats"."claim_achievement"(uuid, uuid, text, integer, integer, bigint, bigint) TO "postgres", "service_role";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "stats"."achievement_levels" TO "postgres", "service_role";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "stats"."achievements" TO "postgres", "service_role";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "stats"."config" TO "postgres", "service_role";

GRANT USAGE ON TYPE "stats"."achievement_kind" TO "postgres";

REVOKE ALL ON TABLE "stats"."config", "stats"."achievement_levels", "stats"."achievements" FROM "anon", "authenticated";

REVOKE ALL ON FUNCTION "stats"."claim_achievement"(uuid, uuid, text, integer, integer, bigint, bigint) FROM "anon", "authenticated";

INSERT INTO "stats"."config" ("id") VALUES (true);

INSERT INTO "stats"."achievement_levels" ("skill")
SELECT unnest(ARRAY[
  'Attack', 'Defence', 'Strength', 'Hitpoints', 'Ranged', 'Prayer', 'Magic', 'Cooking',
  'Woodcutting', 'Fletching', 'Fishing', 'Firemaking', 'Crafting', 'Smithing', 'Mining', 'Herblore',
  'Agility', 'Thieving', 'Slayer', 'Farming', 'Runecraft', 'Hunter', 'Construction', 'Sailing'
]);
