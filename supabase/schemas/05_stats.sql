-- Schema stats: per-user and per-script totals, limits and online counts


CREATE SCHEMA IF NOT EXISTS "stats";

ALTER SCHEMA "stats" OWNER TO "postgres";

CREATE OR REPLACE FUNCTION "stats"."get_level"("experience" bigint) RETURNS integer
    LANGUAGE "sql" IMMUTABLE
    SET "search_path" TO ''
    AS $$
  SELECT floor(experience / (13034431 / 99))::integer;
$$;


CREATE OR REPLACE FUNCTION "stats"."increment_script_stats"("script_id" "uuid", "add_experience" numeric, "add_gold" numeric, "add_runtime" numeric) RETURNS "void"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
BEGIN
  UPDATE stats.values v
  SET experience = v.experience + add_experience,
      gold       = v.gold + add_gold,
      runtime    = v.runtime + add_runtime
  WHERE v.id = script_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'No stats row for script %', script_id USING errcode = 'P0002';
  END IF;
END;
$$;


CREATE OR REPLACE FUNCTION "stats"."increment_user_stats"("user_id" "uuid", "add_experience" numeric, "add_gold" numeric, "add_runtime" numeric) RETURNS "void"
    LANGUAGE "sql"
    SET "search_path" TO ''
    AS $$
  INSERT INTO stats.stats AS s (id, experience, gold, runtime)
  VALUES (user_id, add_experience, add_gold, add_runtime)
  ON CONFLICT (id) DO UPDATE
  SET experience = s.experience + excluded.experience,
      gold       = s.gold + excluded.gold,
      runtime    = s.runtime + excluded.runtime;
$$;


-- Applies one session report to user, script and tracker totals after checking limits; violations raise
CREATE OR REPLACE FUNCTION "stats"."report_session"("p_session" "uuid", "p_experience" bigint, "p_gold" bigint, "p_minutes" numeric, "p_custom" bigint[] DEFAULT '{}'::bigint[]) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_session payments.sessions%ROWTYPE;
  v_limits stats.limits%ROWTYPE;
  v_custom stats.limits_custom%ROWTYPE;
  v_runtime bigint;
  v_n integer;
  i integer;
BEGIN
  SELECT * INTO v_session FROM payments.sessions WHERE id = p_session FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'No session %', p_session USING errcode = 'P0002';
  END IF;
  IF v_session.ended_at IS NOT NULL THEN
    RAISE EXCEPTION 'Session % has ended', p_session USING errcode = '55000';
  END IF;

  p_custom := COALESCE(p_custom, '{}'::bigint[]);
  IF p_minutes IS NULL OR p_minutes < 0 OR p_experience IS NULL OR p_experience < 0 OR p_gold IS NULL THEN
    RAISE EXCEPTION 'Invalid report' USING errcode = '22023';
  END IF;
  IF p_experience = 0 AND p_gold = 0 AND NOT EXISTS (SELECT 1 FROM unnest(p_custom) c WHERE c <> 0) THEN
    RAISE EXCEPTION 'Nothing was reported' USING errcode = '22023';
  END IF;

  -- Both bounds 0 means no limit is configured for that value
  SELECT * INTO v_limits FROM stats.limits WHERE id = v_session.script_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'No stats limits for script %', v_session.script_id USING errcode = 'P0002';
  END IF;
  IF NOT (v_limits.xp_min = 0 AND v_limits.xp_max = 0)
     AND (p_experience < v_limits.xp_min * p_minutes OR p_experience > v_limits.xp_max * p_minutes) THEN
    RAISE EXCEPTION 'Reported experience is outside the script''s approved limits' USING errcode = '23514';
  END IF;
  IF NOT (v_limits.gp_min = 0 AND v_limits.gp_max = 0)
     AND (p_gold < v_limits.gp_min * p_minutes OR p_gold > v_limits.gp_max * p_minutes) THEN
    RAISE EXCEPTION 'Reported gold is outside the script''s approved limits' USING errcode = '23514';
  END IF;

  SELECT * INTO v_custom FROM stats.limits_custom WHERE id = v_session.script_id;
  v_n := COALESCE(cardinality(p_custom), 0);
  IF v_n > COALESCE(cardinality(v_custom.trackers), 0) THEN
    RAISE EXCEPTION 'More custom values than the script has trackers' USING errcode = '23514';
  END IF;
  FOR i IN 1..v_n LOOP
    IF NOT (COALESCE(v_custom.minima[i], 0) = 0 AND COALESCE(v_custom.maxima[i], 0) = 0)
       AND (p_custom[i] < COALESCE(v_custom.minima[i], 0) * p_minutes
            OR p_custom[i] > COALESCE(v_custom.maxima[i], 0) * p_minutes) THEN
      RAISE EXCEPTION 'Reported custom value % is outside the script''s approved limits', i USING errcode = '23514';
    END IF;
  END LOOP;

  v_runtime := round(p_minutes * 60 * 1000);
  PERFORM stats.increment_script_stats(v_session.script_id, p_experience, p_gold, v_runtime);
  PERFORM stats.increment_user_stats(v_session.user_id, p_experience, p_gold, v_runtime);

  IF v_n > 0 THEN
    -- Element-wise add, growing the stored array to the number of trackers
    UPDATE stats.values_custom vc
    SET "values" = (
      SELECT COALESCE(array_agg(COALESCE(vc."values"[g], 0) + COALESCE(p_custom[g], 0) ORDER BY g), '{}'::bigint[])
      FROM generate_series(1, GREATEST(cardinality(vc."values"), v_n)) g
    )
    WHERE vc.id = v_session.script_id;
  END IF;
END;
$$;


-- Tables

CREATE TABLE IF NOT EXISTS "stats"."limits" (
    "id" "uuid" NOT NULL,
    "xp_min" integer DEFAULT 0 NOT NULL,
    "xp_max" integer DEFAULT 0 NOT NULL,
    "gp_min" bigint DEFAULT 0 NOT NULL,
    "gp_max" bigint DEFAULT 0 NOT NULL
);


CREATE TABLE IF NOT EXISTS "stats"."limits_custom" (
    "id" "uuid" NOT NULL,
    "trackers" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "minima" bigint[] DEFAULT '{}'::bigint[] NOT NULL,
    "maxima" bigint[] DEFAULT '{}'::bigint[] NOT NULL
);


COMMENT ON TABLE "stats"."limits_custom" IS 'Custom script stats';

CREATE TABLE IF NOT EXISTS "stats"."stats" (
    "id" "uuid" NOT NULL,
    "experience" bigint DEFAULT 0 NOT NULL,
    "gold" bigint DEFAULT 0 NOT NULL,
    "runtime" bigint DEFAULT 0 NOT NULL,
    "levels" integer GENERATED ALWAYS AS ("stats"."get_level"("experience")) STORED NOT NULL
);


-- Needs a REFRESH MATERIALIZED VIEW from somewhere (cron/API), it is not refreshed automatically.
CREATE MATERIALIZED VIEW "stats"."totals" AS
 SELECT COALESCE("subquery"."experience", (0)::bigint) AS "experience",
    COALESCE("subquery"."gold", (0)::bigint) AS "gold",
    COALESCE("stats"."get_level"(COALESCE("subquery"."experience", (0)::bigint)), 0) AS "levels",
    COALESCE("subquery"."runtime", (0)::bigint) AS "runtime"
   FROM ( SELECT ("sum"("stats"."experience"))::bigint AS "experience",
            ("sum"("stats"."gold"))::bigint AS "gold",
            ("sum"("stats"."runtime"))::bigint AS "runtime"
           FROM "stats"."stats") "subquery";


CREATE TABLE IF NOT EXISTS "stats"."values" (
    "id" "uuid" NOT NULL,
    "experience" bigint DEFAULT 0 NOT NULL,
    "gold" bigint DEFAULT 0 NOT NULL,
    "runtime" bigint DEFAULT 0 NOT NULL,
    "levels" integer GENERATED ALWAYS AS ("stats"."get_level"("experience")) STORED NOT NULL
);


CREATE TABLE IF NOT EXISTS "stats"."values_custom" (
    "id" "uuid" NOT NULL,
    "values" bigint[] DEFAULT '{}'::bigint[] NOT NULL
);


CREATE TABLE IF NOT EXISTS "stats"."website" (
    "id" "uuid" NOT NULL,
    "downloads" "uuid"[] DEFAULT '{}'::"uuid"[] NOT NULL,
    "total" bigint GENERATED ALWAYS AS (COALESCE("array_length"("downloads", 1), 0)) STORED
);


CREATE TABLE IF NOT EXISTS "stats"."website_monthly" (
    "id" "uuid" NOT NULL,
    "date" timestamp with time zone DEFAULT ("now"() AT TIME ZONE 'utc'::"text") NOT NULL,
    "downloads" "uuid"[] DEFAULT '{}'::"uuid"[] NOT NULL,
    "total" bigint GENERATED ALWAYS AS (COALESCE("array_length"("downloads", 1), 0)) STORED
);


CREATE TABLE IF NOT EXISTS "stats"."config" (
    "id" boolean DEFAULT true NOT NULL,
    "achievement_min_drop_value" bigint DEFAULT 1000000 NOT NULL,
    "achievements_per_hour" integer DEFAULT 10 NOT NULL,
    CONSTRAINT "config_singleton" CHECK ("id"),
    CONSTRAINT "config_achievements_check" CHECK ("achievement_min_drop_value" >= 0 AND "achievements_per_hour" > 0)
);

COMMENT ON COLUMN "stats"."config"."achievement_min_drop_value" IS 'The least a tradeable drop, in gp for the whole stack, must be worth to be announced in the Discord achievements channel. Untradeable drops, which have no value, and the items a manifest lists under uniques need only be listed.';

COMMENT ON COLUMN "stats"."config"."achievements_per_hour" IS 'Announcements a user can post in any hour.';


CREATE TABLE IF NOT EXISTS "stats"."achievement_levels" (
    "skill" "text" NOT NULL,
    "min_level" integer DEFAULT 80 NOT NULL,
    CONSTRAINT "achievement_levels_min_level_check" CHECK ("min_level" BETWEEN 1 AND 99)
);

COMMENT ON TABLE "stats"."achievement_levels" IS 'The lowest level announced per skill. A skill without a row is never announced.';


CREATE TYPE "stats"."achievement_kind" AS ENUM (
    'level',
    'drop'
);


CREATE TABLE IF NOT EXISTS "stats"."achievements" (
    "id" bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
    "user_id" "uuid" NOT NULL,
    "session_id" "uuid" NOT NULL,
    "script_id" "uuid" NOT NULL,
    "revision" integer NOT NULL,
    "kind" "stats"."achievement_kind" NOT NULL,
    "skill" "text",
    "level" integer,
    "item_id" integer,
    "quantity" bigint,
    "value" bigint,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "achievements_kind_check" CHECK (
        ("kind" = 'level' AND "skill" IS NOT NULL AND "level" IS NOT NULL AND "item_id" IS NULL AND "quantity" IS NULL AND "value" IS NULL)
        OR ("kind" = 'drop' AND "skill" IS NULL AND "level" IS NULL AND "item_id" IS NOT NULL AND "quantity" >= 1 AND ("value" IS NULL OR "value" >= 0))
    )
);

COMMENT ON TABLE "stats"."achievements" IS 'Achievements posted to the Discord achievements channel, written only by stats.claim_achievement.';


CREATE OR REPLACE FUNCTION "stats"."claim_achievement"("p_user" "uuid", "p_session" "uuid", "p_skill" "text" DEFAULT NULL::"text", "p_level" integer DEFAULT NULL::integer, "p_item" integer DEFAULT NULL::integer, "p_quantity" bigint DEFAULT NULL::bigint, "p_value" bigint DEFAULT NULL::bigint) RETURNS TABLE("user_discord" "text", "author_discord" "text", "author_name" "text", "title" "text", "url" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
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
$$;


-- Author of the script or moderator+: who may read its private stats and edit its limits
CREATE OR REPLACE FUNCTION "stats"."can_manage"("script_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT scripts.is_author(profiles.uid(), script_id) OR profiles.min_role(profiles.uid(), 'moderator'::profiles.roles);
$$;


-- Public online counts from open sessions (numbers only)

CREATE OR REPLACE FUNCTION "stats"."online_count"() RETURNS bigint
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  SELECT count(DISTINCT s.user_id)
  FROM payments.sessions s
  WHERE s.ended_at IS NULL
    AND s.last_seen > now() - make_interval(mins => (SELECT c.session_timeout_minutes FROM payments.config c));
$$;

-- Online sessions per viewable script; MATERIALIZED keeps can_view to once per script
CREATE OR REPLACE FUNCTION "stats"."online_per_script"() RETURNS TABLE ("script_id" "uuid", "users" bigint)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  WITH online AS MATERIALIZED (
    SELECT s.script_id, count(DISTINCT s.user_id) AS users
    FROM payments.sessions s
    WHERE s.ended_at IS NULL
      AND s.last_seen > now() - make_interval(mins => (SELECT c.session_timeout_minutes FROM payments.config c))
    GROUP BY s.script_id
  )
  SELECT o.script_id, o.users
  FROM online o
  WHERE scripts.can_view(profiles.uid(), o.script_id);
$$;

-- Keys

ALTER TABLE ONLY "stats"."config"
    ADD CONSTRAINT "config_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "stats"."achievement_levels"
    ADD CONSTRAINT "achievement_levels_pkey" PRIMARY KEY ("skill");

ALTER TABLE ONLY "stats"."achievements"
    ADD CONSTRAINT "achievements_pkey" PRIMARY KEY ("id");

CREATE INDEX "achievements_user_id_created_at_idx" ON "stats"."achievements" USING "btree" ("user_id", "created_at");

CREATE INDEX "achievements_session_id_skill_idx" ON "stats"."achievements" USING "btree" ("session_id", "skill");

CREATE INDEX "achievements_script_id_idx" ON "stats"."achievements" USING "btree" ("script_id");

ALTER TABLE ONLY "stats"."limits"
    ADD CONSTRAINT "limits_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "stats"."limits_custom"
    ADD CONSTRAINT "limits_custom_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "stats"."stats"
    ADD CONSTRAINT "stats_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "stats"."values"
    ADD CONSTRAINT "values_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "stats"."values_custom"
    ADD CONSTRAINT "values_custom_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "stats"."website"
    ADD CONSTRAINT "website_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "stats"."website_monthly"
    ADD CONSTRAINT "website_monthly_pkey" PRIMARY KEY ("id", "date");

ALTER TABLE ONLY "stats"."achievements"
    ADD CONSTRAINT "achievements_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "profiles"."profiles"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."achievements"
    ADD CONSTRAINT "achievements_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "payments"."sessions"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."achievements"
    ADD CONSTRAINT "achievements_script_id_fkey" FOREIGN KEY ("script_id") REFERENCES "scripts"."scripts"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."limits"
    ADD CONSTRAINT "limits_id_fkey" FOREIGN KEY ("id") REFERENCES "scripts"."scripts"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."limits_custom"
    ADD CONSTRAINT "limits_custom_id_fkey" FOREIGN KEY ("id") REFERENCES "scripts"."scripts"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."stats"
    ADD CONSTRAINT "stats_id_fkey" FOREIGN KEY ("id") REFERENCES "profiles"."profiles"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."values"
    ADD CONSTRAINT "values_id_fkey" FOREIGN KEY ("id") REFERENCES "scripts"."scripts"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."values_custom"
    ADD CONSTRAINT "values_custom_id_fkey" FOREIGN KEY ("id") REFERENCES "scripts"."scripts"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."website"
    ADD CONSTRAINT "website_id_fkey" FOREIGN KEY ("id") REFERENCES "scripts"."scripts"("id") ON UPDATE CASCADE ON DELETE CASCADE;

ALTER TABLE ONLY "stats"."website_monthly"
    ADD CONSTRAINT "website_monthly_id_fkey" FOREIGN KEY ("id") REFERENCES "scripts"."scripts"("id") ON UPDATE CASCADE ON DELETE CASCADE;

-- RLS (service_role bypasses it, so there are no write policies for it)

ALTER TABLE "stats"."config" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."achievement_levels" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."achievements" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."limits" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."limits_custom" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."stats" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."values" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."values_custom" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."website" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "stats"."website_monthly" ENABLE ROW LEVEL SECURITY;

CREATE POLICY "SELECT for OWNER and MODERATOR" ON "stats"."stats" FOR SELECT TO "authenticated" USING ((("id" = "profiles"."uid"()) OR "profiles"."min_role"("profiles"."uid"(), 'moderator'::"profiles"."roles")));

CREATE POLICY "SELECT for OWNER" ON "stats"."limits" FOR SELECT TO "authenticated" USING ("stats"."can_manage"("id"));

CREATE POLICY "SELECT for OWNER" ON "stats"."limits_custom" FOR SELECT TO "authenticated" USING ("stats"."can_manage"("id"));

CREATE POLICY "SELECT for OWNER" ON "stats"."values" FOR SELECT TO "authenticated" USING ("stats"."can_manage"("id"));

CREATE POLICY "SELECT for OWNER" ON "stats"."values_custom" FOR SELECT TO "authenticated" USING ("stats"."can_manage"("id"));

CREATE POLICY "SELECT for OWNER" ON "stats"."website" FOR SELECT TO "authenticated" USING (("scripts"."is_author"("profiles"."uid"(), "id") OR "profiles"."is_role"("profiles"."uid"(), 'administrator'::"profiles"."roles")));

CREATE POLICY "SELECT for OWNER" ON "stats"."website_monthly" FOR SELECT TO "authenticated" USING (("scripts"."is_author"("profiles"."uid"(), "id") OR "profiles"."is_role"("profiles"."uid"(), 'administrator'::"profiles"."roles")));

CREATE POLICY "UPDATE for OWNER" ON "stats"."limits" FOR UPDATE TO "authenticated" USING (("profiles"."min_role"("profiles"."uid"(), 'moderator'::"profiles"."roles") OR "scripts"."is_author"("profiles"."uid"(), "id"))) WITH CHECK (("profiles"."min_role"("profiles"."uid"(), 'moderator'::"profiles"."roles") OR "scripts"."is_author"("profiles"."uid"(), "id")));

CREATE POLICY "UPDATE for OWNER" ON "stats"."limits_custom" FOR UPDATE TO "authenticated" USING (("profiles"."min_role"("profiles"."uid"(), 'moderator'::"profiles"."roles") OR "scripts"."is_author"("profiles"."uid"(), "id"))) WITH CHECK (("profiles"."min_role"("profiles"."uid"(), 'moderator'::"profiles"."roles") OR "scripts"."is_author"("profiles"."uid"(), "id")));

-- Privileges

GRANT USAGE ON SCHEMA "stats" TO "anon", "authenticated", "service_role";

REVOKE ALL ON TABLE "stats"."limits", "stats"."limits_custom", "stats"."stats", "stats"."totals", "stats"."values", "stats"."values_custom", "stats"."website", "stats"."website_monthly" FROM "anon", "authenticated";

REVOKE ALL ON TABLE "stats"."config", "stats"."achievement_levels", "stats"."achievements" FROM "anon", "authenticated";
GRANT ALL ON TABLE "stats"."config", "stats"."achievement_levels", "stats"."achievements" TO "service_role";

GRANT SELECT ON TABLE "stats"."stats" TO "authenticated";
GRANT SELECT ON TABLE "stats"."limits", "stats"."limits_custom", "stats"."values", "stats"."values_custom", "stats"."website", "stats"."website_monthly" TO "authenticated";
GRANT UPDATE ("xp_min", "xp_max", "gp_min", "gp_max") ON TABLE "stats"."limits" TO "authenticated";
GRANT UPDATE ("trackers", "minima", "maxima") ON TABLE "stats"."limits_custom" TO "authenticated";
GRANT ALL ON TABLE "stats"."limits", "stats"."limits_custom", "stats"."stats", "stats"."totals", "stats"."values", "stats"."values_custom", "stats"."website", "stats"."website_monthly" TO "service_role";

REVOKE ALL ON FUNCTION "stats"."increment_script_stats"("script_id" "uuid", "add_experience" numeric, "add_gold" numeric, "add_runtime" numeric) FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "stats"."increment_user_stats"("user_id" "uuid", "add_experience" numeric, "add_gold" numeric, "add_runtime" numeric) FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "stats"."report_session"("p_session" "uuid", "p_experience" bigint, "p_gold" bigint, "p_minutes" numeric, "p_custom" bigint[]) FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION "stats"."can_manage"("script_id" "uuid") TO "anon", "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "stats"."online_count"() TO "anon", "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "stats"."online_per_script"() TO "anon", "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "stats"."get_level"("experience" bigint) TO "anon", "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "stats"."increment_script_stats"("script_id" "uuid", "add_experience" numeric, "add_gold" numeric, "add_runtime" numeric) TO "service_role";
GRANT EXECUTE ON FUNCTION "stats"."increment_user_stats"("user_id" "uuid", "add_experience" numeric, "add_gold" numeric, "add_runtime" numeric) TO "service_role";
REVOKE ALL ON FUNCTION "stats"."claim_achievement"("p_user" "uuid", "p_session" "uuid", "p_skill" "text", "p_level" integer, "p_item" integer, "p_quantity" bigint, "p_value" bigint) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "stats"."claim_achievement"("p_user" "uuid", "p_session" "uuid", "p_skill" "text", "p_level" integer, "p_item" integer, "p_quantity" bigint, "p_value" bigint) TO "service_role";
GRANT EXECUTE ON FUNCTION "stats"."report_session"("p_session" "uuid", "p_experience" bigint, "p_gold" bigint, "p_minutes" numeric, "p_custom" bigint[]) TO "service_role";
