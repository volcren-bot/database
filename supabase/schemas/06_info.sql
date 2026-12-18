-- Schema info: legal documents, one row per published version (the latest is current), and messages to users


CREATE SCHEMA IF NOT EXISTS "info";

ALTER SCHEMA "info" OWNER TO "postgres";

CREATE TYPE "info"."kind" AS ENUM (
    'privacy_policy',
    'user_tos',
    'scripter_tos',
    'community_tos'
);


CREATE TABLE IF NOT EXISTS "info"."documents" (
    "kind" "info"."kind" NOT NULL,
    "version" integer NOT NULL,
    "content" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE ONLY "info"."documents"
    ADD CONSTRAINT "documents_pkey" PRIMARY KEY ("kind", "version");

-- Which document version each user accepted, written only by accept_terms
CREATE TABLE IF NOT EXISTS "info"."acceptances" (
    "user_id" "uuid" NOT NULL,
    "kind" "info"."kind" NOT NULL,
    "version" integer NOT NULL,
    "accepted_at" timestamp with time zone DEFAULT "now"() NOT NULL
);

ALTER TABLE ONLY "info"."acceptances"
    ADD CONSTRAINT "acceptances_pkey" PRIMARY KEY ("user_id", "kind", "version");

ALTER TABLE ONLY "info"."acceptances"
    ADD CONSTRAINT "acceptances_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "profiles"."profiles"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "info"."acceptances"
    ADD CONSTRAINT "acceptances_document_fkey" FOREIGN KEY ("kind", "version") REFERENCES "info"."documents"("kind", "version");

CREATE SEQUENCE IF NOT EXISTS "info"."message_activity";

CREATE TABLE IF NOT EXISTS "info"."messages" (
    "id" bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
    "user_id" "uuid" NOT NULL,
    "sent_by" "uuid",
    "title" "text" NOT NULL,
    "body" "text" NOT NULL,
    "microcredits" bigint DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "read_at" timestamp with time zone,
    "conversation" boolean DEFAULT false NOT NULL,
    "closed_at" timestamp with time zone,
    "activity" bigint DEFAULT "nextval"('"info"."message_activity"'::"regclass") NOT NULL,
    "sender_unread" bigint,
    CONSTRAINT "messages_closed_check" CHECK ("conversation" OR "closed_at" IS NULL),
    CONSTRAINT "messages_title_check" CHECK ("title" = "btrim"("title") AND "char_length"("title") BETWEEN 1 AND 100),
    CONSTRAINT "messages_body_check" CHECK ("body" = "btrim"("body") AND "char_length"("body") BETWEEN 1 AND 4000),
    CONSTRAINT "messages_microcredits_check" CHECK ("microcredits" >= 0)
);

ALTER TABLE ONLY "info"."messages"
    ADD CONSTRAINT "messages_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "info"."messages"
    ADD CONSTRAINT "messages_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "profiles"."profiles"("id") ON DELETE CASCADE;

CREATE INDEX "messages_user_id_idx" ON "info"."messages" USING "btree" ("user_id", "activity" DESC);

CREATE INDEX "messages_sender_unread_idx" ON "info"."messages" USING "btree" ("sent_by") WHERE "sender_unread" IS NOT NULL;

CREATE TABLE IF NOT EXISTS "info"."message_replies" (
    "id" bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
    "message_id" bigint NOT NULL,
    "author_id" "uuid",
    "from_team" boolean NOT NULL,
    "body" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "message_replies_body_check" CHECK ("body" = "btrim"("body") AND "char_length"("body") BETWEEN 1 AND 4000)
);

ALTER TABLE ONLY "info"."message_replies"
    ADD CONSTRAINT "message_replies_pkey" PRIMARY KEY ("id");

ALTER TABLE ONLY "info"."message_replies"
    ADD CONSTRAINT "message_replies_message_id_fkey" FOREIGN KEY ("message_id") REFERENCES "info"."messages"("id") ON DELETE CASCADE;

ALTER TABLE ONLY "info"."message_replies"
    ADD CONSTRAINT "message_replies_author_id_fkey" FOREIGN KEY ("author_id") REFERENCES "profiles"."profiles"("id") ON DELETE SET NULL;

CREATE INDEX "message_replies_message_id_idx" ON "info"."message_replies" USING "btree" ("message_id", "id");

CREATE INDEX "message_replies_author_id_idx" ON "info"."message_replies" USING "btree" ("author_id", "created_at" DESC);

-- Versions count up per kind from 1; published documents are immutable
CREATE OR REPLACE FUNCTION "info"."tr_documents_pre_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO ''
    AS $$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('info.documents.' || NEW.kind::text));

  SELECT COALESCE(max(version), 0) + 1 INTO NEW.version FROM info.documents WHERE kind = NEW.kind;

  RETURN NEW;
END;
$$;


CREATE OR REPLACE TRIGGER "tr_documents_pre_insert" BEFORE INSERT ON "info"."documents" FOR EACH ROW EXECUTE FUNCTION "info"."tr_documents_pre_insert"();

-- Accepts the current scripter_tos or community_tos version; repeating changes nothing
CREATE OR REPLACE FUNCTION "info"."accept_terms"("p_kind" "info"."kind", "p_version" integer) RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_kind NOT IN ('scripter_tos'::info.kind, 'community_tos'::info.kind) THEN
    RAISE EXCEPTION 'only the scripter and community terms are accepted' USING ERRCODE = 'check_violation';
  END IF;

  IF p_version IS DISTINCT FROM (SELECT max(d.version) FROM info.documents d WHERE d.kind = p_kind) THEN
    RAISE EXCEPTION 'only the current version can be accepted' USING ERRCODE = 'check_violation';
  END IF;

  INSERT INTO info.acceptances (user_id, kind, version) VALUES (auth.uid(), p_kind, p_version)
  ON CONFLICT DO NOTHING;
END;
$$;

CREATE OR REPLACE FUNCTION "info"."send_message"("p_admin" "uuid", "p_user" "uuid", "p_title" "text", "p_body" "text", "p_microcredits" bigint, "p_conversation" boolean) RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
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
$$;

CREATE OR REPLACE FUNCTION "info"."reply_message"("p_message" bigint, "p_body" "text") RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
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
$$;

CREATE OR REPLACE FUNCTION "info"."answer_message"("p_admin" "uuid", "p_message" bigint, "p_body" "text") RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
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
$$;

CREATE OR REPLACE FUNCTION "info"."close_conversation"("p_admin" "uuid", "p_message" bigint, "p_closed" boolean) RETURNS void
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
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
$$;

CREATE OR REPLACE FUNCTION "info"."read_replies"("p_admin" "uuid", "p_message" bigint, "p_up_to" bigint) RETURNS boolean
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
  WITH marked AS (
    UPDATE info.messages SET sender_unread = NULL
    WHERE id = p_message AND sent_by = p_admin AND sender_unread <= p_up_to
    RETURNING 1
  )
  SELECT EXISTS (SELECT 1 FROM marked);
$$;

CREATE OR REPLACE FUNCTION "info"."read_messages"("p_up_to" bigint) RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO ''
    SET "row_security" TO 'off'
    AS $$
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
$$;

ALTER TABLE "info"."documents" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "info"."acceptances" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "info"."messages" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "info"."message_replies" ENABLE ROW LEVEL SECURITY;

CREATE POLICY "SELECT for EVERYONE" ON "info"."documents" FOR SELECT USING (true);

CREATE POLICY "INSERT for ADMINISTRATOR" ON "info"."documents" FOR INSERT TO "authenticated" WITH CHECK ("profiles"."is_role"('administrator'::"profiles"."roles"));

-- Users read their own acceptances
CREATE POLICY "SELECT for OWNER" ON "info"."acceptances" FOR SELECT TO "authenticated" USING (("user_id" = ( SELECT "auth"."uid"() AS "uid")));

CREATE POLICY "SELECT for OWNER" ON "info"."messages" FOR SELECT TO "authenticated" USING (("user_id" = ( SELECT "auth"."uid"() AS "uid")));

CREATE POLICY "SELECT for OWNER" ON "info"."message_replies" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1 FROM "info"."messages" "m" WHERE ("m"."id" = "message_replies"."message_id"))));

GRANT USAGE ON SCHEMA "info" TO "anon", "authenticated", "service_role";

REVOKE ALL ON TABLE "info"."documents" FROM "anon", "authenticated";

GRANT SELECT ON TABLE "info"."documents" TO "anon", "authenticated";
GRANT INSERT ("kind", "content") ON TABLE "info"."documents" TO "authenticated";
GRANT ALL ON TABLE "info"."documents" TO "service_role";

REVOKE ALL ON FUNCTION "info"."tr_documents_pre_insert"() FROM PUBLIC, "anon", "authenticated";

REVOKE ALL ON TABLE "info"."acceptances" FROM "anon", "authenticated";
GRANT SELECT ON TABLE "info"."acceptances" TO "authenticated";
GRANT ALL ON TABLE "info"."acceptances" TO "service_role";

REVOKE ALL ON FUNCTION "info"."accept_terms"("p_kind" "info"."kind", "p_version" integer) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "info"."accept_terms"("p_kind" "info"."kind", "p_version" integer) TO "authenticated", "service_role";

REVOKE ALL ON TABLE "info"."messages" FROM "anon", "authenticated";
GRANT SELECT ("id", "user_id", "title", "body", "microcredits", "created_at", "read_at", "conversation", "closed_at", "activity") ON TABLE "info"."messages" TO "authenticated";
GRANT ALL ON TABLE "info"."messages" TO "service_role";

REVOKE ALL ON SEQUENCE "info"."message_activity" FROM "anon", "authenticated";
GRANT ALL ON SEQUENCE "info"."message_activity" TO "service_role";

REVOKE ALL ON TABLE "info"."message_replies" FROM "anon", "authenticated";
GRANT SELECT ("id", "message_id", "from_team", "body", "created_at") ON TABLE "info"."message_replies" TO "authenticated";
GRANT ALL ON TABLE "info"."message_replies" TO "service_role";

REVOKE ALL ON FUNCTION "info"."send_message"("p_admin" "uuid", "p_user" "uuid", "p_title" "text", "p_body" "text", "p_microcredits" bigint, "p_conversation" boolean) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "info"."send_message"("p_admin" "uuid", "p_user" "uuid", "p_title" "text", "p_body" "text", "p_microcredits" bigint, "p_conversation" boolean) TO "service_role";

REVOKE ALL ON FUNCTION "info"."reply_message"("p_message" bigint, "p_body" "text") FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "info"."reply_message"("p_message" bigint, "p_body" "text") TO "authenticated";

REVOKE ALL ON FUNCTION "info"."answer_message"("p_admin" "uuid", "p_message" bigint, "p_body" "text") FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "info"."answer_message"("p_admin" "uuid", "p_message" bigint, "p_body" "text") TO "service_role";

REVOKE ALL ON FUNCTION "info"."close_conversation"("p_admin" "uuid", "p_message" bigint, "p_closed" boolean) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "info"."close_conversation"("p_admin" "uuid", "p_message" bigint, "p_closed" boolean) TO "service_role";

REVOKE ALL ON FUNCTION "info"."read_replies"("p_admin" "uuid", "p_message" bigint, "p_up_to" bigint) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "info"."read_replies"("p_admin" "uuid", "p_message" bigint, "p_up_to" bigint) TO "service_role";

REVOKE ALL ON FUNCTION "info"."read_messages"("p_up_to" bigint) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION "info"."read_messages"("p_up_to" bigint) TO "authenticated";
