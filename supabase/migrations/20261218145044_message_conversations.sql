-- Messages can be conversations the user replies to, which an administrator closes and reopens; the inbox orders and marks read by activity, so a new reply brings a message back as unread.

SET local check_function_bodies = off;

DROP INDEX "info"."messages_user_id_idx";

DROP FUNCTION "info"."send_message"(uuid, uuid, text, text, bigint);

CREATE SEQUENCE "info"."message_activity" AS bigint INCREMENT BY 1 MINVALUE 1 MAXVALUE 9223372036854775807 START WITH 1 CACHE 1 NO CYCLE;

CREATE TABLE "info"."message_replies" (
  "id"         bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "message_id" bigint                   NOT NULL,
  "author_id"  uuid,
  "from_team"  boolean                  NOT NULL,
  "body"       text                     NOT NULL,
  "created_at" timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "message_replies_body_check" CHECK (((body = btrim(body)) AND ((char_length(body) >= 1) AND (char_length(body) <= 4000)))),
  CONSTRAINT "message_replies_pkey" PRIMARY KEY (id)
);

ALTER TABLE "info"."message_replies"
  ENABLE ROW LEVEL SECURITY;

ALTER TABLE "info"."messages"
  ADD COLUMN "conversation" boolean NOT NULL DEFAULT false;

ALTER TABLE "info"."messages"
  ADD COLUMN "closed_at" timestamp WITH time zone;

ALTER TABLE "info"."messages"
  ADD COLUMN "activity" bigint NOT NULL DEFAULT nextval('info.message_activity'::regclass);

UPDATE info.messages SET activity = id;

SELECT setval('info.message_activity', GREATEST((SELECT max(id) FROM info.messages), 1));

ALTER TABLE "info"."messages"
  ADD COLUMN "sender_unread" bigint;

CREATE OR REPLACE FUNCTION info.answer_message (
  p_admin   uuid,
  p_message bigint,
  p_body    text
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
    RAISE EXCEPTION 'only administrators can answer messages' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM info.messages m WHERE m.id = p_message AND m.conversation) THEN
    RAISE EXCEPTION 'conversation not found' USING ERRCODE = 'no_data_found';
  END IF;

  INSERT INTO info.message_replies (message_id, author_id, from_team, body)
  VALUES (p_message, p_admin, true, btrim(p_body))
  RETURNING id INTO v_id;

  UPDATE info.messages SET activity = nextval('info.message_activity'), read_at = NULL WHERE id = p_message;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION info.close_conversation (
  p_admin   uuid,
  p_message bigint,
  p_closed  boolean
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
BEGIN
  IF p_admin IS NULL OR NOT profiles.is_role(p_admin, 'administrator') THEN
    RAISE EXCEPTION 'only administrators can close conversations' USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE info.messages SET closed_at = CASE WHEN p_closed THEN COALESCE(closed_at, now()) END
  WHERE id = p_message AND conversation;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversation not found' USING ERRCODE = 'no_data_found';
  END IF;
END;
$function$;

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
  WHERE user_id = auth.uid() AND activity <= p_up_to AND read_at IS NULL;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

CREATE OR REPLACE FUNCTION info.read_replies (
  p_admin   uuid,
  p_message bigint,
  p_up_to   bigint
)
  RETURNS boolean
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
  WITH marked AS (
    UPDATE info.messages SET sender_unread = NULL
    WHERE id = p_message AND sent_by = p_admin AND sender_unread <= p_up_to
    RETURNING 1
  )
  SELECT EXISTS (SELECT 1 FROM marked);
$function$;

CREATE OR REPLACE FUNCTION info.reply_message (
  p_message bigint,
  p_body    text
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_user uuid := auth.uid();
  v_message info.messages;
  v_id bigint;
BEGIN
  IF v_user IS NULL OR profiles.is_banned(v_user) THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO v_message FROM info.messages m WHERE m.id = p_message AND m.user_id = v_user FOR UPDATE;
  IF NOT FOUND OR NOT v_message.conversation THEN
    RAISE EXCEPTION 'message not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_message.closed_at IS NOT NULL THEN
    RAISE EXCEPTION 'this conversation is closed' USING ERRCODE = 'object_not_in_prerequisite_state';
  END IF;
  IF COALESCE(btrim(p_body), '') = '' THEN
    RAISE EXCEPTION 'write a reply' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('info.message_replies.' || v_user::text));
  IF (SELECT count(*) FROM info.message_replies r WHERE r.author_id = v_user AND r.created_at > now() - interval '10 minutes') >= 30 THEN
    RAISE EXCEPTION 'too many replies' USING ERRCODE = 'program_limit_exceeded';
  END IF;
  IF (SELECT count(*) FROM info.message_replies r WHERE r.message_id = p_message) >= 200 THEN
    RAISE EXCEPTION 'this conversation is full' USING ERRCODE = 'program_limit_exceeded';
  END IF;

  INSERT INTO info.message_replies (message_id, author_id, from_team, body)
  VALUES (p_message, v_user, false, btrim(p_body))
  RETURNING id INTO v_id;

  UPDATE info.messages SET activity = nextval('info.message_activity'), sender_unread = v_id WHERE id = p_message;

  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION info.send_message (
  p_admin        uuid,
  p_user         uuid,
  p_title        text,
  p_body         text,
  p_microcredits bigint,
  p_conversation boolean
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

  INSERT INTO info.messages (user_id, sent_by, title, body, microcredits, conversation)
  VALUES (p_user, p_admin, btrim(p_title), btrim(p_body), p_microcredits, COALESCE(p_conversation, false))
  RETURNING id INTO v_id;

  IF p_microcredits > 0 THEN
    PERFORM payments.post_credits(p_user, 'adjustment', p_microcredits, NULL, NULL, NULL, 'message ' || v_id || ': ' || btrim(p_title), NULL, p_admin, p_microcredits);
  END IF;

  RETURN v_id;
END;
$function$;

ALTER TABLE "info"."message_replies"
  ADD CONSTRAINT "message_replies_author_id_fkey" FOREIGN KEY (author_id) REFERENCES profiles.profiles(id) ON DELETE SET NULL;

ALTER TABLE "info"."message_replies"
  ADD CONSTRAINT "message_replies_message_id_fkey" FOREIGN KEY (message_id) REFERENCES info.messages(id) ON DELETE CASCADE;

ALTER TABLE "info"."messages"
  ADD CONSTRAINT "messages_closed_check" CHECK ((conversation OR (closed_at IS NULL)));

CREATE INDEX message_replies_author_id_idx ON info.message_replies USING btree (author_id, created_at DESC);

CREATE INDEX message_replies_message_id_idx ON info.message_replies USING btree (message_id, id);

CREATE INDEX messages_sender_unread_idx ON info.messages USING btree (sent_by)
  WHERE (sender_unread IS NOT NULL);

CREATE INDEX messages_user_id_idx ON info.messages USING btree (user_id, activity DESC);

CREATE POLICY "SELECT for OWNER" ON "info"."message_replies"
  FOR SELECT
  TO "authenticated"
  USING ((EXISTS ( SELECT 1
   FROM info.messages m
  WHERE (m.id = message_replies.message_id))));

REVOKE ALL ON FUNCTION "info"."answer_message"(uuid, bigint, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "info"."answer_message"(uuid, bigint, text) TO "postgres", "service_role";

REVOKE ALL ON FUNCTION "info"."close_conversation"(uuid, bigint, boolean) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "info"."close_conversation"(uuid, bigint, boolean) TO "postgres", "service_role";

REVOKE ALL ON FUNCTION "info"."read_replies"(uuid, bigint, bigint) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "info"."read_replies"(uuid, bigint, bigint) TO "postgres", "service_role";

REVOKE ALL ON FUNCTION "info"."reply_message"(bigint, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "info"."reply_message"(bigint, text) TO "authenticated", "postgres";

REVOKE ALL ON FUNCTION "info"."send_message"(uuid, uuid, text, text, bigint, boolean) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "info"."send_message"(uuid, uuid, text, text, bigint, boolean) TO "postgres", "service_role";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "info"."message_activity" TO "postgres", "service_role";

GRANT SELECT ("body") ON TABLE "info"."message_replies" TO "authenticated";

GRANT SELECT ("created_at") ON TABLE "info"."message_replies" TO "authenticated";

GRANT SELECT ("from_team") ON TABLE "info"."message_replies" TO "authenticated";

GRANT SELECT ("id") ON TABLE "info"."message_replies" TO "authenticated";

GRANT SELECT ("message_id") ON TABLE "info"."message_replies" TO "authenticated";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "info"."message_replies" TO "postgres", "service_role";

REVOKE ALL ("activity") ON TABLE "info"."messages" FROM "authenticated";

GRANT SELECT ("activity") ON TABLE "info"."messages" TO "authenticated";

REVOKE ALL ("closed_at") ON TABLE "info"."messages" FROM "authenticated";

GRANT SELECT ("closed_at") ON TABLE "info"."messages" TO "authenticated";

REVOKE ALL ("conversation") ON TABLE "info"."messages" FROM "authenticated";

GRANT SELECT ("conversation") ON TABLE "info"."messages" TO "authenticated";
