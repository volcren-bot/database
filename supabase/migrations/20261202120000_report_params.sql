-- 20261201160317 reached production before list_reports took an id and the report functions took the optional script last.

SET local check_function_bodies = off;

DROP FUNCTION "feedback"."submit_report"(feedback.report_kind, feedback.report_target, uuid, text);

DROP FUNCTION "feedback"."file_report"(uuid, feedback.report_kind, feedback.report_target, uuid, text, text, jsonb, jsonb);

DROP FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target, feedback.report_status);

CREATE OR REPLACE FUNCTION feedback.file_report (
  p_user        uuid,
  p_kind        feedback.report_kind,
  p_target      feedback.report_target,
  p_description text,
  p_log         text,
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

  INSERT INTO feedback.reports (kind, target, script_id, user_id, description, log, snapshot, diagnostics)
  VALUES (p_kind, p_target, p_script, p_user, v_description, NULLIF(p_log, ''), p_snapshot, p_diagnostics)
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION feedback.list_reports (
  p_script uuid                   DEFAULT NULL::uuid,
  p_kind   feedback.report_kind   DEFAULT NULL::feedback.report_kind,
  p_target feedback.report_target DEFAULT NULL::feedback.report_target,
  p_status feedback.report_status DEFAULT NULL::feedback.report_status,
  p_id     uuid                   DEFAULT NULL::uuid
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
    has_snapshot    boolean,
    has_diagnostics boolean,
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
    r.log IS NOT NULL, r.snapshot IS NOT NULL, r.diagnostics IS NOT NULL,
    r.status, r.assigned_to, a.username, r.created_at, r.updated_at
  FROM feedback.reports r
  LEFT JOIN scripts.scripts s ON s.id = r.script_id
  JOIN profiles.profiles u ON u.id = r.user_id
  LEFT JOIN profiles.profiles a ON a.id = r.assigned_to
  WHERE (p_script IS NULL OR r.script_id = p_script)
    AND (p_kind IS NULL OR r.kind = p_kind)
    AND (p_target IS NULL OR r.target = p_target)
    AND (p_status IS NULL OR r.status = p_status)
    AND (p_id IS NULL OR r.id = p_id)
    AND feedback.can_view_report(r)
  ORDER BY r.created_at DESC
  LIMIT 200;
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
  RETURN feedback.file_report(auth.uid(), p_kind, p_target, p_description, NULL, NULL, NULL, p_script);
END;
$function$;

REVOKE ALL ON FUNCTION "feedback"."file_report"(uuid, feedback.report_kind, feedback.report_target, text, text, jsonb, jsonb, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."file_report"(uuid, feedback.report_kind, feedback.report_target, text, text, jsonb, jsonb, uuid) TO "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target, feedback.report_status, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target, feedback.report_status, uuid) TO "authenticated", "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."submit_report"(feedback.report_kind, feedback.report_target, text, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."submit_report"(feedback.report_kind, feedback.report_target, text, uuid) TO "authenticated", "postgres";
