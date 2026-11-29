-- Bug reports become one per session (sending again replaces it), and scoring needs a session that billed an hour.
-- Sessions that already have several reports keep only the newest.

SET local check_function_bodies = off;

DELETE FROM "feedback"."reports" r
USING "feedback"."reports" newer
WHERE newer.session_id = r.session_id
  AND (newer.created_at, newer.id) > (r.created_at, r.id);

ALTER TABLE "feedback"."reports"
  ADD CONSTRAINT "reports_session_id_key" UNIQUE (session_id);

DROP FUNCTION "feedback"."recent_sessions"(uuid);

CREATE OR REPLACE FUNCTION feedback.recent_sessions (
  p_user uuid
)
  RETURNS TABLE (
    session_id uuid,
    script_id  uuid,
    title      text,
    url        text,
    revision   integer,
    started_at timestamp with time zone,
    ended_at   timestamp with time zone,
    score      smallint,
    scorable   boolean,
    reported   boolean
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
    EXISTS (SELECT 1 FROM feedback.reports r WHERE r.session_id = s.id)
  FROM payments.sessions s
  JOIN scripts.scripts sc ON sc.id = s.script_id
  WHERE s.user_id = p_user AND COALESCE(s.ended_at, now()) >= now() - interval '24 hours'
  ORDER BY s.started_at DESC
  LIMIT 50;
$function$;

CREATE OR REPLACE FUNCTION feedback.report_session (
  p_user        uuid,
  p_session     uuid,
  p_description text,
  p_log         text,
  p_snapshot    jsonb,
  p_diagnostics jsonb
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_session payments.sessions;
  v_id uuid;
BEGIN
  IF profiles.is_banned(p_user) THEN
    RAISE EXCEPTION 'account banned' USING ERRCODE = 'insufficient_privilege';
  END IF;

  v_session := feedback.recent_session(p_user, p_session);

  PERFORM pg_advisory_xact_lock(hashtext('feedback.reports.' || p_user::text));
  IF NOT EXISTS (SELECT 1 FROM feedback.reports r WHERE r.session_id = v_session.id)
    AND (SELECT count(*) FROM feedback.reports r WHERE r.user_id = p_user AND r.created_at > now() - interval '1 hour') >= 5 THEN
    RAISE EXCEPTION 'too many reports' USING ERRCODE = 'program_limit_exceeded';
  END IF;

  INSERT INTO feedback.reports AS f (script_id, user_id, session_id, revision, description, log, snapshot, diagnostics)
  VALUES (v_session.script_id, p_user, v_session.id, v_session.revision, COALESCE(btrim(p_description), ''), NULLIF(p_log, ''), p_snapshot, p_diagnostics)
  ON CONFLICT (session_id) DO UPDATE
    SET description = EXCLUDED.description, log = EXCLUDED.log, snapshot = EXCLUDED.snapshot, diagnostics = EXCLUDED.diagnostics
  RETURNING f.id INTO v_id;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION feedback.score_session (
  p_user    uuid,
  p_session uuid,
  p_score   integer
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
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
$function$;

COMMENT ON TABLE "feedback"."reports" IS 'Bug reports, one per session. Written only by feedback.report_session, which replaces the session''s earlier report. Visible to the reporter, the script author, the assigned tester and moderator+; clients may change status and assigned_to only.';

REVOKE ALL ON FUNCTION "feedback"."recent_sessions"(uuid) FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION "feedback"."recent_sessions"(uuid) TO "postgres", "service_role";
