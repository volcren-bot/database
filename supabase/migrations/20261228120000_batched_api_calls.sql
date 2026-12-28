CREATE OR REPLACE FUNCTION "scripts"."accessible"("accesser_id" "uuid", "script_ids" "uuid"[]) RETURNS SETOF "uuid"
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  SELECT i.id FROM unnest(script_ids) AS i(id) WHERE scripts.can_access(accesser_id, i.id);
$$;

REVOKE ALL ON FUNCTION "scripts"."accessible"("accesser_id" "uuid", "script_ids" "uuid"[]) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "scripts"."accessible"("accesser_id" "uuid", "script_ids" "uuid"[]) TO "service_role";

CREATE OR REPLACE FUNCTION "payments"."heartbeat_user_session"("p_user" "uuid", "p_session" "uuid") RETURNS TABLE ("alive" boolean, "end_reason" "payments"."session_end", "microcredits" bigint, "charged_until" timestamp with time zone, "rank" integer, "fee" bigint, "fee_charged" bigint)
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
DECLARE
  v_alive boolean;
  v_rank integer;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM payments.sessions s WHERE s.id = p_session AND s.user_id = p_user) THEN
    RETURN;
  END IF;

  v_alive := payments.heartbeat_session(p_session);

  IF v_alive THEN
    v_rank := payments.session_rank(p_session);
  END IF;

  RETURN QUERY
  SELECT v_alive, s.end_reason, COALESCE(a.microcredits, 0), s.charged_until, v_rank,
         CASE WHEN v_alive THEN payments.session_fee(p_user, v_rank) END, s.fee_charged
  FROM payments.sessions s
  LEFT JOIN payments.accounts a ON a.user_id = s.user_id
  WHERE s.id = p_session;
END;
$$;

REVOKE ALL ON FUNCTION "payments"."heartbeat_user_session"("uuid", "uuid") FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "payments"."heartbeat_user_session"("uuid", "uuid") TO "service_role";
