-- Reports get a thread of replies and status changes, and everyone concerned an unread mark per report, shown as a badge on the website and in the loader.

SET local check_function_bodies = off;

DROP FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid);

DROP FUNCTION "feedback"."recent_sessions"(uuid);

CREATE TABLE "feedback"."report_messages" (
  "id"         bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "report_id"  uuid                     NOT NULL,
  "author_id"  uuid,
  "body"       text,
  "status"     feedback.report_status,
  "created_at" timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "report_messages_body_check" CHECK (((body = btrim(body)) AND ((char_length(body) >= 1) AND (char_length(body) <= 2000)))),
  CONSTRAINT "report_messages_content_check" CHECK ((num_nonnulls(body, status) = 1)),
  CONSTRAINT "report_messages_pkey" PRIMARY KEY (id)
);

ALTER TABLE "feedback"."report_messages"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "feedback"."report_unread" (
  "user_id"    uuid   NOT NULL,
  "report_id"  uuid   NOT NULL,
  "message_id" bigint NOT NULL,
  CONSTRAINT "report_unread_pkey" PRIMARY KEY (user_id, report_id)
);

ALTER TABLE "feedback"."report_unread"
  ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION feedback.is_answered (
  p_report uuid
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  SELECT EXISTS (SELECT 1 FROM feedback.report_messages m WHERE m.report_id = p_report AND m.body IS NOT NULL);
$function$;

CREATE OR REPLACE FUNCTION feedback.list_messages (
  p_report uuid
)
  RETURNS TABLE (
    id               bigint,
    author_id        uuid,
    username         text,
    by_script_author boolean,
    body             text,
    status           feedback.report_status,
    created_at       timestamp with time zone
  )
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION feedback.list_reports (
  p_script   uuid                     DEFAULT NULL::uuid,
  p_kind     feedback.report_kind     DEFAULT NULL::feedback.report_kind,
  p_targets  feedback.report_target[] DEFAULT NULL::feedback.report_target[],
  p_statuses feedback.report_status[] DEFAULT NULL::feedback.report_status[],
  p_search   text                     DEFAULT NULL::text,
  p_id       uuid                     DEFAULT NULL::uuid,
  p_unread   boolean                  DEFAULT false
)
  RETURNS TABLE (
    id              uuid,
    kind            feedback.report_kind,
    target          feedback.report_target,
    script_id       uuid,
    script_title    text,
    script_url      text,
    user_id         uuid,
    username        text,
    session_id      uuid,
    revision        integer,
    description     text,
    has_log         boolean,
    has_agent_log   boolean,
    has_snapshot    boolean,
    has_diagnostics boolean,
    has_settings    boolean,
    status          feedback.report_status,
    assigned_to     uuid,
    assignee        text,
    created_at      timestamp with time zone,
    updated_at      timestamp with time zone,
    unread_message  bigint
  )
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
  SELECT r.id, r.kind, r.target, r.script_id, s.title, s.url, r.user_id, u.username, r.session_id, r.revision, r.description,
    r.log IS NOT NULL, r.agent_log IS NOT NULL, r.snapshot IS NOT NULL, r.diagnostics IS NOT NULL, r.settings IS NOT NULL,
    r.status, r.assigned_to, a.username, r.created_at, r.updated_at, n.message_id
  FROM feedback.reports r
  LEFT JOIN scripts.scripts s ON s.id = r.script_id
  JOIN profiles.profiles u ON u.id = r.user_id
  LEFT JOIN profiles.profiles a ON a.id = r.assigned_to
  LEFT JOIN feedback.report_unread n ON n.report_id = r.id AND n.user_id = auth.uid()
  WHERE (p_script IS NULL OR r.script_id = p_script)
    AND (p_kind IS NULL OR r.kind = p_kind)
    AND (p_targets IS NULL OR r.target = ANY (p_targets))
    AND (p_statuses IS NULL OR r.status = ANY (p_statuses))
    AND (p_search IS NULL OR concat_ws(E'\n', r.description, s.title, u.username, a.username)
      ILIKE '%' || replace(replace(replace(p_search, '\', '\\'), '%', '\%'), '_', '\_') || '%')
    AND (p_id IS NULL OR r.id = p_id)
    AND (NOT p_unread OR n.message_id IS NOT NULL)
    AND feedback.can_view_report(r)
  ORDER BY r.created_at DESC
  LIMIT 200;
$function$;

CREATE OR REPLACE FUNCTION feedback.mark_unread (
  p_report  uuid,
  p_message bigint,
  p_users   uuid[],
  p_except  uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  INSERT INTO feedback.report_unread AS f (user_id, report_id, message_id)
  SELECT DISTINCT u, p_report, p_message FROM unnest(p_users) u WHERE u IS NOT NULL AND u IS DISTINCT FROM p_except
  ORDER BY u
  ON CONFLICT (user_id, report_id) DO UPDATE SET message_id = GREATEST(f.message_id, EXCLUDED.message_id);
$function$;

CREATE OR REPLACE FUNCTION feedback.post_message (
  p_report uuid,
  p_body   text
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION feedback.recent_sessions (
  p_user uuid
)
  RETURNS TABLE (
    session_id        uuid,
    script_id         uuid,
    title             text,
    url               text,
    revision          integer,
    started_at        timestamp with time zone,
    ended_at          timestamp with time zone,
    score             smallint,
    scorable          boolean,
    bug_reported      boolean,
    feature_requested boolean,
    bug_answered      boolean,
    feature_answered  boolean
  )
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION feedback.report_session (
  p_user        uuid,
  p_session     uuid,
  p_kind        feedback.report_kind,
  p_target      feedback.report_target,
  p_description text,
  p_log         text,
  p_agent_log   text,
  p_snapshot    jsonb,
  p_diagnostics jsonb,
  p_settings    jsonb
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION feedback.report_watchers (
  r feedback.reports
)
  RETURNS uuid[]
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  SELECT CASE WHEN r.target = 'script'::feedback.report_target
    THEN ARRAY(SELECT p.author FROM scripts.protected p WHERE p.id = r.script_id)
    ELSE ARRAY(SELECT p.id FROM profiles.profiles p WHERE p.role = 'administrator'::profiles.roles)
  END;
$function$;

CREATE OR REPLACE FUNCTION feedback.tr_report_messages_post_insert()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION feedback.tr_reports_post_insert()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
BEGIN
  PERFORM feedback.mark_unread(NEW.id, 0, feedback.report_watchers(NEW), NEW.user_id);
  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION feedback.tr_reports_post_update()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
BEGIN
  IF NEW.status <> OLD.status THEN
    INSERT INTO feedback.report_messages (report_id, author_id, status) VALUES (NEW.id, auth.uid(), NEW.status);
  END IF;
  IF (NEW.target = 'script') <> (OLD.target = 'script') THEN
    PERFORM feedback.mark_unread(NEW.id, 0, feedback.report_watchers(NEW), auth.uid());
  END IF;
  RETURN NULL;
END;
$function$;

ALTER TABLE "feedback"."report_messages"
  ADD CONSTRAINT "report_messages_author_id_fkey" FOREIGN KEY (author_id) REFERENCES profiles.profiles(id) ON DELETE SET NULL;

ALTER TABLE "feedback"."report_messages"
  ADD CONSTRAINT "report_messages_report_id_fkey" FOREIGN KEY (report_id) REFERENCES feedback.reports(id) ON DELETE CASCADE;

ALTER TABLE "feedback"."report_unread"
  ADD CONSTRAINT "report_unread_report_id_fkey" FOREIGN KEY (report_id) REFERENCES feedback.reports(id) ON DELETE CASCADE;

ALTER TABLE "feedback"."report_unread"
  ADD CONSTRAINT "report_unread_user_id_fkey" FOREIGN KEY (user_id) REFERENCES profiles.profiles(id) ON DELETE CASCADE;

CREATE INDEX report_messages_author_id_idx ON feedback.report_messages USING btree (author_id, created_at DESC);

CREATE INDEX report_messages_report_id_idx ON feedback.report_messages USING btree (report_id, id DESC);

CREATE INDEX report_unread_report_id_idx ON feedback.report_unread USING btree (report_id);

CREATE TRIGGER tr_report_messages_post_insert
  AFTER INSERT ON feedback.report_messages
  FOR EACH ROW
  EXECUTE FUNCTION feedback.tr_report_messages_post_insert();

CREATE TRIGGER tr_reports_post_insert
  AFTER INSERT ON feedback.reports
  FOR EACH ROW
  EXECUTE FUNCTION feedback.tr_reports_post_insert();

CREATE TRIGGER tr_reports_post_update
  AFTER UPDATE OF status, target ON feedback.reports
  FOR EACH ROW
  EXECUTE FUNCTION feedback.tr_reports_post_update();

CREATE POLICY "DELETE for OWNER" ON "feedback"."report_unread"
  FOR DELETE
  TO "authenticated"
  USING ((user_id = profiles.uid()));

CREATE POLICY "SELECT for OWNER" ON "feedback"."report_unread"
  FOR SELECT
  TO "authenticated"
  USING (((user_id = profiles.uid()) AND (EXISTS ( SELECT 1
   FROM feedback.reports r
  WHERE (r.id = report_unread.report_id)))));

REVOKE ALL ON FUNCTION "feedback"."is_answered"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."is_answered"(uuid) TO "postgres";

REVOKE ALL ON FUNCTION "feedback"."list_messages"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."list_messages"(uuid) TO "authenticated", "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid, boolean) FROM PUBLIC;

GRANT EXECUTE
  ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid, boolean)
  TO "authenticated", "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."mark_unread"(uuid, bigint, uuid[], uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."mark_unread"(uuid, bigint, uuid[], uuid) TO "postgres";

REVOKE ALL ON FUNCTION "feedback"."post_message"(uuid, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."post_message"(uuid, text) TO "authenticated", "postgres";

REVOKE ALL ON FUNCTION "feedback"."recent_sessions"(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."recent_sessions"(uuid) TO "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."report_watchers"(feedback.reports) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."report_watchers"(feedback.reports) TO "postgres";

REVOKE ALL ON FUNCTION "feedback"."tr_report_messages_post_insert"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."tr_report_messages_post_insert"() TO "postgres";

REVOKE ALL ON FUNCTION "feedback"."tr_reports_post_insert"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."tr_reports_post_insert"() TO "postgres";

REVOKE ALL ON FUNCTION "feedback"."tr_reports_post_update"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."tr_reports_post_update"() TO "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "feedback"."report_messages" TO "postgres", "service_role";

GRANT DELETE, SELECT ON TABLE "feedback"."report_unread" TO "authenticated";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "feedback"."report_unread" TO "postgres", "service_role";
