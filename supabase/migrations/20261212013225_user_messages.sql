-- Messages from an administrator to one user, read in the inbox of the website and the loader, with optional bonus microcredits credited when sent.

SET local check_function_bodies = off;

CREATE TABLE "info"."messages" (
  "id"           bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "user_id"      uuid                     NOT NULL,
  "sent_by"      uuid,
  "title"        text                     NOT NULL,
  "body"         text                     NOT NULL,
  "microcredits" bigint                   NOT NULL DEFAULT 0,
  "created_at"   timestamp with time zone NOT NULL DEFAULT now(),
  "read_at"      timestamp with time zone,
  CONSTRAINT "messages_body_check" CHECK (((body = btrim(body)) AND ((char_length(body) >= 1) AND (char_length(body) <= 4000)))),
  CONSTRAINT "messages_microcredits_check" CHECK ((microcredits >= 0)),
  CONSTRAINT "messages_pkey" PRIMARY KEY (id),
  CONSTRAINT "messages_title_check" CHECK (((title = btrim(title)) AND ((char_length(title) >= 1) AND (char_length(title) <= 100))))
);

ALTER TABLE "info"."messages"
  ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION info.read_messages (
  p_up_to bigint
)
  RETURNS integer
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE info.messages SET read_at = now()
  WHERE user_id = auth.uid() AND id <= p_up_to AND read_at IS NULL;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

CREATE OR REPLACE FUNCTION info.send_message (
  p_admin        uuid,
  p_user         uuid,
  p_title        text,
  p_body         text,
  p_microcredits bigint
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_id bigint;
BEGIN
  IF p_admin IS NULL OR NOT profiles.is_role(p_admin, 'administrator') THEN
    RAISE EXCEPTION 'only administrators can send messages' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_microcredits IS NULL OR p_microcredits < 0 THEN
    RAISE EXCEPTION 'microcredits must not be negative' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  INSERT INTO info.messages (user_id, sent_by, title, body, microcredits)
  VALUES (p_user, p_admin, btrim(p_title), btrim(p_body), p_microcredits)
  RETURNING id INTO v_id;

  IF p_microcredits > 0 THEN
    PERFORM payments.post_credits(p_user, 'adjustment', p_microcredits, NULL, NULL, NULL, 'message ' || v_id || ': ' || btrim(p_title), NULL, p_admin, p_microcredits);
  END IF;

  RETURN v_id;
END;
$function$;

ALTER TABLE "info"."messages"
  ADD CONSTRAINT "messages_user_id_fkey" FOREIGN KEY (user_id) REFERENCES profiles.profiles(id) ON DELETE CASCADE;

CREATE INDEX messages_user_id_idx ON info.messages USING btree (user_id, id DESC);

CREATE POLICY "SELECT for OWNER" ON "info"."messages"
  FOR SELECT
  TO "authenticated"
  USING ((user_id = ( SELECT auth.uid() AS uid)));

REVOKE ALL ON FUNCTION "info"."read_messages"(bigint) FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION "info"."read_messages"(bigint) TO "authenticated", "postgres";

REVOKE ALL ON FUNCTION "info"."send_message"(uuid, uuid, text, text, bigint) FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION "info"."send_message"(uuid, uuid, text, text, bigint) TO "postgres", "service_role";

REVOKE ALL ON TABLE "info"."messages" FROM "anon", "authenticated";

GRANT SELECT ("body") ON TABLE "info"."messages" TO "authenticated";

GRANT SELECT ("created_at") ON TABLE "info"."messages" TO "authenticated";

GRANT SELECT ("id") ON TABLE "info"."messages" TO "authenticated";

GRANT SELECT ("microcredits") ON TABLE "info"."messages" TO "authenticated";

GRANT SELECT ("read_at") ON TABLE "info"."messages" TO "authenticated";

GRANT SELECT ("title") ON TABLE "info"."messages" TO "authenticated";

GRANT SELECT ("user_id") ON TABLE "info"."messages" TO "authenticated";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "info"."messages" TO "postgres", "service_role";
