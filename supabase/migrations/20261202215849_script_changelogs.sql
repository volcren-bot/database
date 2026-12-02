-- Revisions carry an optional changelog, and the webapp posts each script to Discord once (protected.announced_at): scripts already public count as posted.

SET local check_function_bodies = off;

ALTER TABLE "scripts"."protected"
  ADD COLUMN "changelog" text;

ALTER TABLE "scripts"."protected"
  ADD COLUMN "announced_at" timestamp WITH time zone;

ALTER TABLE "scripts"."versions"
  ADD COLUMN "changelog" text;

CREATE OR REPLACE FUNCTION scripts.publish_version (
  script_id uuid,
  revision  integer
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_version scripts.versions;
  v_file text;
  v_author uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' AND (auth.uid() IS NULL OR profiles.is_banned(auth.uid()) OR NOT (
    scripts.is_author(auth.uid(), script_id) OR profiles.min_role(auth.uid(), 'moderator'::profiles.roles)
  ) OR NOT profiles.has_accepted_terms(auth.uid())) THEN
    RAISE EXCEPTION 'not allowed' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO v_version FROM scripts.versions v
  WHERE v.id = script_id AND v.revision = publish_version.revision
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'revision % of script % not found', revision, script_id;
  END IF;

  IF v_version.status <> 'pending' THEN
    RAISE EXCEPTION 'revision % is %, only a pending revision can be published', revision, v_version.status;
  END IF;

  FOREACH v_file IN ARRAY v_version.files LOOP
    IF NOT EXISTS (
      SELECT 1 FROM storage.objects o
      WHERE o.bucket_id = 'scripts'
        AND o.name = script_id::text || '/' || lpad(revision::text, 9, '0') || '/' || v_file
    ) THEN
      RAISE EXCEPTION 'file % of revision % is not uploaded', v_file, revision;
    END IF;
  END LOOP;

  -- Every revision is stored encrypted (set_version_key)
  IF NOT EXISTS (SELECT 1 FROM scripts.version_keys k WHERE k.id = script_id AND k.revision = publish_version.revision) THEN
    RAISE EXCEPTION 'revision % of script % has no encryption key', revision, script_id;
  END IF;

  IF v_version.checked_injector IS NULL OR v_version.problems IS NOT NULL THEN
    RAISE EXCEPTION 'revision % of script % has not passed the script check', revision, script_id USING ERRCODE = 'check_violation';
  END IF;

  IF EXISTS (SELECT 1 FROM scripts.injectors i WHERE i.version = v_version.checked_injector AND i.retired_at IS NOT NULL) THEN
    RAISE EXCEPTION 'revision % of script % was checked against retired injector %', revision, script_id, v_version.checked_injector USING ERRCODE = 'check_violation';
  END IF;

  -- The real sizes of a community author's files have to fit their storage, whatever was declared
  IF scripts.author_is_community(script_id) THEN
    SELECT p.author INTO v_author FROM scripts.protected p WHERE p.id = script_id;

    PERFORM pg_advisory_xact_lock(hashtext('scripts.storage.' || v_author::text));

    IF scripts.storage_used(v_author, false) > (SELECT c.max_community_bytes FROM scripts.config c) THEN
      RAISE EXCEPTION 'community storage limit reached' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  UPDATE scripts.versions v SET status = 'live', published_at = now(), injector = v_version.checked_injector
  WHERE v.id = script_id AND v.revision = publish_version.revision;

  UPDATE scripts.protected p SET revision = publish_version.revision, updated_at = now(),
    queueable = COALESCE((v_version.manifest ->> 'queueable')::boolean, false), broken = false,
    changelog = v_version.changelog
  WHERE p.id = script_id;
END;
$function$;

ALTER TABLE "scripts"."versions"
  ADD CONSTRAINT "versions_changelog_check"
    CHECK (((changelog IS NULL) OR ((changelog = btrim(changelog)) AND ((char_length(changelog) >= 1) AND (char_length(changelog) <= 2000)))));

REVOKE ALL ("changelog") ON TABLE "scripts"."versions" FROM "authenticated";

GRANT INSERT ("changelog") ON TABLE "scripts"."versions" TO "authenticated";

UPDATE scripts.protected p SET announced_at = now()
FROM scripts.scripts s
WHERE s.id = p.id AND s.published AND p.revision > 0;
