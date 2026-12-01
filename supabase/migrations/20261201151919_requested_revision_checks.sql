-- A check the script's author or a moderator asks for moves a live revision's pin even when its manifest turns auto_forward off.

SET local check_function_bodies = off;

DROP FUNCTION "scripts"."record_check"(uuid, integer, text, jsonb);

CREATE OR REPLACE FUNCTION scripts.record_check (
  p_script    uuid,
  p_revision  integer,
  p_injector  text,
  p_problems  jsonb,
  p_requested boolean DEFAULT false
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  SET row_security TO 'off'
  AS $function$
DECLARE
  v_problems jsonb := NULLIF(p_problems, '[]'::jsonb);
  v_checked scripts.injectors;
  v_version scripts.versions;
BEGIN
  SELECT * INTO v_checked FROM scripts.injectors i WHERE i.version = p_injector;

  IF NOT FOUND OR v_checked.retired_at IS NOT NULL THEN
    RAISE EXCEPTION 'a check names a registered injector that isn''t retired' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  UPDATE scripts.versions v
  SET checked_injector = p_injector, checked_at = now(), problems = v_problems
  WHERE v.id = p_script AND v.revision = p_revision
    AND v.status IN ('pending'::scripts.version_status, 'live'::scripts.version_status)
  RETURNING * INTO v_version;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'no pending or live revision % of script %', p_revision, p_script USING ERRCODE = 'no_data_found';
  END IF;

  IF v_version.status = 'live'::scripts.version_status
     AND v_problems IS NULL
     AND (p_requested OR COALESCE((v_version.manifest ->> 'auto_forward')::boolean, true))
     AND NOT EXISTS (
       SELECT 1 FROM scripts.injectors pinned
       WHERE pinned.version = v_version.injector AND pinned.retired_at IS NULL AND pinned.build >= v_checked.build
     ) THEN
    UPDATE scripts.versions v SET injector = p_injector
    WHERE v.id = p_script AND v.revision = p_revision;

    UPDATE scripts.protected p SET broken = false
    WHERE p.id = p_script AND p.revision = p_revision;

    v_version.injector := p_injector;
  END IF;

  IF v_version.status = 'live'::scripts.version_status THEN
    PERFORM webhooks.enqueue('script_check'::webhooks.event, jsonb_build_object(
        'script_id', p_script,
        'title', s.title,
        'url', s.url,
        'revision', p_revision,
        'checked_injector', p_injector,
        'injector', v_version.injector,
        'passed', v_problems IS NULL,
        'problem_count', COALESCE(jsonb_array_length(v_problems), 0),
        'problems', COALESCE((SELECT jsonb_agg(pr.value ORDER BY pr.ordinality) FROM jsonb_array_elements(v_problems) WITH ORDINALITY pr WHERE pr.ordinality <= 10), '[]'::jsonb)),
      pt.author)
    FROM scripts.scripts s JOIN scripts.protected pt ON pt.id = s.id
    WHERE s.id = p_script;
  END IF;
END;
$function$;

COMMENT ON COLUMN "scripts"."versions"."injector" IS 'The client release the loader runs the revision with. publish_version pins the one it passed; record_check moves a live revision to a newer one it passes, unless its manifest sets auto_forward to false and the check wasn''t requested by its author or a moderator.';

REVOKE ALL ON FUNCTION "scripts"."record_check"(uuid, integer, text, jsonb, boolean) FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION "scripts"."record_check"(uuid, integer, text, jsonb, boolean) TO "postgres", "service_role";
