CREATE OR REPLACE FUNCTION "scripts"."store_page"("p_user" "uuid", "p_community" boolean, "p_offset" integer, "p_limit" integer) RETURNS TABLE ("id" "uuid", "url" "text", "title" "text", "description" "text", "categories" "scripts"."category"[], "stage" "scripts"."stage", "type" "scripts"."type", "price" bigint, "revision" integer, "updated_at" timestamp with time zone, "queueable" boolean, "can_access" boolean, "community" boolean, "granted" boolean, "author" "text", "online" bigint)
    LANGUAGE "sql" STABLE
    SET "search_path" TO ''
    AS $$
  WITH page AS MATERIALIZED (
    SELECT s.id, s.url, s.title, s.description, m.categories, m.stage, m.type, m.price, p.revision, p.updated_at, p.queueable, k.community, k.granted, a.username
    FROM scripts.scripts s
    JOIN scripts.metadata m ON m.id = s.id
    JOIN scripts.protected p ON p.id = s.id
    JOIN profiles.profiles a ON a.id = p.author
    CROSS JOIN LATERAL (SELECT a.role < 'scripter'::profiles.roles AS community, scripts.has_grant(p_user, s.id) AS granted) k
    WHERE CASE
        WHEN p_community THEN k.community
        ELSE k.granted OR CASE WHEN k.community THEN p.author = p_user ELSE s.published END
      END
      AND scripts.can_view(p_user, s.id)
    ORDER BY p.updated_at DESC, s.id
    LIMIT p_limit OFFSET p_offset
  )
  SELECT page.id, page.url, page.title, page.description, page.categories, page.stage, page.type, page.price, NULLIF(page.revision, 0), page.updated_at, page.queueable,
         scripts.can_access(p_user, page.id), page.community, page.granted, page.username,
         (SELECT count(DISTINCT o.user_id) FROM payments.sessions o
          WHERE o.script_id = page.id AND o.ended_at IS NULL
            AND o.last_seen > now() - make_interval(mins => (SELECT c.session_timeout_minutes FROM payments.config c)))
  FROM page
  ORDER BY page.updated_at DESC, page.id;
$$;

REVOKE ALL ON FUNCTION "scripts"."store_page"("p_user" "uuid", "p_community" boolean, "p_offset" integer, "p_limit" integer) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "scripts"."store_page"("p_user" "uuid", "p_community" boolean, "p_offset" integer, "p_limit" integer) TO "service_role";

DROP FUNCTION "payments"."session_quote"("uuid", "uuid");

CREATE OR REPLACE FUNCTION "payments"."session_quote"("p_user" "uuid", "p_script" "uuid") RETURNS TABLE ("price" bigint, "rank" integer, "fee" bigint, "required" bigint, "injector" "text")
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  WITH open AS (
    SELECT count(*)::integer AS rank FROM payments.sessions s WHERE s.user_id = p_user AND s.ended_at IS NULL
  ), priced AS (
    SELECT CASE
      WHEN p.author = p_user OR profiles.min_role(p_user, 'tester'::profiles.roles) OR scripts.has_grant(p_user, p_script) THEN 0
      ELSE m.price
    END AS price, v.injector
    FROM scripts.protected p
    JOIN scripts.metadata m ON m.id = p.id
    LEFT JOIN scripts.versions v ON v.id = p.id AND v.revision = p.revision
    WHERE p.id = p_script AND scripts.can_view(p_user, p_script)
  )
  SELECT priced.price, open.rank, payments.session_fee(p_user, open.rank), payments.required_balance(priced.price, payments.session_fee(p_user, open.rank)), priced.injector
  FROM priced, open;
$$;

REVOKE ALL ON FUNCTION "payments"."session_quote"("uuid", "uuid") FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "payments"."session_quote"("uuid", "uuid") TO "service_role";

DROP FUNCTION "payments"."start_session"("uuid", "uuid");

CREATE OR REPLACE FUNCTION "payments"."start_session"("p_user" "uuid", "p_script" "uuid") RETURNS TABLE ("session_id" "uuid", "revision" integer, "files" "text"[], "entry" "text", "rank" integer, "fee" bigint, "injector" "text", "price" bigint)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
DECLARE
  v_author uuid;
  v_revision integer;
  v_listed_price bigint;
  v_price bigint;
  v_files text[];
  v_entry text;
  v_injector text;
  v_id uuid;
  v_rank integer;
  v_fee bigint;
  v_required bigint;
BEGIN
  IF profiles.is_banned(p_user) THEN
    RAISE EXCEPTION 'account banned' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF NOT scripts.can_access(p_user, p_script) OR scripts.author_is_banned(p_script) THEN
    RAISE EXCEPTION 'script not accessible' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT p.author, p.revision, m.price INTO v_author, v_revision, v_listed_price
  FROM scripts.protected p
  JOIN scripts.metadata m ON m.id = p.id
  WHERE p.id = p_script;

  SELECT v.files, v.entry, v.injector INTO v_files, v_entry, v_injector FROM scripts.versions v
  WHERE v.id = p_script AND v.revision = v_revision AND v.status = 'live'::scripts.version_status;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'script % has no live revision', p_script;
  END IF;

  IF v_injector IS NULL OR EXISTS (SELECT 1 FROM scripts.injectors i WHERE i.version = v_injector AND i.retired_at IS NOT NULL) THEN
    RAISE EXCEPTION 'the live revision of script % runs on an injector that is no longer supported', p_script USING ERRCODE = 'object_not_in_prerequisite_state';
  END IF;

  v_price := CASE
    WHEN v_author = p_user OR profiles.min_role(p_user, 'tester'::profiles.roles) OR scripts.has_grant(p_user, p_script) THEN 0
    ELSE v_listed_price
  END;

  -- the new session ranks after every open one, and an extra instance pays the fee even on a free script
  SELECT count(*)::integer INTO v_rank FROM payments.sessions s WHERE s.user_id = p_user AND s.ended_at IS NULL;
  v_fee := payments.session_fee(p_user, v_rank);
  v_required := payments.required_balance(v_price, v_fee);

  IF v_required > 0 AND COALESCE((SELECT a.microcredits FROM payments.accounts a WHERE a.user_id = p_user), 0) < v_required THEN
    RAISE EXCEPTION 'insufficient credits' USING ERRCODE = 'check_violation';
  END IF;

  INSERT INTO payments.sessions AS s (user_id, script_id, author_id, revision, price)
  VALUES (p_user, p_script, v_author, v_revision, v_price)
  RETURNING s.id INTO v_id;

  RETURN QUERY SELECT v_id, v_revision, v_files, v_entry, v_rank, v_fee, v_injector, v_price;
END;
$$;

REVOKE ALL ON FUNCTION "payments"."start_session"("uuid", "uuid") FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "payments"."start_session"("uuid", "uuid") TO "service_role";

DROP FUNCTION "scripts"."accessible"("uuid", "uuid"[]);

DROP FUNCTION "stats"."online_per_script"();
