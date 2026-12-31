SET local check_function_bodies = off;

DROP FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid, boolean);

CREATE OR REPLACE FUNCTION feedback.can_view_report (
  r feedback.reports
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  SELECT feedback.is_involved(r) OR profiles.min_role(auth.uid(), 'tester'::profiles.roles);
$function$;

CREATE OR REPLACE FUNCTION feedback.is_involved (
  r feedback.reports
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  SELECT auth.uid() IS NOT NULL AND (
    r.user_id = auth.uid()
    OR r.assigned_to IS NOT DISTINCT FROM auth.uid()
    OR scripts.is_author(auth.uid(), r.script_id)
  );
$function$;

CREATE OR REPLACE FUNCTION feedback.list_reports (
  p_script   uuid                     DEFAULT NULL::uuid,
  p_kind     feedback.report_kind     DEFAULT NULL::feedback.report_kind,
  p_targets  feedback.report_target[] DEFAULT NULL::feedback.report_target[],
  p_statuses feedback.report_status[] DEFAULT NULL::feedback.report_status[],
  p_search   text                     DEFAULT NULL::text,
  p_id       uuid                     DEFAULT NULL::uuid,
  p_unread   boolean                  DEFAULT false,
  p_involved boolean                  DEFAULT NULL::boolean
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
    status_by       text,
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
$function$;

CREATE OR REPLACE FUNCTION feedback.read_reports (
  p_reports uuid[],
  p_up_to   bigint
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  DELETE FROM feedback.report_unread n
  WHERE n.user_id = auth.uid() AND n.report_id = ANY (p_reports) AND n.message_id <= p_up_to;
$function$;

REVOKE ALL ON FUNCTION "feedback"."is_involved"(feedback.reports) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."is_involved"(feedback.reports) TO "authenticated", "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid, boolean, boolean) FROM PUBLIC;

GRANT EXECUTE
  ON FUNCTION "feedback"."list_reports"(uuid, feedback.report_kind, feedback.report_target[], feedback.report_status[], text, uuid, boolean, boolean)
  TO "authenticated", "postgres", "service_role";

REVOKE ALL ON FUNCTION "feedback"."read_reports"(uuid[], bigint) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "feedback"."read_reports"(uuid[], bigint) TO "authenticated", "postgres";
