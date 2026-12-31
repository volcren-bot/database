-- Schema feedback: internal script scores, and bug reports and feature requests about scripts, the SDK, the client and the website


CREATE SCHEMA IF NOT EXISTS "feedback";

ALTER SCHEMA "feedback" OWNER TO "postgres";

CREATE TYPE "feedback"."report_status" AS ENUM (
    'open',
    'in_progress',
    'resolved',
    'rejected'
);

CREATE TYPE "feedback"."report_kind" AS ENUM (
    'bug',
    'feature'
);

CREATE TYPE "feedback"."report_target" AS ENUM (
    'script',
    'sdk',
    'client',
    'website'
);

-- Tables

-- One score per user per script; scoring again replaces it and remembers the session it was given on
CREATE TABLE IF NOT EXISTS "feedback"."scores" (
    "script_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "session_id" "uuid" NOT NULL,
    "revision" integer NOT NULL,
    "score" smallint NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "scores_score_check" CHECK (("score" >= 1) AND ("score" <= 10))
);

COMMENT ON TABLE "feedback"."scores" IS 'Internal 1-10 scores. Written only by feedback.score_session; authors see aggregates through feedback.score_summary.';

-- A bug report or feature request, from a run (one of each per session; sending again replaces it) or without one. The attachments are cleared after 90 days by clear_old_attachments
CREATE TABLE IF NOT EXISTS "feedback"."reports" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "kind" "feedback"."report_kind" NOT NULL,
    "target" "feedback"."report_target" NOT NULL,
    "script_id" "uuid",
    "user_id" "uuid" NOT NULL,
    "session_id" "uuid",
    "revision" integer,
    "description" "text" DEFAULT ''::"text" NOT NULL,
    "log" "text",
    "agent_log" "text",
    "snapshot" "jsonb",
    "diagnostics" "jsonb",
    "settings" "jsonb",
    "status" "feedback"."report_status" DEFAULT 'open'::"feedback"."report_status" NOT NULL,
    "assigned_to" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "reports_description_check" CHECK (("char_length"("description") <= 2000)),
    CONSTRAINT "reports_log_check" CHECK ((("log" IS NULL) OR ("octet_length"("log") <= 262144))),
    CONSTRAINT "reports_agent_log_check" CHECK ((("agent_log" IS NULL) OR ("octet_length"("agent_log") <= 262144))),
    CONSTRAINT "reports_snapshot_check" CHECK ((("snapshot" IS NULL) OR ("pg_column_size"("snapshot") <= 65536))),
    CONSTRAINT "reports_diagnostics_check" CHECK ((("diagnostics" IS NULL) OR ("pg_column_size"("diagnostics") <= 16384))),
    CONSTRAINT "reports_settings_check" CHECK ((("settings" IS NULL) OR ("pg_column_size"("settings") <= 16384))),
    CONSTRAINT "reports_script_target_check" CHECK ((("target" <> 'script'::"feedback"."report_target") OR ("script_id" IS NOT NULL))),
    CONSTRAINT "reports_session_check" CHECK (((("session_id" IS NULL) = ("revision" IS NULL)) AND (("session_id" IS NULL) OR ("script_id" IS NOT NULL))))
);

COMMENT ON TABLE "feedback"."reports" IS 'Bug reports and feature requests. Written only by feedback.report_session (one of each kind per session, replaced on resend) and feedback.file_report. Visible to the reporter, the script author, the assignee and tester+; clients may change status, assigned_to, kind and target only.';

CREATE TABLE IF NOT EXISTS "feedback"."report_messages" (
    "id" bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
    "report_id" "uuid" NOT NULL,
    "author_id" "uuid",
    "body" "text",
    "status" "feedback"."report_status",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "report_messages_content_check" CHECK ("num_nonnulls"("body", "status") = 1),
    CONSTRAINT "report_messages_body_check" CHECK ("body" = "btrim"("body") AND "char_length"("body") BETWEEN 1 AND 2000)
);

CREATE TABLE IF NOT EXISTS "feedback"."report_unread" (
    "user_id" "uuid" NOT NULL,
    "report_id" "uuid" NOT NULL,
    "message_id" bigint NOT NULL
);

-- Keys

ALTER TABLE ONLY "feedback"."scores"
    ADD CONSTRAINT "scores_pkey" PRIMARY KEY ("script_id", "user_id");

ALTER TABLE ONLY "feedback"."scores"
    ADD CONSTRAINT "scores_script_id_fkey" FOREIGN KEY ("script_id") REFERENCES "scripts"."scripts"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."scores"
    ADD CONSTRAINT "scores_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "profiles"."profiles"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."scores"
    ADD CONSTRAINT "scores_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "payments"."sessions"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."reports"
    ADD CONSTRAINT "reports_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "feedback"."reports"
    ADD CONSTRAINT "reports_session_id_kind_key" UNIQUE ("session_id", "kind");

ALTER TABLE ONLY "feedback"."reports"
    ADD CONSTRAINT "reports_script_id_fkey" FOREIGN KEY ("script_id") REFERENCES "scripts"."scripts"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."reports"
    ADD CONSTRAINT "reports_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "profiles"."profiles"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."reports"
    ADD CONSTRAINT "reports_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "payments"."sessions"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."reports"
    ADD CONSTRAINT "reports_assigned_to_fkey" FOREIGN KEY ("assigned_to") REFERENCES "profiles"."profiles"("id") ON DELETE SET NULL;

ALTER TABLE ONLY "feedback"."report_messages"
    ADD CONSTRAINT "report_messages_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "feedback"."report_messages"
    ADD CONSTRAINT "report_messages_report_id_fkey" FOREIGN KEY ("report_id") REFERENCES "feedback"."reports"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."report_messages"
    ADD CONSTRAINT "report_messages_author_id_fkey" FOREIGN KEY ("author_id") REFERENCES "profiles"."profiles"("id") ON DELETE SET NULL;

ALTER TABLE ONLY "feedback"."report_unread"
    ADD CONSTRAINT "report_unread_pkey" PRIMARY KEY ("user_id", "report_id");

ALTER TABLE ONLY "feedback"."report_unread"
    ADD CONSTRAINT "report_unread_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "profiles"."profiles"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "feedback"."report_unread"
    ADD CONSTRAINT "report_unread_report_id_fkey" FOREIGN KEY ("report_id") REFERENCES "feedback"."reports"("id") ON DELETE CASCADE;

CREATE INDEX "report_messages_report_id_idx" ON "feedback"."report_messages" USING "btree" ("report_id", "id" DESC);

CREATE INDEX "report_messages_author_id_idx" ON "feedback"."report_messages" USING "btree" ("author_id", "created_at" DESC);

CREATE INDEX "report_unread_report_id_idx" ON "feedback"."report_unread" USING "btree" ("report_id");

CREATE INDEX "reports_script_id_idx" ON "feedback"."reports" USING "btree" ("script_id", "created_at" DESC);

CREATE INDEX "reports_user_id_idx" ON "feedback"."reports" USING "btree" ("user_id", "created_at" DESC);

CREATE INDEX "reports_assigned_to_idx" ON "feedback"."reports" USING "btree" ("assigned_to") WHERE ("assigned_to" IS NOT NULL);

CREATE INDEX "reports_attachments_idx" ON "feedback"."reports" USING "btree" ("created_at") WHERE (("log" IS NOT NULL) OR ("agent_log" IS NOT NULL) OR ("snapshot" IS NOT NULL) OR ("diagnostics" IS NOT NULL) OR ("settings" IS NOT NULL));

-- Functions for the API (service_role)

-- The user's session, if it is theirs and started or ended within the last 24 hours
CREATE OR REPLACE FUNCTION "feedback"."recent_session"("p_user" "uuid", "p_session" "uuid") RETURNS "payments"."sessions"
    LANGUAGE "plpgsql" STABLE
    SET "search_path" TO ''
    AS $$
DECLARE
  v_session payments.sessions;
BEGIN
  SELECT * INTO v_session FROM payments.sessions s WHERE s.id = p_session AND s.user_id = p_user;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'session not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF COALESCE(v_session.ended_at, now()) < now() - interval '24 hours' THEN
    RAISE EXCEPTION 'session too old' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN v_session;
END;
$$;

CREATE OR REPLACE FUNCTION "feedback"."is_answered"("p_report" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT EXISTS (SELECT 1 FROM feedback.report_messages m WHERE m.report_id = p_report AND m.body IS NOT NULL);
$$;

-- The user's sessions of the last 24 hours, newest first, with their score of the script, whether the session ran long enough to score and whether they reported a bug or requested a feature from it and whether that has replies
CREATE OR REPLACE FUNCTION "feedback"."recent_sessions"("p_user" "uuid") RETURNS TABLE ("session_id" "uuid", "script_id" "uuid", "title" "text", "url" "text", "revision" integer, "started_at" timestamp with time zone, "ended_at" timestamp with time zone, "score" smallint, "scorable" boolean, "bug_reported" boolean, "feature_requested" boolean, "bug_answered" boolean, "feature_answered" boolean)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  SELECT s.id, s.script_id, sc.title, sc.url, s.revision, s.started_at, s.ended_at,
    (SELECT f.score FROM feedback.scores f WHERE f.script_id = s.script_id AND f.user_id = p_user),
    s.charged_minutes >= 60,
    EXISTS (SELECT 1 FROM feedback.reports r WHERE r.session_id = s.id AND r.kind = 'bug'),
    EXISTS (SELECT 1 FROM feedback.reports r WHERE r.session_id = s.id AND r.kind = 'feature'),
    EXISTS (SELECT 1 FROM feedback.reports r WHERE r.session_id = s.id AND r.kind = 'bug' AND feedback.is_answered(r.id)),
    EXISTS (SELECT 1 FROM feedback.reports r WHERE r.session_id = s.id AND r.kind = 'feature' AND feedback.is_answered(r.id))
  FROM payments.sessions s
  JOIN scripts.scripts sc ON sc.id = s.script_id
  WHERE s.user_id = p_user AND COALESCE(s.ended_at, now()) >= now() - interval '24 hours'
  ORDER BY s.started_at DESC
  LIMIT 50;
$$;

-- Scores the session's script 1-10, replacing the user's earlier score of it; the session must have billed an hour
CREATE OR REPLACE FUNCTION "feedback"."score_session"("p_user" "uuid", "p_session" "uuid", "p_score" integer) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_session payments.sessions;
BEGIN
  IF profiles.is_banned(p_user) THEN
    RAISE EXCEPTION 'account banned' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_score IS NULL OR p_score < 1 OR p_score > 10 THEN
    RAISE EXCEPTION 'score must be 1 to 10' USING ERRCODE = 'check_violation';
  END IF;

  v_session := feedback.recent_session(p_user, p_session);
  IF v_session.charged_minutes < 60 THEN
    RAISE EXCEPTION 'session shorter than an hour' USING ERRCODE = 'object_not_in_prerequisite_state';
  END IF;

  INSERT INTO feedback.scores AS f (script_id, user_id, session_id, revision, score)
  VALUES (v_session.script_id, p_user, v_session.id, v_session.revision, p_score)
  ON CONFLICT (script_id, user_id) DO UPDATE
    SET session_id = EXCLUDED.session_id, revision = EXCLUDED.revision, score = EXCLUDED.score, updated_at = now();
END;
$$;

CREATE OR REPLACE FUNCTION "feedback"."check_report_limit"("p_user" "uuid") RETURNS "void"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('feedback.reports.' || p_user::text));
  IF (SELECT count(*) FROM feedback.reports r WHERE r.user_id = p_user AND r.created_at > now() - interval '1 hour') >= 5 THEN
    RAISE EXCEPTION 'too many reports' USING ERRCODE = 'program_limit_exceeded';
  END IF;
END;
$$;

-- Files the session's bug report or feature request about its script, the SDK or the client, or replaces the one of that kind sent before, keeping its status, assignee and target; once it has replies, the new description joins them instead. A feature request needs a description. An empty log or agent log is stored as none. p_settings are the script settings the run used.
CREATE OR REPLACE FUNCTION "feedback"."report_session"("p_user" "uuid", "p_session" "uuid", "p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_log" "text", "p_agent_log" "text", "p_snapshot" "jsonb", "p_diagnostics" "jsonb", "p_settings" "jsonb") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_session payments.sessions;
  v_description text := COALESCE(btrim(p_description), '');
  v_sent feedback.reports;
  v_answered boolean;
  v_id uuid;
BEGIN
  IF profiles.is_banned(p_user) THEN
    RAISE EXCEPTION 'account banned' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_kind IS NULL OR p_target IS NULL OR p_target = 'website' THEN
    RAISE EXCEPTION 'a run is reported against its script, the SDK or the client' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_kind = 'feature' AND v_description = '' THEN
    RAISE EXCEPTION 'describe the feature' USING ERRCODE = 'check_violation';
  END IF;

  v_session := feedback.recent_session(p_user, p_session);

  SELECT * INTO v_sent FROM feedback.reports r WHERE r.session_id = v_session.id AND r.kind = p_kind FOR UPDATE;
  IF NOT FOUND THEN
    PERFORM feedback.check_report_limit(p_user);
  END IF;
  v_answered := feedback.is_answered(v_sent.id);

  INSERT INTO feedback.reports AS f (kind, target, script_id, user_id, session_id, revision, description, log, agent_log, snapshot, diagnostics, settings)
  VALUES (p_kind, p_target, v_session.script_id, p_user, v_session.id, v_session.revision, v_description, NULLIF(p_log, ''), NULLIF(p_agent_log, ''), p_snapshot, p_diagnostics, p_settings)
  ON CONFLICT (session_id, kind) DO UPDATE
    SET description = CASE WHEN v_answered THEN f.description ELSE EXCLUDED.description END, log = EXCLUDED.log, agent_log = EXCLUDED.agent_log, snapshot = EXCLUDED.snapshot, diagnostics = EXCLUDED.diagnostics, settings = EXCLUDED.settings
  RETURNING f.id INTO v_id;

  IF v_answered AND v_description NOT IN ('', v_sent.description) THEN
    INSERT INTO feedback.report_messages (report_id, author_id, body) VALUES (v_id, p_user, v_description);
  END IF;

  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION "feedback"."file_report"("p_user" "uuid", "p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_log" "text", "p_agent_log" "text", "p_snapshot" "jsonb", "p_diagnostics" "jsonb", "p_script" "uuid" DEFAULT NULL::"uuid") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_description text := COALESCE(btrim(p_description), '');
  v_id uuid;
BEGIN
  IF profiles.is_banned(p_user) THEN
    RAISE EXCEPTION 'account banned' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_kind IS NULL OR p_target IS NULL THEN
    RAISE EXCEPTION 'kind and target are required' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF (p_target = 'script') <> (p_script IS NOT NULL) THEN
    RAISE EXCEPTION 'only script reports name a script' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_script IS NOT NULL AND NOT scripts.can_view(p_user, p_script) THEN
    RAISE EXCEPTION 'script not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_description = '' THEN
    RAISE EXCEPTION 'describe the problem or the feature' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM feedback.check_report_limit(p_user);

  INSERT INTO feedback.reports (kind, target, script_id, user_id, description, log, agent_log, snapshot, diagnostics)
  VALUES (p_kind, p_target, p_script, p_user, v_description, NULLIF(p_log, ''), NULLIF(p_agent_log, ''), p_snapshot, p_diagnostics)
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$$;

-- Drops the log, agent log, snapshot, diagnostics and settings of reports older than 90 days; the rows stay (pg_cron, 00_extensions.sql)
CREATE OR REPLACE FUNCTION "feedback"."clear_old_attachments"() RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_count integer;
BEGIN
  UPDATE feedback.reports r SET log = NULL, agent_log = NULL, snapshot = NULL, diagnostics = NULL, settings = NULL
  WHERE r.created_at < now() - interval '90 days'
    AND (r.log IS NOT NULL OR r.agent_log IS NOT NULL OR r.snapshot IS NOT NULL OR r.diagnostics IS NOT NULL OR r.settings IS NOT NULL);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- Functions for the webapp (authenticated)

CREATE OR REPLACE FUNCTION "feedback"."is_involved"("r" "feedback"."reports") RETURNS boolean
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT auth.uid() IS NOT NULL AND (
    r.user_id = auth.uid()
    OR r.assigned_to IS NOT DISTINCT FROM auth.uid()
    OR scripts.is_author(auth.uid(), r.script_id)
  );
$$;

-- Whether the caller may read the report: reporter, author of its script (even once moved off the script), assignee or tester+
CREATE OR REPLACE FUNCTION "feedback"."can_view_report"("r" "feedback"."reports") RETURNS boolean
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT feedback.is_involved(r) OR profiles.min_role(auth.uid(), 'tester'::profiles.roles);
$$;

-- Whether the caller may change the report's status: assignee, author of a script report or moderator+
CREATE OR REPLACE FUNCTION "feedback"."can_manage_report"("r" "feedback"."reports") RETURNS boolean
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT auth.uid() IS NOT NULL AND (
    r.assigned_to IS NOT DISTINCT FROM auth.uid()
    OR (r.target = 'script'::feedback.report_target AND scripts.is_author(auth.uid(), r.script_id))
    OR profiles.min_role(auth.uid(), 'moderator'::profiles.roles)
  );
$$;

-- Clients change status, assigned_to, kind and target only. The status takes can_manage_report; assigning takes the author of a script report or moderator+, and the assignee must be tester+; kind and target take tester+
CREATE OR REPLACE FUNCTION "feedback"."tr_reports_pre_update"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
BEGIN
  NEW.updated_at := now();
  IF auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.id <> OLD.id OR NEW.script_id IS DISTINCT FROM OLD.script_id OR NEW.user_id <> OLD.user_id
    OR NEW.session_id IS DISTINCT FROM OLD.session_id OR NEW.revision IS DISTINCT FROM OLD.revision
    OR NEW.description <> OLD.description OR NEW.log IS DISTINCT FROM OLD.log OR NEW.agent_log IS DISTINCT FROM OLD.agent_log
    OR NEW.snapshot IS DISTINCT FROM OLD.snapshot OR NEW.diagnostics IS DISTINCT FROM OLD.diagnostics
    OR NEW.settings IS DISTINCT FROM OLD.settings OR NEW.created_at <> OLD.created_at THEN
    RAISE EXCEPTION 'only status, assigned_to, kind and target can change' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF (NEW.kind <> OLD.kind OR NEW.target <> OLD.target) AND NOT profiles.min_role(auth.uid(), 'tester'::profiles.roles) THEN
    RAISE EXCEPTION 'only testers can move a report' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF NEW.status <> OLD.status AND NOT feedback.can_manage_report(OLD) THEN
    RAISE EXCEPTION 'only the assignee, the script''s author or a moderator can change the status' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF NEW.assigned_to IS DISTINCT FROM OLD.assigned_to THEN
    IF NOT ((OLD.target = 'script' AND scripts.is_author(auth.uid(), OLD.script_id)) OR profiles.min_role(auth.uid(), 'moderator'::profiles.roles)) THEN
      RAISE EXCEPTION 'only the author or a moderator can assign a report' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.assigned_to IS NOT NULL AND NOT profiles.min_role(NEW.assigned_to, 'tester'::profiles.roles) THEN
      RAISE EXCEPTION 'reports can only be assigned to testers' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER "tr_reports_pre_update" BEFORE UPDATE ON "feedback"."reports" FOR EACH ROW EXECUTE FUNCTION "feedback"."tr_reports_pre_update"();

CREATE OR REPLACE FUNCTION "feedback"."report_watchers"("r" "feedback"."reports") RETURNS "uuid"[]
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT CASE WHEN r.target = 'script'::feedback.report_target
    THEN ARRAY(SELECT p.author FROM scripts.protected p WHERE p.id = r.script_id)
    ELSE ARRAY(SELECT p.id FROM profiles.profiles p WHERE p.role = 'administrator'::profiles.roles)
  END;
$$;

CREATE OR REPLACE FUNCTION "feedback"."mark_unread"("p_report" "uuid", "p_message" bigint, "p_users" "uuid"[], "p_except" "uuid") RETURNS "void"
    LANGUAGE "sql"
    SET "search_path" TO ''
    AS $$
  INSERT INTO feedback.report_unread AS f (user_id, report_id, message_id)
  SELECT DISTINCT u, p_report, p_message FROM unnest(p_users) u WHERE u IS NOT NULL AND u IS DISTINCT FROM p_except
  ORDER BY u
  ON CONFLICT (user_id, report_id) DO UPDATE SET message_id = GREATEST(f.message_id, EXCLUDED.message_id);
$$;

CREATE OR REPLACE FUNCTION "feedback"."tr_reports_post_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
BEGIN
  PERFORM feedback.mark_unread(NEW.id, 0, feedback.report_watchers(NEW), NEW.user_id);
  RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER "tr_reports_post_insert" AFTER INSERT ON "feedback"."reports" FOR EACH ROW EXECUTE FUNCTION "feedback"."tr_reports_post_insert"();

CREATE OR REPLACE FUNCTION "feedback"."tr_reports_post_update"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
BEGIN
  IF NEW.status <> OLD.status THEN
    INSERT INTO feedback.report_messages (report_id, author_id, status) VALUES (NEW.id, auth.uid(), NEW.status);
  END IF;
  IF (NEW.target = 'script') <> (OLD.target = 'script') THEN
    PERFORM feedback.mark_unread(NEW.id, 0, feedback.report_watchers(NEW), auth.uid());
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER "tr_reports_post_update" AFTER UPDATE OF "status", "target" ON "feedback"."reports" FOR EACH ROW EXECUTE FUNCTION "feedback"."tr_reports_post_update"();

CREATE OR REPLACE FUNCTION "feedback"."tr_report_messages_post_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_report feedback.reports;
  v_users uuid[];
BEGIN
  SELECT * INTO v_report FROM feedback.reports r WHERE r.id = NEW.report_id;
  v_users := ARRAY[v_report.user_id];
  IF NEW.body IS NOT NULL THEN
    v_users := v_users || v_report.assigned_to || feedback.report_watchers(v_report)
      || ARRAY(SELECT DISTINCT m.author_id FROM feedback.report_messages m WHERE m.report_id = NEW.report_id AND m.body IS NOT NULL);
  END IF;
  PERFORM feedback.mark_unread(NEW.report_id, NEW.id, v_users, NEW.author_id);
  RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER "tr_report_messages_post_insert" AFTER INSERT ON "feedback"."report_messages" FOR EACH ROW EXECUTE FUNCTION "feedback"."tr_report_messages_post_insert"();

CREATE OR REPLACE FUNCTION "feedback"."post_message"("p_report" "uuid", "p_body" "text") RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_user uuid := auth.uid();
  v_id bigint;
BEGIN
  IF v_user IS NULL OR profiles.is_banned(v_user) THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM feedback.reports r WHERE r.id = p_report AND feedback.can_view_report(r)) THEN
    RAISE EXCEPTION 'report not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF COALESCE(btrim(p_body), '') = '' THEN
    RAISE EXCEPTION 'write a message' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('feedback.report_messages.' || v_user::text));
  IF (SELECT count(*) FROM feedback.report_messages m WHERE m.author_id = v_user AND m.body IS NOT NULL AND m.created_at > now() - interval '10 minutes') >= 30 THEN
    RAISE EXCEPTION 'too many messages' USING ERRCODE = 'program_limit_exceeded';
  END IF;

  INSERT INTO feedback.report_messages (report_id, author_id, body) VALUES (p_report, v_user, btrim(p_body)) RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION "feedback"."list_messages"("p_report" "uuid") RETURNS TABLE ("id" bigint, "author_id" "uuid", "username" "text", "by_script_author" boolean, "body" "text", "status" "feedback"."report_status", "created_at" timestamp with time zone)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  SELECT m.* FROM (
    SELECT m.id, m.author_id, u.username, scripts.is_author(m.author_id, r.script_id), m.body, m.status, m.created_at
    FROM feedback.reports r
    JOIN feedback.report_messages m ON m.report_id = r.id
    LEFT JOIN profiles.profiles u ON u.id = m.author_id
    WHERE r.id = p_report AND feedback.can_view_report(r)
    ORDER BY m.id DESC
    LIMIT 500
  ) m
  ORDER BY m.id;
$$;

-- Count, average and a 1-10 histogram of a script's scores, for its author or moderator+
CREATE OR REPLACE FUNCTION "feedback"."score_summary"("p_script" "uuid") RETURNS TABLE ("count" integer, "average" numeric, "histogram" integer[])
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT (scripts.is_author(auth.uid(), p_script) OR profiles.min_role(auth.uid(), 'moderator'::profiles.roles)) THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;

  RETURN QUERY
  SELECT
    (SELECT count(*)::integer FROM feedback.scores f WHERE f.script_id = p_script),
    (SELECT round(avg(f.score), 2) FROM feedback.scores f WHERE f.script_id = p_script),
    (SELECT array_agg(h.c ORDER BY h.n) FROM (
       SELECT n, (SELECT count(*)::integer FROM feedback.scores f WHERE f.script_id = p_script AND f.score = n) AS c
       FROM generate_series(1, 10) n) h);
END;
$$;

CREATE OR REPLACE FUNCTION "feedback"."script_scores"() RETURNS TABLE ("script_id" "uuid", "title" "text", "url" "text", "count" bigint, "average" numeric)
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT s.id, s.title, s.url, count(f.score), round(avg(f.score), 2)
  FROM scripts.scripts s
  LEFT JOIN feedback.scores f ON f.script_id = s.id
  GROUP BY s.id, s.title, s.url;
$$;

-- The reports the caller may see, filtered by any of script, kind, target, status, id, unread and whether they involve the caller, newest first and without attachments, with the reporter's and assignee's usernames and the caller's report_unread.message_id
CREATE OR REPLACE FUNCTION "feedback"."list_reports"("p_script" "uuid" DEFAULT NULL::"uuid", "p_kind" "feedback"."report_kind" DEFAULT NULL::"feedback"."report_kind", "p_targets" "feedback"."report_target"[] DEFAULT NULL::"feedback"."report_target"[], "p_statuses" "feedback"."report_status"[] DEFAULT NULL::"feedback"."report_status"[], "p_search" "text" DEFAULT NULL::"text", "p_id" "uuid" DEFAULT NULL::"uuid", "p_unread" boolean DEFAULT false, "p_involved" boolean DEFAULT NULL::boolean) RETURNS TABLE ("id" "uuid", "kind" "feedback"."report_kind", "target" "feedback"."report_target", "script_id" "uuid", "script_title" "text", "script_url" "text", "user_id" "uuid", "username" "text", "session_id" "uuid", "revision" integer, "description" "text", "has_log" boolean, "has_agent_log" boolean, "has_snapshot" boolean, "has_diagnostics" boolean, "has_settings" boolean, "status" "feedback"."report_status", "assigned_to" "uuid", "assignee" "text", "status_by" "text", "created_at" timestamp with time zone, "updated_at" timestamp with time zone, "unread_message" bigint)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  SELECT r.id, r.kind, r.target, r.script_id, s.title, s.url, r.user_id, u.username, r.session_id, r.revision, r.description,
    r.log IS NOT NULL, r.agent_log IS NOT NULL, r.snapshot IS NOT NULL, r.diagnostics IS NOT NULL, r.settings IS NOT NULL,
    r.status, r.assigned_to, a.username, c.username, r.created_at, r.updated_at, n.message_id
  FROM feedback.reports r
  LEFT JOIN scripts.scripts s ON s.id = r.script_id
  JOIN profiles.profiles u ON u.id = r.user_id
  LEFT JOIN profiles.profiles a ON a.id = r.assigned_to
  LEFT JOIN LATERAL (
    SELECT p.username
    FROM feedback.report_messages m
    LEFT JOIN profiles.profiles p ON p.id = m.author_id
    WHERE m.report_id = r.id AND m.status IS NOT NULL
    ORDER BY m.id DESC
    LIMIT 1
  ) c ON true
  LEFT JOIN feedback.report_unread n ON n.report_id = r.id AND n.user_id = auth.uid()
  WHERE (p_script IS NULL OR r.script_id = p_script)
    AND (p_kind IS NULL OR r.kind = p_kind)
    AND (p_targets IS NULL OR r.target = ANY (p_targets))
    AND (p_statuses IS NULL OR r.status = ANY (p_statuses))
    AND (p_search IS NULL OR concat_ws(E'\n', r.description, s.title, u.username, a.username)
      ILIKE '%' || replace(replace(replace(p_search, '\', '\\'), '%', '\%'), '_', '\_') || '%')
    AND (p_id IS NULL OR r.id = p_id)
    AND (NOT p_unread OR n.message_id IS NOT NULL)
    AND (p_involved IS NULL OR feedback.is_involved(r) = p_involved)
    AND feedback.can_view_report(r)
  ORDER BY r.created_at DESC
  LIMIT 200;
$$;

CREATE OR REPLACE FUNCTION "feedback"."read_reports"("p_reports" "uuid"[], "p_up_to" bigint) RETURNS "void"
    LANGUAGE "sql"
    SET "search_path" TO ''
    AS $$
  DELETE FROM feedback.report_unread n
  WHERE n.user_id = auth.uid() AND n.report_id = ANY (p_reports) AND n.message_id <= p_up_to;
$$;

-- The testers a report can be assigned to, for script authors and moderator+
CREATE OR REPLACE FUNCTION "feedback"."list_testers"() RETURNS TABLE ("id" "uuid", "username" "text", "role" "profiles"."roles")
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  SELECT p.id, p.username, p.role
  FROM profiles.profiles p
  WHERE p.role >= 'tester'::profiles.roles AND p.banned_at IS NULL
    AND auth.uid() IS NOT NULL
    AND (profiles.min_role(auth.uid(), 'moderator'::profiles.roles) OR EXISTS (SELECT 1 FROM scripts.protected pr WHERE pr.author = auth.uid()))
  ORDER BY p.username
  LIMIT 200;
$$;

CREATE OR REPLACE FUNCTION "feedback"."submit_report"("p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_script" "uuid" DEFAULT NULL::"uuid") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_target <> 'website' AND p_kind <> 'feature' THEN
    RAISE EXCEPTION 'report bugs in scripts, the SDK and the client from the loader' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN feedback.file_report(auth.uid(), p_kind, p_target, p_description, NULL, NULL, NULL, NULL, p_script);
END;
$$;

-- RLS

ALTER TABLE "feedback"."scores" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "feedback"."reports" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "feedback"."report_messages" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "feedback"."report_unread" ENABLE ROW LEVEL SECURITY;

CREATE POLICY "SELECT for OWNER and MODERATOR" ON "feedback"."scores" FOR SELECT TO "authenticated"
    USING (("user_id" = "profiles"."uid"()) OR "profiles"."min_role"("profiles"."uid"(), 'moderator'::"profiles"."roles"));

CREATE POLICY "SELECT for ALLOWED" ON "feedback"."reports" FOR SELECT TO "authenticated"
    USING ("feedback"."can_view_report"("reports"));

CREATE POLICY "UPDATE for ALLOWED" ON "feedback"."reports" FOR UPDATE TO "authenticated"
    USING (("feedback"."can_manage_report"("reports") OR "profiles"."min_role"("profiles"."uid"(), 'tester'::"profiles"."roles")))
    WITH CHECK (("feedback"."can_manage_report"("reports") OR "profiles"."min_role"("profiles"."uid"(), 'tester'::"profiles"."roles")));

CREATE POLICY "DELETE for OWNER and MODERATOR" ON "feedback"."reports" FOR DELETE TO "authenticated"
    USING (("user_id" = "profiles"."uid"()) OR "profiles"."min_role"("profiles"."uid"(), 'moderator'::"profiles"."roles"));

CREATE POLICY "SELECT for OWNER" ON "feedback"."report_unread" FOR SELECT TO "authenticated"
    USING (("user_id" = "profiles"."uid"()) AND (EXISTS (SELECT 1 FROM "feedback"."reports" "r" WHERE "r"."id" = "report_unread"."report_id")));

CREATE POLICY "DELETE for OWNER" ON "feedback"."report_unread" FOR DELETE TO "authenticated"
    USING ("user_id" = "profiles"."uid"());

-- Grants

GRANT USAGE ON SCHEMA "feedback" TO "authenticated", "service_role";

REVOKE ALL ON TABLE "feedback"."scores" FROM "anon", "authenticated";
GRANT SELECT ON TABLE "feedback"."scores" TO "authenticated";
GRANT ALL ON TABLE "feedback"."scores" TO "service_role";

REVOKE ALL ON TABLE "feedback"."reports" FROM "anon", "authenticated";
GRANT SELECT, DELETE ON TABLE "feedback"."reports" TO "authenticated";
GRANT UPDATE ("status", "assigned_to", "kind", "target") ON TABLE "feedback"."reports" TO "authenticated";
GRANT ALL ON TABLE "feedback"."reports" TO "service_role";

REVOKE ALL ON TABLE "feedback"."report_messages" FROM "anon", "authenticated";
GRANT ALL ON TABLE "feedback"."report_messages" TO "service_role";

REVOKE ALL ON TABLE "feedback"."report_unread" FROM "anon", "authenticated";
GRANT SELECT, DELETE ON TABLE "feedback"."report_unread" TO "authenticated";
GRANT ALL ON TABLE "feedback"."report_unread" TO "service_role";

REVOKE ALL ON FUNCTION "feedback"."recent_session"("p_user" "uuid", "p_session" "uuid") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."recent_sessions"("p_user" "uuid") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."score_session"("p_user" "uuid", "p_session" "uuid", "p_score" integer) FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."check_report_limit"("p_user" "uuid") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."report_session"("p_user" "uuid", "p_session" "uuid", "p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_log" "text", "p_agent_log" "text", "p_snapshot" "jsonb", "p_diagnostics" "jsonb", "p_settings" "jsonb") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."file_report"("p_user" "uuid", "p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_log" "text", "p_agent_log" "text", "p_snapshot" "jsonb", "p_diagnostics" "jsonb", "p_script" "uuid") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."clear_old_attachments"() FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."tr_reports_pre_update"() FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."is_answered"("p_report" "uuid") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."report_watchers"("r" "feedback"."reports") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."mark_unread"("p_report" "uuid", "p_message" bigint, "p_users" "uuid"[], "p_except" "uuid") FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."tr_reports_post_insert"() FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."tr_reports_post_update"() FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."tr_report_messages_post_insert"() FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "feedback"."recent_session"("p_user" "uuid", "p_session" "uuid") TO "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."recent_sessions"("p_user" "uuid") TO "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."score_session"("p_user" "uuid", "p_session" "uuid", "p_score" integer) TO "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."report_session"("p_user" "uuid", "p_session" "uuid", "p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_log" "text", "p_agent_log" "text", "p_snapshot" "jsonb", "p_diagnostics" "jsonb", "p_settings" "jsonb") TO "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."file_report"("p_user" "uuid", "p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_log" "text", "p_agent_log" "text", "p_snapshot" "jsonb", "p_diagnostics" "jsonb", "p_script" "uuid") TO "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."clear_old_attachments"() TO "service_role";

-- Called by the policies (TO authenticated)
REVOKE ALL ON FUNCTION "feedback"."is_involved"("r" "feedback"."reports") FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."can_view_report"("r" "feedback"."reports") FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."can_manage_report"("r" "feedback"."reports") FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."score_summary"("p_script" "uuid") FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."script_scores"() FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION "feedback"."list_reports"("p_script" "uuid", "p_kind" "feedback"."report_kind", "p_targets" "feedback"."report_target"[], "p_statuses" "feedback"."report_status"[], "p_search" "text", "p_id" "uuid", "p_unread" boolean, "p_involved" boolean) FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."read_reports"("p_reports" "uuid"[], "p_up_to" bigint) FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."post_message"("p_report" "uuid", "p_body" "text") FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."list_messages"("p_report" "uuid") FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."list_testers"() FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "feedback"."submit_report"("p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_script" "uuid") FROM PUBLIC, "anon";
GRANT EXECUTE ON FUNCTION "feedback"."is_involved"("r" "feedback"."reports") TO "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."can_view_report"("r" "feedback"."reports") TO "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."can_manage_report"("r" "feedback"."reports") TO "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."score_summary"("p_script" "uuid") TO "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."script_scores"() TO "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."list_reports"("p_script" "uuid", "p_kind" "feedback"."report_kind", "p_targets" "feedback"."report_target"[], "p_statuses" "feedback"."report_status"[], "p_search" "text", "p_id" "uuid", "p_unread" boolean, "p_involved" boolean) TO "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."read_reports"("p_reports" "uuid"[], "p_up_to" bigint) TO "authenticated";
GRANT EXECUTE ON FUNCTION "feedback"."post_message"("p_report" "uuid", "p_body" "text") TO "authenticated";
GRANT EXECUTE ON FUNCTION "feedback"."list_messages"("p_report" "uuid") TO "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."list_testers"() TO "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION "feedback"."submit_report"("p_kind" "feedback"."report_kind", "p_target" "feedback"."report_target", "p_description" "text", "p_script" "uuid") TO "authenticated";
