SET local check_function_bodies = off;

DROP INDEX "feedback"."reports_attachments_idx";

DROP FUNCTION "feedback"."file_report"(uuid, feedback.report_kind, feedback.report_target, text, text, jsonb, jsonb, uuid);

DROP FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid);

DROP FUNCTION "feedback"."report_session"(uuid, uuid, feedback.report_kind, feedback.report_target, text, text, jsonb, jsonb, jsonb);

ALTER TABLE "feedback"."reports"
  ADD COLUMN "agent_log" text;

CREATE OR REPLACE FUNCTION feedback.clear_old_attachments()
  RETURNS integer
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_count integer;
BEGIN
  UPDATE feedback.reports r SET log = NULL, agent_log = NULL, snapshot = NULL, diagnostics = NULL, settings = NULL
  WHERE r.created_at < now() - interval '90 days'
    AND (r.log IS NOT NULL OR r.agent_log IS NOT NULL OR r.snapshot IS NOT NULL OR r.diagnostics IS NOT NULL OR r.settings IS NOT NULL);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

CREATE OR REPLACE FUNCTION feedback.file_report (
  p_user        uuid,
  p_kind        feedback.report_kind,
  p_target      feedback.report_target,
  p_description text,
  p_log         text,
  p_agent_log   text,
  p_snapshot    jsonb,
  p_diagnostics jsonb,
  p_script      uuid                   DEFAULT NULL::uuid
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION feedback.list_reports (
  p_script   uuid                     DEFAULT NULL::uuid,
  p_kind     feedback.report_kind     DEFAULT NULL::feedback.report_kind,
  p_targets  feedback.report_target[] DEFAULT NULL::feedback.report_target[],
  p_statuses feedback.report_status[] DEFAULT NULL::feedback.report_status[],
  p_search   text                     DEFAULT NULL::text,
  p_id       uuid                     DEFAULT NULL::uuid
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
    updated_at      timestamp with time zone
  )
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
  SELECT r.id, r.kind, r.target, r.script_id, s.title, s.url, r.user_id, u.username, r.session_id, r.revision, r.description,
    r.log IS NOT NULL, r.agent_log IS NOT NULL, r.snapshot IS NOT NULL, r.diagnostics IS NOT NULL, r.settings IS NOT NULL,
    r.status, r.assigned_to, a.username, r.created_at, r.updated_at
  FROM feedback.reports r
  LEFT JOIN scripts.scripts s ON s.id = r.script_id
  JOIN profiles.profiles u ON u.id = r.user_id
  LEFT JOIN profiles.profiles a ON a.id = r.assigned_to
  WHERE (p_script IS NULL OR r.script_id = p_script)
    AND (p_kind IS NULL OR r.kind = p_kind)
    AND (p_targets IS NULL OR r.target = ANY (p_targets))
    AND (p_statuses IS NULL OR r.status = ANY (p_statuses))
    AND (p_search IS NULL OR concat_ws(E'\n', r.description, s.title, u.username, a.username)
      ILIKE '%' || replace(replace(replace(p_search, '\', '\\'), '%', '\%'), '_', '\_') || '%')
    AND (p_id IS NULL OR r.id = p_id)
    AND feedback.can_view_report(r)
  ORDER BY r.created_at DESC
  LIMIT 200;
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

  IF NOT EXISTS (SELECT 1 FROM feedback.reports r WHERE r.session_id = v_session.id AND r.kind = p_kind) THEN
    PERFORM feedback.check_report_limit(p_user);
  END IF;

  INSERT INTO feedback.reports AS f (kind, target, script_id, user_id, session_id, revision, description, log, agent_log, snapshot, diagnostics, settings)
  VALUES (p_kind, p_target, v_session.script_id, p_user, v_session.id, v_session.revision, v_description, NULLIF(p_log, ''), NULLIF(p_agent_log, ''), p_snapshot, p_diagnostics, p_settings)
  ON CONFLICT (session_id, kind) DO UPDATE
    SET description = EXCLUDED.description, log = EXCLUDED.log, agent_log = EXCLUDED.agent_log, snapshot = EXCLUDED.snapshot, diagnostics = EXCLUDED.diagnostics, settings = EXCLUDED.settings
  RETURNING f.id INTO v_id;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION feedback.submit_report (
  p_kind        feedback.report_kind,
  p_target      feedback.report_target,
  p_description text,
  p_script      uuid                   DEFAULT NULL::uuid
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_target <> 'website' AND p_kind <> 'feature' THEN
    RAISE EXCEPTION 'report bugs in scripts, the SDK and the client from the loader' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN feedback.file_report(auth.uid(), p_kind, p_target, p_description, NULL, NULL, NULL, NULL, p_script);
END;
$function$;

CREATE OR REPLACE FUNCTION feedback.tr_reports_pre_update()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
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
$function$;

ALTER TABLE "feedback"."reports"
  ADD CONSTRAINT "reports_agent_log_check" CHECK (((agent_log IS NULL) OR (octet_length(agent_log) <= 262144)));

CREATE INDEX reports_attachments_idx ON feedback.reports USING btree (created_at)
  WHERE ((log IS NOT NULL) OR (agent_log IS NOT NULL) OR (snapshot IS NOT NULL) OR (diagnostics IS NOT NULL) OR (settings IS NOT NULL));

REVOKE ALL ON FUNCTION "feedback"."file_report"(uuid, feedback.report_kind, feedback.report_target, text, text, text, jsonb, jsonb, uuid) FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION "feedback"."file_report"(uuid, feedback.report_kind, feedback.report_target, text, text, text, jsonb, jsonb, uuid) TO "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid) FROM PUBLIC, "anon";

GRANT EXECUTE
  ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid)
  TO "authenticated", "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."report_session"(uuid, uuid, feedback.report_kind, feedback.report_target, text, text, text, jsonb, jsonb, jsonb) FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION "feedback"."report_session"(uuid, uuid, feedback.report_kind, feedback.report_target, text, text, text, jsonb, jsonb, jsonb) TO "postgres", "service_role";
