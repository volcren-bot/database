-- The most files a revision can have becomes scripts.config.max_revision_files (500), checked when the revision is inserted, so it can be changed without a migration.

SET local check_function_bodies = off;

ALTER TABLE "scripts"."config"
  DROP CONSTRAINT "config_check";

ALTER TABLE "scripts"."config"
  ADD COLUMN "max_revision_files" integer NOT NULL DEFAULT 500;

CREATE OR REPLACE FUNCTION scripts.tr_versions_pre_insert()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_author uuid;
  v_max_files integer := (SELECT c.max_revision_files FROM scripts.config c);
BEGIN
  UPDATE scripts.protected
  SET last_revision = last_revision + 1
  WHERE id = NEW.id
  RETURNING last_revision, author INTO NEW.revision, v_author;

  NEW.status := 'pending';
  NEW.published_at := NULL;

  IF cardinality(NEW.files) > v_max_files THEN
    RAISE EXCEPTION 'a revision can have at most % files', v_max_files USING ERRCODE = 'check_violation';
  END IF;

  -- A single file is the entry. With several, the uploader has to say which one.
  IF NEW.entry IS NULL AND cardinality(NEW.files) = 1 THEN
    NEW.entry := NEW.files[1];
  ELSIF NEW.entry IS NULL THEN
    RAISE EXCEPTION 'a revision with several files needs an entry file' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- A community author declares each file's size; publish_version rechecks the real ones
  IF scripts.author_is_community(NEW.id) THEN
    IF cardinality(NEW.sizes) <> cardinality(NEW.files) THEN
      RAISE EXCEPTION 'every file needs its size' USING ERRCODE = 'check_violation';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('scripts.storage.' || v_author::text));

    IF scripts.storage_used(v_author) + (SELECT COALESCE(sum(z), 0) FROM unnest(NEW.sizes) z) > (SELECT c.max_community_bytes FROM scripts.config c) THEN
      RAISE EXCEPTION 'community storage limit reached' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION scripts.valid_files (
  files text[]
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  SELECT cardinality(files) >= 1
    AND cardinality(files) = (SELECT count(DISTINCT f) FROM unnest(files) f)
    AND NOT EXISTS (
      SELECT 1 FROM unnest(files) f
      WHERE f IS NULL
         OR char_length(f) > 200
         OR f !~ '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$'
         OR f ~ '(^|/)\.\.?(/|$)'
    );
$function$;

ALTER TABLE "scripts"."config"
  ADD CONSTRAINT "config_check"
    CHECK
    (((max_community_scripts > 0) AND (max_community_bytes > 0) AND (max_open_share_codes > 0) AND (max_share_code_days > 0) AND (redeem_max_failures > 0) AND
    (redeem_window_minutes > 0) AND (max_revision_files > 0)));

COMMENT ON COLUMN "scripts"."config"."max_revision_files" IS 'Files a revision can have, for every author (tr_versions_pre_insert).';
